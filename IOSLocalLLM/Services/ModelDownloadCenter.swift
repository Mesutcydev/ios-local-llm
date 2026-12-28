import Foundation
import Combine

// MARK: - DownloadableModel
// Metadata + download manager for a single model package.

@MainActor
final class DownloadableModel: ObservableObject, Identifiable {

    let id: String
    /// Canonical Hugging Face repository. `id` may be an app preset slug
    /// (for example `bonsai-27b-1bit`), which is not loadable by HubApi.
    let sourceRepoID: String
    let displayName: String
    let subtitle: String
    let sizeLabel: String
    let category: Category
    let isRequired: Bool
    /// True for built-in catalog entries (presets, curated VLMs, voice/image
    /// entries) that must remain listed for re-download after deletion.
    let isCurated: Bool
    let docURL: String?

    // ── Catalog presentation metadata ───────────────────────────────
    //
    // All inferred when not provided so legacy call sites stay
    // compatible. The Catalog UI consumes these to draw vendor
    // thumbnails, capability pills, family grouping, gated lock
    // icons. None of these affect the download itself.

    /// Capabilities to show as pills on the row (vision / thinking /
    /// best / recommended / newRelease / gated).
    let capabilities: Set<ModelCapability>

    /// Publisher — inferred from the repo id (`google/`, `Qwen/`,
    /// `mlx-community/`, …) when not provided. Drives the thumbnail.
    let vendor: ModelVendor

    /// Group key for catalog rows. Multiple entries with the same
    /// familyID collapse into one summary row ("Qwen 3 VL · 2 models").
    let familyID: String

    /// Long description shown when the row is expanded / on the
    /// family detail sheet. Falls back to `subtitle` when nil.
    let longDescription: String?

    /// Explicit runtime hint when the catalog knows which backend
    /// executes this model. Lets pickers and registries avoid repo-name
    /// guessing for curated entries.
    let runtime: ModelRuntime?

    /// Best-effort working-set estimate and context length when known.
    /// Curated assistant rows populate these from AssistantModelCatalog;
    /// imported/custom models can fall back to heuristics.
    let approxRAMBytes: Int64?
    let contextWindowTokens: Int?
    let platformCompatibility: ModelPlatformCompatibility?

    /// In-app voice engine implemented for this repo, if any. Nil means
    /// "stored locally only" — the app recognizes the files but has no
    /// selectable runtime for them yet.
    let supportedVoiceEngine: VoiceEngineKind?

    enum Category { case assistant, vlm, voice, imageGen }

    /// A package can serve more than its primary catalog category. Today this
    /// is used by unified text+vision models: they stay a single download but
    /// surface in both Assistant and Lens.
    func supportsCategory(_ requested: Category) -> Bool {
        if category == requested { return true }
        return requested == .vlm && capabilities.contains(.vision)
    }

    var isDFlash2: Bool {
        downloader?.companionSources.isEmpty == false
            || id.localizedCaseInsensitiveContains("dflash2")
            || sourceRepoID.localizedCaseInsensitiveContains("dflash2")
    }

    // The underlying downloader. Nil for entries that aren't downloaded
    // through this catalog (none in current usage — every catalog entry
    // sets this).
    let downloader: HFModelDownloadManager?

    init(
        id: String,
        displayName: String,
        subtitle: String,
        sizeLabel: String,
        category: Category,
        isRequired: Bool = false,
        isCurated: Bool = true,
        docURL: String? = nil,
        downloader: HFModelDownloadManager? = nil,
        // ── Catalog metadata (all optional) ─────────────────────────
        // `repoID` is the source of truth for vendor + family + gated
        // inference. Passed explicitly because `id` may be a slug
        // (`qwen3-4b`) rather than a full repo path.
        repoID: String? = nil,
        capabilities: Set<ModelCapability> = [],
        vendor: ModelVendor? = nil,
        familyID: String? = nil,
        longDescription: String? = nil,
        runtime: ModelRuntime? = nil,
        approxRAMBytes: Int64? = nil,
        contextWindowTokens: Int? = nil,
        platformCompatibility: ModelPlatformCompatibility? = nil,
        supportedVoiceEngine: VoiceEngineKind? = nil
    ) {
        self.id               = id
        self.displayName      = displayName
        self.subtitle         = subtitle
        self.sizeLabel        = sizeLabel
        self.category         = category
        self.isRequired       = isRequired
        self.isCurated        = isCurated
        self.docURL           = docURL
        self.downloader       = downloader

        // Source for inference. Prefer the explicit repoID arg, then
        // the downloader's repoID, then the subtitle (which IS the
        // repoID for most catalog entries today). subtitle is
        // non-optional so the chain bottoms out there — no need for
        // a further `?? id` fallback.
        let inferenceSource: String = repoID
            ?? downloader?.repoID
            ?? subtitle
        self.sourceRepoID = inferenceSource
        self.vendor   = vendor   ?? ModelVendor.infer(from: inferenceSource, displayName: displayName)
        self.familyID = familyID ?? ModelFamily.inferID(from: inferenceSource)

        // Merge explicit capabilities with auto-detected gated flag —
        // this way curated entries don't have to remember to add .gated
        // by hand for `meta-llama/...` repos.
        var caps = capabilities
        if KnownGatedRepos.isGated(repoID: inferenceSource) {
            caps.insert(.gated)
        }
        if ModelReleaseCatalog.isNew(id) {
            caps.insert(.newRelease)
        }
        self.capabilities = caps

        self.longDescription = longDescription
        self.runtime = runtime
        self.approxRAMBytes = approxRAMBytes
        self.contextWindowTokens = contextWindowTokens
        self.platformCompatibility = platformCompatibility
        self.supportedVoiceEngine = supportedVoiceEngine
    }

    // MARK: - State pass-through

    var state: HFModelDownloadManager.DownloadState { downloader?.state ?? .idle }
    var progress: Double { downloader?.progress ?? 0 }
    var downloadedBytes: Int64 { downloader?.downloadedBytes ?? 0 }
    var totalBytes: Int64 { downloader?.totalBytes ?? 0 }
    var currentFile: String { downloader?.currentFile ?? "" }
    var isReady: Bool { state == .ready }
    var isPaused: Bool { downloader?.isPaused ?? false }
    /// Belongs in the Downloads lists: transferring, paused, or failed.
    var hasUnfinishedDownload: Bool {
        if state.isActive || isPaused { return true }
        if case .failed = state { return true }
        return false
    }
    var lastFailureKind: HFModelDownloadManager.FailureKind {
        downloader?.lastFailureKind ?? .none
    }

    func start() {
        if let compatibility = platformCompatibility,
           !compatibility.supportsCurrentPlatform {
            ToastCenter.shared.error(
                "Model not supported on this device",
                detail: compatibility.detail
            )
            return
        }

        let footprint = approxRAMBytes ?? MemoryAdvisor.estimatedFootprint(for: id)
        // The 6 GB Bonsai 2.5 PTQ1_0 file runs only inside the GPU budget of a
        // 12 GB iPhone; below it llama.cpp falls back to the CPU and thrashes.
        // Qwen4-35B-A3B IQ1 and MiniCPM5-15B-A2.5B stream routed MoE experts
        // from storage, which likewise requires a 12 GB+ device.
        var wontFit = (sourceRepoID == "prism-ml/Ternary-Bonsai-2.5-27B-GGUF"
            && GGUFLoadPolicy.metalBudget < 5_993_834_848)
            || ((sourceRepoID == "unsloth/Qwen4-35B-A3B-GGUF"
                || sourceRepoID == "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF"
                || sourceRepoID == "Hugme06/Pack-of-Pups-GGUF"
                || sourceRepoID == "openbmb/MiniCPM5-15B-A2.5B-GGUF")
                && ProcessInfo.processInfo.physicalMemory < 11_000_000_000)
        if footprint > 0, case .over = MemoryAdvisor.fit(forFootprint: footprint, runtime: runtime) { wontFit = true }
        if wontFit {
            ToastCenter.shared.error(
                "Model won't run safely on this device",
                detail: "This model needs more working memory than iOS can reliably provide. Choose a smaller model."
            )
            return
        }
        downloader?.start()
    }
    func cancel() { downloader?.cancel() }
    func pause() { downloader?.pause() }
    func delete() async throws {
        try await delete(excludingIDs: [])
    }

    /// Computes relative paths owned by `model` that must be preserved because
    /// another active, ready, or paused sibling entry (outside `excludingIDs`)
    /// shares the same destination directory and references those paths.
    static func sharedPathsToPreserve(
        for model: DownloadableModel,
        among catalog: [DownloadableModel],
        excludingIDs: Set<String> = []
    ) -> Set<String> {
        guard let downloader = model.downloader else { return [] }
        let myRules = Set(downloader.allTrackedAllowlistRules ?? [])
        guard !myRules.isEmpty else { return [] }
        let myDest = downloader.destination.standardizedFileURL.path
        var sharedPaths = Set<String>()
        for other in catalog where other.id != model.id && !excludingIDs.contains(other.id) {
            guard let otherDownloader = other.downloader,
                  otherDownloader.destination.standardizedFileURL.path == myDest,
                  otherDownloader.state == .ready || otherDownloader.state.isActive || otherDownloader.isPaused,
                  let otherRules = otherDownloader.allTrackedAllowlistRules.map(Set.init) else {
                continue
            }
            // Preserve sibling base files when deleting a superset entry
            // (e.g. removing LFM3 DFlash2 keeps base LFM3 weights). When
            // deleting a base entry, do not block removal because of a
            // superset companion entry — refreshAllStates() updates it.
            if otherRules.isStrictSuperset(of: myRules) {
                continue
            }
            sharedPaths.formUnion(otherRules.intersection(myRules))
        }
        return sharedPaths
    }

    func delete(
        excludingIDs: Set<String>,
        refreshAfter: Bool = true,
        catalog: [DownloadableModel]? = nil
    ) async throws {
        guard let downloader else { return }
        let models = catalog ?? ModelDownloadCenter.shared.models
        let sharedPaths = Self.sharedPathsToPreserve(
            for: self,
            among: models,
            excludingIDs: excludingIDs
        )
        try await downloader.delete(preservingSharedPaths: sharedPaths)
        let myDest = downloader.destination.standardizedFileURL.path
        // The packed copy of the Metal 4 weights is of no use without them, but
        // it still belongs to the LFM3 1.7B · DFlash2 entry when that stays
        // installed in the shared folder.
        let metal4UserRemains = models.contains { other in
            other.id == LFM3DFlash2Catalog.metal4ModelID
                && other.id != id
                && !excludingIDs.contains(other.id)
                && other.downloader?.destination.standardizedFileURL.path == myDest
                && (other.isReady || other.state.isActive || other.isPaused)
        }
        if !metal4UserRemains {
            Metal4PackedWeightCache().purgeConvertedCache(in: downloader.destination)
        }
        if downloader.allTrackedAllowlistRules != nil {
            let otherUsersRemain = models.contains { other in
                other.id != id
                    && !excludingIDs.contains(other.id)
                    && other.downloader?.destination.standardizedFileURL.path == myDest
                    && (other.isReady || other.state.isActive || other.isPaused)
            }
            if !otherUsersRemain {
                Self.removeDirectoryIfOnlyMetadataRemains(downloader.destination)
            }
        }
        if refreshAfter {
            ModelDownloadCenter.shared.refreshAllStates()
        }
    }

