import Foundation
import Combine
import UIKit

// MARK: - KnowledgeBaseService
//
// On-device RAG over the user's own files / pasted text. Index a document and
// it's chunked, embedded with `OnDeviceEmbedder` (no download, no network),
// and persisted to Application Support. At ask-time the assistant retrieves the
// most relevant chunks by cosine similarity and injects them as grounding
// context — "chat with your documents/codebase, fully offline."
//
// Everything stays on device: vectors live in a local JSON index, never
// uploaded. This is the flagship differentiator — no competitor offers private
// on-device RAG.

struct KBDocument: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var addedAt: Date
    var chunkCount: Int
    var byteCount: Int
}

struct KBChunk: Codable, Sendable {
    let id: UUID
    let docID: UUID
    let text: String
    let vector: [Float]
}

/// A retrieved chunk with its similarity score and originating document name.
struct KBRetrieval: Identifiable {
    let id: UUID
    let docName: String
    let text: String
    let score: Float
}

@MainActor
final class KnowledgeBaseService: ObservableObject {

    static let shared = KnowledgeBaseService()

    @Published private(set) var documents: [KBDocument] = []
    @Published private(set) var isIndexing = false
    /// When true the assistant augments answers with retrieved KB context.
    @Published var isEnabled: Bool {
        didSet { preferences.set(isEnabled, forKey: Self.enabledKey) }
    }

    private var chunks: [KBChunk] = []
    private lazy var embedder = OnDeviceEmbedder()
    private let storageURL: URL
    private let preferences: UserDefaults
    private let embedding: (@Sendable (String) async -> [Float]?)?
    private var importGeneration: UInt64 = 0
    private var importJobs: [UUID: Task<[KBChunk], Never>] = [:]
    /// True while index.json exists on disk but could not be read (for example
    /// on a background launch while the device is locked). Never overwrite it
    /// until a load succeeds or the user explicitly wipes.
    private var loadBlocked = false
    private let ioQueue = DispatchQueue(label: "com.codelens.knowledge-base.io", qos: .utility)
    private let stateLock = NSLock()
    nonisolated(unsafe) private var persistGeneration: UInt64 = 0
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []

    private static let enabledKey = "knowledgeBase.enabled"

    /// Guardrails so a giant paste can't OOM the embedder or balloon the index.
    private let maxCharsPerDoc = 600_000          // ~150k tokens of source
    private let chunkChars = 1_600                // ~400 tokens
    private let overlapChars = 200                // ~50 tokens
    private let maxChunksPerDoc = 400
    private let maxTotalChunks: Int

    /// True when on-device embeddings are usable (language model present).
    var isAvailable: Bool { embedding != nil || embedder.isAvailable }
    var totalChunks: Int { chunks.count }

