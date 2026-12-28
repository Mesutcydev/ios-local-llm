import Foundation
import UIKit

// MARK: - Persistent conversation storage
// Saves to ~/Documents/conversations.json via Codable.
// Each conversation is a named list of messages.

@MainActor
final class ConversationStore: ObservableObject {
    static let shared = ConversationStore()

    @Published private(set) var conversations: [StoredConversation] = []

    private let fileURL: URL
    /// True while conversations.json exists but could not be read. Nothing is
    /// saved over the file until a load succeeds.
    private var loadBlocked = false

    private let decoder = JSONDecoder()
    private let ioQueue = DispatchQueue(label: "com.codelens.conversation-store.io", qos: .utility)
    private let stateLock = NSLock()
    nonisolated(unsafe) private var saveGeneration: UInt64 = 0
    nonisolated(unsafe) private var saveTask: Task<Void, Never>?
    nonisolated(unsafe) private var persistRetryCount = 0
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []

    private static var defaultFileURL: URL {
        let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Conversations", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("conversations.json")
    }

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let target = Self.defaultFileURL
            // One-time migration out of Documents/ (which is visible in Files
            // via UIFileSharingEnabled) into Application Support/Conversations/.
            let legacy = FileManager.default
                .urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("conversations.json")
            let fm = FileManager.default
            if !fm.fileExists(atPath: target.path), fm.fileExists(atPath: legacy.path) {
                try? fm.moveItem(at: legacy, to: target)
            }
            self.fileURL = target
        }
        decoder.dateDecodingStrategy = .iso8601
        load()
        // Retry a blocked load once the file can be read again.
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification,
                     UIApplication.didBecomeActiveNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.loadBlocked else { return }
                    self.load()
                }
            }
            observerTokens.append(token)
        }
    }

    deinit {
        saveTask?.cancel()
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - CRUD

    func create(title: String = "New Chat") -> StoredConversation {
        let conv = StoredConversation(title: title)
        conversations.insert(conv, at: 0)
        scheduleSave()
        return conv
    }

    func update(id: UUID, messages: [ChatMessage]) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].messages = messages.map(StoredMessage.init)
        conversations[idx].updatedAt = .now
        if conversations[idx].title == "New Chat", let first = messages.first(where: { $0.role == .user }) {
            conversations[idx].title = String(first.content.prefix(40))
        }
        scheduleSave()
    }

    func delete(id: UUID) {
        conversations.removeAll { $0.id == id }
        // Tombstone the id so an enabled iCloud sync propagates the deletion
        // to CloudKit instead of pulling the remote record back next sync.
        CloudSyncTombstones.mark(id)
        scheduleSave()
    }

    func messages(for id: UUID) -> [ChatMessage] {
        conversations.first(where: { $0.id == id })?.messages.map(\.chatMessage) ?? []
    }

    // Creates a new conversation or updates an existing one by id.
    func saveConversation(
        id: UUID,
        messages: [ChatMessage],
        contextMemory: ConversationContextMemory? = nil,
        assistantModelID: String? = nil
    ) {
        if let idx = conversations.firstIndex(where: { $0.id == id }) {
            conversations[idx].messages = messages.map(StoredMessage.init)
            conversations[idx].updatedAt = .now
            if conversations[idx].title == "New Chat", let first = messages.first(where: { $0.role == .user }) {
                conversations[idx].title = String(first.content.prefix(40))
            }
            conversations[idx].contextMemory = contextMemory
            if let assistantModelID {
                conversations[idx].assistantModelID = assistantModelID
            }
        } else {
            var conv = StoredConversation()
            conv.id = id
            conv.messages = messages.map(StoredMessage.init)
            conv.contextMemory = contextMemory
            conv.assistantModelID = assistantModelID
            if let first = messages.first(where: { $0.role == .user }) {
                conv.title = String(first.content.prefix(40))
            }
            conversations.insert(conv, at: 0)
        }
        scheduleSave()
    }

    func deleteConversations(at offsets: IndexSet) {
        offsets.map { conversations[$0].id }.forEach { delete(id: $0) }
    }

    /// Used by CloudSyncService to overwrite the local set after a pull.
    func replaceAll(with newSet: [StoredConversation]) {
        conversations = newSet.sorted { $0.updatedAt > $1.updatedAt }
        scheduleSave()
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            loadBlocked = false
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            // Unreadable is not corrupt. The file is protected until the
            // device is unlocked, so a launch while locked (a background
            // download finishing, for example) cannot read it. Keep the file,
            // save nothing over it, and retry when it becomes readable.
            Diagnostics.shared.error(
                "conversation read failed: \(error.localizedDescription)",
                category: "conversations"
            )
            loadBlocked = true
            return
        }
        loadBlocked = false
        let stored: [StoredConversation]
        do {
            stored = try decoder.decode([StoredConversation].self, from: data)
        } catch {
            Diagnostics.shared.error(
                "conversation load failed: \(error.localizedDescription)",
                category: "conversations"
            )
            // Quarantine the unreadable file so the next debounced save can't
            // silently overwrite the only copy of the user's history.
            let quarantine = fileURL.deletingLastPathComponent()
                .appendingPathComponent(
                    "conversations-corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: fileURL, to: quarantine)
            return
        }
        // One-time cleanup: older builds let a thinking model's raw "<think>…"
        // output become the conversation title (visible in History / Home).
        // Strip any reasoning so the list reads cleanly.
        var changed = false
        let loaded: [StoredConversation] = stored.map { conv in
            guard conv.title.contains("<think>") else { return conv }
            var c = conv
            c.title = Self.stripReasoningFromTitle(conv.title)
            changed = true
            return c
        }
        // Chats started while the load was blocked exist only in memory.
        let unsaved = conversations
        if unsaved.isEmpty {
            conversations = loaded
        } else {
            conversations = (unsaved + loaded.filter { l in !unsaved.contains { $0.id == l.id } })
                .sorted { $0.updatedAt > $1.updatedAt }
            changed = true
        }
        if changed { scheduleSave() }
    }

    /// Removes a `<think>…</think>` (or unclosed `<think>…`) block from a
    /// title; falls back to "Chat" when nothing usable remains.
    private static func stripReasoningFromTitle(_ raw: String) -> String {
        var s = raw
        if let close = s.range(of: "</think>", options: [.backwards]) {
            s = String(s[close.upperBound...])
        } else if let open = s.range(of: "<think>") {
            s = String(s[..<open.lowerBound])
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Chat" : String(s.prefix(60))
    }

    nonisolated private func nextSaveGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        saveGeneration &+= 1
        return saveGeneration
    }

    nonisolated private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return saveGeneration == gen
    }

    private func scheduleSave() {
        guard !loadBlocked else { return }
        let gen = nextSaveGeneration()
        saveTask?.cancel()
        let snapshot = conversations
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.isCurrentGeneration(gen) else { return }
            self.enqueuePersist(snapshot, generation: gen)
        }
    }

    nonisolated private func enqueuePersist(_ snapshot: [StoredConversation], generation: UInt64) {
        ioQueue.async { [weak self] in
            self?.persistLocked(snapshot, generation: generation)
        }
    }

    nonisolated private func persistLocked(_ snapshot: [StoredConversation], generation: UInt64) {
        // Discard stale writes or writes superseded by `flush()` / `clearAllForWipe()`.
        guard isCurrentGeneration(generation) else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            guard isCurrentGeneration(generation) else { return }
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // At-rest encryption: .completeUnlessOpen means the file is encrypted
            // until first unlock after boot, then stays accessible while the
            // device is unlocked.
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
            stateLock.lock(); persistRetryCount = 0; stateLock.unlock()
            guard isCurrentGeneration(generation) else { return }
            SpotlightIndexer.reindexAll(snapshot)
        } catch {
            guard isCurrentGeneration(generation) else { return }
            Diagnostics.shared.error(
                "conversation persist failed: \(error.localizedDescription)",
                category: "conversations"
            )
            stateLock.lock()
            let canRetry = persistRetryCount < 2
            if canRetry { persistRetryCount += 1 } else { persistRetryCount = 0 }
            stateLock.unlock()
            if canRetry {
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(750))
                    guard !Task.isCancelled, let self, self.isCurrentGeneration(generation) else { return }
                    self.enqueuePersist(snapshot, generation: generation)
                }
            } else {
                Task { @MainActor in
                    ToastCenter.shared.error(
                        "Couldn't save conversations",
                        detail: "Your latest changes may be lost if the app closes. Try again."
                    )
                }
            }
        }
    }

    /// Cancel the debounce and persist immediately. Call on scene-phase
    /// background so the user's most recent turn isn't lost if the app is
    /// suspended/terminated within the 500 ms save window.
    func flush() {
        guard !loadBlocked else { return }
        let gen = nextSaveGeneration()
        saveTask?.cancel()
        saveTask = nil
        let snapshot = conversations
        ioQueue.sync {
            persistLocked(snapshot, generation: gen)
        }
    }

    /// Clear all in-memory conversations for a privacy wipe. Advances the
    /// generation counter, clears `loadBlocked`, invalidates pending Spotlight
    /// work, and drains the serial I/O queue so no in-flight debounced save
    /// can rewrite conversations.json or rebuild Spotlight after
    /// WipeAllDataService deletes them.
    func clearAllForWipe() {
        loadBlocked = false
        SpotlightIndexer.cancelPendingForWipe()
        _ = nextSaveGeneration()
        saveTask?.cancel()
        saveTask = nil
        conversations = []
        ioQueue.sync { }
    }

    /// Public title update — used by ConversationTitler.
    func setTitle(_ title: String, for id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].title = title
        conversations[idx].updatedAt = .now
        scheduleSave()
    }

    /// Persists model-facing long-conversation memory without rewriting the
    /// visible transcript (which may currently contain a streaming message).
    func setContextMemory(_ memory: ConversationContextMemory?, for id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].contextMemory = memory
        conversations[idx].updatedAt = .now
        scheduleSave()
    }

    // MARK: - Pagination

    /// Returns the most recent `pageSize` messages for a conversation, plus
    /// a flag indicating whether older messages exist. Use to lazy-load long
    /// chat histories instead of loading 500+ messages on conversation open.
    func recentMessages(for id: UUID, pageSize: Int = 200) -> (messages: [ChatMessage], hasMore: Bool) {
        guard let conv = conversations.first(where: { $0.id == id }) else {
            return ([], false)
        }
        let count = max(0, pageSize)
        if conv.messages.count <= count {
            return (conv.messages.map(\.chatMessage), false)
        }
        // Slice the stored transcript before restoring display messages. Long
        // histories should only allocate/convert the page the caller needs.
        return (conv.messages.suffix(count).map(\.chatMessage), conv.messages.count > count)
    }

    /// Returns the next-older window of messages for incremental scroll-back.
    /// `before` is the index from the end of the conversation (so callers
    /// can paginate without keeping cursors).
    func olderMessages(for id: UUID, before: Int, pageSize: Int = 200) -> [ChatMessage] {
        guard let conv = conversations.first(where: { $0.id == id }) else { return [] }
        let offset = min(conv.messages.count, max(0, before))
        let endIdx = conv.messages.count - offset
        let count = min(endIdx, max(0, pageSize))
        return conv.messages[(endIdx - count)..<endIdx].map(\.chatMessage)
    }
}