    /// Removes `directory` when all tracked model files are gone and only
    /// empty space or bookkeeping dotfiles (`.repoID`, `.DS_Store`) remain.
    private nonisolated static func removeDirectoryIfOnlyMetadataRemains(_ directory: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              let entries = try? fm.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        let metadataOnly: Set<String> = [".repoID", ".DS_Store"]
        if entries.allSatisfy({ metadataOnly.contains($0) }) {
            try? fm.removeItem(at: directory)
        }
    }

    /// Actual on-disk bytes currently occupied by this model's tracked files
    /// (or its entire destination folder for unallowlisted downloads).
    nonisolated static func actualDiskBytes(
        destination: URL,
        trackedAllowlistRules: [String]?
    ) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destination.path) else { return 0 }
        guard let rules = trackedAllowlistRules else {
            return (try? fm.allocatedSizeOfDirectory(at: destination)) ?? 0
        }
        var countedFiles = Set<String>()
        var total: Int64 = 0
        for rule in rules {
            let target = destination.appendingPathComponent(rule)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: target.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                guard let enumerator = fm.enumerator(
                    at: target,
                    includingPropertiesForKeys: [.fileSizeKey],
                    options: .skipsHiddenFiles
                ) else { continue }
                for case let fileURL as URL in enumerator {
                    let stdPath = fileURL.standardizedFileURL.path
                    guard countedFiles.insert(stdPath).inserted else { continue }
                    let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    total += Int64(size)
                }
            } else {
                let stdPath = target.standardizedFileURL.path
                guard countedFiles.insert(stdPath).inserted else { continue }
                let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                total += Int64(size)
            }
        }
        // The Metal 4 engine keeps its own copy of LFM3 and its drafter.
        if rules.contains(LFM3DFlash2Catalog.textSpec.primaryGGUFRelativePath) {
            let packed = destination.appendingPathComponent(Metal4PackedWeightCache.cacheSubdirectoryName)
            total += (try? fm.allocatedSizeOfDirectory(at: packed)) ?? 0
        }
        return total
    }

    func checkIfReady() { downloader?.checkIfReady() }
}

// MARK: - ModelDownloadCenter

@MainActor
final class ModelDownloadCenter: ObservableObject {

    static let shared = ModelDownloadCenter()

    // ── Gemma 4 12B staging gate ──────────────────────────────────────────
    // The Swift runtime was migrated to mlx-swift-lm 3.x specifically to get
    // the `gemma4` VLM loader (text+vision; audio not yet supported upstream).
    // That bump changes the inference runtime for EVERY model, so Gemma 4 is
    // kept off the visible catalog until the bump is verified on-device via
    // TestFlight. Flip this to `true` once a real device confirms the 12B
    // loads + generates and existing models (Qwen3-VL, Gemma 3) still work.
    // See the curated-VLM list in `buildCatalog()` for the gated entry.
    static let gemma4CatalogEnabled = false

    // ── Pinned catalog revisions ──────────────────────────────────────────
    // Commit each curated repository was at when it was last reviewed
    // (2026-11-10). Downloads fetch exactly these files, so an upstream
    // re-upload can't silently change what a catalog entry installs. When a
    // commit disappears upstream the downloader falls back to "main".
    // Entries that pin their own revision (the LFM3 GGUFs) are not listed.
    static let pinnedRevisions: [String: String] = [
        "mlx-community/Qwen3-4B-Instruct-2507-4bit": "50d427756c6b1b2fe0c0a10f67fbda1fc8e82c1b",
        "mlx-community/Qwen3-4B-Thinking-2507-4bit": "627b019c66f22d4de0a641d289b41497651a55c9",
        "mlx-community/Qwen3-4B-Instruct-2507-8bit": "0e42af58449718de7931ee04f28191fbe6c43a56",
        "mlx-community/Qwen3-4B-4bit": "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25",
        "mlx-community/Qwen3-1.7B-4bit": "3b1b1768f8f8cf8351c712464f906e86c2b8269e",
        "mlx-community/Qwen3-8B-4bit": "545dc4251c05440727734bcd94334791f6ab0192",
        "mlx-community/Ornith-1.0-9B-4bit": "1e980b9742a9e554a4d57e90b4c597811fb2fc4e",
        "prism-ml/Bonsai-27B-mlx-1bit": "ef22f239c670078e1507f9769bcaa66657332b96",
        "prism-ml/Ternary-Bonsai-27B-mlx-2bit": "70f75f3ad081ab840a42f3304c02c27e7f89bfb7",
        "prism-ml/Ternary-Bonsai-8B-mlx-2bit": "9260b24298e4211e804663e9f519962cf59f34be",
        "prism-ml/Bonsai-8B-mlx-1bit": "019934f87a61a654e3960ea22f53688e0d2c49ba",
        "prism-ml/Ternary-Bonsai-4B-mlx-2bit": "e1374ad6bf9b1b56afd743936b8faa33c409a75f",
        "prism-ml/Bonsai-4B-mlx-1bit": "3d25c52f7fa171affb188e27796be61be3df52db",
        "prism-ml/Ternary-Bonsai-1.7B-mlx-2bit": "5f3e306330f636cfc6c6241b4850fae6711c5985",
        "prism-ml/Bonsai-1.7B-mlx-1bit": "fac480d016cf265838ad087f9f3f2abac4a2c1a5",
        "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit": "b3252a2f97102b1fb1571fec2c9b27219a8536be",
        "mlx-community/Qwen3-0.6B-4bit": "73e3e38d981303bc594367cd910ea6eb48349da8",
        "mlx-community/Qwen2.5-0.5B-Instruct-4bit": "a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3",
        "mlx-community/Qwen2.5-1.5B-Instruct-4bit": "8b403126fc14f14cfc99bb4cfa72ecbc129ea677",
        "mlx-community/Qwen2.5-7B-Instruct-4bit": "c26a38f6a37d0a51b4e9a1eb3026530fa35d9fed",
        "mlx-community/Llama-3.2-3B-Instruct-4bit": "7f0dc925e0d0afb0322d96f9255cfddf2ba5636e",
        "mlx-community/Llama-3.2-1B-Instruct-4bit": "08231374eeacb049a0eade7922910865b8fce912",
        "mlx-community/Phi-3.5-mini-instruct-4bit": "7b2052fd882fe017300d4d42a4eb06a27b816af4",
        "mlx-community/gemma-2-2b-it-4bit": "2c715097ff9c081a6ac1e5cd239e2ac756b5bd99",
        "mlx-community/Qwen3-VL-2B-Instruct-4bit": "9c4f5209e57b31f4b9dfba735de3fb983739c9cc",
        "mlx-community/Qwen3-VL-4B-Instruct-4bit": "2fd8dacbdb8f1e54b8c005f081ec5bf79c56376b",
        "ggml-org/gemma-3-4b-it-GGUF": "d0976223747697cb51e056d85c532013931fe52e",
        "ggml-org/SmolVLM2-500M-Video-Instruct-GGUF": "ccd7aae53bcb1997355c2f094959e72b3642ce17",
        "mlx-community/gemma-4-12B-it-4bit": "73bcf09092aa277861d5a191b989b666f7f32e8f",
    ]

    // All registered downloadable models in display order.
    @Published private(set) var models: [DownloadableModel] = [] {
        didSet { rebindDownloaders() }
    }

    private var cancellables: Set<AnyCancellable> = []

    // Forwarding subscriptions from each downloader's @Published `state` to
    // this center's objectWillChange. DownloadableModel and
    // HFModelDownloadManager are nested ObservableObjects whose changes do NOT
    // propagate to a view observing the center — so without this, tapping
    // "Download" flipped the downloader to .enumerating but the catalog list
    // never re-rendered to move the row into the in-flight section ("Download
    // does nothing"). We forward `$state` only (not `progress`): state drives
    // the section a model lives in; live progress is rendered by InstallingRow,
    // which observes the downloader directly, so per-tick re-renders here would
    // be pure waste.
    private var downloaderBindings: Set<AnyCancellable> = []