    init(indexURL: URL? = nil, preferences: UserDefaults = .standard,
         maxTotalChunks: Int = 5_000,
         embedding: (@Sendable (String) async -> [Float]?)? = nil) {
        self.storageURL = indexURL ?? Self.indexURL
        self.preferences = preferences
        self.maxTotalChunks = max(0, maxTotalChunks)
        self.embedding = embedding
        isEnabled = preferences.bool(forKey: Self.enabledKey)
        load()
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
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func cancelImports() {
        importGeneration &+= 1
        importJobs.values.forEach { $0.cancel() }
        importJobs.removeAll()
        isIndexing = false
    }

    /// Cancel producers before deleting their output so a late import cannot
    /// restore private documents or recreate the index after a reset.
    func wipeFromDisk() {
        cancelImports()
        _ = nextPersistGeneration()
        loadBlocked = false
        documents.removeAll()
        chunks.removeAll()
        isEnabled = false
        preferences.removeObject(forKey: Self.enabledKey)
        ioQueue.sync { }
        try? FileManager.default.removeItem(at: storageURL)
    }

    // MARK: - Mutation

    /// Chunk + embed `text` and add it as a document named `name`. Embedding
    /// runs off the main actor; the index is updated and persisted on return.
    func addDocument(name: String, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isAvailable else {
            if !isAvailable {
                ToastCenter.shared.error("Knowledge Base unavailable",
                                         detail: "On-device embeddings aren't supported for this language.")
            }
            return
        }
        if chunks.count >= maxTotalChunks {
            ToastCenter.shared.error("Knowledge Base full",
                                     detail: "Remove older documents before indexing more.")
            return
        }
        let clipped = String(trimmed.prefix(maxCharsPerDoc))
        let generation = importGeneration
        let jobID = UUID()
        isIndexing = true
        defer {
            importJobs.removeValue(forKey: jobID)
            isIndexing = !importJobs.isEmpty
        }

        let docID = UUID()
        let embedding = self.embedding
        let chunkChars = self.chunkChars
        let overlapChars = self.overlapChars
        let maxChunks = self.maxChunksPerDoc

        let job = Task.detached(priority: .userInitiated) { () -> [KBChunk] in
            // Each import owns its NaturalLanguage objects.
            let worker = embedding == nil ? OnDeviceEmbedder() : nil
            let windows = Self.chunk(clipped, chunkChars: chunkChars,
                                     overlapChars: overlapChars, maxChunks: maxChunks)
            var out: [KBChunk] = []
            out.reserveCapacity(windows.count)
            for w in windows {
                guard !Task.isCancelled else { return [] }
                let vector: [Float]?
                if let embedding { vector = await embedding(w) }
                else { vector = worker?.embed(w) }
                guard let v = vector else { continue }
                out.append(KBChunk(id: UUID(), docID: docID, text: w, vector: v))
            }
            return out
        }
        importJobs[jobID] = job
        let newChunks = await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            job.cancel()
        }
        guard generation == importGeneration, !Task.isCancelled, !job.isCancelled else { return }

        guard !newChunks.isEmpty else {
            ToastCenter.shared.error("Couldn't index \(name)", detail: "No embeddable text found.")
            return
        }

        guard newChunks.count <= maxTotalChunks - chunks.count else {
            ToastCenter.shared.error("Knowledge Base full",
                                     detail: "Remove older documents before indexing more.")
            return
        }
        chunks.append(contentsOf: newChunks)
        documents.append(KBDocument(id: docID, name: name, addedAt: Date(),
                                    chunkCount: newChunks.count, byteCount: clipped.utf8.count))
        await persistAsync()
        HapticManager.impact(.medium)
        ToastCenter.shared.success("Added to Knowledge Base",
                                   detail: "\(name) · \(newChunks.count) chunks")
    }

    func removeDocument(_ id: UUID) {
        documents.removeAll { $0.id == id }
        chunks.removeAll { $0.docID == id }
        persist()
    }

    func clear() {
        cancelImports()
        documents.removeAll()
        chunks.removeAll()
        persistSync()
    }

    // MARK: - Retrieval

    /// Top-`k` chunks most similar to `query` (cosine), above `minScore`.
    func retrieve(query: String, topK: Int = 5, minScore: Float = 0.15) -> [KBRetrieval] {
        guard !chunks.isEmpty, let q = embedder.embed(query) else { return [] }
        let scored: [(KBChunk, Float)] = chunks.map { ($0, OnDeviceEmbedder.cosine(q, $0.vector)) }
        let docNames = Dictionary(uniqueKeysWithValues: documents.map { ($0.id, $0.name) })
        return scored
            .filter { $0.1 >= minScore }
            .sorted { $0.1 > $1.1 }
            .prefix(topK)
            .map { KBRetrieval(id: $0.0.id, docName: docNames[$0.0.docID] ?? "document", text: $0.0.text, score: $0.1) }
    }

    /// Rendered grounding block for the assistant prompt, or nil when the KB
    /// is empty/disabled or nothing relevant is found. Honors an approximate
    /// token budget (chars/4).
    func contextBlock(for query: String, tokenBudget: Int = 1_200) -> (block: String, sources: [String])? {
        guard isEnabled, !chunks.isEmpty else { return nil }
        let hits = retrieve(query: query, topK: 6)
        guard !hits.isEmpty else { return nil }

        var lines: [String] = [
            "KNOWLEDGE BASE CONTEXT — excerpts from the user's own files. Use them to answer and cite the [source] when you do. If they don't contain the answer, say so.",
            ""
        ]
        var usedChars = lines.joined().count
        let budgetChars = tokenBudget * 4
        var sources: [String] = []
        for h in hits {
            let entry = "[\(h.docName)]\n\(h.text)\n"
            if usedChars + entry.count > budgetChars { break }
            lines.append(entry)
            usedChars += entry.count
            if !sources.contains(h.docName) { sources.append(h.docName) }
        }
        lines.append("KNOWLEDGE BASE END")
        guard sources.count > 0 else { return nil }
        return (lines.joined(separator: "\n"), sources)
    }

    // MARK: - Chunking