// MARK: - Codable models

struct StoredConversation: Identifiable, Codable, Sendable {
    var id: UUID
    var title: String
    var messages: [StoredMessage]
    /// Model selected for this thread. Optional keeps older conversation files
    /// decodable; nil means use the user's default assistant model.
    var assistantModelID: String?
    /// Bounded model-facing memory made from turns older than the live context
    /// window. The full transcript remains in `messages` for display/export.
    var contextMemory: ConversationContextMemory?
    var createdAt: Date
    var updatedAt: Date

    init(title: String = "New Chat") {
        self.id = UUID()
        self.title = title
        self.messages = []
        self.assistantModelID = nil
        self.contextMemory = nil
        self.createdAt = .now
        self.updatedAt = .now
    }

    // MARK: - Export

    private static let markdownDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df
    }()

    /// Plain markdown export — pastes nicely into Notes, Obsidian, GitHub, etc.
    var markdownExport: String {
        var out = "# \(title)\n\n"
        out += "_Created \(Self.markdownDateFormatter.string(from: createdAt)) · "
        out += "Last updated \(Self.markdownDateFormatter.string(from: updatedAt))_\n\n---\n\n"
        for m in messages where m.role != "system" {
            let heading = m.role == "user" ? "### You" : "### Assistant"
            out += "\(heading)\n\n\(m.content)\n\n"
        }
        return out
    }

    /// Structured JSON export for round-tripping back into the app.
    var jsonExport: Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(self)
    }

    /// True when any message body matches `query` (case-insensitive),
    /// or when the title matches. Empty query returns true.
    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || title.localizedStandardContains(q)
            || messages.contains { $0.content.localizedStandardContains(q) }
    }
}

