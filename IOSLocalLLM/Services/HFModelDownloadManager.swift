import Foundation
import Combine

extension Notification.Name {
    static let hfModelDownloadCompleted = Notification.Name("hfModelDownloadCompleted")
    static let hfModelDownloadStarted = Notification.Name("hfModelDownloadStarted")
}

// MARK: - HFModelDownloadManager
// Generic resumable downloader for any Hugging Face repository.
//
// Usage:
//   let mgr = HFModelDownloadManager(
//       repoID:      "mlx-community/llava-fastvithd_0.5b_stage3_llm.fp16",
//       destination: URL(fileURLWithPath: "…/FastVLMModels/llava-fastvithd_0.5b_stage3_llm.fp16")
//   )
//   await mgr.start()
//
// File enumeration:
//   1. Uses the HF file-tree API to list every blob in the repo.
//   2. Skips files that are already fully present at the destination.
//   3. Interrupted transfers resume via URLSession resume data that
//      BackgroundDownloadCoordinator persists per source URL (no HTTP
//      Range handling of our own — the background session owns it).
//
// Thread safety: all @Published mutations happen on MainActor.

/// Pending "download this over cellular?" questions, shown by ContentView.
@MainActor
final class CellularDownloadPrompt: ObservableObject {
    static let shared = CellularDownloadPrompt()
    struct Request {
        let downloader: HFModelDownloadManager
        let bytes: Int64
    }
    @Published private(set) var pending: Request?
    private var queue: [Request] = []

    func enqueue(downloader: HFModelDownloadManager, bytes: Int64) {
        if pending?.downloader === downloader || queue.contains(where: { $0.downloader === downloader }) {
            return
        }
        let req = Request(downloader: downloader, bytes: bytes)
        if pending == nil {
            pending = req
        } else {
            queue.append(req)
        }
    }

    func dismissCurrent() {
        pending = queue.isEmpty ? nil : queue.removeFirst()
    }
}

@MainActor
final class HFModelDownloadManager: ObservableObject, Identifiable {

    /// Optional secondary repository artifacts fetched into a subdirectory of
    /// `destination` (for example a paired DFlash2 speculative drafter that
    /// shares its target model's folder without duplicating target weights).
    struct CompanionSource: Hashable, Sendable {
        let repoID: String
        let branch: String
        let fileAllowlist: [String]
        let subdirectory: String
        /// Files from an earlier version of this companion, relative to
        /// `destination`. One of them counts as the whole companion, so an app
        /// update that switches the drafter doesn't ask for a new download.
        var alternatePaths: [String] = []

        var trackedAllowlistRules: [String] {
            fileAllowlist.map { rule in
                subdirectory.isEmpty ? rule : "\(subdirectory)/\(rule)"
            }
        }
    }

    // MARK: - Identity / config

    let id: String              // unique key, typically the repoID
    let repoID: String
    let branch: String
    let destination: URL
    /// If non-nil, only download files whose **path** matches the allowlist.
    /// Each entry is matched as a prefix (e.g. `"kitten_tts_nano.mlpackage/"`)
    /// OR exact equality (e.g. `"voices.npz"`).
    var fileAllowlist: [String]?
    let companionSources: [CompanionSource]

    /// Combined primary + companion tracked paths when allowlisted. Returns nil
    /// only for unallowlisted full-repo downloads with no companion sources.
    var allTrackedAllowlistRules: [String]? {
        if fileAllowlist == nil && companionSources.isEmpty { return nil }
        return (fileAllowlist ?? []) + companionSources.flatMap { $0.trackedAllowlistRules + $0.alternatePaths }
    }

    /// The rules that must be on disk for the download to count as installed.
    private var requiredAllowlistRules: [String]? {
        if fileAllowlist == nil && companionSources.isEmpty { return nil }
        return (fileAllowlist ?? []) + companionSources.flatMap { source in
            let hasAlternate = source.alternatePaths.contains {
                Self.isNonEmptyFile(destination.appendingPathComponent($0))
            }
            return hasAlternate ? [] : source.trackedAllowlistRules
        }
    }

    // MARK: - Published state

    @Published private(set) var state: DownloadState = .idle
    @Published private(set) var progress: Double = 0           // 0–1
    @Published private(set) var downloadedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var currentFile: String = ""
    @Published private(set) var filesDone: Int = 0
    @Published private(set) var filesTotal: Int = 0
    /// True after `pause()`: the files downloaded so far are still on disk
    /// and `start()` continues from them.
    /// Saved, so a pause survives a relaunch: the storage cleanup treats
    /// anything that is neither ready, active nor paused as a leftover.
    @Published private(set) var isPaused = false {
        didSet { if isPaused != oldValue { Self.setPaused(isPaused, forKey: resumeKey) } }
    }

    /// Structured category for the most-recent failure. Cleared when
    /// a new run starts. Catalog UI branches on this to decide whether
    /// to show a generic Retry button or the auth-specific "Set Token"
    /// CTA. .none means either no failure or a non-categorized one.
    @Published private(set) var lastFailureKind: FailureKind = .none

    enum FailureKind: Equatable {
        case none
        case generic
        case tokenRequired    // 401/403 with no token sent
        case tokenRejected    // 401/403 with a token sent (invalid / no access)
    }

    enum DownloadState: Equatable {
        case idle
        case enumerating            // fetching file list from HF API
        case downloading
        case ready                  // all files present
        case failed(String)

        var isActive: Bool {
            self == .enumerating || self == .downloading
        }