    private func rebindDownloaders() {
        downloaderBindings.removeAll(keepingCapacity: true)
        for m in models {
            m.downloader?.$state
                .removeDuplicates()
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &downloaderBindings)
            m.downloader?.$isPaused
                .dropFirst()
                .removeDuplicates()
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                    self?.refreshStorageStats()
                }
                .store(in: &downloaderBindings)
        }
    }

    private init() {
        migrateBackupExclusion()
        buildCatalog()
        BackgroundDownloadCoordinator.shared.onBackgroundFileCompleted = { [weak self] _ in
            await self?.resumeInterruptedDownloadsForBackgroundSession()
        }
        // Defer the custom-download scan (+ role repair + state refresh) off
        // the synchronous launch path: its per-folder allocatedSizeOfDirectory
        // deep-walk blocked the first frame for users with many/large
        // downloaded repos. The curated catalog (buildCatalog) is already
        // populated for immediate display; custom repos appear a beat later,
        // and ContentView.onAppear also kicks a refreshAllStates().
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.scanCustomDownloads()
            InstalledModelRegistry.shared.reconcileWithDisk()
            // Check curated catalog readiness BEFORE reconciling the registry so
            // already-installed curated presets/VLMs keep their pinned revisions
            // and file allowlists instead of being replaced with unpinned ones.
            for model in self.models { model.checkIfReady() }
            self.reconcileInstalledRegistry()
            self.repairInvalidRoleAssignments()
            self.refreshAllStates()
            self.resumeInterruptedDownloads()
        }
        // Keep the cached storage stats fresh when any download completes.
        // Also reconcile the installed-model registry so freshly-downloaded
        // models appear in pickers immediately — no relaunch needed.
        NotificationCenter.default.publisher(for: .hfModelDownloadCompleted)
            .sink { [weak self] note in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshStorageStats()
                    // Reconcile the registry with disk — newly downloaded
                    // models get discovered and published to pickers.
                    InstalledModelRegistry.shared.reconcileWithDisk()
                    self.reconcileInstalledRegistry()
                    for model in self.models { model.checkIfReady() }
                    if let completedDownloader = note.object as? HFModelDownloadManager,
                       let completedModel = self.models.first(where: { $0.downloader === completedDownloader }) {
                        self.upgradeDefaultSelectionIfPlainSibling(forCompletedModelID: completedModel.id)
                    }
                    MemoryAdvisor.invalidateFootprintCache()
                }
            }
            .store(in: &cancellables)

    }

    /// When a DFlash2 companion download finishes while the user's saved
    /// default is the identical plain base preset, transparently upgrade the
    /// default to the lossless DFlash2 sibling.
    func upgradeDefaultSelectionIfPlainSibling(forCompletedModelID completedModelID: String) {
        guard let completedPreset = AssistantModelCatalog.model(forID: completedModelID) else { return }
        let currentStored = LocalModelRegistry.unwrapAssistantSelectionID(AppSettings.shared.assistantModelID)
        guard let currentPreset = AssistantModelCatalog.model(forID: currentStored),
              AssistantModelCatalog.isDFlash2Upgrade(of: currentPreset, to: completedPreset) else {
            return
        }
        AppSettings.shared.assistantModelID = completedPreset.id
        Diagnostics.shared.notice(
            "upgraded assistant default to DFlash2 · from=\(currentPreset.id) · to=\(completedPreset.id)",
            category: "assistant"
        )
        CodingAssistantService.shared.syncDefaultSelectionFromSettings()
    }

    /// Restarts downloads that were transferring when the app was last
    /// terminated. Finished files are skipped, so this only fetches the rest.
    private func resumeInterruptedDownloads() {
        let interrupted = HFModelDownloadManager.inFlightKeys()
        guard !interrupted.isEmpty else { return }
        for model in models {
            guard let downloader = model.downloader,
                  interrupted.contains(downloader.resumeKey) else { continue }
            if downloader.state == .ready {
                downloader.finalizeBackgroundCompletionIfNeeded()
            } else if downloader.state == .idle {
                downloader.start()
            }
        }
    }

    /// Invoked during an iOS `handleEventsForBackgroundURLSession` wake when a
    /// shard finishes while the app was terminated. Enqueues the next shard
    /// into `nsurlsessiond` before the system completion handler suspends us.
    func resumeInterruptedDownloadsForBackgroundSession() async {
        scanCustomDownloads()
        for model in models { model.checkIfReady() }
        let interrupted = HFModelDownloadManager.inFlightKeys()
        guard !interrupted.isEmpty else {
            InstalledModelRegistry.shared.reconcileWithDisk()
            reconcileInstalledRegistry()
            return
        }
        var started: [HFModelDownloadManager] = []
        for model in models {
            guard let downloader = model.downloader,
                  interrupted.contains(downloader.resumeKey) else { continue }
            if downloader.state == .ready {
                downloader.finalizeBackgroundCompletionIfNeeded()
            } else if downloader.state == .idle {
                downloader.start()
                started.append(downloader)
            } else if downloader.state.isActive {
                started.append(downloader)
            }
        }
        for downloader in started {
            await downloader.waitUntilEnqueuedOrSettled(timeoutSeconds: 12)
        }
    }

    /// Mark every existing model-storage root as excluded from iCloud/iTunes
    /// backups on launch. Fast and idempotent so roots created after first
    /// launch (e.g. `Documents/huggingface` or `LLMModels`) are also excluded.
    private func migrateBackupExclusion() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let roots = ["HFModels", "LLMModels", "FastVLMModels", "GGUFModels",
                     "VoiceModels", "WhisperModels", "huggingface"]
            .map { docs.appendingPathComponent($0, isDirectory: true) }
        for root in roots where fm.fileExists(atPath: root.path) {
            FileManager.excludeFromBackup(root)
        }
    }

    /// Older builds could let a voice repo masquerade as the active camera
    /// model (or other cross-role combinations) after a bad category guess.
    /// Repair those persisted ids against the category map we just rebuilt
    /// from disk so the wrong model stops poisoning the picker state.
    private func repairInvalidRoleAssignments() {
        let settings = AppSettings.shared

        func matchingModel(_ storedID: String) -> DownloadableModel? {
            models.first { $0.id == storedID }
                ?? models.first { $0.sourceRepoID == storedID }
        }

        let assistantStored = LocalModelRegistry.unwrapAssistantSelectionID(settings.assistantModelID)
        if let assistantModel = matchingModel(assistantStored),
           !assistantModel.supportsCategory(.assistant),
           !(assistantModel.category == .vlm
                && !assistantModel.isRequired
                && assistantModel.sourceRepoID.caseInsensitiveCompare(BundledVLMInstaller.bundledRepoID) != .orderedSame) {
            settings.assistantModelID = AssistantModelCatalog.presets.first?.id ?? ""
            settings.hasPickedAssistantModel = false
        }

        let voiceConversationStored = LocalModelRegistry.unwrapAssistantSelectionID(settings.voiceConversationModelID)
        if let voiceConversationModel = matchingModel(voiceConversationStored),
           !voiceConversationModel.supportsCategory(.assistant) {
            settings.voiceConversationModelID = ""
        }

        let visualStored = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        if let visualModel = matchingModel(visualStored),
           !visualModel.supportsCategory(.vlm) {
            settings.cameraVisualModelID = ""
            settings.hasPickedCameraVisualModel = false
        }
    }

    // MARK: - Custom (HF-searched) downloads

    /// Registers a model downloaded ad-hoc via HF Search, so it shows up in
    /// the catalog and can be re-opened / deleted later.
    func registerCustom(
        repoID: String,
        displayName: String,
        subtitle: String,
        category: DownloadableModel.Category,
        sizeLabel: String,
        docURL: String? = nil,
        downloader: HFModelDownloadManager,
        runtime: ModelRuntime? = nil
    ) {
        guard ConsumerModelPolicy.allows(repoID: repoID) else { return }
        // Avoid duplicates — by repoID AND by on-disk destination. Two ids can
        // point at the same directory (e.g. a curated catalog VLM whose slash
        // form and a custom scan's underscore form both resolve to the same
        // HFModels/<repo> folder); deduping on the standardized path collapses
        // them to one row instead of showing the model twice.
        let destPath = downloader.destination.standardizedFileURL.path
        guard !models.contains(where: {
            $0.id == repoID || $0.downloader?.destination.standardizedFileURL.path == destPath
        }) else { return }
        let model = DownloadableModel(
            id: repoID,
            displayName: displayName,
            subtitle: subtitle,
            sizeLabel: sizeLabel,
            category: category,
            isRequired: false,
            isCurated: false,
            docURL: docURL,
            downloader: downloader,
            capabilities: category == .vlm ? [.vision] : [],
            runtime: runtime
        )
        models.append(model)
        model.checkIfReady()
        // Register in the installed-model registry so a freshly-imported or
        // HF-searched model shows in every picker immediately instead of only
        // after the next cold start (when scanCustomDownloads re-scans).
        // InstalledModelRegistry.validateDirectory now accepts GGUF bundles,
        // so imported/copied GGUFs land here too instead of being dropped for
        // lacking config.json.
        if let record = InstalledModelRegistry.validateDirectory(
            downloader.destination,
            repoID: repoID
        ) {
            InstalledModelRegistry.shared.register(record)
        }
    }

    /// Drops a custom (non-curated) model from the catalog (called after delete).
    func unregisterCustom(repoID: String) {
        models.removeAll { $0.id == repoID && !$0.isCurated }
    }

    /// Removes all non-curated (HF-searched / locally imported) entries after a
    /// full data wipe so wiped custom models don't linger in the UI.
    func removeAllNonCuratedModels() {
        models.removeAll { !$0.isCurated }
    }

    /// Returns the existing downloader for `repoID` if registered, or nil.
    /// HFSearchRow uses this so the search row shares progress state with the
    /// catalog instead of spawning a parallel downloader.
    func existingDownloader(forRepoID repoID: String) -> HFModelDownloadManager? {
        models.first { $0.id.caseInsensitiveCompare(repoID) == .orderedSame }?.downloader
            ?? models.first { $0.sourceRepoID.caseInsensitiveCompare(repoID) == .orderedSame }?.downloader
    }

    /// Makes the model center reflect every valid record in the authoritative
    /// installed registry. The conversation picker already consumes that
    /// registry directly; without this merge, a valid community model could
    /// appear in chat while remaining absent from the Models tab.
    func reconcileInstalledRegistry() {
        reconcileInstalledRegistry(records: InstalledModelRegistry.shared.records)
    }

    /// Injectable variant used by regression tests. A registry-backed entry
    /// replaces a matching non-ready catalog entry so the actual on-disk
    /// location wins over a stale downloader destination.
    func reconcileInstalledRegistry(records: [InstalledModelRecord]) {
        var updated = models
        var changed = false

        for storedRecord in records {
            guard let record = InstalledModelRegistry.reanchoredRecord(storedRecord),
                  record.validationState.isActivatable else { continue }
            let matchingIndices = updated.indices.filter { idx in
                let candidate = updated[idx]
                return candidate.sourceRepoID.caseInsensitiveCompare(record.repoID) == .orderedSame
                    || candidate.id.caseInsensitiveCompare(record.repoID) == .orderedSame
            }
            if !matchingIndices.isEmpty {
                // Re-probe allowlisted curated entries at the record's folder
                // so sibling presets sharing one repo/directory (e.g. Qwen4
                // NVFP4 Q8T + Fast, Unsloth IQ1/IQ2/IQ3) reflect only the
                // allowlist(s) actually present on disk without corrupting
                // uninstalled siblings.
                var matchedAllowlistedCurated = false
                for idx in matchingIndices {
                    let candidate = updated[idx]
                    if candidate.isCurated, candidate.downloader?.fileAllowlist != nil {
                        if candidate.downloader?.destination.standardizedFileURL.path
                            == record.localURL.standardizedFileURL.path {
                            candidate.downloader?.checkIfReady()
                        }
                        if candidate.isReady || candidate.state.isActive || candidate.isPaused {
                            matchedAllowlistedCurated = true
                        }
                    }
                }
                if matchedAllowlistedCurated {
                    continue
                }
            }
            let existingIndex = matchingIndices.first { idx in
                let candidate = updated[idx]
                return !(candidate.isCurated && candidate.downloader?.fileAllowlist != nil)
            }
            if let existingIndex {
                let current = updated[existingIndex]
                if current.isReady || current.state.isActive || current.isPaused {
                    continue
                }
            }

            let existing = existingIndex.map { updated[$0] }
            let downloader: HFModelDownloadManager
            if let existingDownloader = existing?.downloader,
               existingDownloader.destination.standardizedFileURL.path == record.localURL.standardizedFileURL.path {
                downloader = existingDownloader
            } else {
                downloader = HFModelDownloadManager(
                    repoID: record.repoID,
                    destination: record.localURL,
                    branch: existing?.downloader?.branch ?? "main",
                    fileAllowlist: existing?.downloader?.fileAllowlist
                )
            }
            downloader.checkIfReady()

            let category = LocalModelRegistry.category(in: record.localURL)
            var capabilities = record.capabilities
            capabilities.formUnion(existing?.capabilities ?? [])
            if category == .vlm { capabilities.insert(.vision) }

            let installed = DownloadableModel(
                id: existing?.id ?? record.repoID,
                displayName: existing?.displayName ?? record.displayName,
                subtitle: existing?.subtitle
                    ?? "\(record.engine) · \(record.quantization ?? "unknown")",
                sizeLabel: record.downloadBytes > 0
                    ? record.downloadBytes.formattedBytes
                    : existing?.sizeLabel ?? "—",
                category: existing?.category ?? category,
                isRequired: existing?.isRequired ?? false,
                isCurated: existing?.isCurated ?? false,
                docURL: existing?.docURL
                    ?? "https://huggingface.co/\(record.repoID)",
                downloader: downloader,
                repoID: record.repoID,
                capabilities: capabilities,
                vendor: existing?.vendor,
                familyID: existing?.familyID,
                longDescription: existing?.longDescription,
                runtime: record.engine,
                approxRAMBytes: existing?.approxRAMBytes,
                contextWindowTokens: existing?.contextWindowTokens,
                platformCompatibility: existing?.platformCompatibility,
                supportedVoiceEngine: existing?.supportedVoiceEngine
            )

            if let existingIndex {
                updated[existingIndex] = installed
            } else {
                updated.append(installed)
            }
            changed = true
        }

        if changed {
            models = updated
        }
    }

    /// Scans `Documents/HFModels/`, `Documents/GGUFModels/`, and
    /// `Documents/LLMModels/` for previously-downloaded HF repos and
    /// user-copied model folders so they appear in the library and survive
    /// restarts. Returns names of any folders skipped due to incomplete GGUF
    /// files when `verifyGGUFCompleteness` is true.
    @discardableResult
    func scanCustomDownloads(verifyGGUFCompleteness: Bool = false) -> [String] {
        let fm = FileManager.default
        let trackedPaths = Set(
            models.compactMap { $0.downloader?.destination.standardizedFileURL.path }
        )
        var incompleteItems: [String] = []

        for root in ModelStoragePaths.modelRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for entry in entries.sorted() where !entry.hasPrefix(".") {
                let dest = root.appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue else { continue }

                // Leave directories owned by curated or already-registered
                // catalog entries alone so allowlisted/in-flight presets are
                // never duplicated as separate custom models.
                if trackedPaths.contains(dest.standardizedFileURL.path) { continue }

                // Try the folder itself first.
                let incompleteCountBefore = incompleteItems.count
                if registerIfReady(
                    folderName: entry,
                    directory: dest,
                    verifyGGUFCompleteness: verifyGGUFCompleteness,
                    incompleteItems: &incompleteItems
                ) { continue }
                if incompleteItems.count > incompleteCountBefore { continue }

                // Recursive fallback: a model can sit one level down (e.g. a Files
                // import that wrapped the real model folder, or a repo stored as
                // <author>/<name>). Scan immediate subdirectories so those aren't
                // silently invisible.
                guard let subs = try? fm.contentsOfDirectory(atPath: dest.path) else { continue }
                for sub in subs.sorted() where !sub.hasPrefix(".") {
                    let subDir = dest.appendingPathComponent(sub)
                    var subIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: subDir.path, isDirectory: &subIsDir), subIsDir.boolValue else { continue }
                    if trackedPaths.contains(subDir.standardizedFileURL.path) { continue }
                    _ = registerIfReady(
                        folderName: sub,
                        directory: subDir,
                        verifyGGUFCompleteness: verifyGGUFCompleteness,
                        incompleteItems: &incompleteItems
                    )
                }
            }
        }
        return incompleteItems
    }

    /// Registers the model at `directory` if its files are complete. Returns
    /// true when a model was found (already registered or newly added).
    @discardableResult
    private func registerIfReady(
        folderName: String,
        directory: URL,
        verifyGGUFCompleteness: Bool = false,
        incompleteItems: inout [String]
    ) -> Bool {
        // Prefer the lossless sidecar written at download time. Folder name
        // encoding is `author/name → author_name`, which is lossy whenever
        // either side already contains an underscore.
        let repoID = recoverRepoID(from: folderName, in: directory)
        guard ConsumerModelPolicy.allows(repoID: repoID) else { return false }

        let downloader = HFModelDownloadManager(repoID: repoID, destination: directory)
        downloader.checkIfReady()
        // A search download that was interrupted by app termination is not
        // ready yet, but it must be listed so it can resume.
        guard downloader.state == .ready
                || HFModelDownloadManager.inFlightKeys().contains(downloader.resumeKey)
        else { return false }

        if verifyGGUFCompleteness,
           downloader.state == .ready,
           !LocalModelImportService.allGGUFFilesComplete(in: directory) {
            if !incompleteItems.contains(folderName) {
                incompleteItems.append(folderName)
            }
            return false
        }

        let destPath = directory.standardizedFileURL.path
        if models.contains(where: {
            $0.id.caseInsensitiveCompare(repoID) == .orderedSame
                || $0.downloader?.destination.standardizedFileURL.path == destPath
        }) {
            return true
        }

        // Persist `.repoID` when missing (e.g. a folder copied directly into
        // HFModels/GGUFModels/LLMModels via the Files app) so
        // InstalledModelRegistry.reconcileWithDisk() keeps recognizing it.
        if downloader.state == .ready {
            let sidecar = directory.appendingPathComponent(".repoID")
            if !FileManager.default.fileExists(atPath: sidecar.path) {
                try? repoID.data(using: .utf8)?.write(to: sidecar, options: [.atomic])
            }
            FileManager.excludeFromBackup(directory)
        }

        let dirSize = (try? FileManager.default
            .allocatedSizeOfDirectory(at: directory)) ?? 0
        let runtime: ModelRuntime? = (
            LocalModelFileValidator.hasValidGGUFTextModel(in: directory)
                || LocalModelFileValidator.hasCompleteGGUFVLMPair(in: directory)
        ) ? .llamaCpp : nil
        let category = LocalModelRegistry.category(in: directory)
        let isLocalOnly = repoID.hasPrefix("local/")
        let rawDisplay = repoID.split(separator: "/").last.map(String.init) ?? repoID
        let displayName: String = {
            if isLocalOnly, rawDisplay.hasPrefix("local_") {
                let stripped = String(rawDisplay.dropFirst("local_".count))
                if !stripped.isEmpty { return stripped }
            }
            return rawDisplay
        }()
        let model = DownloadableModel(
            id: repoID,
            displayName: displayName,
            subtitle: isLocalOnly ? "local · imported from Files" : repoID,
            sizeLabel: dirSize > 0 ? dirSize.formattedBytes : "—",
            // Inspect config.json so a model downloaded via HFSearch keeps its
            // real category across restarts — otherwise every restored entry
            // came back as .assistant, and VLMs vanished from the vision
            // picker even though the files were on disk.
            category: category,
            isRequired: false,
            isCurated: false,
            docURL: isLocalOnly ? nil : "https://huggingface.co/\(repoID)",
            downloader: downloader,
            capabilities: category == .vlm ? [.vision] : [],
            runtime: runtime
        )
        models.append(model)
        // Also register in the installed-model registry so community/
        // custom downloads appear in pickers immediately without a relaunch.
        if let record = InstalledModelRegistry.validateDirectory(directory, repoID: repoID) {
            InstalledModelRegistry.shared.register(record)
        }
        return true
    }

    /// Recovers the original `author/name` repo id from a download folder.
    /// New downloads drop a `.repoID` sidecar inside the folder; for legacy
    /// folders (created before the sidecar existed) we fall back to splitting
    /// on the FIRST underscore only — that's correct as long as the author
    /// part has no underscores, which is the common case on HuggingFace. The
    /// previous global `_` → `/` substitution corrupted any repo with
    /// underscores in either component.
    private func recoverRepoID(from folderName: String, in directory: URL) -> String {
        let sidecar = directory.appendingPathComponent(".repoID")
        if let data = try? Data(contentsOf: sidecar),
           let id = String(data: data, encoding: .utf8)?
                       .trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            return id
        }
        if folderName.hasPrefix("local_") {
            return "local/\(folderName)"
        }
        if let firstUnderscore = folderName.firstIndex(of: "_") {
            let author = folderName[..<firstUnderscore]
            let name = folderName[folderName.index(after: firstUnderscore)...]
            if !author.isEmpty && !name.isEmpty {
                return "\(author)/\(name)"
            }
        }
        return "local/\(folderName)"
    }

    // MARK: - Catalog

    private func buildCatalog() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // ── 1. Assistant LLMs ─────────────────────────────────────────────────
        // One Download Center entry per AssistantModelCatalog preset. Each
        // writes to Documents/LLMModels/<dirName>/ where <dirName> is the
        // repoID's last path component — that's the directory
        // CodingAssistantService.preStagedDirectory() looks for, so a
        // pre-staged download is picked up directly without a second
        // round-trip through HubApi.
        //
        // Hardcoding a single Qwen3-4B entry (the previous shape) meant
        // users on any other preset (Qwen3-1.7B, Qwen3-8B, Llama 3.2,
        // Qwen2.5-Coder, etc.) had no way to pre-stage their model —
        // every cold launch re-downloaded silently via HubApi.
        for preset in AssistantModelCatalog.presets {
            let dirName = AssistantModelCatalog.storageDirectoryName(for: preset)
            let dest = docs.appendingPathComponent("LLMModels")
                .appendingPathComponent(dirName)
            // Prefer a preset's published package size. Conventional 4-bit
            // models can still use the historical RAM × 0.6 estimate, but
            // Bonsai's 1/2-bit packages are far smaller and need an explicit
            // value for an honest download label and disk preflight.
            let downloadBytes = preset.downloadSizeBytes
                ?? Int64(Double(preset.approxRAMBytes) * 0.6)
            let sizeLabel = "~\(downloadBytes.formattedBytes)"

            models.append(DownloadableModel(
                id: preset.id,
                // The section/selector already says "Coding Assistant"; the old
                // per-row suffix was pure noise and clipped the long Qwen ids.
                displayName: preset.displayName,
                // Human one-liner ("4-bit · 2.3 GB · refreshed flagship"); the
                // raw repo id is demoted to the card's muted meta line.
                subtitle: preset.subtitle,
                sizeLabel: sizeLabel,
                category: .assistant,
                isRequired: false,
                docURL: "https://huggingface.co/\(preset.repoID)",
                downloader: HFModelDownloadManager(
                    repoID: preset.repoID,
                    destination: dest,
                    branch: preset.downloadRevision
                        ?? Self.pinnedRevisions[preset.repoID] ?? "main",
                    fileAllowlist: preset.downloadFiles,
                    companionSources: preset.companionDrafter.map { drafter in
                        [HFModelDownloadManager.CompanionSource(
                            repoID: drafter.repoID,
                            branch: drafter.revision,
                            fileAllowlist: drafter.files,
                            subdirectory: drafter.subdirectory,
                            alternatePaths: drafter.alternateGGUFRelativePaths
                        )]
                    } ?? []
                ),
                repoID: preset.repoID,
                capabilities: preset.capabilities,
                runtime: preset.runtime,
                approxRAMBytes: preset.approxRAMBytes,
                contextWindowTokens: preset.contextWindowTokens,
                platformCompatibility: preset.platformCompatibility
            ))
        }

        // ── 2b. Curated VLM catalog ──────────────────────────────────────────
        // These appear in the Models tab → Catalog section so users can
        // download them with one tap, bypassing HF Search. HF Search
        // tends to surface Google's gated `google/gemma-3-*` repos first
        // (401 without an HF login), and our preferred mlx-community
        // quantized mirrors don't always rank high enough to find
        // without the exact repo path.
        //
        // Every entry here lands in `Documents/HFModels/<flattened>/`
        // (matches the path checked by `LensInferenceLoop.stagedDirectory`
        // and `CodingAssistantService.preStagedDirectory`).
        struct CuratedVLM {
            let repoID: String
            let displayName: String
            let sizeLabel: String
            let approxRAMBytes: Int64
            /// Capability pills shown on the row. .vision is implicit
            /// for every VLM and added below — list only the extras
            /// (.thinking, .best, .recommended, .newRelease).
            let capabilities: Set<ModelCapability>
            /// Optional one-paragraph description for the detail sheet.
            let longDescription: String?
            /// Repositories such as GGUF collections contain several complete
            /// quantizations. Download only the validated model/projector pair
            /// instead of every variant in the repository.
            var fileAllowlist: [String]? = nil
            /// Execution backend is part of the curated compatibility contract;
            /// do not infer it from a repository naming convention.
            var runtime: ModelRuntime = .mlx
            var revision: String = "main"
            /// Optional overrides when a companion-drafter entry shares the
            /// base VLM's folder without colliding with its picker identity.
            var id: String? = nil
            var sourceRepoIDOverride: String? = nil
            var docURLOverride: String? = nil
            var contextWindowTokens: Int? = nil
            var companionSources: [HFModelDownloadManager.CompanionSource] = []
        }
        var curatedVLMs: [CuratedVLM] = [
            // Qwen3-VL family — Qwen3VL.swift in mlx-swift-examples.
            // Compatible (no upstream bug). Sizes picked to fit the
            // per-process memory cap on each device class.
            CuratedVLM(
                repoID: "mlx-community/Qwen3-VL-2B-Instruct-4bit",
                displayName: "Qwen 3 VL 2B Instruct (4-bit)",
                sizeLabel: "~1.7 GB",
                approxRAMBytes: 2_700_000_000,
                capabilities: [.thinking],
                longDescription: "Compact multimodal model from the Qwen team. Strong at general scene description and document understanding; ideal for mid-tier devices."
            ),
            CuratedVLM(
                repoID: "mlx-community/Qwen3-VL-4B-Instruct-4bit",
                displayName: "Qwen 3 VL 4B Instruct (4-bit)",
                sizeLabel: "~2.9 GB",
                approxRAMBytes: 4_600_000_000,
                capabilities: [.thinking, .best],
                longDescription: "Larger Qwen 3 VL variant with sharper visual reasoning. Recommended for Pro / Max devices with ≥6 GB process memory."
            ),
            // Gemma 3 4B IT multimodal. Route this family through the
            // vendored llama.cpp + mtmd backend rather than MLX. Gemma's MLX
            // processor forces a 896² SigLIP pass and previously crossed the
            // iOS process ceiling during vision prefill. The same app already
            // vendors mtmd's Gemma 3 implementation; its bounded context and
            // mmap-backed Q4 weights make the model practical on Max devices.
            // The allowlist is essential: this repo contains Q4, Q8 and f16
            // variants (15+ GB total), but one text model + mmproj is a complete
            // runnable VLM pair.
            CuratedVLM(
                repoID: "ggml-org/gemma-3-4b-it-GGUF",
                displayName: "Gemma 3 4B IT (Q4_K_M GGUF)",
                sizeLabel: "~3.4 GB",
                // 2.49 GB Q4 text weights + 851 MB f16 vision projector.
                // Runtime estimate includes the bounded 1K context, mtmd
                // vision graph and transient load/warmup buffers.
                approxRAMBytes: 5_350_000_000,
                capabilities: [],
                longDescription: "Google's multimodal Gemma 3 with its 896² SigLIP encoder, running through llama.cpp + mtmd with a memory-bounded Lens profile.",
                fileAllowlist: [
                    "gemma-3-4b-it-Q4_K_M.gguf",
                    "mmproj-model-f16.gguf",
                ],
                runtime: .llamaCpp
            ),
            // SmolVLM2-500M-Video-Instruct GGUF — runs through
            // llama.cpp + mtmd (LlamaCppVLMService), NOT MLX. The
            // MLX integration of this model family is broken
            // upstream (see LENS_PIPELINE.md); the GGUF + llama.cpp
            // path doesn't share that bug. ~520 MB total (LLM Q8_0
            // + mmproj Q8_0). Fast, well-tested OCR / screen-reading.
            CuratedVLM(
                repoID: "ggml-org/SmolVLM2-500M-Video-Instruct-GGUF",
                displayName: "SmolVLM 2 500M (Q8 GGUF)",
                sizeLabel: "~520 MB",
                approxRAMBytes: 850_000_000,
                capabilities: [.recommended],
                longDescription: "Tiny but capable VLM by Hugging Face, running through llama.cpp + mtmd. Fast on every device tier — great default for screen reading and OCR.",
                fileAllowlist: [
                    "SmolVLM2-500M-Video-Instruct-Q8_0.gguf",
                    "mmproj-SmolVLM2-500M-Video-Instruct-Q8_0.gguf",
                ],
                runtime: .llamaCpp
            ),
            CuratedVLM(
                repoID: "LiquidAI/LFM3-VL-2B-GGUF",
                displayName: "LFM3 VL 2B",
                sizeLabel: "~1.25 GB",
                approxRAMBytes: 1_800_000_000,
                capabilities: [.thinking],
                longDescription: "Liquid AI's LFM3 vision model for images and Lens. Uses a bounded 4K context. LFM Open License v1.0; commercial use is subject to its revenue terms.",
                fileAllowlist: [
                    "LFM3-VL-2B-QAD-Q4_0.gguf",
                    "mmproj-LFM3-VL-2B-Q8_0.gguf",
                    "LICENSE",
                ],
                runtime: .llamaCpp,
                revision: "7c3b4a43c9023e80bf234fec5e826a3365c8dda8",
                contextWindowTokens: 4_096
            ),
            CuratedVLM(
                repoID: LFM3DFlash2Catalog.visionBaseRepoID,
                displayName: "LFM3 VL 2B · DFlash2",
                sizeLabel: "~1.48 GB",
                approxRAMBytes: 2_300_000_000,
                capabilities: [.fast, .thinking],
                longDescription: "Liquid AI's LFM3 vision model paired with the official LFM3-VL-2B-DFlash2 speculative drafter (~232 MB). Uses a bounded 4K context. LFM Open License v1.0; commercial use is subject to its revenue terms.",
                fileAllowlist: LFM3DFlash2Catalog.visionBaseFiles,
                runtime: .llamaCpp,
                revision: LFM3DFlash2Catalog.visionBaseRevision,
                id: LFM3DFlash2Catalog.visionModelID,
                sourceRepoIDOverride: LFM3DFlash2Catalog.visionModelID,
                docURLOverride: "https://huggingface.co/\(LFM3DFlash2Catalog.visionModelID)",
                contextWindowTokens: 4_096,
                companionSources: [
                    HFModelDownloadManager.CompanionSource(
                        repoID: LFM3DFlash2Catalog.visionSpec.repoID,
                        branch: LFM3DFlash2Catalog.visionSpec.revision,
                        fileAllowlist: LFM3DFlash2Catalog.visionSpec.files,
                        subdirectory: LFM3DFlash2Catalog.visionSpec.subdirectory
                    ),
                ]
            ),
        ]
        // Gemma 4 12B (4-bit) — Google's unified encoder-free multimodal
        // model. Loads via the `gemma4` type registered in mlx-swift-lm 3.x
        // (text+vision; audio parsed but not yet processed). ~7 GB on disk,
        // ~16 GB real footprint → .max-tier only. STAGED: appended only when
        // `gemma4CatalogEnabled` is flipped after on-device verification of
        // the runtime bump (see the flag near the top of this file).
        if Self.gemma4CatalogEnabled {
            curatedVLMs.append(
                CuratedVLM(
                    repoID: "mlx-community/gemma-4-12B-it-4bit",
                    displayName: "Gemma 4 12B IT (4-bit)",
                    sizeLabel: "~7 GB",
                    approxRAMBytes: 16_000_000_000,
                    capabilities: [.best],
                    longDescription: "Google's unified, encoder-free multimodal Gemma 4. Vision + text in a single backbone; strong document and scene understanding. Large — best on Max-tier devices with ≥16 GB unified memory."
                )
            )
        }
        for vlm in curatedVLMs {
            let flattened = vlm.repoID.replacingOccurrences(of: "/", with: "_")
            let dest = docs.appendingPathComponent("HFModels")
                .appendingPathComponent(flattened)
            // Every entry in this list is a VLM, so .vision is implicit.
            var caps = vlm.capabilities
            caps.insert(.vision)
            let effectiveID = vlm.id ?? vlm.repoID
            let effectiveSourceRepoID = vlm.sourceRepoIDOverride ?? vlm.repoID
            models.append(DownloadableModel(
                id: effectiveID,
                displayName: vlm.displayName,
                // Human description first; repo id is demoted to the meta line.
                subtitle: vlm.longDescription ?? vlm.repoID,
                sizeLabel: vlm.sizeLabel,
                category: .vlm,
                isRequired: false,
                docURL: vlm.docURLOverride ?? "https://huggingface.co/\(vlm.repoID)",
                downloader: HFModelDownloadManager(
                    repoID: vlm.repoID,
                    destination: dest,
                    branch: vlm.revision == "main"
                        ? Self.pinnedRevisions[vlm.repoID] ?? "main"
                        : vlm.revision,
                    fileAllowlist: vlm.fileAllowlist,
                    companionSources: vlm.companionSources
                ),
                repoID: effectiveSourceRepoID,
                capabilities: caps,
                longDescription: vlm.longDescription,
                runtime: vlm.runtime,
                approxRAMBytes: vlm.approxRAMBytes,
                contextWindowTokens: vlm.contextWindowTokens
            ))
        }

        // ── 3. Official KittenTTS 0.8 ONNX variants ───────────────────────────
        // The repo's real layout (probed via HF tree API):
        //   nano/kittentts_10s.mlmodelc/...     ← pre-compiled CoreML
        //   nano/voices.npz                      ← voice embeddings
        //   mini/kittentts_mini_10s.mlmodelc/...
        //   mini/voices.npz
        // Previous allowlist asked for `kitten_tts_nano.mlpackage/` which
        // doesn't exist in this repo — so the download fetched nothing into
        // the expected location and the validator reported "not found" on
        // every cold launch (the user-reported "re-download every time"
        // bug). Allowlist now matches real paths exactly.
        for configuration in KittenManifest.configurations {
            let title: String
            let memory: Int64
            switch configuration.id {
            case .micro08:
                title = "KittenTTS Micro 0.8"
                memory = 300_000_000
            case .nano08Int8:
                title = "KittenTTS Nano 0.8 INT8"
                memory = 220_000_000
            case .mini08:
                title = "KittenTTS Mini 0.8"
                memory = 550_000_000
            }
            let bytes = configuration.artifacts.reduce(Int64(0)) { $0 + $1.expectedBytes }
            models.append(DownloadableModel(
                id: configuration.id.rawValue,
                displayName: title,
                subtitle: "Official KittenML ONNX · 8 English voices · 24 kHz",
                sizeLabel: "~\(bytes.formattedBytes)",
                category: .voice,
                docURL: "https://huggingface.co/\(configuration.repositoryID)",
                downloader: HFModelDownloadManager(
                    repoID: configuration.repositoryID,
                    destination: configuration.installedDirectory,
                    branch: configuration.revision,
                    fileAllowlist: configuration.artifacts.map(\.relativePath)
                ),
                approxRAMBytes: memory,
                platformCompatibility: .iosOnly,
                supportedVoiceEngine: .kittenTTS
            ))
        }

        // ── 5. Kokoro-82M CoreML ─────────────────────────────────────────────
        // Uses aufklarer/Kokoro-82M-CoreML — the cleanest public CoreML
        // export of Kokoro-82M today. Layout (probed via HF tree API):
        //
        //   kokoro_5s.mlmodelc/   ← main acoustic model, pre-compiled
        //   G2PEncoder.mlmodelc/  ← grapheme-to-phoneme encoder
        //   G2PDecoder.mlmodelc/  ← grapheme-to-phoneme decoder
        //   voices/<voice>.json   ← per-voice style vectors (57 voices)
        //   config.json, pipeline_config.json, g2p_vocab.json,
        //   vocab_index.json
        //
        // Allowlist matches these exact paths so the downloader produces
        // a usable directory that VoiceModelBundleValidator.kokoroModelURL
        // and KokoroTTSService.load can find offline. Earlier the catalog
        // had no Kokoro entry at all — users could pick the engine but
        // never download it through the app.
        let kokoroDest = docs.appendingPathComponent("VoiceModels/Kokoro")
        models.append(DownloadableModel(
            id: "kokoro-82m",
            displayName: "Kokoro-82M",
            subtitle: "aufklarer/Kokoro-82M-CoreML · 57 voices, 9 languages",
            // Measured: the pinned revision's allowlisted files total 327 MB.
            sizeLabel: "~330 MB",
            category: .voice,
            docURL: "https://huggingface.co/aufklarer/Kokoro-82M-CoreML",
            downloader: HFModelDownloadManager(
                repoID: "aufklarer/Kokoro-82M-CoreML",
                destination: kokoroDest,
                // Pinned: upstream re-exported kokoro_5s on 2026-10-23; this is
                // the revision KokoroTTSService was validated against.
                branch: "f8ff771e4cab0bb3368e8af3a090a7e847485401",
                fileAllowlist: [
                    "kokoro_5s.mlmodelc/",
                    "G2PEncoder.mlmodelc/",
                    "G2PDecoder.mlmodelc/",
                    "voices/",
                    "config.json",
                    "pipeline_config.json",
                    "g2p_vocab.json",
                    "vocab_index.json",
                ]
            ),
            approxRAMBytes: 400_000_000,
            supportedVoiceEngine: .kokoro
        ))

        // ── 5b. Paradee-8M / Supertonic 3 — ONNX voices, pinned revisions ────
        models.append(DownloadableModel(
            id: "paradee-8m",
            displayName: "Paradee-8M",
            subtitle: "sahilmahendrakar/Paradee-8M-v1.2 · 4 English voices · Apache-2.0",
            sizeLabel: "~9 MB",
            category: .voice,
            docURL: "https://huggingface.co/sahilmahendrakar/Paradee-8M-v1.2",
            downloader: HFModelDownloadManager(
                repoID: "sahilmahendrakar/Paradee-8M-v1.2",
                destination: docs.appendingPathComponent("VoiceModels/Paradee"),
                branch: "ed2934d4df8a4fd891e29584c5e1104649409765",
                fileAllowlist: ["onnx/paradee_int8.onnx", "config.json", "LICENSE"]
            ),
            approxRAMBytes: 60_000_000,
            platformCompatibility: .iosOnly,
            supportedVoiceEngine: .paradee
        ))
        models.append(DownloadableModel(
            id: "supertonic-3",
            displayName: "Supertonic 3",
            subtitle: "Supertone/supertonic-3 · 31 languages incl. Turkish · OpenRAIL-M",
            sizeLabel: "~400 MB",
            category: .voice,
            docURL: "https://huggingface.co/Supertone/supertonic-3",
            downloader: HFModelDownloadManager(
                repoID: "Supertone/supertonic-3",
                destination: docs.appendingPathComponent("VoiceModels/Supertonic"),
                branch: "3cadd1ee6394adea1bd021217a0e650ede09a323",
                fileAllowlist: ["onnx/", "voice_styles/", "LICENSE"]
            ),
            approxRAMBytes: 900_000_000,
            platformCompatibility: .iosOnly,
            supportedVoiceEngine: .supertonic
        ))

        // ── 6. Whisper.cpp base.en — on-device English STT ────────────────────
        // Replaces SFSpeechRecognizer's network-dependent path for users who
        // download this model. ~142 MB, ~3× realtime on A17 Pro. Lives in
        // HFModels/ggerganov_whisper.cpp/ so WhisperModelCatalog.installedModelPath
        // can resolve it via the standard staged-directory probe.
        let whisperDest = docs
            .appendingPathComponent("HFModels")
            .appendingPathComponent("ggerganov_whisper.cpp")
        models.append(DownloadableModel(
            id: "whisper-base-en",
            displayName: "Whisper base.en",
            subtitle: "ggerganov/whisper.cpp · English STT, on-device",
            sizeLabel: "~142 MB",
            category: .voice,
            docURL: "https://huggingface.co/ggerganov/whisper.cpp",
            downloader: HFModelDownloadManager(
                repoID: "ggerganov/whisper.cpp",
                destination: whisperDest,
                fileAllowlist: ["ggml-base.en.bin"]
            )
        ))

        // ── 6. Whisper.cpp base (multilingual) — 99-language STT ──────────────
        // Slightly larger (~142 MB same as english-only base), but covers 99
        // languages so users who dictate in non-English can pick this instead.
        // Lives in the same staged dir; WhisperModelCatalog falls back to
        // whichever .bin it finds first.
        models.append(DownloadableModel(
            id: "whisper-base-multi",
            displayName: "Whisper base (multilingual)",
            subtitle: "ggerganov/whisper.cpp · 99 languages, on-device",
            sizeLabel: "~142 MB",
            category: .voice,
            docURL: "https://huggingface.co/ggerganov/whisper.cpp",
            downloader: HFModelDownloadManager(
                repoID: "ggerganov/whisper.cpp",
                destination: whisperDest,
                fileAllowlist: ["ggml-base.bin"]
            )
        ))

        // ── 6. Whisper.cpp small / large-v3-turbo (multilingual, quantized) ───
        // Opt-in accuracy upgrades on the same runtime. WhisperModelCatalog
        // prefers them over base only while memory headroom allows.
        models.append(DownloadableModel(
            id: "whisper-small-multi",
            displayName: "Whisper small (multilingual)",
            subtitle: "ggerganov/whisper.cpp · q5_1 · 99 languages, on-device",
            sizeLabel: "~190 MB",
            category: .voice,
            docURL: "https://huggingface.co/ggerganov/whisper.cpp",
            downloader: HFModelDownloadManager(
                repoID: "ggerganov/whisper.cpp",
                destination: whisperDest,
                fileAllowlist: [WhisperModelCatalog.smallMultiFilename]
            ),
            approxRAMBytes: 400_000_000
        ))
        models.append(DownloadableModel(
            id: "whisper-large-v3-turbo",
            displayName: "Whisper large-v3-turbo",
            subtitle: "ggerganov/whisper.cpp · q5_0 · 99 languages, most accurate",
            sizeLabel: "~574 MB",
            category: .voice,
            docURL: "https://huggingface.co/ggerganov/whisper.cpp",
            downloader: HFModelDownloadManager(
                repoID: "ggerganov/whisper.cpp",
                destination: whisperDest,
                fileAllowlist: [WhisperModelCatalog.turboFilename]
            ),
            approxRAMBytes: 1_100_000_000
        ))
    }

    // MARK: - Deletion

    /// Single funnel for deleting a model from the UI. The services using it
    /// are unloaded before the files go. Its selections are reset only once
    /// they are gone, so no stale id survives and a failed delete keeps the
    /// user's pick. Failures surface as a toast instead of being swallowed by
    /// `try?`.
    @discardableResult
    func handleDeletion(of model: DownloadableModel) -> Task<Void, Never> {
        Task { @MainActor in
            await unloadServices(using: model)
            do {
                try await model.delete()
            } catch {
                ToastCenter.shared.error("Couldn't delete \(model.displayName)",
                                          detail: error.localizedDescription)
                return
            }
            await resetActiveSelections(for: model)
            // Custom (HF-searched / imported) models also leave the catalog —
            // built-in curated entries stay so the user can re-download.
            if !model.isCurated {
                unregisterCustom(repoID: model.id)
            }
            // Only remove the shared `sourceRepoID` registry record when no
            // sibling preset from that repo remains installed on disk.
            let siblings = models.filter {
                $0.id != model.id
                    && $0.sourceRepoID.caseInsensitiveCompare(model.sourceRepoID) == .orderedSame
            }
            for sibling in siblings { sibling.checkIfReady() }
            if siblings.contains(where: \.isReady) {
                InstalledModelRegistry.shared.reconcileWithDisk()
            } else {
                InstalledModelRegistry.shared.remove(repoID: model.sourceRepoID)
            }
            InstalledModelRegistry.shared.remove(repoID: model.id)
            HapticManager.impact(.medium)
            ToastCenter.shared.info("Deleted \(model.displayName)")
            refreshStorageStats()
        }
    }

    /// Sequentially deletes `modelsToDelete`, passing the entire batch ID set
    /// into shared-path computation so sibling entries sharing a folder or base
    /// weights (e.g. Whisper variants, base + DFlash2 pair) are removed cleanly
    /// together instead of preserving each other's files. Per-model toasts are
    /// suppressed; actual disk bytes freed are measured across the touched
    /// directories, and optional orphan cleanup + state refresh run only after
    /// all deletions have finished.
    func deleteModelsBatch(
        _ modelsToDelete: [DownloadableModel],
        cleanupOrphans: Bool = false
    ) async -> (deletedCount: Int, freedBytes: Int64, failures: [String]) {
        await deleteModelsBatch(
            modelsToDelete,
            catalog: nil,
            cleanupOrphans: cleanupOrphans,
            syncGlobalState: true
        )
    }

    /// Internal testable variant that allows injecting an isolated catalog
    /// without mutating `ModelDownloadCenter.shared` or global registries.
    func deleteModelsBatch(
        _ modelsToDelete: [DownloadableModel],
        catalog: [DownloadableModel]?,
        cleanupOrphans: Bool,
        syncGlobalState: Bool
    ) async -> (deletedCount: Int, freedBytes: Int64, failures: [String]) {
        var seen = Set<String>()
        let uniqueModels = modelsToDelete.filter { seen.insert($0.id).inserted }
        let batchIDs = Set(uniqueModels.map(\.id))
        let effectiveCatalog = catalog ?? models

        let touchedDirs = Array(Set(uniqueModels.compactMap {
            $0.downloader?.destination.standardizedFileURL
        }))
        let beforeBytes = await Self.measureDirectoriesBytes(touchedDirs)

        var deletedCount = 0
        var failures: [String] = []
        var deletedModels: [DownloadableModel] = []

        for model in uniqueModels {
            if syncGlobalState {
                await unloadServices(using: model)
            }
            do {
                try await model.delete(
                    excludingIDs: batchIDs,
                    refreshAfter: false,
                    catalog: effectiveCatalog
                )
                deletedCount += 1
                deletedModels.append(model)
                if syncGlobalState {
                    await resetActiveSelections(for: model)
                }
                if syncGlobalState, !model.isCurated {
                    unregisterCustom(repoID: model.id)
                }
            } catch {
                failures.append(model.displayName)
            }
        }

        if syncGlobalState {
            let affectedSourceRepos = Set(deletedModels.map(\.sourceRepoID))
            for sourceRepo in affectedSourceRepos {
                let siblings = models.filter {
                    $0.sourceRepoID.caseInsensitiveCompare(sourceRepo) == .orderedSame
                }
                for sibling in siblings { sibling.checkIfReady() }
                if siblings.contains(where: \.isReady) {
                    InstalledModelRegistry.shared.reconcileWithDisk()
                } else {
                    InstalledModelRegistry.shared.remove(repoID: sourceRepo)
                }
            }
            for model in deletedModels {
                InstalledModelRegistry.shared.remove(repoID: model.id)
            }
        } else {
            for candidate in effectiveCatalog {
                candidate.checkIfReady()
            }
        }

        let afterBytes = await Self.measureDirectoriesBytes(touchedDirs)
        var freedBytes = max(0, beforeBytes - afterBytes)

        if cleanupOrphans {
            freedBytes += cleanupOrphanedDownloads()
        }

        if syncGlobalState {
            refreshAllStates()
        }

        return (deletedCount: deletedCount, freedBytes: freedBytes, failures: failures)
    }

    /// Computes actual on-disk bytes for each requested model off the main
    /// actor, scoped to each allowlisted model's tracked files.
    func diskBytesByModelID(for targetModels: [DownloadableModel]) async -> [String: Int64] {
        let specs: [(String, URL, [String]?)] = targetModels.compactMap { model in
            guard let downloader = model.downloader else { return nil }
            return (model.id, downloader.destination, downloader.allTrackedAllowlistRules)
        }
        return await Task.detached(priority: .userInitiated) {
            var result: [String: Int64] = [:]
            result.reserveCapacity(specs.count)
            for (id, dest, rules) in specs {
                result[id] = DownloadableModel.actualDiskBytes(
                    destination: dest,
                    trackedAllowlistRules: rules
                )
            }
            return result
        }.value
    }

    private static func measureDirectoriesBytes(_ directories: [URL]) async -> Int64 {
        guard !directories.isEmpty else { return 0 }
        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var total: Int64 = 0
            for dir in directories where fm.fileExists(atPath: dir.path) {
                // Hidden entries count: removing a model also removes its
                // `.metal4-packed` copy, and that space is freed too.
                total += (try? fm.allocatedSizeOfDirectoryIncludingHidden(at: dir)) ?? 0
            }
            return total
        }.value
    }

    /// Whether an assistant selection, saved or live, points at `model`.
    private static func isAssistantSelection(_ stored: String, of model: DownloadableModel) -> Bool {
        let selection = LocalModelRegistry.unwrapAssistantSelectionID(stored)
        if selection == model.id { return true }
        let isCuratedPreset = AssistantModelCatalog.model(forID: model.id) != nil
        if !isCuratedPreset || AssistantModelCatalog.presets(forRepoID: model.sourceRepoID).count <= 1 {
            return selection == model.sourceRepoID
        }
        return false
    }

    /// The model the assistant itself is on, which a conversation or voice mode
    /// can point away from the saved default. Private Cloud isn't using one.
    private static func isLiveAssistantModel(where matches: (String) -> Bool) -> Bool {
        let assistant = CodingAssistantService.shared
        if let loaded = assistant.loadedModelID, matches(loaded) { return true }
        return assistant.activeExecutionLocation != .applePrivateCloud && matches(assistant.activeModel.id)
    }

    /// Points the assistant selections of a removed model back at the default.
    static func resetAssistantSelections(where matches: (String) -> Bool) async {
        let settings = AppSettings.shared
        if matches(settings.assistantModelID) {
            settings.assistantModelID = AssistantModelCatalog.presets.first?.id ?? ""
            settings.hasPickedAssistantModel = false
        }
        if matches(settings.voiceConversationModelID) {
            settings.voiceConversationModelID = ""
        }
        // Otherwise the open chat's next message would load the deleted files.
        if isLiveAssistantModel(where: matches) {
            await CodingAssistantService.shared.adoptSelectionWithoutLoading(
                AssistantModelCatalog.currentSelection()
            )
        }
    }

    /// Camera / visual persists the canonical source repo, which can differ
    /// from the catalog preset id for one-package, dual-role models.
    private static func isVisualSelection(_ model: DownloadableModel) -> Bool {
        let selection = LocalModelRegistry.storedVisionSelectionID(AppSettings.shared.cameraVisualModelID)
        return selection == model.id || selection == model.sourceRepoID || selection == model.subtitle
    }

    private static func selectedKittenVariant(of model: DownloadableModel) -> KittenVariant? {
        KittenVariant(rawValue: model.id).flatMap {
            VoiceSettingsStore.shared.selectedKittenVariant == $0 ? $0 : nil
        }
    }

    /// Unloads every service holding `model`, so its weights aren't left mapped
    /// in memory once the files are deleted.
    private func unloadServices(using model: DownloadableModel) async {
        if Self.isLiveAssistantModel(where: { Self.isAssistantSelection($0, of: model) }) {
            await CodingAssistantService.shared.unloadAndWaitForCleanup()
        }
        if Self.isVisualSelection(model) {
            if model.id == FastVLMService.modelID {
                FastVLMService.shared.unload()
            } else {
                MLXVisionService.shared.unload()
                LlamaCppVLMService.shared.unload()   // GGUF (e.g. LFM3 Omni)
            }
        }
        if Self.selectedKittenVariant(of: model) != nil {
            VoiceService.shared.kittenEngine.unload()
        }
    }

    /// Points every selection of the deleted `model` back at its default.
    private func resetActiveSelections(for model: DownloadableModel) async {
        let settings = AppSettings.shared

        await Self.resetAssistantSelections { Self.isAssistantSelection($0, of: model) }
        if Self.isVisualSelection(model) {
            settings.cameraVisualModelID = ""        // default = FastVLM
            settings.hasPickedCameraVisualModel = false
        }

        if let engine = model.supportedVoiceEngine,
           settings.voiceEngine == engine.rawValue {
            settings.voiceEngine = VoiceEngineKind.appleSystem.rawValue
        }
        if Self.selectedKittenVariant(of: model) != nil {
            VoiceSettingsStore.shared.selectEngine(.appleSystem)
        }
    }

    // MARK: - Refresh

    func refreshAllStates() {
        for model in models { model.checkIfReady() }
        reconcileInstalledRegistry()
        for model in models { model.checkIfReady() }
        // A download may have completed or a model been removed; drop the
        // cached on-disk sizes so the Models-tab fit badges re-measure.
        MemoryAdvisor.invalidateFootprintCache()
        refreshStorageStats()
    }

    // MARK: - Convenience

    var fastvlmModel: DownloadableModel? { models.first { $0.id == FastVLMService.modelID } }
    var qwen3Model:   DownloadableModel? { models.first { $0.id == "qwen3-4b" } }

    // MARK: - Storage stats (cached, computed off-main)
    //
    // The directory walks behind these cover multi-GB trees; computing them
    // synchronously on MainActor froze the UI. The UI reads these cached
    // values; `refreshStorageStats()` recomputes them in the background on
    // the existing triggers (init / refreshAllStates / delete / cleanup /
    // download completion).

    @Published private(set) var totalStorageUsed: Int64 = 0
    @Published private(set) var orphanedDownloadBytes: Int64 = 0

    private struct StorageInputs: Sendable {
        let readyDirs: Set<String>
        let hubCache: URL
        let orphans: [URL]
        let includeResumeSidecars: Bool
    }

    private struct StorageTotals: Sendable {
        let total: Int64
        let orphanBytes: Int64
    }

    private lazy var storageRefresh = CoalescingRefresh<StorageInputs, StorageTotals>(
        collect: { inputs in
            let fm = FileManager.default
            var total: Int64 = 0
            for path in inputs.readyDirs {
                total += (try? fm.allocatedSizeOfDirectory(
                    at: URL(fileURLWithPath: path, isDirectory: true))) ?? 0
            }
            total += (try? fm.allocatedSizeOfDirectory(at: inputs.hubCache)) ?? 0
            let orphanDirBytes = inputs.orphans.reduce(Int64(0)) { sum, url in
                sum + ((try? fm.allocatedSizeOfDirectory(at: url)) ?? 0)
            }
            let resumeBytes = inputs.includeResumeSidecars
                ? BackgroundDownloadCoordinator.staleResumeDataBytes()
                : 0
            return StorageTotals(total: total, orphanBytes: orphanDirBytes + resumeBytes)
        },
        publish: { [weak self] totals in
            guard let self else { return }
            if self.totalStorageUsed != totals.total { self.totalStorageUsed = totals.total }
            if self.orphanedDownloadBytes != totals.orphanBytes {
                self.orphanedDownloadBytes = totals.orphanBytes
            }
        }
    )

    /// Recomputes `totalStorageUsed` and `orphanedDownloadBytes` off the
    /// main actor and publishes the results.
    func refreshStorageStats() {
        // Snapshot inputs on MainActor. Shared destinations (KittenTTS
        // Nano/Mini, the two Whisper variants) are deduped via the Set so
        // each unique directory is summed exactly once.
        var readyDirs = Set<String>()
        for m in models {
            guard let d = m.downloader, d.state == .ready else { continue }
            readyDirs.insert(d.destination.standardizedFileURL.path)
        }
        // Core AI packs live outside the Hub and MLX/GGUF roots. Include
        // their allocated storage in the same background scan.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        readyDirs.insert(support.appendingPathComponent("CoreAIModels", isDirectory: true).standardizedFileURL.path)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // The HubApi cache (assistant lazy-downloads + image-gen models)
        // is real model storage too — it was invisible to this number.
        // It's disjoint from the Download Center roots, so no dedupe needed.
        let hubCache = docs.appendingPathComponent("huggingface", isDirectory: true)
        let orphans = orphanedDownloadDirectories()
        // Exclude resume-sidecar bytes while any download is paused so
        // `orphanedDownloadBytes` matches what `cleanupOrphanedDownloads()`
        // can actually free.
        let anyPaused = models.contains { $0.downloader?.isPaused == true }

        storageRefresh.request(StorageInputs(
            readyDirs: readyDirs,
            hubCache: hubCache,
            orphans: orphans,
            includeResumeSidecars: !anyPaused
        ))
    }

    // MARK: - Orphaned / partial download cleanup
    //
    // A download that's cancelled or fails partway leaves completed files on
    // disk inside its destination folder. Those folders never reach `.ready`,
    // so `scanCustomDownloads()` skips them — meaning they're invisible in the
    // catalog and there's no way to delete them from the UI. They quietly pile
    // up (a user reported ~33 GB of these leftovers). This surfaces them and
    // lets the user reclaim the space with one tap.

    /// Roots that hold one-repo-per-subdirectory model downloads. Voice models
    /// live under shared, allowlisted folders (KittenTTS/Kokoro variants share
    /// a directory) so they're deliberately excluded — partial cleanup there
    /// would risk deleting a sibling variant's files.
    private var modelStorageRoots: [URL] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return ["HFModels", "LLMModels", "GGUFModels", "FastVLMModels"]
            .map { docs.appendingPathComponent($0, isDirectory: true) }
    }

    /// Destination paths cleanup must never touch: any model that's ready,
    /// actively downloading/enumerating, or required (e.g. FastVLM).
    private func protectedDestinationPaths() -> Set<String> {
        var protected = Set<String>()
        for m in models {
            guard let d = m.downloader else { continue }
            // A paused download is not a leftover: the user means to resume it.
            let keep = m.isReady || d.state.isActive || d.isPaused || m.isRequired || d.isCleaningUp
            if keep {
                protected.insert(d.destination.standardizedFileURL.path)
            }
        }
        // HubApi-cache directories holding a usable model are not orphans:
        //   • any assistant preset (plus the current selection, which can be
        //     a non-preset downloaded/custom id) whose weights resolve via
        //     preStagedDirectory — the exact directory MLX loads from;
        //   • image-generation repos ImageGenerationService reports installed.
        for preset in AssistantModelCatalog.presets {
            if let staged = CodingAssistantService.preStagedDirectory(for: preset) {
                protected.insert(staged.standardizedFileURL.path)
            }
        }
        // Non-preset current selection (downloaded:/imported:/custom: ids).
        // Resolved against our own `models` rather than via
        // AssistantModelCatalog.currentSelection() — that helper reaches
        // back into ModelDownloadCenter.shared, which would re-enter the
        // singleton while init is still running.
        let storedAssistant = AppSettings.shared.assistantModelID
        if !AssistantModelCatalog.presets.contains(where: { $0.id == storedAssistant }),
           let descriptor = LocalModelRegistry.descriptor(
               forStoredAssistantID: storedAssistant, catalog: models),
           let assistantModel = descriptor.assistantModel,
           let staged = CodingAssistantService.preStagedDirectory(
               for: assistantModel) {
            protected.insert(staged.standardizedFileURL.path)
        }
        // Belt-and-suspenders: ALWAYS protect the active assistant's hub-cache
        // directories derived straight from its repoID — even when the
        // descriptor above fails to resolve (it can miss for downloaded:/custom:
        // ids while the scan is still running). Otherwise the orphan sweep
        // ("Clean up partial downloads") deletes the loaded model's weights.
        var bareRepo = storedAssistant
        for prefix in ["downloaded:", "imported:", "custom:"] where bareRepo.hasPrefix(prefix) {
            bareRepo = String(bareRepo.dropFirst(prefix.count))
        }
        let parts = bareRepo.split(separator: "/")
        if parts.count == 2 {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let hf = docs.appendingPathComponent("huggingface", isDirectory: true)
            protected.insert(hf.appendingPathComponent("models/\(bareRepo)").standardizedFileURL.path)
            protected.insert(hf.appendingPathComponent("hub/models--\(parts[0])--\(parts[1])").standardizedFileURL.path)
        }

        let imageGen = ImageGenerationService.shared
        for m in ImageGenerationService.catalog where imageGen.isInstalled(m) {
            protected.insert(imageGen.repoDirectory(m.id).standardizedFileURL.path)
        }
        return protected
    }

    /// Per-repo directories inside the HubApi cache (Documents/huggingface).
    /// Two layouts exist there:
    ///   • models/<author>/<name>        — HubApi downloadBase default
    ///   • hub/models--<author>--<name>  — HF Hub canonical cache
    private func hubCacheRepoDirectories() -> [URL] {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let hfRoot = docs.appendingPathComponent("huggingface", isDirectory: true)

        func subdirectories(of url: URL) -> [URL] {
            guard let entries = try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: .skipsHiddenFiles
            ) else { return [] }
            return entries.filter { entry in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: entry.path, isDirectory: &isDir)
                    && isDir.boolValue
            }
        }

        var repos: [URL] = []
        // models/<author>/<name> — repos sit one level below the author dir.
        for author in subdirectories(of: hfRoot.appendingPathComponent("models", isDirectory: true)) {
            repos.append(contentsOf: subdirectories(of: author))
        }
        repos.append(contentsOf: subdirectories(of: hfRoot.appendingPathComponent("hub", isDirectory: true)))
        return repos
    }

    /// Directories under the model storage roots that don't correspond to a
    /// ready / in-flight / required model — leftovers from a download that was
    /// cancelled or failed partway.
    func orphanedDownloadDirectories() -> [URL] {
        let fm = FileManager.default
        let protected = protectedDestinationPaths()
        var candidates: [URL] = []
        for root in modelStorageRoots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: .skipsHiddenFiles
            ) else { continue }
            for entry in entries {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir),
                      isDir.boolValue else { continue }
                candidates.append(entry)
            }
        }
        // HubApi cache repos (Documents/huggingface) used to be invisible
        // here, so partial lazy-downloads piled up with no way to clean
        // them. Usable assistant caches and installed image-gen repos are
        // protected above.
        candidates.append(contentsOf: hubCacheRepoDirectories())

        var orphans: [URL] = []
        for entry in candidates {
            let p = entry.standardizedFileURL.path
            // Skip anything that IS a protected destination, or an
            // ancestor/descendant of one (shared-root layouts).
            let collides = protected.contains { prot in
                prot == p || prot.hasPrefix(p + "/") || p.hasPrefix(prot + "/")
            }
            if collides { continue }
            orphans.append(entry)
        }
        return orphans
    }

    /// Deletes orphaned/partial download leftovers. Returns the number of bytes
    /// freed. Safe to call anytime — in-flight and ready models are protected.
    @discardableResult
    func cleanupOrphanedDownloads() -> Int64 {
        let fm = FileManager.default
        // ponytail: resume sidecars are keyed by URL hash, not by repo, so
        // while anything is paused they are all kept. Key them by repo if
        // stale sidecars ever pile up next to a long-lived pause.
        let anyPaused = models.contains { $0.downloader?.isPaused == true }
        var freed = anyPaused ? 0 : BackgroundDownloadCoordinator.clearAllResumeData()
        for url in orphanedDownloadDirectories() {
            let size = (try? fm.allocatedSizeOfDirectory(at: url)) ?? 0
            do {
                try fm.removeItem(at: url)
                freed += size
            } catch {
                print("[ModelDownloadCenter] Failed to remove orphan \(url.lastPathComponent): \(error)")
            }
        }
        refreshStorageStats()
        return freed
    }
}

// MARK: - FileManager+BackupExclusion

extension FileManager {
    /// Marks `url` as excluded from iCloud/iTunes backups. Model weights are
    /// large and re-downloadable; without this every downloaded model was
    /// silently shipped into the user's backup. Setting the flag on a
    /// directory covers everything beneath it.
    static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

// MARK: - FileManager+DirectorySize

extension FileManager {
    func allocatedSizeOfDirectory(at url: URL) throws -> Int64 {
        try sizeOfDirectory(at: url, includingHidden: false)
    }

    /// Same as `allocatedSizeOfDirectory(at:)`, but counts hidden entries too
    /// (the Metal 4 engine's `.metal4-packed` cache is hidden and is deleted
    /// with its model folder). Use it for space freed, not for fit estimates.
    func allocatedSizeOfDirectoryIncludingHidden(at url: URL) throws -> Int64 {
        try sizeOfDirectory(at: url, includingHidden: true)
    }

    private func sizeOfDirectory(at url: URL, includingHidden: Bool) throws -> Int64 {
        guard let enumerator = self.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: includingHidden ? [] : .skipsHiddenFiles
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }
}