struct StoredMessage: Codable, Sendable {
    var id: UUID
    var role: String        // "user" | "assistant" | "system"
    var content: String
    /// Hidden grounding used by the model for later turns. Optional keeps
    /// conversations written by older builds fully decodable.
    var modelContent: String?
    var timestamp: Date
    var generationTokensPerSecond: Double?
    var generationDuration: TimeInterval?
    var generationModelID: String?
    var generationExecutionLocation: ModelExecutionLocation?
    var hitTokenLimit: Bool?
    /// The reply was stopped, or was still streaming when it was saved.
    /// Optional keeps conversations written by older builds decodable.
    var wasInterrupted: Bool?
    /// Native tool-call payload for template replay (LFM3). Optional for
    /// backward compatibility with older conversation files.
    var toolCallJSON: String?
    /// Whether this reply used structured JSON output mode.
    var isJSONMode: Bool?
    /// Compressed thumbnail(s) attached to the turn. Optional for backward
    /// compatibility.
    var imageThumbnailData: Data?
    var imageThumbnails: [ChatMessage.ImageAttachment]?

    init(_ msg: ChatMessage) {
        self.id = msg.id
        self.role = msg.role.rawValue
        self.content = msg.content
        self.modelContent = msg.modelContent
        self.timestamp = msg.timestamp
        self.generationTokensPerSecond = msg.generationTokensPerSecond
        self.generationDuration = msg.generationDuration
        self.generationModelID = msg.generationModelID
        self.generationExecutionLocation = msg.generationExecutionLocation
        self.hitTokenLimit = msg.hitTokenLimit
        self.wasInterrupted = (msg.wasInterrupted || msg.isStreaming) ? true : nil
        self.toolCallJSON = msg.toolCallJSON
        self.isJSONMode = msg.isJSONMode ? true : nil
        self.imageThumbnailData = msg.imageThumbnailData
        self.imageThumbnails = msg.imageThumbnails.isEmpty ? nil : msg.imageThumbnails
    }