        static func == (lhs: DownloadState, rhs: DownloadState) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.enumerating, .enumerating),
                 (.downloading, .downloading), (.ready, .ready): return true
            case (.failed(let a), .failed(let b)): return a == b
            default: return false
            }
        }
    }

    // MARK: - Private

    private var downloadTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var cleanupID: UUID?
    private var cleanupError: Error?
    private var isDeleting = false
    private var generation = UUID()
    /// The user agreed to this download over cellular; persisted while the
    /// download is in flight so background relaunches don't stall on a repeat
    /// prompt.
    var cellularConfirmed = false {
        didSet {
            if cellularConfirmed {
                Self.setCellularConfirmed(true, forKey: resumeKey)
            }
        }
    }
    /// Preserves `.isPaused` if a resumed download pauses for the cellular alert.
    private var wasPausedBeforeStart = false
    /// File the background session is writing right now, so `pause()` can
    /// stop exactly that transfer (several catalog entries share a folder).
    private var currentFileDestination: URL?
    /// Background wake token held across the `downloadFile` -> next-shard
    /// `URLSessionTask.resume()` boundary so iOS does not suspend multi-shard
    /// downloads while verifying checksums or preparing the next shard.
    private var backgroundTransitionToken: UUID?
    private let fetchData: (URLRequest) async throws -> (Data, URLResponse)

    // MARK: - Init

    init(
        repoID: String,
        destination: URL,
        branch: String = "main",
        fileAllowlist: [String]? = nil,
        companionSources: [CompanionSource] = [],
        fetchData: @escaping (URLRequest) async throws -> (Data, URLResponse) = {
            try await URLSession.shared.data(for: $0)
        }
    ) {
        self.id               = repoID
        self.repoID           = repoID
        self.branch           = branch
        self.destination      = destination
        self.fileAllowlist    = fileAllowlist
        self.companionSources = companionSources
        self.fetchData        = fetchData
        let key = Self.makeResumeKey(
            repoID: repoID,
            branch: branch,
            fileAllowlist: fileAllowlist,
            companionSources: companionSources
        )
        self.cellularConfirmed = Self.isCellularConfirmed(forKey: key)
        self.isPaused = Self.pausedKeys().contains(key)
    }

    private static func makeResumeKey(
        repoID: String,
        branch: String,
        fileAllowlist: [String]?,
        companionSources: [CompanionSource]
    ) -> String {
        var parts = [repoID, branch] + (fileAllowlist ?? [])
        for source in companionSources {
            parts.append("companion:\(source.repoID)@\(source.branch):\(source.subdirectory)")
            parts.append(contentsOf: source.fileAllowlist)
        }
        return parts.joined(separator: "|")
    }

    // MARK: - Public API

    func start() {
        guard ConsumerModelPolicy.allows(repoID: repoID) else {
            state = .failed("This model's research-only license excludes use in a consumer product. Choose a different model.")
            return
        }
        guard !state.isActive, !isDeleting else { return }
        let pendingCleanup = cleanupTask
        let runID = UUID()
        generation = runID
        // Claim the slot synchronously: two taps must not enqueue two runs.
        wasPausedBeforeStart = isPaused
        state = .enumerating
        isPaused = false
        downloadTask = Task {
            await pendingCleanup?.value
            guard !Task.isCancelled, generation == runID else { return }
            if let pendingError = cleanupError {
                // Surface once, then clear — a transient cleanup failure must
                // not permanently block every future start.
                cleanupError = nil
                state = .failed(pendingError.localizedDescription)
                return
            }
            await run()
        }
        NotificationCenter.default.post(
            name: .hfModelDownloadStarted,
            object: self,
            userInfo: ["repoID": repoID]
        )
    }

    /// Stops the download and deletes everything it wrote.
    func cancel() { stop(keepingFiles: false) }

    /// Stops the download but keeps every byte on disk. `start()` skips the
    /// finished files and resumes the interrupted one where it stopped.
    func pause() {
        guard state.isActive else { return }
        stop(keepingFiles: true)
        isPaused = true
    }

    private func stop(keepingFiles: Bool, preservingSharedPaths: Set<String> = []) {
        generation = UUID()
        let cancellationGeneration = generation
        let identifier = UUID()
        cleanupID = identifier
        let previous = downloadTask
        let previousCleanup = cleanupTask
        if keepingFiles, let file = currentFileDestination {
            // Ask URLSession for resume data before the task is torn down.
            BackgroundDownloadCoordinator.shared.pause(destination: file)
        }
        previous?.cancel()
        downloadTask = nil
        isPaused = false
        cleanupTask = Task {
            await previousCleanup?.value
            // URLSession cancellation is scoped to the exact file task. Wait
            // for its delegate/continuation and the old run before deleting.
            await previous?.value
            if !keepingFiles {
                Self.setCellularConfirmed(false, forKey: resumeKey)
                do {
                    try removeTrackedFiles(preserving: preservingSharedPaths)
                    cleanupError = nil
                } catch {
                    cleanupError = error
                    if generation == cancellationGeneration { state = .failed(error.localizedDescription) }
                }
            }
            if cleanupID == identifier { cleanupID = nil }
        }
        if state.isActive { state = .idle }
    }

    /// Also used by callers that must wait before removing registry entries.
    func waitForCleanup() async {
        await cleanupTask?.value
    }

    /// True while a cancellation's file cleanup is still running. The orphan
    /// sweep must treat this destination as active so it can't delete files
    /// out from under the manager's own removal.
    var isCleaningUp: Bool { cleanupID != nil }

    func delete() async throws {
        try await delete(preservingSharedPaths: [])
    }

    func delete(preservingSharedPaths sharedPaths: Set<String>) async throws {
        guard !isDeleting else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "A deletion is already in progress."
            ])
        }
        isDeleting = true
        defer { isDeleting = false }
        stop(keepingFiles: false, preservingSharedPaths: sharedPaths)
        await waitForCleanup()
        if let cleanupError { throw cleanupError }
        if allTrackedAllowlistRules == nil, FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        reset()
    }

    func checkIfReady() {
        // Critical: don't override state when a download is actively running.
        // refreshAllStates() fires on every foreground transition, and without
        // this guard a partially-completed download would flip to .ready as
        // soon as the user backgrounds and returns to the app.
        if state.isActive || cleanupID != nil || isDeleting { return }
        let onDisk = stateOnDisk()
        if state != onDisk { state = onDisk }
        if onDisk == .ready { removeSupersededFiles() }
    }

    private func stateOnDisk() -> DownloadState {
        let fm = FileManager.default
        if let allowlist = requiredAllowlistRules {
            // Directory-rule downloads (e.g. Kokoro `.mlmodelc/` + `voices/`,
            // Supertonic `onnx/`) transfer smallest files first, so their root
            // directories become non-empty long before the big weight files
            // finish. While the download is recorded as in-flight from a prior
            // interrupted session, keep it `.idle` so auto-resume completes it.
            let hasDirectoryRule = allowlist.contains { $0.hasSuffix("/") }
            if hasDirectoryRule && Self.inFlightKeys().contains(resumeKey) { return .idle }
            if Self.inFlightKeys().contains(resumeKey) {
                let hasActivePart = allowlist.contains { rule in
                    guard !rule.hasSuffix("/") else { return false }
                    let url = destination.appendingPathComponent(rule)
                    return fm.fileExists(atPath: BackgroundDownloadCoordinator.partURL(for: url).path)
                }
                if hasActivePart { return .idle }
            }
            // For each rule, ensure at least one matching file exists.
            // Directory rules (ending in '/') require the directory to be non-empty.
            let allPresent = allowlist.allSatisfy { rule in
                let url = destination.appendingPathComponent(rule)
                if rule.hasSuffix("/") {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &isDir),
                          isDir.boolValue,
                          let contents = try? fm.contentsOfDirectory(atPath: url.path),
                          !contents.isEmpty else { return false }
                    // Compiled CoreML bundles always carry coremldata.bin at
                    // their root — and when a `weights/` subdir exists, its
                    // `weight.bin` must also be present and non-empty.
                    if rule.hasSuffix(".mlmodelc/") {
                        guard fm.fileExists(
                            atPath: url.appendingPathComponent("coremldata.bin").path
                        ) else { return false }
                        let weightsDir = url.appendingPathComponent("weights")
                        var weightsIsDir: ObjCBool = false
                        if fm.fileExists(atPath: weightsDir.path, isDirectory: &weightsIsDir),
                           weightsIsDir.boolValue {
                            let weightBin = weightsDir.appendingPathComponent("weight.bin")
                            if !Self.isNonEmptyFile(weightBin) { return false }
                        }
                        return true
                    }
                    return true
                }
                guard fm.fileExists(atPath: url.path),
                      let attrs = try? fm.attributesOfItem(atPath: url.path),
                      let size = attrs[.size] as? Int64 else { return false }
                return size > 0
            }
            return allPresent && uncheckedFiles().isEmpty ? .ready : .idle
        }
        if fm.fileExists(atPath: destination.path) {
            // For repos without an allowlist we expect a marker file.
            //   • MLX layout has `config.json` at the root — primary signal.
            //   • GGUF VLM layout has no config.json; instead it ships a
            //     pair: `<model>.gguf` + `mmproj-<model>.gguf`. Without
            //     this branch the bundled SmolVLM2-500M GGUF (copied into
            //     HFModels/ on first launch by BundledVLMInstaller) was
            //     scanned but rejected as not-ready, hiding the
            //     pre-installed model from Models → Installed and pushing
            //     users to re-download it.
            //   • Bare partial downloads with just a stray .tmp still
            //     don't trigger a false ready.
            return Self.looksReady(in: destination) && uncheckedFiles().isEmpty ? .ready : .idle
        }
        return .idle
    }

    /// Heuristic for "this directory holds a loadable model". Recognizes more
    /// valid shapes than a bare `config.json` check so legitimately-complete
    /// imports/downloads aren't rejected:
    ///   • `config.json`            — MLX / HF transformers layout
    ///   • `model_index.json`       — diffusers layout
    ///   • a complete GGUF pair     — llama.cpp VLM
    ///   • real weights + a tokenizer/processor companion — covers repos that
    ///     ship `tokenizer_config.json` but no top-level `config.json`
    /// Requiring an actual weights file present (not just JSON) keeps a
    /// partially-downloaded repo from flipping to a false "ready".
    static func looksReady(in dir: URL) -> Bool {
        let fm = FileManager.default
        // Same tokenizer rule as InstalledModelRegistry: an MLX folder
        // (config.json, not GGUF) without tokenizer files isn't loadable.
        // Otherwise a download cut off after the weights showed as installed
        // in Models but never appeared in the assistant picker.
        if fm.fileExists(atPath: dir.appendingPathComponent("config.json").path),
           !fm.fileExists(atPath: dir.appendingPathComponent("tokenizer.json").path),
           !fm.fileExists(atPath: dir.appendingPathComponent("tokenizer_config.json").path),
           !hasGGUFPair(in: dir), !LocalModelFileValidator.hasValidGGUFTextModel(in: dir) {
            return false
        }
        // Text GGUF files embed their tokenizer and metadata, so a single
        // valid standalone LLM GGUF is a complete model. Check before the
        // safetensors index guard so a hybrid repo that ships GGUF alongside a
        // safetensors index isn't rejected for un-downloaded safetensor shards.
        if hasGGUFPair(in: dir) || LocalModelFileValidator.hasValidGGUFTextModel(in: dir) {
            return true
        }
        // Sharded safetensors: when the index file is present, require EVERY
        // shard it references. config.json lands long before the multi-GB
        // shards finish, so the bare config.json check below marked partial
        // sharded downloads as installed.
        let indexURL = dir.appendingPathComponent("model.safetensors.index.json")
        if fm.fileExists(atPath: indexURL.path),
           let data = try? Data(contentsOf: indexURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let weightMap = json["weight_map"] as? [String: String] {
            let shards = Set(weightMap.values)
            return !shards.isEmpty && shards.allSatisfy { shard in
                isNonEmptyFile(dir.appendingPathComponent(shard))
            }
        }
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        let hasWeights = names.contains { name in
            let lower = name.lowercased()
            guard lower.hasSuffix(".safetensors") || lower.hasSuffix(".gguf")
                    || lower.hasSuffix(".bin") || lower.hasSuffix(".npz")
            else { return false }
            if lower.hasSuffix(".gguf") {
                return LocalModelFileValidator.isValidStandaloneGGUFLLM(dir.appendingPathComponent(name))
            }
            return isNonEmptyFile(dir.appendingPathComponent(name))
        }
        let hasCompanion = names.contains { n in
            n == "config.json" || n == "model_index.json"
                || n == "tokenizer_config.json" || n == "tokenizer.json"
                || n == "preprocessor_config.json" || n == "generation_config.json"
        }
        return hasWeights && hasCompanion
    }

    /// `model_type` of a repo whose config.json names its own loader
    /// (`requires_runtime`, e.g. Prism's Hadamard packs). MLX Swift can't load
    /// those, so downloading the weights would only waste gigabytes.
    static func customRuntimeModelType(in dir: URL) -> String? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["requires_runtime"] != nil else { return nil }
        return json["model_type"] as? String ?? "custom"
    }

    private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return false }
        return size.int64Value > 0
    }

    /// Resolves a repo-supplied relative path inside `root`, rejecting
    /// absolute paths, `..` traversal, and backslash separators so a
    /// malicious/compromised repository cannot write outside its folder.
    static func containedDestination(for relativePath: String, in root: URL) -> URL? {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\") else { return nil }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty,
              !components.contains(".."),
              !components.contains(".") else { return nil }
        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        let rootPath = root.standardizedFileURL.path
        let candidatePath = candidate.path
        guard candidatePath == rootPath
                || candidatePath.hasPrefix(rootPath + "/") else { return nil }
        return candidate
    }

    /// True when `dir` contains a complete GGUF VLM pair: at least one
    /// `<model>.gguf` (LLM weights) AND at least one `mmproj-*.gguf`
    /// (vision projector). Mirrors LlamaCppVLMService.hasGGUFPair so
    /// the readiness check agrees with the load path.
    private static func hasGGUFPair(in dir: URL) -> Bool {
        LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir)
    }

    // MARK: - Interrupted-download bookkeeping
    //
    // The file loop below lives in memory. When iOS terminates the app
    // mid-download the remaining files were never queued, and the model sat
    // half-installed until the user found it and tapped Download again. Each
    // run records itself here while it is transferring; a key still present
    // at the next launch means the run never finished, and
    // ModelDownloadCenter restarts it.

    private static let inFlightDefaultsKey = "hfDownloadsInFlight"
    private static let cellularConfirmedDefaultsKey = "hfDownloadsCellularConfirmed"

    /// Identifies this download across launches. Catalog entries can share a
    /// repo (the Whisper variants and companion-drafter presets), so the
    /// allowlist and companion sources are part of the key.
    var resumeKey: String {
        Self.makeResumeKey(
            repoID: repoID,
            branch: branch,
            fileAllowlist: fileAllowlist,
            companionSources: companionSources
        )
    }

    static func inFlightKeys() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: inFlightDefaultsKey) ?? [])
    }

    private func markInFlight(_ inFlight: Bool) {
        var keys = Self.inFlightKeys()
        if inFlight { keys.insert(resumeKey) } else { keys.remove(resumeKey) }
        UserDefaults.standard.set(Array(keys), forKey: Self.inFlightDefaultsKey)
    }

    /// Clears a stale in-flight key after a download finished while the app
    /// was terminated and was discovered ready on the next launch.
    func finalizeBackgroundCompletionIfNeeded() {
        guard state == .ready, Self.inFlightKeys().contains(resumeKey) else { return }
        markInFlight(false)
        Self.setCellularConfirmed(false, forKey: resumeKey)
        removeSupersededFiles()
        announceCompletion()
    }

    private static let pausedDefaultsKey = "hfDownloadsPaused"

    private static func pausedKeys() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: pausedDefaultsKey) ?? [])
    }

    private static func setPaused(_ paused: Bool, forKey key: String) {
        var keys = pausedKeys()
        if paused { keys.insert(key) } else { keys.remove(key) }
        UserDefaults.standard.set(Array(keys), forKey: pausedDefaultsKey)
    }

    private static func isCellularConfirmed(forKey key: String) -> Bool {
        let keys = Set(UserDefaults.standard.stringArray(forKey: cellularConfirmedDefaultsKey) ?? [])
        return keys.contains(key)
    }

    private static func setCellularConfirmed(_ confirmed: Bool, forKey key: String) {
        var keys = Set(UserDefaults.standard.stringArray(forKey: cellularConfirmedDefaultsKey) ?? [])
        if confirmed { keys.insert(key) } else { keys.remove(key) }
        UserDefaults.standard.set(Array(keys), forKey: cellularConfirmedDefaultsKey)
    }

    // MARK: - GGUF variant selection

    /// A GGUF repository usually publishes one model in a dozen
    /// quantizations, and hybrid repositories can also ship speculative
    /// decoding drafters (e.g. DSpark / DFlash) or raw PyTorch safetensors
    /// alongside the GGUF. Keeps one standalone LLM GGUF (4-bit preferred),
    /// one matching projector, and non-weight metadata files — dropping
    /// companion drafters and duplicate non-GGUF weight blobs when a GGUF
    /// model is selected.
    static func selectingOneGGUFVariant(from files: [HFFileMeta]) -> [HFFileMeta] {
        func isGGUF(_ file: HFFileMeta) -> Bool { file.name.lowercased().hasSuffix(".gguf") }
        func isProjector(_ file: HFFileMeta) -> Bool {
            LocalModelFileValidator.isGGUFProjectorName(file.name)
        }
        func isAuxiliary(_ file: HFFileMeta) -> Bool {
            LocalModelFileValidator.isAuxiliaryGGUFName(file.name)
        }
        func isDuplicateNonGGUFWeight(_ file: HFFileMeta) -> Bool {
            let lower = file.name.lowercased()
            return lower.hasSuffix(".safetensors")
                || lower.hasSuffix(".bin")
                || lower.hasSuffix(".npz")
                || lower.hasSuffix(".pt")
                || lower.hasSuffix(".pth")
                || lower.hasSuffix(".ckpt")
                || lower.hasSuffix(".onnx")
                || lower.hasSuffix(".h5")
                || lower.hasSuffix(".msgpack")
                || lower == "model.safetensors.index.json"
                || lower == "pytorch_model.bin.index.json"
        }
        // Split files ("-00001-of-00003.gguf") are one variant.
        func variant(_ file: HFFileMeta) -> String {
            file.path.lowercased().replacingOccurrences(
                of: #"-\d{5}-of-\d{5}\.gguf$"#, with: ".gguf", options: .regularExpression)
        }
        func choose(_ group: [HFFileMeta], preferring tag: String?) -> String? {
            let variants = Dictionary(grouping: group, by: variant)
            if let tag, let match = variants.keys.sorted().first(where: { $0.contains(tag) }) {
                return match
            }
            return variants.min { lhs, rhs in
                let lhsRank = LocalModelFileValidator.ggufQuantizationRank(lhs.key)
                let rhsRank = LocalModelFileValidator.ggufQuantizationRank(rhs.key)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                let lhsBytes = lhs.value.reduce(0) { $0 + $1.size }
                let rhsBytes = rhs.value.reduce(0) { $0 + $1.size }
                return lhsBytes != rhsBytes ? lhsBytes < rhsBytes : lhs.key < rhs.key
            }?.key
        }
        let ggufs = files.filter(isGGUF)
        let candidateModels = ggufs.filter { !isAuxiliary($0) }
        let primaryModels = candidateModels.filter {
            !LocalModelFileValidator.isDeprioritizedGGUFName($0.name)
        }
        let model = choose(primaryModels.isEmpty ? candidateModels : primaryModels, preferring: nil)
        let modelTag = model.flatMap(LocalModelFileValidator.ggufQuantizationTag)
        let projector = model == nil ? nil : choose(ggufs.filter(isProjector), preferring: modelTag)
        return files.filter { file in
            if isGGUF(file) {
                return variant(file) == model || variant(file) == projector
            }
            // Once a standalone GGUF model is selected, don't also fetch
            // multi-GB PyTorch/safetensors weights from the same repo.
            if model != nil && isDuplicateNonGGUFWeight(file) {
                return false
            }
            return true
        }
    }

    // MARK: - Core download loop

    private static func matchesAllowlistRule(_ file: HFFileMeta, rule: String) -> Bool {
        rule.hasSuffix("/") ? file.path.hasPrefix(rule) : file.path == rule
    }

    private func run() async {
        state = .enumerating
        reset(keepState: true)
        lastFailureKind = .none
        // Cleared on every exit; a key that survives means the app was
        // terminated mid-run (see "Interrupted-download bookkeeping").
        defer {
            markInFlight(false)
            releaseBackgroundTransition()
        }

        do {
            // The last file can finish overnight and the app open on a plane.
            if try await checkArrivedFiles(), stateOnDisk() == .ready {
                finishAlreadyDownloaded()
                return
            }
            // 1. List files from HF API (retried — the tree endpoint is
            //    rate-limited and 429s/5xxs under load like the LFS hosts).
            // Enumeration, size probes and transfers must use one revision.
            // A missing pin requires a catalog update, not different weights.
            let allFiles = try await withRetries { try await self.fetchFileList() }
            try Task.checkCancellation()
            var files: [HFFileMeta]
            if let allowlist = fileAllowlist {
                let missing = allowlist.filter { rule in
                    !allFiles.contains { Self.matchesAllowlistRule($0, rule: rule) }
                }
                guard missing.isEmpty else {
                    lastFailureKind = .generic
                    state = .failed("Required files are missing from \(repoID) at revision \(branch): \(missing.joined(separator: ", ")).")
                    return
                }
                files = allFiles.filter { f in
                    allowlist.contains { Self.matchesAllowlistRule(f, rule: $0) }
                }
            } else {
                files = Self.selectingOneGGUFVariant(from: allFiles)
                let hadGGUF = allFiles.contains { $0.name.lowercased().hasSuffix(".gguf") }
                let hasAnyWeight = files.contains { file in
                    let lower = file.name.lowercased()
                    return lower.hasSuffix(".gguf")
                        || lower.hasSuffix(".safetensors")
                        || lower.hasSuffix(".bin")
                        || lower.hasSuffix(".npz")
                }
                if hadGGUF && !hasAnyWeight {
                    lastFailureKind = .generic
                    state = .failed("No standalone GGUF model found in \(repoID). Companion draft or projector files cannot run on their own.")
                    return
                }
            }

            for source in companionSources {
                guard ConsumerModelPolicy.allows(repoID: source.repoID) else {
                    lastFailureKind = .generic
                    state = .failed("Companion model \(source.repoID) is excluded by policy.")
                    return
                }
                let sourceFiles = try await withRetries {
                    try await self.fetchFileList(repoID: source.repoID, branch: source.branch)
                }
                try Task.checkCancellation()
                let missing = source.fileAllowlist.filter { rule in
                    !sourceFiles.contains { Self.matchesAllowlistRule($0, rule: rule) }
                }
                guard missing.isEmpty else {
                    lastFailureKind = .generic
                    state = .failed("Required companion files are missing from \(source.repoID) at revision \(source.branch): \(missing.joined(separator: ", ")).")
                    return
                }
                let matched = sourceFiles.filter { f in
                    source.fileAllowlist.contains { Self.matchesAllowlistRule(f, rule: $0) }
                }
                files.append(contentsOf: matched.map { f in
                    let localPath = source.subdirectory.isEmpty ? f.path : "\(source.subdirectory)/\(f.path)"
                    return HFFileMeta(
                        path: localPath,
                        name: f.name,
                        size: f.size,
                        sha256: f.sha256,
                        sourceRepoID: source.repoID,
                        sourceBranch: source.branch,
                        remotePath: f.path
                    )
                })
            }

            guard !files.isEmpty else {
                state = .failed("No matching files found in repo \(repoID). Check the repo path or allowlist.")
                return
            }

            guard !Task.isCancelled else { return }

            // 2. Filter out already-complete files
            let pending = files.filter { !isComplete($0) }

            if pending.isEmpty {
                filesDone = files.count
                filesTotal = files.count
                finishAlreadyDownloaded()
                return
            }

            // 3. Compute total size. Files with unknown size (still 0 after
            //    HEAD) just don't contribute to the byte total — progress will
            //    still tick by file count.
            totalBytes  = files.map { max(0, $0.size) }.reduce(0, +)
            filesTotal  = files.count
            filesDone   = files.count - pending.count
            downloadedBytes = alreadyDownloadedBytes(files)
            if totalBytes > 0 {
                progress = min(1.0, Double(downloadedBytes) / Double(totalBytes))
            }

            // Disk space pre-check: refuse if not enough room. Headroom
            // scales with the download — max(200 MB, 5% of pending bytes) —
            // so a 40 GB fetch doesn't squeak by on a 200 MB margin.
            // Resumable `.part` files count only their remaining bytes (a
            // 21.76 GB Qwen 4 shard paused at 18 GB needs 3.76 GB, not 21.76).
            let pendingBytes = pending.reduce(Int64(0)) { sum, meta in
                let onDisk = bytesOnDisk(meta)
                if onDisk > 0 { return sum + max(0, meta.size - onDisk) }
                if let url = fileURL(for: meta), BackgroundDownloadCoordinator.willResume(url) {
                    return sum
                }
                return sum + max(0, meta.size)
            }
            // Wi-Fi only is off by default, so without this a 36 GB model
            // (including a resumed single-file download whose bytes sit in
            // opaque resume data) would transfer over cellular with no warning.
            let cellularBytes = max(pendingBytes, max(0, totalBytes - downloadedBytes))
            if cellularBytes >= 1_000_000_000, !cellularConfirmed,
               !AppSettings.shared.wifiOnlyDownloads,
               BackgroundDownloadCoordinator.shared.isOnExpensiveNetwork {
                state = .idle
                isPaused = wasPausedBeforeStart
                CellularDownloadPrompt.shared.enqueue(downloader: self, bytes: cellularBytes)
                return
            }
            if pendingBytes >= 1_000_000_000 {
                ToastCenter.shared.info(
                    "Large model download",
                    detail: "About \(pendingBytes.formattedBytes) will be stored on this device. Use Models → Storage Cleanup anytime to keep only the models you need."
                )
            }
            if pendingBytes > 0, let free = Self.freeDiskBytes() {
                let headroom: Int64 = max(200_000_000, pendingBytes / 20)
                if free < pendingBytes {
                    // Hard-fail ONLY when the raw bytes can't possibly fit.
                    // freeDiskBytes() (VolumeAvailableCapacityForImportantUsage)
                    // is an optimistic figure, so a strict free < bytes+headroom
                    // gate could falsely block a download that would actually
                    // succeed. Below this floor it genuinely can't fit.
                    let need  = pendingBytes.formattedBytes
                    let avail = free.formattedBytes
                    state = .failed(
                        "Not enough disk space. Need ~\(need) free, only \(avail) available. " +
                        "Delete other models or apps and retry."
                    )
                    ToastCenter.shared.error("Download cancelled — disk full",
                                              detail: "need \(need), have \(avail)")
                    return
                } else if free < pendingBytes + headroom {
                    // Tight but plausible — warn and let the authoritative
                    // per-file write errors gate it, rather than refusing here.
                    ToastCenter.shared.info("Low disk space",
                                            detail: "This download may fail if space runs out.")
                }
            }

            state = .downloading
            markInFlight(true)

            // 4. Create destination directory
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: true)
            // Model weights are large and re-downloadable — keep them out
            // of iCloud/iTunes backups. Directory-level exclusion covers
            // every file written beneath it.
            FileManager.excludeFromBackup(destination)

            // Drop a sidecar carrying the original repoID. The folder name is
            // a lossy `/` → `_` substitution and can't be reversed for repos
            // whose author or name contains an underscore (e.g.
            // `author/name_with_underscores`). ModelDownloadCenter reads this
            // file on cold start to recover the exact id.
            let sidecar = destination.appendingPathComponent(".repoID")
            try? repoID.data(using: .utf8)?
                .write(to: sidecar, options: [.atomic])

            // 5. Download each pending file, smallest first: config and
            //    tokenizer land before multi-GB weights, so an interrupted
            //    download can't look complete without its tokenizer, and an
            //    unloadable repo is refused before the big files.
            for meta in pending.sorted(by: { $0.size < $1.size }) {
                guard !Task.isCancelled else { return }
                if let modelType = Self.customRuntimeModelType(in: destination) {
                    throw NSError(domain: "HFDownload", code: -5, userInfo: [
                        NSLocalizedDescriptionKey:
                            "This model (\(modelType)) needs its publisher's own runtime and can't run in this app. Delete it in Models to free the space."
                    ])
                }
                currentFile = meta.path     // show full path, not just filename
                guard let dest = Self.containedDestination(
                    for: meta.path, in: destination
                ) else {
                    throw NSError(domain: "HFDownload", code: -4, userInfo: [
                        NSLocalizedDescriptionKey:
                            "The repository listed a file path outside the model folder."
                    ])
                }

                let parent = dest.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: true)

                // Snapshot the byte baseline EXCLUDING any `.part` bytes
                // already on disk for THIS file — BackgroundDownloadCoordinator
                // reports cumulative progress starting from `filePartial`, so
                // subtracting it here prevents double-counting resumed shards.
                alreadyDownloadedBytesSnapshot = max(0, downloadedBytes - bytesOnDisk(meta))

                _ = try await downloadFile(meta: meta, to: dest)
                try Task.checkCancellation()

                // Resync byte counter from disk so it survives reconnects.
                if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
                   let sz = attrs[.size] as? Int64 {
                    downloadedBytes = alreadyDownloadedBytesSnapshot + sz
                }
                filesDone += 1
                if totalBytes > 0 {
                    progress = min(1.0, Double(downloadedBytes) / Double(totalBytes))
                } else {
                    progress = Double(filesDone) / Double(max(filesTotal, 1))
                }
            }

            Self.setCellularConfirmed(false, forKey: resumeKey)
            state = .ready
            removeSupersededFiles()
            progress = 1.0
            currentFile = ""
            announceCompletion()

        } catch is CancellationError {
            // Pause or cancel: stop() already set the state.
        } catch let error where Self.isUserCancellation(error) {
            // URLSession surfaces a user cancel as NSURLErrorCancelled, not
            // CancellationError — treat it the same so a Cancel tap doesn't
            // show a "Download failed" toast.
        } catch let authErr as HFAuthError {
            guard !Task.isCancelled else { return }
            // Auth-specific failure: tag the kind so the catalog UI
            // can offer "Set Token" inline instead of a generic Retry.
            // Skip the failure toast in this case — the inline CTA
            // is a better surface than a transient toast for an
            // actionable error.
            switch authErr {
            case .tokenRequired: lastFailureKind = .tokenRequired
            case .tokenRejected: lastFailureKind = .tokenRejected
            }
            state = .failed(authErr.errorDescription ?? "Authentication required")
        } catch {
            guard !Task.isCancelled else { return }
            lastFailureKind = .generic
            state = .failed(error.localizedDescription)
            ToastCenter.shared.error("Download failed: \(repoID)",
                                      detail: error.localizedDescription)
        }
    }

    private func finishAlreadyDownloaded() {
        // Still recorded as in flight: the background session delivered the
        // last file while the app was not running. Announce it like any
        // completion so storage totals and pickers refresh.
        let finishedWhileAway = Self.inFlightKeys().contains(resumeKey)
        Self.setCellularConfirmed(false, forKey: resumeKey)
        state = .ready
        removeSupersededFiles()
        progress = 1.0
        if finishedWhileAway { announceCompletion() }
    }

    private func announceCompletion() {
        ToastCenter.shared.success("Downloaded \(repoID)")
        NotificationCenter.default.post(
            name: .hfModelDownloadCompleted,
            object: self,
            userInfo: ["repoID": repoID]
        )
    }

    // MARK: - HF file-tree API

    struct HFFileMeta {
        let path: String    // local path relative to destination (e.g. "DFlash2/model.gguf")
        let name: String    // last path component
        let size: Int64
        /// LFS sha256 from the tree API (`lfs.oid`), when the file is an
        /// LFS blob. Nil for plain git blobs and fallback enumerations —
        /// integrity verification is skipped in that case.
        let sha256: String?
        /// Override repository, revision, and remote path for companion files.
        let sourceRepoID: String?
        let sourceBranch: String?
        let remotePath: String?

        init(
            path: String,
            name: String,
            size: Int64,
            sha256: String? = nil,
            sourceRepoID: String? = nil,
            sourceBranch: String? = nil,
            remotePath: String? = nil
        ) {
            self.path = path
            self.name = name
            self.size = size
            self.sha256 = sha256
            self.sourceRepoID = sourceRepoID
            self.sourceBranch = sourceBranch
            self.remotePath = remotePath
        }
    }

    func fetchFileList() async throws -> [HFFileMeta] {
        try await fetchFileList(repoID: repoID, branch: branch)
    }

    private func fetchFileList(repoID targetRepoID: String, branch targetBranch: String) async throws -> [HFFileMeta] {
        // HF tree API with recursive=true to enumerate subdirectories
        // (mlpackage repos have files nested under <model>.mlpackage/...).
        // Also append &expand=true for richer metadata where supported.
        let urlString = "https://huggingface.co/api/models/\(targetRepoID)/tree/\(targetBranch)?recursive=true&expand=true"
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }

        var json: [[String: Any]] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            try Task.checkCancellation()
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw URLError(.badURL)
            }
            if let cursor {
                components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "cursor", value: cursor)]
            }
            guard let pageURL = components.url else { throw URLError(.badURL) }
            var request = URLRequest(url: pageURL)
            request.setValue("ios-local-llm/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 30
            HFTokenStore.authorize(&request)

            let (data, response) = try await fetchData(request)
            guard let http = response as? HTTPURLResponse else {
                throw NSError(domain: "HFDownload", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "No HTTP response from huggingface.co"
                ])
            }

            // Remote error bodies can contain account details; log only status.
            if http.statusCode != 200 {
                print("[HFDownload] File listing failed with HTTP \(http.statusCode)")
            }

            guard http.statusCode == 200 else {
                // Auth-specific paths surface as a structured `HFAuthError`
                // so the catalog UI can offer a "Set Token" CTA instead of
                // a generic failure toast. The distinction:
                //   • token absent + 401  → .tokenRequired (asks for token)
                //   • token present + 401 → .tokenRejected (token invalid/no access)
                //   • 403                 → .tokenRejected (terms-acceptance gated)
                if http.statusCode == 401 || http.statusCode == 403 {
                    let tokenPresent = HFTokenStore.authorizationHeaderValue() != nil
                    if tokenPresent {
                        throw HFAuthError.tokenRejected(repoID: targetRepoID)
                    } else {
                        throw HFAuthError.tokenRequired(repoID: targetRepoID)
                    }
                }
                let reason: String
                switch http.statusCode {
                case 404:
                    reason = targetBranch == "main"
                        ? "Repo \(targetRepoID) not found (404). Verify it exists at huggingface.co/\(targetRepoID)"
                        : "The selected revision \(targetBranch) of \(targetRepoID) is unavailable (404). Retry later or update the app's model catalog."
                case 429: reason = "Rate limited by huggingface.co (429). Wait a minute and retry."
                case 500...599: reason = "huggingface.co server error (\(http.statusCode)). Retry shortly."
                default:  reason = "huggingface.co returned HTTP \(http.statusCode) for \(targetRepoID)"
                }
                throw NSError(domain: "HFDownload", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: reason])
            }

            guard let raw = try? JSONSerialization.jsonObject(with: data) else {
                print("[HFDownload] File listing JSON could not be decoded")
                throw NSError(domain: "HFDownload", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: "Could not parse file tree from huggingface.co"
                ])
            }

            // Tree API can return either a top-level array OR a {tree: [...]} dict
            // depending on endpoint version. Handle both.
            let page: [[String: Any]]
            if let arr = raw as? [[String: Any]] {
                page = arr
            } else if let dict = raw as? [String: Any], let tree = dict["tree"] as? [[String: Any]] {
                page = tree
            } else if let dict = raw as? [String: Any], let siblings = dict["siblings"] as? [[String: Any]] {
                page = siblings    // /api/models/{repo} returns "siblings" with {rfilename}
            } else {
                print("[HFDownload] Unexpected file listing JSON shape")
                throw NSError(domain: "HFDownload", code: -3, userInfo: [
                    NSLocalizedDescriptionKey: "Unexpected response shape from huggingface.co"
                ])
            }

            try Task.checkCancellation()
            json.append(contentsOf: page)
            cursor = HFHubMetadata.nextCursor(fromLinkHeader: http.value(forHTTPHeaderField: "Link"))
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw NSError(domain: "HFDownload", code: -4, userInfo: [
                    NSLocalizedDescriptionKey: "Hugging Face returned a repeated file-list cursor. Retry the download."
                ])
            }
        } while cursor != nil

        var seenPaths = Set<String>()
        var blobs = try json.compactMap { item -> HFFileMeta? in
            // HF returns:
            //   tree API     → {path, type:"file"|"directory", size, lfs?}
            //   models API   → {rfilename, size?}
            let path = (item["path"] as? String) ?? (item["rfilename"] as? String)
            guard let path, seenPaths.insert(path).inserted else { return nil }
            // Reject directories (type-based or trailing slash)
            if let type_ = item["type"] as? String, type_ == "directory" || type_ == "tree" {
                return nil
            }
            if path.hasSuffix("/") { return nil }

            let size: Int64 = {
                if let n = item["size"] as? NSNumber { return n.int64Value }
                if let n = item["size"] as? Int      { return Int64(n) }
                if let lfs = item["lfs"] as? [String: Any] {
                    if let n = lfs["size"] as? NSNumber { return n.int64Value }
                    if let n = lfs["size"] as? Int      { return Int64(n) }
                }
                return 0
            }()
            // LFS blobs carry their sha256 as `lfs.oid` — captured so the
            // download can be integrity-checked after it completes.
            let oid = (item["lfs"] as? [String: Any])?["oid"] as? String
            let checksum = oid.flatMap(HFHubMetadata.normalizedSHA256)
            if oid != nil, checksum == nil {
                throw NSError(domain: "HFDownload", code: -5, userInfo: [
                    NSLocalizedDescriptionKey: "Hugging Face returned an invalid LFS checksum. Retry the download."
                ])
            }
            let name = URL(fileURLWithPath: path).lastPathComponent
            return HFFileMeta(path: path, name: name, size: size, sha256: checksum)
        }

        // Diagnostic — log what we found
        print("[HFDownload] \(targetRepoID): tree returned \(json.count) entries, \(blobs.count) files")

        // For any blob still reporting size 0, resolve real size via HEAD so
        // progress + isComplete checks work correctly. Probed concurrently
        // (mirrors probeStandardMLXFiles) — the previous sequential loop
        // serialized one round-trip per zero-size blob.
        let zeroSizeIndices = blobs.indices.filter { blobs[$0].size <= 0 }
        if !zeroSizeIndices.isEmpty {
            let resolved = await withTaskGroup(of: (Int, Int64?).self) { group in
                for i in zeroSizeIndices {
                    let path = blobs[i].path
                    group.addTask { [weak self] in
                        (i, await self?.headSize(for: path, repoID: targetRepoID, branch: targetBranch))
                    }
                }
                var sizes: [Int: Int64] = [:]
                for await (i, size) in group where (size ?? 0) > 0 {
                    sizes[i] = size
                }
                return sizes
            }
            for (i, real) in resolved {
                blobs[i] = HFFileMeta(path: blobs[i].path,
                                      name: blobs[i].name,
                                      size: real,
                                      sha256: blobs[i].sha256)
            }
        }

        // Fallback A: try /api/models/{repo} siblings endpoint
        if blobs.isEmpty && targetRepoID == repoID && targetBranch == branch {
            print("[HFDownload] Tree returned 0 files, trying siblings endpoint")
            if let sib = try? await fetchFileListViaSiblings(), !sib.isEmpty {
                return sib
            }
        }

        // Fallback B: probe a standard MLX-model file list via HEAD requests.
        // If the user is downloading e.g. `mlx-community/Qwen3-4B-Instruct-...`
        // we expect a known set of files. We HEAD each, keep the ones that
        // exist. This works even when both tree + siblings endpoints fail.
        if blobs.isEmpty && targetRepoID == repoID && targetBranch == branch {
            print("[HFDownload] Siblings empty, probing standard MLX file list")
            let probed = await probeStandardMLXFiles()
            if !probed.isEmpty { return probed }
        }

        return blobs
    }

    /// HEAD-probe a standard MLX/CoreML repo layout. Keeps every file that
    /// actually exists (200/206 response).
    private func probeStandardMLXFiles() async -> [HFFileMeta] {
        // Common files across MLX-quantised LLM repos + LLaVA-style VLM repos
        let candidates: [String] = [
            // Config / tokenizer
            "config.json",
            "tokenizer.json",
            "tokenizer_config.json",
            "special_tokens_map.json",
            "merges.txt",
            "vocab.json",
            "preprocessor_config.json",
            "generation_config.json",
            "chat_template.jinja",
            // Single safetensors
            "model.safetensors",
            // Sharded safetensors (probe up to 8 shards for big models)
            "model.safetensors.index.json",
            "model-00001-of-00002.safetensors",
            "model-00002-of-00002.safetensors",
            "model-00001-of-00003.safetensors",
            "model-00002-of-00003.safetensors",
            "model-00003-of-00003.safetensors",
            "model-00001-of-00004.safetensors",
            "model-00002-of-00004.safetensors",
            "model-00003-of-00004.safetensors",
            "model-00004-of-00004.safetensors",
            "model-00001-of-00005.safetensors",
            "model-00002-of-00005.safetensors",
            "model-00003-of-00005.safetensors",
            "model-00004-of-00005.safetensors",
            "model-00005-of-00005.safetensors",
        ]
        var results: [HFFileMeta] = []
        await withTaskGroup(of: HFFileMeta?.self) { group in
            for path in candidates {
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    guard let size = await self.headSize(for: path), size > 0 else { return nil }
                    return HFFileMeta(
                        path: path,
                        name: URL(fileURLWithPath: path).lastPathComponent,
                        size: size
                    )
                }
            }
            for await result in group {
                if let r = result { results.append(r) }
            }
        }
        print("[HFDownload] Standard-file probe found \(results.count) files in \(repoID)")
        return results
    }

    /// Fallback file enumeration via the model-info endpoint at the same revision.
    /// Returns less metadata (sizes via HEAD only) but works when tree fails.
    private func fetchFileListViaSiblings() async throws -> [HFFileMeta] {
        let revisionPath = branch == "main" ? "" : "/revision/\(branch)"
        let urlString = "https://huggingface.co/api/models/\(repoID)\(revisionPath)"
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("ios-local-llm/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        HFTokenStore.authorize(&request)
        let (data, _) = try await fetchData(request)
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let siblings = dict["siblings"] as? [[String: Any]] else { return [] }
        var blobs: [HFFileMeta] = []
        for s in siblings {
            guard let fname = s["rfilename"] as? String else { continue }
            let size = await headSize(for: fname) ?? 0
            blobs.append(HFFileMeta(
                path: fname,
                name: URL(fileURLWithPath: fname).lastPathComponent,
                size: size
            ))
        }
        print("[HFDownload] \(repoID): siblings returned \(blobs.count) files")
        return blobs
    }

    /// HEAD request to resolve a single file's content length when the tree
    /// API omitted it (LFS-pointer files in some repos).
    private func headSize(for path: String, repoID targetRepoID: String? = nil, branch targetBranch: String? = nil) async -> Int64? {
        let effectiveRepoID = targetRepoID ?? repoID
        let effectiveBranch = targetBranch ?? branch
        let encoded = path
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let urlString = "https://huggingface.co/\(effectiveRepoID)/resolve/\(effectiveBranch)/\(encoded)"
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("ios-local-llm/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        HFTokenStore.authorize(&request)
        do {
            let (_, response) = try await fetchData(request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200 else { return nil }
            if let len = http.value(forHTTPHeaderField: "Content-Length"),
               let bytes = Int64(len) { return bytes }
            if let lfsLen = http.value(forHTTPHeaderField: "X-Linked-Size"),
               let bytes = Int64(lfsLen) { return bytes }
            return nil
        } catch {
            return nil
        }
    }

    // MARK: - Single-file download
    //
    // Routes through BackgroundDownloadCoordinator so downloads keep running
    // when the user backgrounds the app. URLSession's background config does
    // not support partial-file Range resume directly, but it handles its own
    // resume data internally across app launches.

    /// Download URL for one repo file. Also the key its resume data is stored under.
    private func fileURL(for path: String, repoID targetRepoID: String? = nil, branch targetBranch: String? = nil) -> URL? {
        let effectiveRepoID = targetRepoID ?? repoID
        let effectiveBranch = targetBranch ?? branch
        // Percent-encode each path component so files with spaces, '+', etc work
        let encoded = path
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return URL(string: "https://huggingface.co/\(effectiveRepoID)/resolve/\(effectiveBranch)/\(encoded)")
    }

    private func fileURL(for meta: HFFileMeta) -> URL? {
        fileURL(
            for: meta.remotePath ?? meta.path,
            repoID: meta.sourceRepoID ?? repoID,
            branch: meta.sourceBranch ?? branch
        )
    }

    private func downloadFile(meta: HFFileMeta, to destination: URL) async throws -> Int64 {
        guard let url = fileURL(for: meta) else { throw URLError(.badURL) }

        if isComplete(meta) { return meta.size }

        // The file can arrive while the app isn't running, or the app can die
        // during the check below. The marker keeps a file nobody has checked
        // from counting as installed and holds the checksum it must have.
        let marker = Self.uncheckedMarker(for: destination)
        if let expected = meta.sha256 { try Data(expected.utf8).write(to: marker) }

        let snapshot = alreadyDownloadedBytesSnapshot
        let runID = generation
        currentFileDestination = destination
        defer { if generation == runID { currentFileDestination = nil } }

        // Retry transient failures (dropped connection, timeout, 5xx, 429,
        // CDN expiry, truncated stream) with exponential backoff + jitter
        // (Retry-After honored when sent). Permanent errors (origin 404/401/403)
        // are not retried — they won't fix themselves and the user needs to see them.
        let maxAttempts = 6
        var attempt = 0
        while true {
            do {
                try Task.checkCancellation()
                _ = try await BackgroundDownloadCoordinator.shared.download(
                    from: url,
                    to: destination,
                    expectedSize: meta.size,
                    onTaskRegistered: { [weak self] in
                        self?.releaseBackgroundTransition()
                    }
                ) { [weak self] received, _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == runID else { return }
                        self.downloadedBytes = snapshot + received
                        if self.totalBytes > 0 {
                            self.progress = min(1.0, Double(self.downloadedBytes) / Double(self.totalBytes))
                        }
                    }
                }
                // Hold the background wake open across checksum verification,
                // `downloadFile` return, and the outer loop's preparation until
                // the next shard's URLSessionTask is registered (or `run()` exits).
                acquireBackgroundTransition()

                // Integrity check: LFS blobs carry their sha256 in the tree
                // metadata. For chunked large files, BackgroundDownloadCoordinator
                // already computed the exact streaming sha256 during chunk
                // assembly — avoiding a 20–40 s flash re-read at 100%. If the
                // streaming hash is absent or disagrees, verify from disk
                // before discarding a multi-GB shard.
                if let expected = meta.sha256 {
                    let streamed = BackgroundDownloadCoordinator.shared.consumeComputedSHA256(for: destination)
                    let actual: String
                    if let streamed, streamed.caseInsensitiveCompare(expected) == .orderedSame {
                        actual = streamed
                    } else {
                        actual = try await Self.sha256Hex(of: destination)
                    }
                    if actual.caseInsensitiveCompare(expected) != .orderedSame {
                        try? FileManager.default.removeItem(at: destination)
                        BackgroundDownloadCoordinator.cleanupPartialFiles(for: destination, sourceURL: url)
                        throw NSError(domain: "HFDownload", code: Self.checksumMismatchCode,
                                      userInfo: [NSLocalizedDescriptionKey:
                                        "Checksum mismatch for \(meta.name) — file corrupted in transit."])
                    }
                    try? FileManager.default.removeItem(at: marker)
                }
                return meta.size
            } catch {
                attempt += 1
                if Task.isCancelled || Self.isUserCancellation(error) { throw CancellationError() }
                // Per-file 401/403 from Hugging Face origin (never redirected
                // CDN expiry, which BackgroundDownloadCoordinator maps to
                // `cdnExpiredCode`) map to HFAuthError so the catalog shows
                // the "Set Token" CTA instead of a generic Retry.
                let ns = error as NSError
                if ns.domain == "HFDownload", ns.code == 401 || ns.code == 403 {
                    if HFTokenStore.authorizationHeaderValue() != nil {
                        throw HFAuthError.tokenRejected(repoID: repoID)
                    } else {
                        throw HFAuthError.tokenRequired(repoID: repoID)
                    }
                }
                guard attempt < maxAttempts, Self.isRetryable(error) else { throw error }
                if Self.requiresFreshRestart(error) {
                    BackgroundDownloadCoordinator.clearResumeData(for: url)
                }
                print("[HFDownload] \(meta.name): attempt \(attempt) failed (\(error.localizedDescription)) — retrying")
                // The progress stays where it was: the next attempt reports
                // where it really resumed, usually the same place.
                try? await Task.sleep(nanoseconds: Self.retryDelayNs(attempt: attempt, error: error))
            }
        }
    }

    private func acquireBackgroundTransition() {
        guard backgroundTransitionToken == nil else { return }
        backgroundTransitionToken = BackgroundDownloadCoordinator.shared.beginBackgroundTransition()
    }

    private func releaseBackgroundTransition() {
        guard let token = backgroundTransitionToken else { return }
        backgroundTransitionToken = nil
        BackgroundDownloadCoordinator.shared.endBackgroundTransition(token)
    }

    /// Waits briefly until this download either enqueues its active
    /// `URLSessionDownloadTask` or leaves the active state. Used during
    /// terminated-app background wakes so `systemCompletionHandler` does not
    /// fire before the next shard has been handed to `nsurlsessiond`.
    func waitUntilEnqueuedOrSettled(timeoutSeconds: Double = 12) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            guard state.isActive else { return }
            if let dest = currentFileDestination,
               BackgroundDownloadCoordinator.shared.hasActiveTask(for: dest) {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Whether a download error is worth retrying. Network-layer hiccups,
    /// background session disconnects, POSIX resets, server-side
    /// throttling/5xx, CDN signed-URL expirations, truncated streams, and
    /// stale/corrupt URLSession resume/temp format errors (`NSCocoaErrorDomain`
    /// 259 / 3840) are retryable; origin client errors (404/401/403) are not.
    static func isRetryable(_ error: Error) -> Bool {
        if BackgroundDownloadCoordinator.isTransientNetworkError(error) {
            return true
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotDecodeRawData,
                 NSURLErrorCannotDecodeContentData,
                 NSURLErrorDownloadDecodingFailedMidStream,
                 NSURLErrorDownloadDecodingFailedToComplete:
                return true
            default:
                return false
            }
        }
        if ns.domain == NSCocoaErrorDomain {
            return ns.code == NSFileReadCorruptFileError
                || ns.code == NSPropertyListReadCorruptError
        }
        // BackgroundDownloadCoordinator surfaces HTTP failures as
        // domain "HFDownload" with the status code as `code`. Synthetic
        // negative codes cover checksum mismatch, CDN signed-URL expiry,
        // truncated transfers, stalled background sessions, and ETag change.
        if ns.domain == "HFDownload" {
            return ns.code == 429 || (500...599).contains(ns.code)
                || ns.code == checksumMismatchCode
                || ns.code == BackgroundDownloadCoordinator.cdnExpiredCode
                || ns.code == BackgroundDownloadCoordinator.truncatedTransferCode
                || ns.code == BackgroundDownloadCoordinator.backgroundStalledCode
                || ns.code == BackgroundDownloadCoordinator.etagChangedCode
        }
        return false
    }

    private static func requiresFreshRestart(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            return ns.code == NSFileReadCorruptFileError
                || ns.code == NSPropertyListReadCorruptError
        }
        if ns.domain == NSURLErrorDomain {
            return ns.code == NSURLErrorDownloadDecodingFailedMidStream
                || ns.code == NSURLErrorDownloadDecodingFailedToComplete
                || ns.code == NSURLErrorCannotDecodeRawData
                || ns.code == NSURLErrorCannotDecodeContentData
        }
        return ns.domain == "HFDownload" && (
            ns.code == checksumMismatchCode
                || ns.code == BackgroundDownloadCoordinator.truncatedTransferCode
                || ns.code == BackgroundDownloadCoordinator.cdnExpiredCode
                || ns.code == BackgroundDownloadCoordinator.etagChangedCode
        )
    }

    /// Synthetic "HFDownload"-domain code for a post-download sha256
    /// mismatch (real HTTP statuses are positive).
    private static let checksumMismatchCode = -4

    /// True when the error is URLSession's representation of a user cancel.
    /// URLSession cancels surface as NSURLErrorCancelled, not
    /// CancellationError — without this mapping a Cancel tap fell into the
    /// generic failure path and showed a "Download failed" toast.
    private static func isUserCancellation(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// Delay before retry number `attempt` (1-based). Honors a server
    /// `Retry-After` header when the failed response carried one (attached
    /// to the error's userInfo by BackgroundDownloadCoordinator); otherwise
    /// exponential backoff with ±25% jitter. Capped at 60 s either way.
    private static func retryDelayNs(attempt: Int, error: Error) -> UInt64 {
        let capSeconds: Double = 60
        if let retryAfter = (error as NSError).userInfo["Retry-After"] as? String,
           let seconds = Double(retryAfter), seconds > 0 {
            return UInt64(min(seconds, capSeconds) * 1_000_000_000)
        }
        let base = 1.5 * pow(2, Double(attempt - 1))      // 1.5s, 3s, 6s, …
        let jittered = base * Double.random(in: 0.75...1.25)
        return UInt64(min(jittered, capSeconds) * 1_000_000_000)
    }

    /// Runs `operation`, retrying transient failures (see `isRetryable`)
    /// with the same backoff policy as the per-file download loop.
    private func withRetries<T>(
        maxAttempts: Int = 3,
        _ operation: () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch {
                attempt += 1
                if Task.isCancelled || Self.isUserCancellation(error) { throw CancellationError() }
                guard attempt < maxAttempts, Self.isRetryable(error) else { throw error }
                print("[HFDownload] \(repoID): attempt \(attempt) failed (\(error.localizedDescription)) — retrying")
                try? await Task.sleep(nanoseconds: Self.retryDelayNs(attempt: attempt, error: error))
            }
        }
    }

    /// Streamed sha256 of a file, computed off the main actor so multi-GB
    /// weights don't stall the UI. Uses `.userInitiated` priority so Apple
    /// Silicon verifies on performance cores instead of throttled E-cores.
    private static nonisolated func sha256Hex(of url: URL) async throws -> String {
        let worker = Task.detached(priority: .userInitiated) {
            try HFHubMetadata.sha256Hex(ofFileAt: url)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // MARK: - Helpers

    private var alreadyDownloadedBytesSnapshot: Int64 = 0

    /// Returns the device's free disk space in bytes, or nil on failure.
    static func freeDiskBytes() -> Int64? {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return Int64(capacity)
    }

    private func isComplete(_ meta: HFFileMeta) -> Bool {
        guard let file = Self.containedDestination(for: meta.path, in: destination) else { return false }
        // Unknown sizes are never complete, so the download runs instead of
        // silently skipping the file. The match is exact: an oversized file
        // (error body appended, truncated retry merge, …) is as wrong as a
        // short one.
        guard meta.size > 0,
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? Int64 else { return false }
        return size == meta.size
    }

    private static let uncheckedSuffix = ".unchecked"

    /// Sits next to a file from the start of its download until its checksum
    /// has been verified.
    static func uncheckedMarker(for file: URL) -> URL {
        URL(fileURLWithPath: file.path + uncheckedSuffix)
    }

    /// Files of this model that have a marker. Models can share a folder, so
    /// another model's files are left out.
    private func uncheckedFiles() -> [URL] {
        guard let paths = FileManager.default.enumerator(atPath: destination.path) else { return [] }
        let rules = allTrackedAllowlistRules
        return paths.compactMap { entry in
            guard let path = entry as? String, path.hasSuffix(Self.uncheckedSuffix) else { return nil }
            let file = String(path.dropLast(Self.uncheckedSuffix.count))
            guard rules?.contains(where: { $0.hasSuffix("/") ? file.hasPrefix($0) : file == $0 }) ?? true else {
                return nil
            }
            return destination.appendingPathComponent(file)
        }
    }

    /// Checks files that arrived while the app wasn't running and deletes the
    /// damaged ones, so they download again. Works offline. Returns whether
    /// there was anything to check.
    private func checkArrivedFiles() async throws -> Bool {
        var checkedAny = false
        for file in uncheckedFiles() where FileManager.default.fileExists(atPath: file.path) {
            let marker = Self.uncheckedMarker(for: file)
            guard let expected = try? String(contentsOf: marker, encoding: .utf8) else { continue }
            var actual = BackgroundDownloadCoordinator.shared.consumeComputedSHA256(for: file)
            if actual?.caseInsensitiveCompare(expected) != .orderedSame {
                actual = try await Self.sha256Hex(of: file)
            }
            try Task.checkCancellation()
            if actual?.caseInsensitiveCompare(expected) != .orderedSame {
                try FileManager.default.removeItem(at: file)
            }
            try FileManager.default.removeItem(at: marker)
            checkedAny = true
        }
        return checkedAny
    }

    private func removeSupersededFiles() {
        removeSupersededProjectors()
        removeSupersededCompanions()
    }

    /// A pinned revision can swap its projector (LFM3 Q8_0 → Q4_K_M). Once the
    /// allowlisted one is on disk, delete the others: the loader takes the
    /// first `mmproj*.gguf` it finds, and the old file wastes hundreds of MB.
    private func removeSupersededProjectors() {
        let isProjector = { (name: String) in
            name.lowercased().hasSuffix(".gguf") && LocalModelFileValidator.isGGUFProjectorName(name)
        }
        guard let wanted = fileAllowlist?.filter(isProjector), !wanted.isEmpty,
              let names = try? FileManager.default.contentsOfDirectory(atPath: destination.path) else { return }
        for name in names where isProjector(name) && !wanted.contains(name) {
            try? FileManager.default.removeItem(at: destination.appendingPathComponent(name))
        }
    }

    /// Once the current drafter is complete, the one it replaced is only
    /// wasted storage: the loader always takes the current one first.
    private func removeSupersededCompanions() {
        for source in companionSources where !source.alternatePaths.isEmpty {
            let current = source.trackedAllowlistRules.map { destination.appendingPathComponent($0) }
            guard !current.isEmpty, current.allSatisfy(Self.isNonEmptyFile) else { continue }
            for path in source.alternatePaths {
                try? FileManager.default.removeItem(at: destination.appendingPathComponent(path))
            }
        }
    }

    private func sourceURLForTrackedRule(_ rule: String) -> URL? {
        for source in companionSources {
            if source.subdirectory.isEmpty {
                if source.fileAllowlist.contains(where: { rule == $0 || ($0.hasSuffix("/") && rule.hasPrefix($0)) }) {
                    return fileURL(for: rule, repoID: source.repoID, branch: source.branch)
                }
            } else {
                let prefix = source.subdirectory + "/"
                if rule.hasPrefix(prefix) {
                    let remote = String(rule.dropFirst(prefix.count))
                    return fileURL(for: remote, repoID: source.repoID, branch: source.branch)
                }
            }
        }
        return fileURL(for: rule)
    }

    private func removeTrackedFiles(preserving sharedPaths: Set<String> = []) throws {
        let fm = FileManager.default
        if let allowlist = allTrackedAllowlistRules {
            for rule in allowlist where !sharedPaths.contains(rule) {
                let url = destination.appendingPathComponent(rule)
                if !rule.hasSuffix("/") {
                    BackgroundDownloadCoordinator.cleanupPartialFiles(
                        for: url,
                        sourceURL: sourceURLForTrackedRule(rule)
                    )
                    try? fm.removeItem(at: Self.uncheckedMarker(for: url))
                }
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
                // Prune now-empty intermediate dirs up from THIS file's parent
                // (e.g. `DFlash2/`, `nano/foo.mlmodelc/` → `nano/`) — but never
                // the shared `destination` root, which a sibling variant still
                // lives under.
                pruneEmptyParents(below: url.deletingLastPathComponent())
            }
            return
        }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
    }

    /// Removes empty directories walking UP from `start`, stopping BEFORE the
    /// shared `destination` root. The root is NEVER deleted here: allowlisted
    /// variants (KittenTTS Nano/Mini, the two Whisper models) share one
    /// destination, and deleting it on one variant's removal would orphan the
    /// other. Previously this started AT `destination` and could remove it
    /// outright once empty.
    private func pruneEmptyParents(below start: URL) {
        let fm = FileManager.default
        let stopPath = destination.standardizedFileURL.path
        var current = start.standardizedFileURL
        while current.path != stopPath && current.path.hasPrefix(stopPath + "/") {
            guard let entries = try? fm.contentsOfDirectory(atPath: current.path),
                  entries.isEmpty else { break }
            try? fm.removeItem(at: current)
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path { break }
            current = parent
        }
    }

    private func alreadyDownloadedBytes(_ files: [HFFileMeta]) -> Int64 {
        files.reduce(Int64(0)) { $0 + bytesOnDisk($1) }
    }

    private func bytesOnDisk(_ meta: HFFileMeta) -> Int64 {
        guard let file = Self.containedDestination(for: meta.path, in: destination) else { return 0 }
        if isComplete(meta) { return meta.size }
        return BackgroundDownloadCoordinator.partialBytesOnDisk(
            for: file,
            expectedSize: meta.size,
            sourceURL: fileURL(for: meta)
        )
    }

    private func reset(keepState: Bool = false) {
        if !keepState { state = .idle; isPaused = false }
        progress = 0
        downloadedBytes = 0
        totalBytes = 0
        currentFile = ""
        filesDone = 0
        filesTotal = 0
        alreadyDownloadedBytesSnapshot = 0
    }
}