    nonisolated static func chunk(_ text: String, chunkChars: Int, overlapChars: Int, maxChunks: Int) -> [String] {
        var out: [String] = []
        var cursor = text.startIndex
        while cursor < text.endIndex && out.count < maxChunks {
            let end = text.index(cursor, offsetBy: chunkChars, limitedBy: text.endIndex) ?? text.endIndex
            let snapEnd = snapToBoundary(in: text, range: cursor..<end)
            let raw = String(text[cursor..<snapEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty { out.append(raw) }
            if snapEnd >= text.endIndex { break }
            let advance = max(snapEnd.utf16Offset(in: text) - overlapChars,
                              cursor.utf16Offset(in: text) + 1)
            cursor = String.Index(utf16Offset: min(advance, text.utf16.count), in: text)
        }
        return out
    }

    nonisolated private static func snapToBoundary(in text: String, range: Range<String.Index>) -> String.Index {
        let candidates: Set<Character> = [".", "!", "?", "\n"]
        var idx = range.upperBound
        let lower = range.lowerBound
        while idx > lower {
            let prev = text.index(before: idx)
            if candidates.contains(text[prev]) { return idx }
            idx = prev
        }
        return range.upperBound
    }

    // MARK: - Persistence

    private struct Index: Codable, Sendable { var documents: [KBDocument]; var chunks: [KBChunk] }

    private static var indexURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KnowledgeBase", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.excludeFromBackup(dir)
        return dir.appendingPathComponent("index.json")
    }

    nonisolated private func nextPersistGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        persistGeneration &+= 1
        return persistGeneration
    }

    nonisolated private func isCurrentPersistGeneration(_ gen: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return persistGeneration == gen
    }

    private func persist() {
        guard !loadBlocked else { return }
        let snapshot = Index(documents: documents, chunks: chunks)
        let gen = nextPersistGeneration()
        let url = storageURL
        ioQueue.async { [weak self] in
            guard let self, self.isCurrentPersistGeneration(gen) else { return }
            Self.writeIndex(snapshot, to: url)
        }
    }

    private func persistAsync() async {
        guard !loadBlocked else { return }
        let snapshot = Index(documents: documents, chunks: chunks)
        let gen = nextPersistGeneration()
        let url = storageURL
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async { [weak self] in
                if let self, self.isCurrentPersistGeneration(gen) {
                    Self.writeIndex(snapshot, to: url)
                }
                continuation.resume()
            }
        }
    }

    private func persistSync() {
        guard !loadBlocked else { return }
        let snapshot = Index(documents: documents, chunks: chunks)
        let gen = nextPersistGeneration()
        let url = storageURL
        ioQueue.sync {
            guard isCurrentPersistGeneration(gen) else { return }
            Self.writeIndex(snapshot, to: url)
        }
    }

    nonisolated private static func writeIndex(_ index: Index, to url: URL) {
        do {
            let parent = url.deletingLastPathComponent()
            // A privacy reset removes the parent directory as well as the file.
            // Recreate it only when the user adds or edits the index again.
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            FileManager.excludeFromBackup(parent)
            let data = try JSONEncoder().encode(index)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            FileManager.excludeFromBackup(url)
        } catch {
            // Non-fatal: the in-memory index still works this session.
            Diagnostics.shared.error("knowledge base persist failed: \(error.localizedDescription)", category: "rag")
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            loadBlocked = false
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: storageURL)
        } catch {
            // Unreadable is not corrupt (e.g. locked device on background wake).
            // Keep the file untouched and retry when protected data unlocks.
            Diagnostics.shared.error("knowledge base read failed: \(error.localizedDescription)", category: "rag")
            loadBlocked = true
            return
        }
        loadBlocked = false
        let index: Index
        do {
            index = try JSONDecoder().decode(Index.self, from: data)
        } catch {
            Diagnostics.shared.error("knowledge base load failed: \(error.localizedDescription)", category: "rag")
            let quarantine = storageURL.deletingLastPathComponent()
                .appendingPathComponent("index-corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: storageURL, to: quarantine)
            FileManager.excludeFromBackup(quarantine)
            return
        }
        FileManager.excludeFromBackup(storageURL.deletingLastPathComponent())
        FileManager.excludeFromBackup(storageURL)

        let unsavedDocs = documents
        let unsavedChunks = chunks
        if unsavedDocs.isEmpty {
            documents = index.documents
            chunks = index.chunks
        } else {
            let unsavedIDs = Set(unsavedDocs.map(\.id))
            let mergedDocs = unsavedDocs + index.documents.filter { !unsavedIDs.contains($0.id) }
            let mergedChunks = unsavedChunks + index.chunks.filter { !unsavedIDs.contains($0.docID) }
            documents = mergedDocs
            chunks = mergedChunks
            persist()
        }
    }
}