    var chatMessage: ChatMessage {
        ChatMessage(
            id: id,
            role: ChatMessage.Role(rawValue: role) ?? .user,
            content: content,
            modelContent: modelContent,
            timestamp: timestamp,
            wasInterrupted: wasInterrupted ?? false,
            imageThumbnailData: imageThumbnailData,
            imageThumbnails: imageThumbnails ?? [],
            isJSONMode: isJSONMode ?? false,
            generationTokensPerSecond: generationTokensPerSecond,
            generationDuration: generationDuration,
            generationModelID: generationModelID,
            generationExecutionLocation: generationExecutionLocation,
            hitTokenLimit: hitTokenLimit,
            toolCallJSON: toolCallJSON
        )
    }
}

// MARK: - Conversation sharing

enum ConversationShareFormatter {
    /// A clean, portable transcript for the system share sheet.
    ///
    /// System prompts and tool plumbing are deliberately omitted because they
    /// are not part of the visible conversation. Streaming placeholders with
    /// no content are omitted as well.
    static func markdown(title: String, messages: [ChatMessage]) -> String {
        let turns = messages.compactMap { message -> String? in
            let content = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }

            let heading: String
            switch message.role {
            case .user:
                heading = String(localized: "You")
            case .assistant:
                heading = String(localized: "Assistant")
            case .system, .tool:
                return nil
            }
            return "### \(heading)\n\n\(content)"
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = cleanTitle.isEmpty ? String(localized: "Conversation") : cleanTitle
        return (["# \(displayTitle)"] + turns).joined(separator: "\n\n")
    }
}

// MARK: - Long-conversation context compaction

/// Persistent, model-facing memory for the part of a transcript that no
/// longer fits verbatim. `compactedThroughMessageID` makes compaction
/// incremental: later sends summarize only newly-expired turns.
struct ConversationContextMemory: Codable, Equatable, Sendable {
    var summary: String
    var compactedThroughMessageID: UUID
    var updatedAt: Date
}

struct ConversationContextPreparation {
    var messages: [ChatMessage]
    var memory: ConversationContextMemory?
    var didCompact: Bool
}

enum ConversationContextCompactor {
    /// Start before the runtime's hard trim point, leaving room for attachment,
    /// web, tool, and chat-template overhead that is added after this pass.
    static let triggerFraction = 0.72
    static let recentDialogFraction = 0.46
    static let memoryFraction = 0.20

    static func prepare(
        messages: [ChatMessage],
        existingMemory: ConversationContextMemory?,
        maxTokens: Int
    ) -> ConversationContextPreparation {
        guard maxTokens > 0 else {
            return .init(messages: messages, memory: existingMemory, didCompact: false)
        }

        let systemMessages = messages.filter { $0.role == .system }
        let fullDialog = messages.filter { $0.role != .system }

        // If the stored boundary disappeared (for example after importing or
        // editing a transcript), discard the stale memory instead of hiding
        // unrelated messages behind an invalid cursor.
        let validMemory: ConversationContextMemory?
        let activeDialog: [ChatMessage]
        if let existingMemory,
           let boundary = fullDialog.firstIndex(where: {
               $0.id == existingMemory.compactedThroughMessageID
           }) {
            validMemory = existingMemory
            activeDialog = Array(fullDialog.suffix(from: boundary + 1))
        } else {
            validMemory = nil
            activeDialog = fullDialog
        }

        let current = assemble(
            systemMessages: systemMessages,
            memory: validMemory,
            dialog: activeDialog
        )
        let triggerTokens = max(1, Int(Double(maxTokens) * triggerFraction))
        guard estimateTokens(current) > triggerTokens else {
            return .init(messages: current, memory: validMemory, didCompact: false)
        }

        // Keep a generous recent suffix verbatim. Only compact a prefix ending
        // in a completed assistant/tool response so a user/assistant turn is
        // never split across memory and live context.
        let recentBudget = max(128, Int(Double(maxTokens) * recentDialogFraction))
        var recentCost = 0
        var provisionalCut = activeDialog.count
        for index in activeDialog.indices.reversed() {
            let cost = estimateTokens(activeDialog[index])
            if recentCost + cost > recentBudget, index < activeDialog.count - 2 {
                provisionalCut = index + 1
                break
            }
            recentCost += cost
            provisionalCut = index
        }

        guard provisionalCut > 0 else {
            return .init(messages: current, memory: validMemory, didCompact: false)
        }
        let completedCut = stride(from: provisionalCut, through: 1, by: -1)
            .first { cut in
                let role = activeDialog[cut - 1].role
                return role == .assistant || role == .tool
            }
        guard let cut = completedCut, activeDialog.count - cut >= 2 else {
            return .init(messages: current, memory: validMemory, didCompact: false)
        }

        let expired = Array(activeDialog[..<cut])
        let recent = Array(activeDialog[cut...])
        guard let boundaryID = expired.last?.id else {
            return .init(messages: current, memory: validMemory, didCompact: false)
        }

        let summary = mergedSummary(
            previous: validMemory?.summary,
            expired: expired,
            maxCharacters: max(600, Int(Double(maxTokens * 4) * memoryFraction))
        )
        let memory = ConversationContextMemory(
            summary: summary,
            compactedThroughMessageID: boundaryID,
            updatedAt: .now
        )
        return .init(
            messages: assemble(
                systemMessages: systemMessages,
                memory: memory,
                dialog: recent
            ),
            memory: memory,
            didCompact: true
        )
    }

    static func estimateTokens(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) { $0 + estimateTokens($1) }
    }

    private static func estimateTokens(_ message: ChatMessage) -> Int {
        message.contentForModel.count / 4 + 4
    }

    private static func assemble(
        systemMessages: [ChatMessage],
        memory: ConversationContextMemory?,
        dialog: [ChatMessage]
    ) -> [ChatMessage] {
        guard let memory else { return systemMessages + dialog }
        let memoryMessage = ChatMessage(
            id: memory.compactedThroughMessageID,
            role: .system,
            content: """
            [CONVERSATION MEMORY]
            This is a compact record of earlier turns. Use it as background \
            context, preserve stated goals and decisions, and defer to newer \
            verbatim messages if anything conflicts.

            \(memory.summary)
            """
        )
        return systemMessages + [memoryMessage] + dialog
    }

    private static func mergedSummary(
        previous: String?,
        expired: [ChatMessage],
        maxCharacters: Int
    ) -> String {
        var sections: [String] = []
        if let previous, !previous.isEmpty {
            sections.append("Earlier memory:\n\(previous)")
        }
        sections.append("Newly compacted turns:\n" + expired.map(summaryLine).joined(separator: "\n"))
        return bounded(sections.joined(separator: "\n\n"), maxCharacters: maxCharacters)
    }

    private static func summaryLine(_ message: ChatMessage) -> String {
        let label: String
        switch message.role {
        case .user: label = "User"
        case .assistant: label = "Assistant"
        case .tool: label = "Tool"
        case .system: label = "System"
        }
        var content = message.contentForModel
            .replacingOccurrences(of: "\\s+", with: " ",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if content.count > 700 {
            content = bounded(content, maxCharacters: 700)
        }
        if !message.imageThumbnails.isEmpty || message.imageThumbnailData != nil {
            content += " [image attached]"
        }
        return "- \(label): \(content)"
    }

    /// Preserve both the original goal at the beginning and the most recent
    /// compacted decisions at the end when memory itself reaches its cap.
    private static func bounded(_ text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        let marker = "\n[…older detail compacted…]\n"
        let available = max(0, maxCharacters - marker.count)
        let headCount = Int(Double(available) * 0.45)
        let tailCount = available - headCount
        return String(text.prefix(headCount)) + marker + String(text.suffix(tailCount))
    }
}
