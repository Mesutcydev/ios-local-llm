import Foundation
import UIKit
import MLX
import MLXLLM
import MLXVLM
import CoreImage
import MLXLMCommon
import MLXLMTransformers  // default TransformersLoader for loadContainer(from:configuration:)
import os                  // OSAllocatedUnfairLock

// MARK: - CodingAssistantService
// Runs whatever AssistantModel is selected (default: AssistantModelCatalog
// .presets[0]) on-device via MLX Swift. On first use the model is loaded
// from one of three on-disk locations, in priority order:
//   1. Documents/huggingface/models/<repoID>/   — HubApi lazy cache
//   2. Documents/LLMModels/<dirName>/           — Download Center pre-stage
//   3. Documents/HFModels/<repoID>/             — legacy generic HF pre-stage
// If none exist, MLX falls back to HubApi which downloads into (1). See
// `modelConfig(for:)` for the bridge that picks between directory- and
// repo-id-based ModelConfiguration.

@MainActor
final class CodingAssistantService: ObservableObject {
    static let shared = CodingAssistantService()

    /// Context / output budget policy for the currently selected imported
    /// GGUF. See `GGUFGenerationProfile` for why only recurrent Gemma 3n /
    /// Gemma 4 E-series quants get the compact profile.
    private var ggufProfile: GGUFGenerationProfile {
        GGUFGenerationProfile.resolve(
            repoID: activeModel.repoID,
            displayName: activeModel.displayName
        )
    }

    @Published private(set) var state: ServiceState = .unloaded
    @Published private(set) var tokenRate: Double = 0
    /// Estimated token count of the trimmed input sent on the last generate().
    /// Used by the UI to render a context-window progress bar.
    @Published private(set) var estimatedInputTokens: Int = 0
    /// True when the most recent reply ended by exhausting its token
    /// budget rather than at an end-of-generation token — i.e. the answer is
    /// truncated and the UI should say so. Reset at each generation start.
    @Published private(set) var lastGenerationHitTokenLimit = false
    /// True when the last standard-GGUF reply hit the token budget and the
    /// native KV is still resident. Compact Gemma never sets this.
    @Published private(set) var canResumeFromCache = false
    /// Tokenizer-exact prompt / completion counts from the last finished
    /// generate(). Local API usage fields and the usage tracker read these
    /// instead of guessing from streamed pieces or tok/s × elapsed.
    @Published private(set) var lastPromptTokens: Int = 0
    @Published private(set) var lastOutputTokens: Int = 0
    /// Output budget the chrome should advertise: user setting, thermal
    /// advisor, and (for imported GGUF) the compact-profile 128-token cap.
    var effectiveOutputTokenCap: Int {
        if activeModel.runtime == .coreAI {
            return coreAIOutputCap(requested: effectiveGenerationSettings.maxTokens)
        }
        return GGUFGenerationProfile.outputTokenCap(
            isGGUF: activeModel.runtime == .llamaCpp,
            profile: ggufProfile,
            requested: effectiveGenerationSettings.maxTokens,
            thermalCap: DeviceSafetyMonitor.shared.recommendedMaxTokens
        )
    }
    /// Cloud execution is deliberately tracked separately from local model
    /// residency. A PCC request can fail or be cancelled without making a
    /// downloaded MLX / llama.cpp model appear failed.
    @Published private(set) var activeExecutionLocation: ModelExecutionLocation
    @Published private(set) var applePrivateCloudStatus: ApplePCCStatus = .unsupportedOS
    @Published private(set) var applePrivateCloudGenerationState: ApplePCCGenerationState = .idle
    @Published private(set) var applePrivateCloudContextSize: Int?

    /// Practical input budget used by the chat context compactor. This mirrors
    /// the runtime's device/model cap so compaction happens before the final
    /// hard safety trim in `generate()`.
    var effectiveGenerationSettings: AssistantModelGenerationSettings {
        AssistantModelSettingsStore.shared.effectiveSettings(
            for: activeModel.repoID,
            supportsThinking: activeThinkingSwitch,
            appSettings: AppSettings.shared
        )
    }

    /// True when the selected local model's reasoning can be switched per turn.
    var activeThinkingSwitch: Bool {
        activeExecutionLocation == .localDownloaded && Self.thinkingSwitch(for: activeModel)
    }

    private nonisolated static let thinkingSwitchCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])

    /// A model can switch reasoning when its on-disk chat template reads
    /// `enable_thinking` (Qwen 3/3.5, SmolLM3, Gemma 4, …). Templates that
    /// always or never think answer the same either way, so they get no
    /// switch. Models without an on-disk template (GGUF, Core AI, not yet
    /// downloaded) keep the catalog's `supportsThinking`.
    static nonisolated func thinkingSwitch(for model: AssistantModel) -> Bool {
        if let cached = thinkingSwitchCache.withLock({ $0[model.repoID] }) { return cached }
        let fallback = model.supportsThinking
            || (model.runtime == .llamaCpp && model.chatTemplate.supportsThinking)
        guard let directory = preStagedDirectory(for: model),
              let reads = ChatTemplate.readsThinkingSwitch(in: directory)
        else { return fallback }
        thinkingSwitchCache.withLock { $0[model.repoID] = reads }
        return reads
    }

    var currentInputBudget: Int {
        if activeExecutionLocation == .applePrivateCloud {
            guard let contextSize = applePrivateCloudContextSize else {
                // No guessed PCC window: retain only the newest prompt until
                // the SDK reports its actual context size.
                return 512
            }
            return ApplePrivateCloud.inputBudget(
                contextSize: contextSize,
                maximumResponseTokens: AppSettings.shared.assistantMaxTokens
            )
        }
        if activeModel.runtime == .coreAI {
            return max(128, coreAIContextTokens - effectiveOutputTokenCap - 64)
        }
        if activeModel.runtime == .llamaCpp {
            return ggufProfile.inputBudget(
                requestedOutputTokens: effectiveGenerationSettings.maxTokens,
                contextTokens: ggufContextTokens
            )
        }
        let executionProfile = sizedExecutionProfile()
        let deviceContextCap = Self.deviceContextCap
        let requestedOutput = min(
            effectiveGenerationSettings.maxTokens,
            DeviceSafetyMonitor.shared.recommendedMaxTokens
        )
        return executionProfile.inputBudget(
            modelContextWindowTokens: activeModel.contextWindowTokens,
            deviceContextCap: deviceContextCap,
            requestedOutputTokens: requestedOutput
        )
    }

    enum ServiceState: Equatable {
        case unloaded
        case loading(String)
        case ready
        case generating
        case failed(String)
    }

    /// True when the model weights are resident in memory and able to
    /// serve a generate() call — either idle (`.ready`) or busy
    /// (`.generating`). Used by the Mac-pairing UI to decide whether
    /// to show the "load a model first" banner; a generation in
    /// flight is NOT a reason to scare the user into thinking
    /// nothing is loaded. Loading/failed/unloaded all read false.
    var isModelLoaded: Bool {
        if resolvedMLXContainer != nil { return true }
        switch state {
        case .ready, .generating: return true
        case .unloaded, .loading, .failed: return false
        }
    }

    private var container: ModelContainer?
    /// True when `container` was loaded via `VLMModelFactory` (so it carries
    /// a live vision processor), false for bounded text-only `LLMModelFactory`
    /// loads.
    private var containerSupportsVision: Bool = false
    /// Resolved capabilities for an Assistant-owned MLX VLM container, used to
    /// size attached images to the architecture's expected patch/tile grid.
    private var containerVLMCapabilities: VLMCapabilities?

    /// True when the currently resident Assistant runtime accepts native image
    /// inputs (either an Assistant-owned `VLMModelFactory` container, a shared
    /// Lens VLM container, or a GGUF runtime loaded with a vision `mmproj`).
    /// Text-only MLXLLM containers and GGUF assistants without a vision
    /// projector stay `false` so callers never send pixels to a text-only
    /// backend.
    @Published private(set) var isVisionChatCapable: Bool = false

    /// True when `activeModel` has vision capabilities (by catalog metadata,
    /// on-disk `config.json`, or non-audio GGUF `mmproj` pair), regardless of
    /// whether it is currently loaded in memory.
    var activeModelSupportsVision: Bool {
        Self.modelSupportsVision(
            activeModel,
            stagedDirectory: Self.preStagedDirectory(for: activeModel)
        )
    }

    nonisolated static func modelSupportsVision(
        _ model: AssistantModel,
        stagedDirectory: URL?
    ) -> Bool {
        if model.runtime == .coreAI { return false }
        if model.supportsVision { return true }
        return LocalModelRegistry.supportsVision(
            repoID: model.repoID,
            directory: stagedDirectory,
            allowedFiles: model.downloadFiles
        )
    }

    /// Re-evaluate `isVisionChatCapable` against the currently resident
    /// runtime. Called at every load / unload / model-switch state
    /// transition site so the flag tracks what is actually in memory.
    @MainActor
    private func refreshVisionChatCapability() {
        switch state {
        case .ready, .generating:
            break
        case .unloaded, .loading, .failed:
            isVisionChatCapable = false
            return
        }
        if activeModel.runtime == .llamaCpp {
            isVisionChatCapable = ggufModel?.supportsVision == true
            return
        }
        guard activeModel.runtime == .mlx else {
            isVisionChatCapable = false
            return
        }
        if container != nil {
            isVisionChatCapable = containerSupportsVision
            return
        }
        isVisionChatCapable =
            activeModelSupportsVision
            && LensInferenceLoop.shared.sharedContainer(for: activeModel.repoID) != nil
    }

    /// Text-only runtimes are owned here. A unified text+vision runtime is
    /// borrowed from Lens only when its full vision envelope fits; otherwise
    /// Assistant owns a smaller, bounded text container for the same package.
    private var resolvedMLXContainer: ModelContainer? {
        container ?? LensInferenceLoop.shared.sharedContainer(for: activeModel.repoID)
    }
    private var ggufModel: LlamaCppVLM?

    /// The one model the Metal 4 engine (ThirdParty/lfm3-metal) runs. Every
    /// other GGUF, and this one wherever that engine can't run, uses llama.cpp.
    private static let metal4ModelID = "lfm3-1.7b-dflash2-gguf"
    /// Set when the engine failed on this device, so later loads in this run
    /// of the app go straight to llama.cpp.
    private var metal4Failed = false

    /// Set just before the Metal 4 engine is entered (a load or a chat turn)
    /// and cleared when that call returns. If the app starts with it still set
    /// the previous run died inside the engine — the one crash the in-process
    /// self-check and error fallback cannot catch — so the engine is skipped
    /// for this launch and llama.cpp loads instead.
    private static let metal4AttemptKey = "assistant.metal4EngineAttemptInFlight"

    /// Consumes a stale attempt flag from a launch that never cleared it.
    private static func metal4EndedLastLaunch() -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: metal4AttemptKey) else { return false }
        defaults.set(false, forKey: metal4AttemptKey)
        return true
    }

    /// The LFM3 Metal 4 engine is loaded and serving the active model.
    var isMetal4EngineActive: Bool { usesMetal4 }

    private var usesMetal4: Bool {
        activeModel.id == Self.metal4ModelID
            && Metal4LFM3Coordinator.shared.activeModelID == Self.metal4ModelID
    }

    private var hasGGUFRuntime: Bool { ggufModel != nil || usesMetal4 }

    private var ggufContextTokens: Int {
        ggufModel?.contextSize
            ?? (usesMetal4 ? Metal4LFM3Coordinator.shared.residentContextSize : nil)
            ?? ggufProfile.contextTokens
    }
    private var generateTask: Task<Void, Never>?
    /// Replies waiting for a busy or loading model, and who asked for each.
    /// `stopGeneration(owner:)` removes them, and a removed reply never starts.
    private var waitingReplies: [UUID: UUID] = [:]
    private var coreAIGenerateTask: Task<Void, Never>?
    private var pccGenerateTask: Task<Void, Never>?
    private var activePCCRequestID: UUID?
    /// Identity of the MLX load currently allowed to publish a container.
    /// Model loading itself cannot be interrupted safely, so an unload/model
    /// switch invalidates this token and lets the stale load finish without
    /// committing its result over the newly-selected model.
    private var activeLoadID: UUID?
    /// Kernel-peak probe for the resident model; see MemoryAdvisor.recordPeak.
    private var peakProbe: MemoryAdvisor.PeakProbe?
    private var kvShapeCache: (modelID: String, shape: KVCacheShape?)?

    /// True when the active model was auto-loaded because the user opened an
    /// archived conversation with a different stored model ID, rather than
    /// chosen directly in the model picker or loaded as the default.
    private(set) var isActiveModelConversationScoped: Bool = false

    /// Context ceiling. Phones keep the per-tier caps: MLX re-reads the whole
    /// history every turn (fresh KV cache per generation), so prefill time and
    /// heat bind before memory does. Memory sizing can still lower it.
    static var deviceContextCap: Int {
        #if targetEnvironment(macCatalyst)
        return 32_768
        #else
        return DeviceTierAdvisor.current == .max ? 16_384 : 8_192
        #endif
    }

    /// Core AI context: the window the Core AI catalog declares for the pack;
    /// packs it doesn't list keep the conservative 1K.
    private var coreAIContextTokens: Int {
        CoreAIZooCatalog.model(forSelectionID: activeModel.id)?.contextWindow
            ?? min(1_024, activeModel.contextWindowTokens)
    }

    /// Core AI reply cap: user setting, heat, the pack manifest, and half the
    /// window so the prompt keeps room.
    private func coreAIOutputCap(requested: Int) -> Int {
        min(max(1, requested),
            DeviceSafetyMonitor.shared.recommendedMaxTokens,
            CoreAIModelStore.shared.manifest?.maximumOutputTokens ?? 512,
            max(1, coreAIContextTokens / 2))
    }

    /// Room kept for prefill activations on top of the load reserve.
    private static let activationReserveBytes: Int64 = 300_000_000

    /// The family profile with its context window sized to live memory.
    private func sizedExecutionProfile() -> MLXAssistantExecutionProfile {
        if kvShapeCache?.modelID != activeModel.id {
            kvShapeCache = (activeModel.id, Self.preStagedDirectory(for: activeModel)
                .flatMap(KVCacheShape.init(modelDirectory:)))
        }
        return MLXAssistantExecutionProfile.resolve(repoID: activeModel.repoID).sized(
            shape: kvShapeCache?.shape,
            headroomBytes: MemoryAdvisor.availableMemoryForModel
                - MemoryAdvisor.loadHeadroomReserve - Self.activationReserveBytes,
            contextCap: min(Self.deviceContextCap, activeModel.contextWindowTokens)
        )
    }
    /// Identifies the GGUF task currently allowed to mutate service state.
    /// A late completion from a cancelled/unloaded task must never mark a
    /// newer generation ready.
    private var activeGGUFGenerationID: UUID?
    private var ggufLoadTask: Task<LlamaCppVLM, Error>?
    private var ggufPrewarmTask: Task<Void, Never>?
    private var metal4WarmedPrefix: String?
    private var isStartingLoad = false
    private var memoryWarningObserver: NSObjectProtocol?
    private var isTransitioning = false
    /// Highest load-progress fraction seen during the active load().
    /// Progress callbacks hop to the MainActor via unordered `Task`s,
    /// so without this monotonic guard percentages can render out of order.
    private var loadProgressFraction: Double = 0

    // MARK: - Init / Deinit

    private init() {
        activeExecutionLocation =
            ApplePrivateCloud.isSupportedOnCurrentOS
            && AppSettings.shared.assistantModelID == ApplePrivateCloud.modelID
                ? .applePrivateCloud
                : .localDownloaded
        // Listen for global memory warnings so we can shed the model
        // proactively before iOS Jetsam-kills us.
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // Queue a GPU cache clear only — do NOT unload the model. Proactive
            // unloading on every memory warning is too aggressive: iOS fires
            // these warnings regularly during inference even when the process
            // has plenty of room left. Let Jetsam handle a true OOM; our job
            // is to free the easiest-to-reclaim GPU buffers and keep running.
            Task { @MainActor in
                self?.ggufPrewarmTask?.cancel()
                self?.ggufPrewarmTask = nil
                self?.ggufModel?.cancelPrewarm()
                self?.ggufModel?.clearCheckpoints()
            }
            Task { await MLXGenerationGate.shared.clearCacheWhenIdle() }
        }
    }

    deinit {
        if let o = memoryWarningObserver {
            NotificationCenter.default.removeObserver(o)
        }
        generateTask?.cancel()
        ggufPrewarmTask?.cancel()
        pccGenerateTask?.cancel()
        if let activePCCRequestID {
            ApplePrivateCloud.cancel(activePCCRequestID)
        }
    }

    // MARK: - Model config
    // HubApi downloads to Documents/huggingface/models/<repoID>/ on first
    // use (see swift-transformers HubApi.swift — downloadBase defaults to
    // Documents/huggingface, not Caches/). The active model is chosen by
    // the user via AssistantModelCatalog and persisted in
    // AppSettings.assistantModelID.

    /// Currently active model — exposed so the picker UI can show it.
    @Published private(set) var activeModel: AssistantModel = AssistantModelCatalog.currentSelection()

    /// The exact model ID that owns the currently resident runtime (`ggufModel`,
    /// `container`, shared Lens container, or Core AI engine). Cleared on unload
    /// or failure so switching defaults never mistakes a different resident model
    /// for the newly selected one.
    @Published private(set) var loadedModelID: String?

    var activeSelectionID: String {
        activeExecutionLocation == .applePrivateCloud
            ? ApplePrivateCloud.modelID
            : activeModel.id
    }

    var activeDisplayName: String {
        activeExecutionLocation == .applePrivateCloud
            ? ApplePrivateCloud.displayName
            : activeModel.displayName
    }

    /// Uses the same validated storage probe as the loader. API controls must
    /// never turn a Load action into an implicit network download.
    var selectedModelIsInstalled: Bool {
        if activeModel.runtime == .coreAI { return Self.isInstalled(activeModel) }
        return activeExecutionLocation == .localDownloaded && Self.isInstalled(activeModel)
    }

    /// The same storage probe for any catalog model, so pickers can tell
    /// "switch" from "download first" before the user taps.
    static func isInstalled(_ model: AssistantModel) -> Bool {
        if model.runtime == .coreAI { return CoreAIModelStore.shared.installedModel(id: model.id) != nil }
        guard let directory = preStagedDirectory(for: model) else { return false }
        guard model.runtime == .llamaCpp else { return true }
        guard LocalModelFileValidator.ggufLLM(in: directory, allowedFiles: model.downloadFiles) != nil else {
            return false
        }
        if let drafter = model.companionDrafter {
            return LocalModelFileValidator.ggufDFlashDrafter(
                in: directory,
                allowedFiles: drafter.allowedGGUFRelativePaths
            ) != nil
        }
        return true
    }

    var isSelectedLocalModelResident: Bool {
        if activeModel.runtime == .coreAI { return CoreAIInferenceService.shared.isLoaded(as: activeModel.id) }
        guard activeExecutionLocation == .localDownloaded, loadedModelID == activeModel.id else { return false }
        return activeModel.runtime == .llamaCpp ? hasGGUFRuntime : resolvedMLXContainer != nil
    }

    var canGenerateSelectedTarget: Bool {
        if activeExecutionLocation == .applePrivateCloud {
            return AppSettings.shared.hasCurrentApplePCCPrivacyConsent
                && applePrivateCloudStatus.canSend
                && applePrivateCloudGenerationState != .generating
        }
        return state == .ready
    }

    var isGeneratingSelectedTarget: Bool {
        if activeExecutionLocation == .applePrivateCloud {
            return applePrivateCloudGenerationState == .generating
        }
        return state == .generating
    }

    var selectedContextWindowTokens: Int {
        if activeExecutionLocation == .applePrivateCloud {
            return applePrivateCloudContextSize ?? 0
        }
        return activeModel.contextWindowTokens
    }

    /// True only when the user had explicitly started a cold model load and
    /// iOS backgrounded the app before it finished. Foregrounding may resume
    /// that load; ordinary unloaded models remain lazy and are not auto-loaded.
    private var resumeLoadAfterLifecycleInterruption = false

    /// The repo ID of the currently loaded model, or nil when nothing is
    /// resident. Used by LifecycleController for crash breadcrumbs.
    var activeModelRepoID: String? {
        switch state {
        case .ready, .generating:
            return activeModel.repoID
        case .unloaded, .loading, .failed:
            return nil
        }
    }

    /// Builds the MLX configuration for whatever the user has selected.
    ///
    /// If the user pre-staged weights via the Download Center, use them
    /// directly via a directory-based ModelConfiguration. Otherwise fall
    /// back to a repo-id config — MLX will lazy-download into HubApi's
    /// cache on first use.
    ///
    /// This is the bridge between two parallel storage layouts:
    ///   • Download Center writes to Documents/LLMModels/<dirName>/
    ///   • HubApi reads from Documents/huggingface/models/<repoID>/
    /// Without this preference check, a Download-Center-staged copy sat
    /// idle on disk while MLX silently re-downloaded its own copy via
    /// HubApi — doubling disk use and confusing users who'd already
    /// "downloaded" the model.
    private static func modelConfig(for model: AssistantModel) -> ModelConfiguration {
        // mlx-swift-lm 3.x dropped `overrideTokenizer:` (which forced the
        // tokenizer *class*). Class selection is now handled automatically by
        // AutoTokenizer in the TransformersLoader, so it's simply omitted.
        if let staged = preStagedDirectory(for: model) {
            return ModelConfiguration(
                directory: staged,
                defaultPrompt: "Hello",
                extraEOSTokens: ["<|im_end|>"]
            )
        }
        return ModelConfiguration(
            id: model.repoID,
            defaultPrompt: "Hello",
            extraEOSTokens: ["<|im_end|>"]
        )
    }

    /// Legacy default — used by anything still calling the old API.
    /// Resolves the directory at access time so the first-launch path
    /// can short-circuit HubApi too.
    static var modelConfig: ModelConfiguration {
        modelConfig(for: AssistantModelCatalog.presets[0])
    }

    /// Returns the on-disk directory where pre-staged weights for `model`
    /// live, if any. Walks the layouts the app writes to in priority order:
    /// HubApi cache first (so a previously-used model wins), then the
    /// Download Center destinations. A directory only counts as "staged"
    /// when it passes `ModelCacheProbe.isUsableModelDirectory` (config +
    /// weights both present) — a half-finished download would otherwise
    /// trick MLX into trying to load incomplete state.
    static nonisolated func preStagedDirectory(for model: AssistantModel) -> URL? {
        if model.runtime == .llamaCpp,
           LFM3DFlash2Catalog.visionSpec(for: model.repoID) != nil {
            return LlamaCppVLMService.stagedDirectory(for: model.repoID)
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dirName = model.repoID.split(separator: "/").last.map(String.init) ?? model.repoID
        // HF Search downloads land at `HFModels/<author>_<name>/` (slash
        // flattened to underscore) — see ModelsManagerView.registerAndDownload
        // and HFSearchRow.init. LocalModelImport drops to `HFModels/<tail>/`
        // where tail is the repoID's last path component. Without both
        // variants, every launch fell through to the HubApi fetch path and
        // re-downloaded the weights even though they were already on disk.
        let flattened = model.repoID.replacingOccurrences(of: "/", with: "_")
        // HuggingFace Hub canonical cache layout: `models--<author>--<name>`
        // with weights inside a `snapshots/<rev-hash>/` subdir. mlx-swift's
        // HubApi follows this convention when it's not pointed at a custom
        // cache root. Probe missed this entirely before — every cold launch
        // of an MLX-loaded model that wasn't ALSO catalog-downloaded would
        // mislabel as "Downloading" until the speed latch flipped.
        let dashedRepo = model.repoID.replacingOccurrences(of: "/", with: "--")
        let hfHubBase = docs.appendingPathComponent("huggingface")
            .appendingPathComponent("hub")
            .appendingPathComponent("models--\(dashedRepo)")
        var candidates: [URL] = [
            docs.appendingPathComponent("huggingface")
                .appendingPathComponent("models")
                .appendingPathComponent(model.repoID),
            docs.appendingPathComponent("LLMModels").appendingPathComponent(flattened),
            docs.appendingPathComponent("LLMModels").appendingPathComponent(dirName),
            docs.appendingPathComponent("HFModels").appendingPathComponent(model.repoID),
            docs.appendingPathComponent("HFModels").appendingPathComponent(flattened),
            docs.appendingPathComponent("HFModels").appendingPathComponent(dirName),
            docs.appendingPathComponent("GGUFModels").appendingPathComponent(flattened),
            docs.appendingPathComponent("GGUFModels").appendingPathComponent(dirName),
            // HF Hub-compatible layout — base dir AND each snapshot subdir.
            // ModelCacheProbe recurses, so the base entry catches it; the
            // explicit snapshot enumeration below is belt-and-suspenders
            // for cases where only one snapshot is complete and another
            // is mid-download.
            hfHubBase,
        ]
        let snapshotsDir = hfHubBase.appendingPathComponent("snapshots")
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: snapshotsDir.path) {
            for snap in entries {
                candidates.append(snapshotsDir.appendingPathComponent(snap))
            }
        }
        // Require tokenizer.json (not just any tokenizer companion) — the MLX
        // text loader throws configurationMissing("tokenizer.json") otherwise.
        // A dir missing only tokenizer.json is rejected here so modelConfig
        // falls back to the repo-id config and HubApi re-fetches the snapshot,
        // skipping the weights already on disk. See
        // LocalModelFileValidator.isUsableMLXTextModelDirectory.
        return candidates.first { directory in
            if model.runtime == .llamaCpp {
                guard LocalModelFileValidator.ggufLLM(in: directory, allowedFiles: model.downloadFiles) != nil else {
                    return false
                }
                if let drafter = model.companionDrafter {
                    return LocalModelFileValidator.ggufDFlashDrafter(
                        in: directory,
                        allowedFiles: drafter.allowedGGUFRelativePaths
                    ) != nil
                }
                return true
            }
            return LocalModelFileValidator.isUsableMLXTextModelDirectory(directory)
        }
    }

    /// Returns true when the model's weights are already cached and look
    /// complete (both config.json and at least one weights file). Drives
    /// the "Preparing" vs "Downloading" label in the load progress pill.
    /// Mirrors the logic in `preStagedDirectory` — anything we'd accept
    /// as a load source counts as "cached" here too.
    private static func isModelCachedLocally(_ model: AssistantModel) -> Bool {
        preStagedDirectory(for: model) != nil
    }

    /// First built-in preset whose weights are already fully staged on disk
    /// AND that passes the device safety gate, excluding `excludedID`. Used as
    /// the storage-fallback target: a model that needs no download (so it can't
    /// re-trigger the out-of-space failure) and fits memory. Returns nil when
    /// nothing usable is cached.
    private static func firstReadyOnDiskAssistantModel(excluding excludedID: String) -> AssistantModel? {
        for model in AssistantModelCatalog.presets where model.id != excludedID {
            guard isModelCachedLocally(model) else { continue }
            guard MemoryAdvisor.safetyBlocker(for: model.id) == nil else { continue }
            return model
        }
        return nil
    }

    /// Best-effort weight-size estimate. If weights are pre-staged, sum
    /// the actual safetensors / .npz / .bin files; otherwise fall back
    /// to `AssistantModel.approxRAMBytes × 0.6` (4-bit weights are
    /// roughly half a byte per parameter, so disk ≈ RAM × 0.5–0.6).
    /// Used by ModelResidency to decide whether the assistant LLM and
    /// the visual VLM can both live in memory at once on this device.
    ///
    /// `static nonisolated` so it can be called from outside the actor.
    static nonisolated func estimatedWeightBytes(for model: AssistantModel) -> UInt64 {
        if let dir = preStagedDirectory(for: model) {
            let measured = sumWeightFiles(in: dir)
            if measured > 0 { return measured }
        }
        if let published = model.downloadSizeBytes {
            return UInt64(max(0, published))
        }
        // RAM estimate × 0.6 ≈ 4-bit disk size. Conservative when no
        // weights are on disk yet (predicts the eventual download size
        // for the memory-budget math).
        return UInt64(Double(model.approxRAMBytes) * 0.6)
    }

    /// Sum the weight-file sizes under `dir`. Mirrors the helper in
    /// LensInferenceLoop; kept local here so this file doesn't depend
    /// on the lens module. Returns 0 if no recognizable weight files
    /// are present.
    private static nonisolated func sumWeightFiles(in dir: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            let isWeight = name.hasSuffix(".safetensors")
                        || name.hasSuffix(".npz")
                        || name.hasSuffix(".bin")
            guard isWeight else { continue }
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += UInt64(size)
            }
        }
        return total
    }

    // MARK: - System prompt

    nonisolated static let systemPrompt = """
    You are an expert coding assistant running entirely on-device in IOSLocalLLM.

    Your capabilities:
    • Code completion, generation, and refactoring across all languages
    • Bug detection, root cause analysis, and fixes with explanations
    • Architecture review: design patterns, SOLID, performance trade-offs
    • Security audit: OWASP Top 10, injection, auth flaws, data exposure
    • Code explanation at any depth
    • Test generation (unit, integration, property-based)
    • Documentation and inline comment writing

    Rules:
    - Prefer working, runnable code when the APIs are in context or widely known
    - If a file, API, or fact is not in the conversation, say so — do not invent it
    - Prefer clarity over cleverness; name things explicitly
    - Cite the specific line/pattern when reviewing
    - Use markdown with fenced code blocks and language tags
    - Put a blank line between paragraphs and use Markdown bullets or numbered
      lists for multiple items. Never run headings, labels, or list items
      together without whitespace.
    - Be concise — no filler phrases
    """

    /// Shared anti-hallucination rules appended to every chat system prompt.
    /// Local models otherwise invent citations, tool results, and live data
    /// when a persona only describes tone.
    nonisolated static let groundingPrompt = """
    Grounding:
    - Answer only from the conversation, attached files, and tool results.
    - Do not invent citations, URLs, quotes, file contents, tool results, or live data (news, weather, prices, sports).
    - If you do not know, say so. Do not guess to sound complete.
    """

    /// Short line folded into compact GGUF prompts (no system role).
    nonisolated static let compactGroundingPrompt = """
    Answer from this conversation only. Do not invent citations, tool results, URLs, or live data. If unsure, say so.
    """

    nonisolated static let responseFormattingPrompt = """
    Format every answer for a narrow mobile screen. Put a blank line between
    paragraphs. When presenting multiple fields, choices, steps, or facts, use
    a Markdown bullet or numbered list with one item per line. Never concatenate
    a heading, label, sentence, or list item directly into the next one.
    For an explanation longer than one short paragraph, open with a `##`
    heading, answer directly in one or two sentences, then group the details
    under `###` headings with bullet points.
    """

    private func loadSelectedCoreAI() async {
        switch state {
        case .loading, .generating: return
        default: break
        }

        if let reason = CoreAIInferenceService.availabilityReason {
            state = .failed(reason)
            return
        }
        guard ConsumerModelPolicy.allows(repoID: activeModel.repoID) else {
            state = .failed("This research-only model is unavailable in the consumer app.")
            return
        }
        let store = CoreAIModelStore.shared
        store.refresh()
        let installed: CoreAIInstalledModel
        do {
            installed = try store.selectModel(id: activeModel.id)
        } catch {
            let detail = "Download \(activeModel.displayName) from the Models tab first."
            state = .failed(detail)
            ToastCenter.shared.error("Core AI model not installed", detail: detail)
            return
        }
        let selected: AssistantModel
        guard let chatModel = installed.assistantModel else {
            let detail = "\(activeModel.displayName) is not a chat model. Choose an official or chat Core AI pack."
            state = .failed(detail)
            ToastCenter.shared.error("Core AI pack is not a chat model", detail: detail)
            return
        }
        selected = chatModel
        if case .ready = state,
           CoreAIInferenceService.shared.isLoaded(as: installed.assistantSelectionID) {
            return
        }

        let loadID = UUID()
        activeLoadID = loadID
        state = .loading("Preparing \(selected.displayName) with Core AI…")
        defer { if activeLoadID == loadID { activeLoadID = nil } }
        if Metal4LFM3Coordinator.shared.hasActiveWork {
            await Metal4LFM3Coordinator.shared.unloadAndWaitForCleanup()
        }
        if ggufModel != nil || container != nil || generateTask != nil {
            let oldGeneration = generateTask
            oldGeneration?.cancel()
            ggufModel?.cancelCurrent()
            if let oldGeneration { _ = await oldGeneration.value }
            ggufModel = nil
            container = nil
            loadedModelID = nil
            generateTask = nil
        }
        ModelResidency.shared.cancelPrefetch()

        // One heavy runtime at a time. Lens/voice stay part of the workbench,
        // but their resident model must leave before Core AI specializes a
        // multi-gigabyte pack.
        MLXVisionService.shared.unload()
        FastVLMService.shared.unload()
        await LlamaCppVLMService.shared.unloadAndWaitForCleanup()
        await MLXGenerationGate.shared.clearCacheWhenIdle()
        await CoreAIInferenceService.shared.unload()
        guard activeLoadID == loadID else { return }
        guard !Task.isCancelled else {
            state = .unloaded
            return
        }

        // Core AI is local and heavy — it must pass the same live
        // RAM/thermal/low-power admission policy as MLX instead of bypassing
        // residency protection merely because its executor is different.
        if let block = MemoryAdvisor.safetyBlocker(
            for: activeModel.id,
            allowTightFit: AppSettings.shared.largeModelLowMemoryEnabled,
            runtime: .coreAI
        ) {
            state = .failed(block)
            ToastCenter.shared.error("Can’t load selected Core AI model", detail: block)
            return
        }

        guard activeLoadID == loadID else { return }
        guard !Task.isCancelled else {
            state = .unloaded
            return
        }
        tokenRate = 0
        estimatedInputTokens = 0
        do {
            _ = try store.selectModel(id: selected.id)
            try await CoreAIInferenceService.shared.load()
            guard activeLoadID == loadID,
                  CoreAIInferenceService.shared.isLoaded(as: selected.id),
                  activeExecutionLocation == .localDownloaded && activeModel.runtime == .coreAI,
                  activeModel.id == selected.id else {
                await CoreAIInferenceService.shared.unload()
                if activeLoadID == loadID {
                    activeLoadID = nil
                    if case .loading = state { state = .unloaded }
                }
                return
            }
            activeLoadID = nil
            loadedModelID = selected.id
            state = .ready
            isVisionChatCapable = false
            Diagnostics.shared.breadcrumb(
                "assistant Core AI ready · \(installed.manifest.id) · \(installed.manifest.totalDownloadBytes) bytes",
                category: "assistant"
            )
        } catch is CancellationError {
            if activeLoadID == loadID {
                await CoreAIInferenceService.shared.unload()
                activeLoadID = nil
                state = .unloaded
            }
        } catch {
            guard activeLoadID == loadID else { return }
            await CoreAIInferenceService.shared.unload()
            activeLoadID = nil
            let detail = String(describing: error)
            state = .failed(detail)
            ToastCenter.shared.error(
                "Couldn’t load \(selected.displayName)",
                detail: detail
            )
        }
    }


    // MARK: - Load

    func load(
        allowStorageFallback: Bool = true,
        reselectFromSettings: Bool = true,
        allowTightMemoryFit: Bool = false,
        allowDownload: Bool = true
    ) async {
        guard allowDownload || activeExecutionLocation == .localDownloaded else { return }
        if activeExecutionLocation == .applePrivateCloud {
            await refreshApplePrivateCloudStatus()
            return
        }

        if case .loading = state { return }
        if case .generating = state { return }
        guard !isStartingLoad else { return }
        isStartingLoad = true
        defer { isStartingLoad = false }
        if reselectFromSettings {
            isActiveModelConversationScoped = false
            activeModel = Self.loadTarget(activeModel: activeModel, savedDefault: AssistantModelCatalog.currentSelection(), reselectFromSettings: true)
        }
        if activeModel.runtime == .coreAI {
            await loadSelectedCoreAI()
            return
        }

        // Resolve `model_type: nanbeige` before MLX reads config.json.
        // Registration is actor-isolated and idempotent.
        await NanbeigeMLXRegistration.register()

        // Loading/generation cannot be re-entered. A `.ready` state is only a
        // no-op when its actual runtime still exists; a shared Lens container
        // may have been reclaimed independently on memory pressure.
        switch state {
        case .loading, .generating: return
        default: break
        }

        // Pick up the user's current model selection FIRST so the safety
        // checks reflect what the user actually picked (not just qwen3-4b).
        // Skipped on a storage-fallback re-entry, which has already pointed
        // activeModel at an on-disk model without disturbing the saved choice.
        activeModel = Self.loadTarget(
            activeModel: activeModel,
            savedDefault: AssistantModelCatalog.currentSelection(),
            reselectFromSettings: reselectFromSettings
        )

        let installedDirectory = allowDownload ? nil : Self.preStagedDirectory(for: activeModel)
        if !allowDownload, installedDirectory == nil {
            Diagnostics.shared.error(
                "assistant load refused · not installed · id=\(activeModel.id) · repoID=\(activeModel.repoID)",
                category: "assistant"
            )
            state = .failed("Download this model in Models before loading it for the local API.")
            return
        }

        guard ConsumerModelPolicy.allows(repoID: activeModel.repoID) else {
            state = .failed("This research-only model is unavailable in the consumer app.")
            return
        }
        let runtimeIsResident: Bool = {
            guard loadedModelID == activeModel.id else { return false }
            return activeModel.runtime == .llamaCpp
                ? hasGGUFRuntime
                : resolvedMLXContainer != nil
        }()
        if case .ready = state, runtimeIsResident { return }
        if case .ready = state { state = .unloaded }

        if let compatibility = activeModel.platformCompatibility,
           !compatibility.supportsCurrentPlatform {
            state = .failed(compatibility.detail)
            ToastCenter.shared.error("Can't load \(activeModel.displayName)",
                                     detail: compatibility.detail)
            return
        }

        // A failed/cancelled generation can leave its model resident while the
        // service state allows `load()` to be entered again. Never begin a
        // retry or a newly-selected runtime on top of those weights: a 4.7 GB
        // GGUF followed by Qwen briefly exceeds the iOS process limit and is
        // terminated by Jetsam. `switchTo` already drains explicitly; this
        // closes the direct retry/load path as well.
        if ggufModel != nil || container != nil || generateTask != nil || CoreAIInferenceService.shared.isReady || Metal4LFM3Coordinator.shared.hasActiveWork {
            Diagnostics.shared.breadcrumb(
                "assistant reload draining resident runtime · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
                category: "assistant"
            )
            await unloadAndWaitForCleanup()
        }

        // The Lens runtime is the neutral owner for unified text+vision
        // packages. If it already has this model, attach instantly instead of
        // unloading it and loading identical weights through MLXLLM.
        if let _ = LensInferenceLoop.shared.sharedContainer(for: activeModel.repoID) {
            FastVLMService.shared.unload()
            await LlamaCppVLMService.shared.unloadAndWaitForCleanup()
            loadedModelID = activeModel.id
            state = .ready
            refreshVisionChatCapability()
            Diagnostics.shared.breadcrumb(
                "assistant attached to shared dual-role runtime · \(activeModel.id) · visionChat=\(isVisionChatCapable)",
                category: "assistant"
            )
            return
        }

        // LFM3 Omni equivalent for llama.cpp: borrow the Lens's instance.
        if activeModel.runtime == .llamaCpp,
           DualRoleModelPolicy.sharesGGUFRuntime(repoID: activeModel.repoID),
           let shared = LlamaCppVLMService.shared.residentModel(for: activeModel.repoID) {
            await LlamaCppVLMService.shared.drainInference()
            MLXVisionService.shared.unload()
            FastVLMService.shared.unload()
            attachSharedGGUF(shared)
            return
        }

        // Assistant is a single-runtime surface. Drain any resident visual
        // backend before measuring or loading the chat model. Skip MLX GPU
        // cache clearing when loading a GGUF with no MLX runtime resident so
        // cold GGUF loads never bootstrap the MLX Metal runtime unnecessarily.
        let hadMLXVisual = MLXVisionService.shared.state != .unloaded
        if hadMLXVisual {
            MLXVisionService.shared.unload(clearGPUCache: false)
        }
        FastVLMService.shared.unload()
        if LlamaCppVLMService.shared.state != .unloaded {
            await LlamaCppVLMService.shared.unloadAndWaitForCleanup()
        }
        let shouldClearMLXCache = activeModel.runtime == .mlx || hadMLXVisual || container != nil
        if shouldClearMLXCache {
            await MLXGenerationGate.shared.clearCacheWhenIdle()
        }

        // Combined device-safety gate — covers RAM, live free memory, thermal
        // state, and low-power mode. Refuses outright when unsafe.
        // GGUF uses mmap and can fall back to CPU layers when Metal headroom
        // is tight. The generic gate estimates every imported directory like
        // an eagerly-materialized MLX model (disk × 1.6), which rejected valid
        // large GGUFs before llama.cpp was even attempted.
        if activeModel.runtime != .llamaCpp,
           let block = MemoryAdvisor.safetyBlocker(
                for: activeModel.id,
                allowTightFit: AppSettings.shared.largeModelLowMemoryEnabled || allowTightMemoryFit,
                runtime: activeModel.runtime
            ) {
            state = .failed(block)
            ToastCenter.shared.error("Can't load selected model",
                                      detail: block)
            return
        }
        let loadPeakProbe = MemoryAdvisor.beginPeakProbe(modelID: activeModel.id)
        if allowTightMemoryFit {
            Diagnostics.shared.breadcrumb(
                "user-confirmed tight memory fit · \(activeModel.id)",
                category: "assistant"
            )
            ToastCenter.shared.info(
                "Loading with a smaller memory margin",
                detail: "Memory limits, recovery cooldowns and thermal protection remain active."
            )
        }

        // Open with "Preparing" by default — the verb users want for a
        // warm cache. The on-disk probe (preStagedDirectory) tries hard
        // but can miss HubApi cache variants. If the load turns out to
        // be a real network download, the latch below flips to
        // "Downloading" once we observe genuine network-slow progress
        // (≥3 s elapsed AND <20% complete). This way a cached model
        // never shows "Downloading" by accident — worst case is a
        // brief "Preparing" before "Downloading" on a true cold fetch,
        // which reads correctly because preparation IS the first phase
        // of any network download.
        let stagedDirectory = installedDirectory ?? Self.preStagedDirectory(for: activeModel)
        let probedWarm = stagedDirectory != nil

        // Pre-flight DISK check for the download path. When nothing usable is
        // staged, the id-based load fetches the weights via HubApi. On a
        // near-full device that write fails late with a raw ENOSPC AFTER
        // writing a multi-GB partial snapshot that then squats on disk across
        // retries — making "no space" worse each attempt. Refuse early with the
        // honest free-vs-needed message instead, writing nothing.
        //
        // CRITICAL: credit bytes ALREADY on disk. HubApi resumes — it skips
        // files already downloaded — so the real requirement is the REMAINING
        // bytes, not the full model. Without this, a model that's 90% fetched
        // (e.g. interrupted by a previous ENOSPC, or a partial the shard-probe
        // rejected) is wrongly refused for space it doesn't actually need.
        if !probedWarm {
            let estimatedTotal = Int64(Self.estimatedWeightBytes(for: activeModel))
            let alreadyOnDisk = Self.hubCacheBytesOnDisk(for: activeModel)
            let needBytes = max(0, estimatedTotal - alreadyOnDisk) + 300_000_000
            if let free = HFModelDownloadManager.freeDiskBytes(), free < needBytes {
                let msg = Self.outOfStorageMessage(for: activeModel, remainingBytes: needBytes)
                state = .failed(msg)
                ToastCenter.shared.error("\(activeModel.displayName) needs more storage", detail: msg)
                return
            }
        }

        state = .loading("Preparing \(activeModel.displayName)…")
        loadProgressFraction = 0
        let loadStart = Date()

        // Record the selected MLX model before entering the package loader.
        // MLX promotes low-level validation failures to fatalError/SIGTRAP,
        // so a post-load breadcrumb is never reached in exactly the failure
        // mode we most need to diagnose (for example an unsupported weight
        // quantization kernel).
        if activeModel.runtime == .mlx {
            Diagnostics.shared.breadcrumb(
                "MLX assistant load · \(activeModel.id) · repo=\(activeModel.repoID) · cached=\(probedWarm)",
                category: "assistant"
            )
        }

        if activeModel.runtime == .llamaCpp {
            guard let directory = stagedDirectory else {
                state = .failed("The imported GGUF file could not be found on disk.")
                return
            }
            if let reason = DeviceSafetyMonitor.shared.stopReason {
                state = .failed(reason.detail)
                return
            }
            if let remaining = MemoryAdvisor.pressureCooldownRemaining {
                let secs = max(1, Int(remaining.rounded(.up)))
                state = .failed("iOS just reported a memory-pressure spike. Wait ~\(secs)s for it to recover memory, then retry.")
                return
            }
            let loadID = UUID()
            activeLoadID = loadID
            let loadingModel = activeModel
            let profile = ggufProfile
            let pagingEnabled = AppSettings.shared.largeModelLowMemoryEnabled
            let cacheOverrideGiB = AppSettings.shared.moeCacheOverrideGiB
            let moeRoutingBias = GGUFLoadPolicy.moeRoutingBias(forLevel: AppSettings.shared.moeRoutingBiasLevel)
            let contextCap = UInt32(Self.deviceContextCap)
            if loadingModel.id == Self.metal4ModelID, !metal4Failed, Self.metal4EndedLastLaunch() {
                // The previous launch died while inside the engine (its attempt
                // flag was never cleared). llama.cpp carries this launch.
                metal4Failed = true
                Diagnostics.shared.warning(
                    "Metal4 engine off for this launch · the last launch ended inside the engine",
                    category: "assistant"
                )
            }
            if loadingModel.id == Self.metal4ModelID, !metal4Failed {
                let loaded = await loadOnMetal4(loadingModel, from: directory, loadID: loadID)
                guard activeLoadID == loadID else { return }
                if loaded {
                    loadedModelID = loadingModel.id
                    peakProbe = loadPeakProbe
                    state = .ready
                    refreshVisionChatCapability()
                    ModelUsageTracker.shared.recordLoadTime(
                        modelID: loadingModel.id,
                        ms: Date().timeIntervalSince(loadStart) * 1_000
                    )
                    metal4WarmedPrefix = nil
                    scheduleGGUFSystemPromptPrewarm(for: nil, template: loadingModel.chatTemplate)
                    return
                }
                loadProgressFraction = 0
            }
            do {
                // Keep all shard/header I/O (`ggufLLM`, `inspectWeightLayout`)
                // and native model loading off `@MainActor` so "Preparing…"
                // renders immediately with live progress and cooperative cancel.
                let audioModel = loadingModel.supportsNativeAudio
                let vlmProfile = LlamaCppVLMExecutionProfile.resolve(repoID: loadingModel.repoID)
                let loadTask = Task.detached(priority: .userInitiated) { [weak self] () throws -> LlamaCppVLM in
                    try Task.checkCancellation()
                    guard let modelURL = LocalModelFileValidator.ggufLLM(
                        in: directory,
                        allowedFiles: loadingModel.downloadFiles
                    ) else {
                        throw RuntimeError.modelLoadBlocked(reason: "The imported GGUF file could not be found on disk.")
                    }
                    // Load any paired projector (`mmproj`) for audio models AND
                    // vision-capable GGUFs (curated VLMs like LFM3-VL / Gemma 3
                    // as well as imported GGUF+mmproj pairs). Text-only presets
                    // whose `downloadFiles` allowlist omits an mmproj stay nil.
                    let candidateProjectorURL: URL? = {
                        if audioModel {
                            return LocalModelFileValidator.ggufProjector(in: directory, allowedFiles: loadingModel.downloadFiles)
                        }
                        if LocalModelRegistry.isAudioOnlyGGUF(repoID: loadingModel.repoID) {
                            return nil
                        }
                        return LocalModelFileValidator.ggufProjector(in: directory, allowedFiles: loadingModel.downloadFiles)
                    }()
                    if audioModel && candidateProjectorURL == nil { throw LlamaCppError.mmprojLoadFailed(directory.path) }

                    let available = MemoryAdvisor.availableMemoryForModel
                    let highMemoryDevice = ProcessInfo.processInfo.physicalMemory >= 11_000_000_000
                    let candidateDraftURL: URL? = {
                        if audioModel { return nil }
                        if let drafter = loadingModel.companionDrafter {
                            return LocalModelFileValidator.ggufDFlashDrafter(
                                in: directory,
                                allowedFiles: drafter.allowedGGUFRelativePaths
                            )
                        }
                        if let visionDrafter = LFM3DFlash2Catalog.visionSpec(for: loadingModel.repoID) {
                            return LocalModelFileValidator.ggufDFlashDrafter(
                                in: directory,
                                allowedFiles: [visionDrafter.primaryGGUFRelativePath]
                            )
                        }
                        if loadingModel.downloadFiles == nil {
                            return LocalModelFileValidator.ggufDFlashDrafter(in: directory)
                        }
                        return nil
                    }()
                    if loadingModel.companionDrafter != nil, candidateDraftURL == nil {
                        Diagnostics.shared.warning(
                            "GGUF assistant missing expected DFlash2 drafter · id=\(loadingModel.id) · dir=\(directory.lastPathComponent)",
                            category: "assistant"
                        )
                    }

                    func resolvePlacement(projector: URL?, draft: URL?) -> (layout: GGUFWeightLayout, policy: GGUFLoadPolicy, minimumNeeded: Int64) {
                        let layout = LlamaCppVLM.inspectWeightLayout(
                            llmPath: modelURL.path,
                            extraFiles: [projector, draft].compactMap { $0 }
                        )
                        let policy = GGUFLoadPolicy.resolve(
                            layout: layout,
                            pagingEnabled: pagingEnabled,
                            allowsAutomaticMoEStreaming: highMemoryDevice && layout.hasMoEExperts
                        )
                        let minimumNeeded = max(
                            policy.minimumAvailableBytes,
                            audioModel ? loadingModel.approxRAMBytes : 0
                        )
                        return (layout, policy, minimumNeeded)
                    }

                    var activeProjectorURL = candidateProjectorURL
                    var activeDraftURL = candidateDraftURL
                    var placement = resolvePlacement(projector: activeProjectorURL, draft: activeDraftURL)
                    try Task.checkCancellation()

                    // Optional DFlash2 drafters degrade gracefully when live
                    // headroom only fits the target model.
                    if activeDraftURL != nil,
                       (!placement.policy.admits(availableBytes: available) || available < placement.minimumNeeded) {
                        let withoutDraft = resolvePlacement(projector: activeProjectorURL, draft: nil)
                        if withoutDraft.policy.admits(availableBytes: available) && available >= withoutDraft.minimumNeeded {
                            Diagnostics.shared.notice(
                                "GGUF assistant skipping DFlash2 drafter due to tight headroom · \(loadingModel.id) · required=\(placement.minimumNeeded.formattedBytes) · available=\(available.formattedBytes)",
                                category: "assistant"
                            )
                            activeDraftURL = nil
                            placement = withoutDraft
                        }
                    }

                    // Non-audio vision GGUFs degrade gracefully to text-only if
                    // LLM + projector together exceed live headroom, matching
                    // the bounded-text fallback used for MLX dual-role models.
                    if !audioModel,
                       activeProjectorURL != nil,
                       (!placement.policy.admits(availableBytes: available) || available < placement.minimumNeeded) {
                        let textOnly = resolvePlacement(projector: nil, draft: activeDraftURL)
                        if textOnly.policy.admits(availableBytes: available) && available >= textOnly.minimumNeeded {
                            Diagnostics.shared.notice(
                                "GGUF assistant using text-only runtime · \(loadingModel.id) · vision projector required=\(placement.minimumNeeded.formattedBytes) · available=\(available.formattedBytes)",
                                category: "assistant"
                            )
                            activeProjectorURL = nil
                            placement = textOnly
                        }
                    }

                    let weightLayout = placement.layout
                    let loadPolicy = placement.policy
                    let minimumNeeded = placement.minimumNeeded
                    guard loadPolicy.admits(availableBytes: available), available >= minimumNeeded else {
                        throw RuntimeError.modelLoadBlocked(reason: String(
                            format: "This GGUF needs about %.1f GB available in the selected loading mode; the app currently has %.1f GB. Close other apps, enable storage-backed paging, or use a smaller quantization.",
                            Double(minimumNeeded) / 1_000_000_000,
                            Double(available) / 1_000_000_000
                        ))
                    }
                    let gpuLayers = loadPolicy.gpuLayers
                    let gpuWeightBytes = loadPolicy.gpuResidentWeightBytes(for: weightLayout)
                    let draftFileBytes: Int64 = {
                        guard let draftURL = activeDraftURL else { return 0 }
                        return (((try? FileManager.default.attributesOfItem(atPath: draftURL.path))?[.size] as? NSNumber)?.int64Value) ?? 0
                    }()
                    let dflashReserve: Int64 = activeDraftURL != nil
                        ? GGUFLoadPolicy.dflashMoECacheReserveBytes(draftFileBytes: draftFileBytes) : 0
                    let dflashMetalReserve: Int64 = activeDraftURL != nil
                        ? GGUFLoadPolicy.dflashMetalRuntimeReserveBytes(draftFileBytes: draftFileBytes) : 0
                    let spareMetalBeforeCache = loadPolicy.storageBacked && gpuLayers > 0
                        ? max(0, GGUFLoadPolicy.metalBudget - gpuWeightBytes) : 0
                    let liveSpareDirty = max(0, available - minimumNeeded)
                    let fullMoECacheBytes: Int64 = {
                        guard loadPolicy.streamMoEExpertsFromStorage && gpuLayers > 0 else { return 0 }
                        if let overridden = GGUFLoadPolicy.moeCacheOverride(
                            overrideGiB: cacheOverrideGiB,
                            available: available, minimumNeeded: minimumNeeded,
                            gpuWeightBytes: gpuWeightBytes,
                            metalBudget: GGUFLoadPolicy.metalBudget,
                            dflashReserve: dflashReserve,
                            dflashMetalReserve: dflashMetalReserve
                        ) {
                            return overridden
                        }
                        let metalBound = GGUFLoadPolicy.moeCacheBudget(
                            spareMetal: max(0, spareMetalBeforeCache - dflashMetalReserve),
                            hasDFlashDraft: activeDraftURL != nil
                        )
                        let dirtyBound = GGUFLoadPolicy.moeCacheBudget(
                            spareMetal: max(0, liveSpareDirty - dflashReserve),
                            hasDFlashDraft: activeDraftURL != nil
                        )
                        return min(metalBound, dirtyBound)
                    }()
                    let hasProjector = activeProjectorURL != nil
                    // A cache size the user picked is left as it is.
                    let moeCacheBytes = GGUFLoadPolicy.mtpDraftingEnabled
                        && weightLayout.hasMTPDraft && cacheOverrideGiB == 0
                        && !audioModel && !hasProjector && activeDraftURL == nil
                        ? GGUFLoadPolicy.moeCacheLeavingRoomForMTP(fullMoECacheBytes, availableBytes: available)
                        : fullMoECacheBytes
                    let context: UInt32 = {
                        if audioModel {
                            return UInt32(max(profile.contextTokens, 8_192))
                        }
                        if hasProjector {
                            // Keep vision-capable GGUF contexts bounded to the
                            // stricter of the chat profile and VLM profile (e.g.
                            // Gemma 3 4B's 1K SigLIP-safe window on iOS).
                            return UInt32(min(profile.contextTokens, Int(vlmProfile.contextSize)))
                        }
                        return UInt32(profile.contextTokens)
                    }()
                    let maxContext: UInt32? = {
                        if audioModel || hasProjector || profile == .compact { return nil }
                        if loadPolicy.streamMoEExpertsFromStorage, activeDraftURL != nil,
                           let dflashCap = GGUFLoadPolicy.moeStreamingDFlashContextCap() {
                            return min(contextCap, dflashCap)
                        }
                        return contextCap
                    }()
                    let kvBudget = GGUFLoadPolicy.kvBudget(
                        spareMemory: max(0, liveSpareDirty - fullMoECacheBytes - dflashReserve),
                        spareMetal: loadPolicy.storageBacked && gpuLayers > 0
                            ? max(0, spareMetalBeforeCache - fullMoECacheBytes - dflashMetalReserve) : nil)
                    let threads = GGUFLoadPolicy.threadCounts()
                    let routingBiasSuffix = moeRoutingBias > 0
                        ? " · rbias=\(String(format: "%.3f", moeRoutingBias))"
                        : ""
                    Diagnostics.shared.breadcrumb(
                        "GGUF assistant load · id=\(loadingModel.id) · \(modelURL.lastPathComponent) · mmproj=\(activeProjectorURL?.lastPathComponent ?? "none") · draft=\(activeDraftURL?.lastPathComponent ?? "none") · bytes=\(weightLayout.totalFileBytes) · lazy=\(weightLayout.lazyTensorBytes) · moe=\(weightLayout.moeExpertBytes) · dense=\(weightLayout.denseNonExpertBytes) · embdCPU=\(weightLayout.cpuInputEmbeddingBytes) · available=\(available) · gpuLayers=\(gpuLayers) · storageBacked=\(loadPolicy.storageBacked) · moeStream=\(loadPolicy.streamMoEExpertsFromStorage) · moeCache=\(moeCacheBytes) · cacheOverride=\(cacheOverrideGiB)GiB\(routingBiasSuffix) · kvBudget=\(kvBudget) · threads=\(threads.decode)/\(threads.batch)",
                        category: "assistant")
                    let weakSelf = self
                    let progressCallback: @Sendable (Double) -> Void = { fraction in
                        let pct = Int((fraction * 100).rounded())
                        Task { @MainActor [weakSelf, loadID, fraction, pct] in
                            guard let weakSelf,
                                  weakSelf.activeLoadID == loadID,
                                  fraction >= weakSelf.loadProgressFraction else { return }
                            weakSelf.loadProgressFraction = fraction
                            weakSelf.state = .loading("Preparing \(pct)%")
                        }
                    }
                    do {
                        return try LlamaCppVLM(
                            llmPath: modelURL.path,
                            mmprojPath: activeProjectorURL?.path,
                            draftModelPath: activeDraftURL?.path,
                            nThreads: threads.decode,
                            nThreadsBatch: threads.batch,
                            contextSize: context,
                            gpuLayers: gpuLayers,
                            enableAudio: audioModel,
                            maxContextSize: maxContext,
                            kvBudgetBytes: kvBudget,
                            streamMoEExpertsFromStorage: loadPolicy.streamMoEExpertsFromStorage,
                            lazyModeOn: loadPolicy.lazyModeOn,
                            moeCacheBytes: moeCacheBytes,
                            moeRoutingBias: moeRoutingBias,
                            precomputedLayout: weightLayout,
                            onLoadProgress: progressCallback,
                            shouldCancel: { Task.isCancelled }
                        )
                    } catch let err as LlamaCppError where !audioModel && activeProjectorURL != nil && {
                        switch err {
                        case .mmprojLoadFailed, .visionUnsupported: return true
                        default: return false
                        }
                    }() {
                        // A mismatched or incompatible projector in an imported
                        // folder shouldn't prevent text chat with the LLM.
                        Diagnostics.shared.warning(
                            "GGUF vision projector failed (\(err.localizedDescription)) — retrying text-only",
                            category: "assistant"
                        )
                        let textLayout = LlamaCppVLM.inspectWeightLayout(
                            llmPath: modelURL.path,
                            extraFiles: [activeDraftURL].compactMap { $0 }
                        )
                        return try LlamaCppVLM(
                            llmPath: modelURL.path,
                            mmprojPath: nil,
                            draftModelPath: activeDraftURL?.path,
                            nThreads: threads.decode,
                            nThreadsBatch: threads.batch,
                            contextSize: UInt32(profile.contextTokens),
                            gpuLayers: gpuLayers,
                            enableAudio: false,
                            maxContextSize: profile == .compact ? nil : contextCap,
                            kvBudgetBytes: kvBudget,
                            streamMoEExpertsFromStorage: loadPolicy.streamMoEExpertsFromStorage,
                            lazyModeOn: loadPolicy.lazyModeOn,
                            moeCacheBytes: moeCacheBytes,
                            moeRoutingBias: moeRoutingBias,
                            precomputedLayout: textLayout,
                            onLoadProgress: progressCallback,
                            shouldCancel: { Task.isCancelled }
                        )
                    }
                }
                ggufLoadTask = loadTask
                let loadedGGUF = try await loadTask.value
                // A newer load (or unload) may own the handle by now; only
                // clear our own, or unloadAndWaitForCleanup() loses track of it.
                if activeLoadID == loadID { ggufLoadTask = nil }
                guard activeLoadID == loadID else {
                    // Superseded by unload()/switchTo() while loading off-main.
                    // Drop the newly loaded instance instead of stacking it.
                    Diagnostics.shared.breadcrumb("discarded stale GGUF load", category: "assistant")
                    return
                }
                ggufModel = loadedGGUF
                loadedModelID = loadingModel.id
                Diagnostics.shared.breadcrumb(
                    "GGUF assistant loaded · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel) · usesGPU=\(ggufModel?.usesGPU ?? false) · context=\(ggufModel?.contextSize ?? 0) · mtp=\(ggufModel?.usesMTP ?? false) · dflash2=\(ggufModel?.usesDFlash2 ?? false) · q4kv=\(ggufModel?.usesQ4KV ?? false)",
                    category: "assistant"
                )
                state = .ready
                // `stepDownPlacement` ends in a CPU retry when Metal refuses
                // every GPU placement. That works, but is far slower; say so.
                if loadedGGUF.requestedGPULayers > 0 && !loadedGGUF.usesGPU {
                    ToastCenter.shared.info(
                        "Running on CPU",
                        detail: "The GPU didn't have enough memory for this model, so replies will be slower.",
                        duration: 6.0
                    )
                }
                peakProbe = loadPeakProbe
                MemoryAdvisor.recordPeak(since: loadPeakProbe)
                refreshVisionChatCapability()
                let elapsedMs = Date().timeIntervalSince(loadStart) * 1_000
                ModelUsageTracker.shared.recordLoadTime(modelID: activeModel.id, ms: elapsedMs)
                if GGUFLoadPolicy.shouldPrewarmGGUFSystemPrompt(
                    isAudioModel: audioModel,
                    profile: ggufProfile
                ) {
                    scheduleGGUFSystemPromptPrewarm(
                        for: loadedGGUF,
                        template: activeModel.chatTemplate
                    )
                } else {
                    Diagnostics.shared.breadcrumb(
                        "GGUF prewarm skipped · audio=\(audioModel) · vision=\(loadedGGUF.supportsVision) · profile=\(ggufProfile)",
                        category: "assistant"
                    )
                }
                // Readiness is persistent state; the Assistant's inline
                // status row reflects `.ready` without covering the chat.
            } catch {
                if activeLoadID == loadID { ggufLoadTask = nil }
                guard activeLoadID == loadID else { return }
                ggufModel = nil
                loadedModelID = nil
                if error is CancellationError || (error as? LlamaCppError) == .cancelled {
                    state = .unloaded
                    loadProgressFraction = 0
                    return
                }
                state = .failed(error.localizedDescription)
                Diagnostics.shared.error(
                    "GGUF assistant load failed · \(error.localizedDescription)",
                    category: "assistant"
                )
                ToastCenter.shared.error("GGUF model failed to load", detail: error.localizedDescription)
            }
            return
        }

        // Latch tracks whether THIS specific load looks like a real
        // network transfer (still slow after 3 s). Starts false (=
        // "Preparing"). Flips once on slow-progress evidence and stays
        // there for the rest of the load so the label doesn't bounce.
        final class VerbLatch: @unchecked Sendable {
            private let lock = NSLock()
            private var _isNetwork: Bool
            init(_ v: Bool) { _isNetwork = v }
            var isNetwork: Bool { lock.withLock { _isNetwork } }
            func markNetwork() { lock.withLock { _isNetwork = true } }
        }
        let latch = VerbLatch(false)

        let loadingModel = activeModel
        let loadID = UUID()
        activeLoadID = loadID

        let modelSupportsVision = Self.modelSupportsVision(
            loadingModel,
            stagedDirectory: stagedDirectory
        )
        let visionCapabilitiesProbe: VLMCapabilities? = modelSupportsVision
            ? VLMCapabilities.load(
                modelDirectory: stagedDirectory ?? URL(fileURLWithPath: "/"),
                repoID: loadingModel.repoID
            )
            : nil
        let isMLXVLMCompatible = visionCapabilitiesProbe?.isLensPipelineCompatible ?? true
        let isDualRole = DualRoleModelPolicy.isTextAndVision(repoID: loadingModel.repoID)
        let requiredVisionBytes = modelSupportsVision
            ? LensInferenceLoop.requiredVisionLoadBytes(
                repoID: loadingModel.repoID,
                stagedDirectory: stagedDirectory
            )
            : 0
        let availableBytes = UInt64(max(0, MemoryAdvisor.availableMemoryForModel))
        let shouldShareVisionRuntime = DualRoleModelPolicy.shouldShareRuntime(
            isDualRole: isDualRole,
            selectionsMatch: isDualRole
                && DualRoleModelPolicy.selectionsMatch(repoID: loadingModel.repoID),
            requiredVisionBytes: requiredVisionBytes,
            availableBytes: availableBytes
        )
        let shouldLoadNativeVision = DualRoleModelPolicy.shouldLoadNativeMLXVision(
            supportsVision: modelSupportsVision,
            isCompatibleWithMLXVLM: isMLXVLMCompatible,
            requiredVisionBytes: requiredVisionBytes,
            availableBytes: availableBytes
        )

        // The API may reuse an already resident shared container, but its
        // local-only load must not ask Lens to fetch another runtime.
        if shouldShareVisionRuntime && (allowDownload || LensInferenceLoop.shared.sharedContainer(for: loadingModel.repoID) != nil) {
            await LensInferenceLoop.shared.switchTo(
                repoID: loadingModel.repoID,
                preserveMatchingAssistant: true
            )
            guard activeLoadID == loadID, activeModel.id == loadingModel.id else { return }
            activeLoadID = nil
            if LensInferenceLoop.shared.sharedContainer(for: loadingModel.repoID) != nil {
                containerSupportsVision = false
                containerVLMCapabilities = nil
                loadedModelID = loadingModel.id
                state = .ready
                refreshVisionChatCapability()
                let elapsedMs = Date().timeIntervalSince(loadStart) * 1_000
                Diagnostics.shared.breadcrumb(
                    "assistant loaded shared dual-role runtime · \(loadingModel.id) · \(String(format: "%.1fs", elapsedMs / 1_000)) · visionChat=\(isVisionChatCapable)",
                    category: "assistant"
                )
                ModelUsageTracker.shared.recordLoadTime(modelID: loadingModel.id, ms: elapsedMs)
                // The Assistant status row owns model-ready feedback.
            } else if case .failed(let message) = LensInferenceLoop.shared.state {
                state = .failed(message)
            } else {
                state = .failed("The shared text + vision runtime could not be prepared.")
            }
            return
        } else if modelSupportsVision && !shouldLoadNativeVision {
            Diagnostics.shared.notice(
                "assistant using bounded text runtime · \(loadingModel.id) · visionCompatible=\(isMLXVLMCompatible) · vision required=\(Int64(requiredVisionBytes).formattedBytes) · available=\(Int64(availableBytes).formattedBytes)",
                category: "assistant"
            )
        }

        do {
            // Snapshot self-derived values up here so the gate's @Sendable
            // closure doesn't have to capture self for them.
            let modelConfig = stagedDirectory.map {
                ModelConfiguration(directory: $0, defaultPrompt: "Hello", extraEOSTokens: ["<|im_end|>"])
            } ?? Self.modelConfig(for: loadingModel)
            let lowMemoryPolicy = MLXLowMemoryPolicy.resolve(
                enabled: AppSettings.shared.largeModelLowMemoryEnabled,
                physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                processCeilingBytes: MemoryAdvisor.processMemoryCeiling
            )
            let vlmProfile = MLXVLMExecutionProfile.resolve(repoID: loadingModel.repoID)
            let progressHandler: @Sendable (Progress) -> Void = { [weak self, latch, loadID] progress in
                let fraction = progress.fractionCompleted
                let pct = Int(fraction * 100)
                let elapsed = Date().timeIntervalSince(loadStart)
                // Network-slow detection: ≥3 seconds elapsed AND
                // less than 20% complete means this is a real
                // download (cached loads finish their progress
                // sweep in well under 3 s on every device class).
                if !latch.isNetwork,
                   !probedWarm,
                   elapsed > 3.0,
                   progress.fractionCompleted < 0.20 {
                    latch.markNetwork()
                }
                let isNetwork = latch.isNetwork
                let weakSelf = self
                Task { @MainActor [weakSelf, isNetwork, pct, fraction, loadID] in
                    guard let weakSelf,
                          weakSelf.activeLoadID == loadID,
                          fraction >= weakSelf.loadProgressFraction else { return }
                    weakSelf.loadProgressFraction = fraction
                    let verb = isNetwork ? "Downloading" : "Preparing"
                    weakSelf.state = .loading("\(verb) \(pct)%")
                }
            }
            // Gated so weight uploads can't race a concurrent MLXVision /
            // FastVLM load or another service's in-flight generate.
            let (loadedContainer, loadedWithVision): (ModelContainer, Bool) = try await MLXGenerationGate.shared.run {
                let previousMemoryLimit = MLX.Memory.memoryLimit
                let previousCacheLimit = MLX.Memory.cacheLimit
                if let limit = lowMemoryPolicy.memoryLimitBytes {
                    MLX.Memory.memoryLimit = limit
                }
                if let cache = lowMemoryPolicy.cacheLimitBytes {
                    MLX.Memory.cacheLimit = cache
                }
                defer {
                    MLX.Memory.memoryLimit = previousMemoryLimit
                    MLX.Memory.cacheLimit = previousCacheLimit
                }
                if shouldLoadNativeVision {
                    let visionCacheLimit = min(
                        lowMemoryPolicy.cacheLimitBytes ?? .max,
                        vlmProfile.cacheLimitBytes
                    )
                    MLX.Memory.cacheLimit = max(0, visionCacheLimit)
                    do {
                        let vlmContainer = try await VLMModelFactory.shared.loadContainer(
                            from: HubApiDownloader(),
                            configuration: modelConfig,
                            progressHandler: progressHandler
                        )
                        mlxClearCache()
                        return (vlmContainer, true)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch is MLXGenerationGate.Cancelled {
                        throw MLXGenerationGate.Cancelled()
                    } catch {
                        // A model whose config.json wasn't registered in
                        // VLMModelFactory can still serve text through
                        // LLMModelFactory rather than failing outright.
                        Diagnostics.shared.warning(
                            "assistant native VLM load fell back to text runtime · \(loadingModel.id) · \(error.localizedDescription)",
                            category: "assistant"
                        )
                        mlxClearCache()
                        if let cache = lowMemoryPolicy.cacheLimitBytes {
                            MLX.Memory.cacheLimit = cache
                        } else {
                            MLX.Memory.cacheLimit = previousCacheLimit
                        }
                    }
                }
                let textContainer = try await LLMModelFactory.shared.loadContainer(
                    from: HubApiDownloader(),
                    configuration: modelConfig,
                    progressHandler: progressHandler
                )
                return (textContainer, false)
            }
            guard activeLoadID == loadID, activeModel.id == loadingModel.id else {
                Diagnostics.shared.breadcrumb(
                    "discarded stale assistant load · \(loadingModel.id)",
                    category: "assistant"
                )
                await MLXGenerationGate.shared.clearCacheWhenIdle()
                return
            }
            activeLoadID = nil
            container = loadedContainer
            containerSupportsVision = loadedWithVision
            loadedModelID = loadingModel.id
            if loadedWithVision {
                let resolvedDir = stagedDirectory
                    ?? Self.preStagedDirectory(for: loadingModel)
                    ?? LensInferenceLoop.stagedDirectory(for: loadingModel.repoID)
                containerVLMCapabilities = VLMCapabilities.load(
                    modelDirectory: resolvedDir ?? URL(fileURLWithPath: "/"),
                    repoID: loadingModel.repoID
                )
            } else {
                containerVLMCapabilities = nil
            }
            state = .ready
            peakProbe = loadPeakProbe
            MemoryAdvisor.recordPeak(since: loadPeakProbe)
            refreshVisionChatCapability()
            let elapsedMs = Date().timeIntervalSince(loadStart) * 1000
            Diagnostics.shared.breadcrumb("assistant loaded · \(loadingModel.id) · \(String(format: "%.1fs", elapsedMs / 1000)) · visionChat=\(isVisionChatCapable)", category: "assistant")
            ModelUsageTracker.shared.recordLoadTime(modelID: loadingModel.id, ms: elapsedMs)
            // The Assistant status row owns model-ready feedback.
            // The LLM is now resident and idle. Schedule a background
            // prefetch of the VLM's weight files into the OS page cache
            // after 4 seconds of continued idleness. If the user starts
            // generating before the timer fires, the prefetch is
            // cancelled by `cancelPrefetch()` in `generate()`. Doesn't
            // load the VLM into MLX (would OOM); just primes the
            // kernel's page cache so the eventual MLX load is faster.
            ModelResidency.shared.schedulePrefetch(currentTab: .assistant)
        } catch is MLXGenerationGate.Cancelled {
            guard activeLoadID == loadID else { return }
            activeLoadID = nil
            // Gate drained mid-load — back to unloaded, not a failure.
            state = .unloaded
        } catch {
            guard activeLoadID == loadID else { return }
            activeLoadID = nil
            // Background cleanup cancels Hub/MLX work cooperatively. That is a
            // lifecycle interruption, not a broken model. Build 75 surfaced
            // the raw "cancelled" error as "Qwen failed to load" after the user
            // briefly left the app, even though memory and the model were fine.
            if Self.isCancellationError(error) {
                state = .unloaded
                Diagnostics.shared.breadcrumb(
                    "assistant load interrupted · \(activeModel.id) · willResume=\(resumeLoadAfterLifecycleInterruption)",
                    category: "assistant"
                )
                return
            }
            // Translate a raw out-of-storage POSIX error (ENOSPC) into an
            // honest, actionable message. The default localizedDescription is
            // just "The operation couldn't be completed. No space left on
            // device" — which reads as a bug to users who believe they have
            // space, because iOS's "available" figure counts purgeable caches
            // the download path can't actually use. Report the *real* free
            // bytes so the user can tell whether the disk is genuinely full.
            let outOfStorage = Self.isOutOfStorageError(error)
            if outOfStorage {
                // Reclaim the partial snapshot HubApi wrote before running out
                // of space, so it doesn't squat on disk and make the next retry
                // fail even sooner. Guarded to delete only an INCOMPLETE copy of
                // THIS model — a usable cache is never touched.
                Self.removeIncompleteHubSnapshot(for: activeModel)
            }
            let message = outOfStorage
                ? Self.outOfStorageMessage(for: activeModel)
                : error.localizedDescription
            Diagnostics.shared.error("assistant load failed · \(activeModel.id) · \(error.localizedDescription)", category: "assistant")

            // Storage-fallback safety net: when the selected model can't load
            // because the device is out of space, don't strand the user on a
            // dead "Failed to load" screen if another model is already fully on
            // disk. Switch to it for THIS session only — the saved selection is
            // left untouched, so once space is freed a retry still loads the
            // model the user actually picked. allowStorageFallback is false on
            // the re-entry so a second failure can't loop.
            if outOfStorage, allowStorageFallback,
               let fallback = Self.firstReadyOnDiskAssistantModel(excluding: activeModel.id) {
                let failedName = activeModel.displayName
                Diagnostics.shared.breadcrumb(
                    "assistant storage fallback · \(activeModel.id) → \(fallback.id)",
                    category: "assistant")
                activeModel = fallback
                state = .unloaded   // clear .loading so the re-entrant load runs
                ToastCenter.shared.info(
                    "Loaded \(fallback.displayName) instead",
                    detail: "\(failedName) needs more storage. Switched to a model already on your device — free up space, then reselect it in the picker.")
                await load(allowStorageFallback: false, reselectFromSettings: false)
                return
            }

            state = .failed(message)
            ToastCenter.shared.error("\(activeModel.displayName) failed to load",
                                      detail: message)
        }
    }

    /// Removes an INCOMPLETE HubApi snapshot for `model` left behind by a
    /// failed download (e.g. ENOSPC mid-fetch). Checks both default snapshot
    /// layouts and deletes a directory only when it exists AND fails the
    /// usable-model probe, so a complete cache is never destroyed.
    private static func removeIncompleteHubSnapshot(for model: AssistantModel) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dashed = model.repoID.replacingOccurrences(of: "/", with: "--")
        let candidates = [
            docs.appendingPathComponent("huggingface/models/\(model.repoID)", isDirectory: true),
            docs.appendingPathComponent("huggingface/hub/models--\(dashed)", isDirectory: true),
        ]
        for dir in candidates {
            guard FileManager.default.fileExists(atPath: dir.path),
                  !ModelCacheProbe.isUsableModelDirectory(dir) else { continue }
            try? FileManager.default.removeItem(at: dir)
            Diagnostics.shared.breadcrumb(
                "removed incomplete snapshot \(dir.lastPathComponent) after out-of-space",
                category: "assistant")
        }
        MemoryAdvisor.invalidateFootprintCache()
    }

    /// True when `error` (or any error it wraps) is a filesystem
    /// out-of-space condition (POSIX `ENOSPC`). MLX/HubApi surfaces this as
    /// an NSCocoaError wrapping an NSPOSIXError, so we walk the underlying
    /// chain rather than string-matching the localized text.
    private static func isOutOfStorageError(_ error: Error) -> Bool {
        var ns: NSError? = error as NSError
        var depth = 0
        while let current = ns, depth < 6 {
            if current.domain == NSPOSIXErrorDomain && current.code == Int(ENOSPC) {
                return true
            }
            if current.domain == NSCocoaErrorDomain &&
               (current.code == NSFileWriteOutOfSpaceError || current.code == NSFileWriteVolumeReadOnlyError) {
                return true
            }
            ns = current.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        // Last-resort substring check for paths that flatten the error chain.
        return error.localizedDescription.localizedCaseInsensitiveContains("No space left on device")
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return true }
        if ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError { return true }
        return ns.localizedDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "cancelled"
    }

    /// Records whether background cleanup interrupted an explicit model load.
    /// Called before lifecycle cancellation changes the published state.
    func noteLifecycleInterruption() {
        if case .loading = state {
            resumeLoadAfterLifecycleInterruption = true
        }
    }

    /// Resumes only a load that was already underway when the app backgrounded.
    /// This preserves the normal lazy-load policy for every other model.
    func resumeInterruptedLoadIfNeeded() async {
        guard resumeLoadAfterLifecycleInterruption else { return }
        resumeLoadAfterLifecycleInterruption = false
        guard case .loading = state else {
            state = .unloaded
            await load()
            return
        }
        // Cleanup may still be retiring the cancelled loader. The generation
        // gate serializes this retry behind it so two model loads never overlap.
        await MLXGenerationGate.shared.clearCacheWhenIdle()
        state = .unloaded
        // Resume the model whose load was interrupted. It may be a
        // conversation-specific choice that intentionally differs from the
        // saved default.
        await load(reselectFromSettings: false)
    }

    /// Keeps the distinction between an explicit runtime target and the
    /// user's saved default testable without loading model weights.
    nonisolated static func loadTarget(
        activeModel: AssistantModel,
        savedDefault: AssistantModel,
        reselectFromSettings: Bool
    ) -> AssistantModel {
        reselectFromSettings ? savedDefault : activeModel
    }

    /// Honest, actionable out-of-storage message reporting the device's real
    /// free space alongside the model's approximate footprint.
    /// Honest, actionable out-of-storage message. `remainingBytes`, when given,
    /// is the still-to-download amount (full size minus what's already cached)
    /// so the figure matches what the user must actually free; otherwise it
    /// falls back to the model's full estimated on-disk size.
    private static func outOfStorageMessage(for model: AssistantModel, remainingBytes: Int64? = nil) -> String {
        let freeStr = HFModelDownloadManager.freeDiskBytes()?.formattedBytes ?? "an unknown amount"
        let needStr = (remainingBytes ?? Int64(Double(model.approxRAMBytes) * 0.6)).formattedBytes
        return "Not enough storage to load \(model.displayName). About \(freeStr) is free, but it needs ~\(needStr) more on disk. Free up space in Settings → General → iPhone Storage, or delete other downloaded models in the Models tab, then retry."
    }

    /// Bytes of `model`'s weights already present in the HubApi cache — the
    /// location an id-based load downloads/resumes into. HubApi skips files
    /// already on disk, so the disk pre-flight credits these against the total.
    private static func hubCacheBytesOnDisk(for model: AssistantModel) -> Int64 {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dashed = model.repoID.replacingOccurrences(of: "/", with: "--")
        let dirs = [
            docs.appendingPathComponent("huggingface/models/\(model.repoID)", isDirectory: true),
            docs.appendingPathComponent("huggingface/hub/models--\(dashed)", isDirectory: true),
        ]
        var total: Int64 = 0
        for dir in dirs where FileManager.default.fileExists(atPath: dir.path) {
            if let sz = try? FileManager.default.allocatedSizeOfDirectory(at: dir) {
                total += sz
            }
        }
        return total
    }

    // MARK: - Generate (streaming, full conversation history)

    /// `maxTokensOverride` bypasses `AppSettings.assistantMaxTokens` for
    /// lightweight background calls (e.g. conversation titling) so they don't
    /// clobber the user's preferred response length.
    /// The active model's thinking mode for a local turn: model capability,
    /// per-model or global setting, and the caller's override.
    func thinkingEnabled(forceNoThinking: Bool = false) -> Bool {
        let wants = AssistantModelSettingsStore.shared.settings(for: activeModel.repoID)?.thinkingEnabled
            ?? AppSettings.shared.assistantThinking
        return activeThinkingSwitch && wants && !forceNoThinking
    }

    /// True when the next prompt ends inside an opened `<think>` block (LFM3,
    /// Qwen 3.5), so streamed output starts with reasoning and never contains
    /// the opening tag. Tool parsers must treat that prefix as reasoning.
    func promptOpensReasoning(forceNoThinking: Bool = false) -> Bool {
        let template = activeModel.chatTemplate
        return thinkingEnabled(forceNoThinking: forceNoThinking)
            && template.supportsThinking
            && template.thinkTag?.hasPrefix("<think>") == true
    }

    func generate(
        messages: [ChatMessage],
        // Who asked. Pass the same value to `stopGeneration(owner:)` so a stop
        // also drops this reply if it is still waiting for the model.
        owner: UUID? = nil,
        maxTokensOverride: Int? = nil,
        temperatureOverride: Double? = nil,
        topPOverride: Double? = nil,
        samplerConfig: SamplerConfig? = nil,
        jsonMode: Bool = false,
        collectLogprobs: Bool = false,
        forceNoThinking: Bool = false,
        resumeTruncatedReply: Bool = false,
        allowAnswerCards: Bool = true,
        audioInput: [Float]? = nil,
        generateSpeech: Bool = false,
        letModelChooseAudio: Bool = false,
        onAudio: (@Sendable ([Float], Double) -> Void)? = nil,
        // Native speech as the codec emits it, so playback can start before
        // the reply finishes. Called off the main actor, in order.
        onAudioChunk: (@Sendable ([Float], Double) -> Void)? = nil,
        // The chat screen: LFM3's Metal 4 engine then sends text about 30
        // times a second. Leave it off where one call is counted as one token.
        batchesText: Bool = false,
        onToken: @escaping @Sendable (String) -> Void,
        // Optional logprob stream sits before onComplete so call sites that
        // pass it (the chat view) match declaration order; callers that omit
        // it (benchmark, compare, quality eval, titler) skip the default.
        onLogprobToken: (@Sendable (TokenLogprob) -> Void)? = nil,
        onComplete: @escaping @Sendable (Double) -> Void,
        // Optional failure channel for API/bridge callers that must
        // distinguish an error from an empty-but-successful generation.
        // Local failures invoke it before onComplete(0); user-initiated
        // cancellation deliberately does not.
        onError: (@Sendable (String) -> Void)? = nil
    ) {
        var messages = ConsumerContentPolicy.messagesWithSafetyInstructions(messages)
        // --- Answer cards (native tables / charts / diagrams in replies) ---
        // Keyword-gated on the user's own request, so an 8K on-device context
        // window never spends tokens on card grammar a turn doesn't use.
        // Hosted (Apple Private Cloud) turns include it only when the user
        // turned cards on for them in Settings. Core AI's compact 1K window
        // never gets it. JSON Mode owns the reply — no mixing.
        if allowAnswerCards,
           AppSettings.shared.answerCardsEnabled,
           !jsonMode,
           activeModel.runtime != .coreAI,
           // LFM3's prompt already offers the card functions (LFM3ToolCodec.cardTools).
           !activeModel.chatTemplate.format.hasPrefix("lfm3"),
           let userText = messages.last(where: { $0.role == .user })?.contentForModel,
           AnswerComponents.wantsCards(userText) {
            let hosted = activeExecutionLocation == .applePrivateCloud
            if !hosted || AppSettings.shared.answerCardsHostedEnabled {
                let hint = hosted
                    ? AnswerComponents.hostedInstructions
                    : AnswerComponents.deviceInstructions
                if let sysIdx = messages.lastIndex(where: { $0.role == .system }) {
                    messages[sysIdx].content += "\n\n" + hint
                } else {
                    messages.insert(ChatMessage(role: .system, content: hint), at: 0)
                }
            }
        }
        if (audioInput != nil || generateSpeech)
            && (activeExecutionLocation != .localDownloaded || !activeModel.supportsNativeAudio) {
            onError?("Select an installed LFM3 Audio or Omni model for native audio.")
            onComplete(0)
            return
        }
        if activeExecutionLocation == .localDownloaded, activeModel.runtime == .coreAI {
            generateWithCoreAI(messages: messages, maxTokensOverride: maxTokensOverride,
                temperatureOverride: temperatureOverride, jsonMode: jsonMode,
                forceNoThinking: forceNoThinking, onToken: onToken,
                onComplete: onComplete, onError: onError)
            return
        }
        if activeExecutionLocation == .applePrivateCloud {
            generateWithApplePrivateCloud(
                messages: messages,
                maxTokensOverride: maxTokensOverride,
                temperatureOverride: temperatureOverride,
                jsonMode: jsonMode,
                forceNoThinking: forceNoThinking,
                onToken: onToken,
                onComplete: onComplete,
                onError: onError
            )
            return
        }

        // A native GGUF decode is not re-entrant. Voice Mode turn 2 used to
        // land here while turn 1 was still draining and silently no-op —
        // the mic looked live but the model never answered again. Defer
        // briefly onto the main actor so a just-finished decode can flip
        // back to `.ready`, then retry once.
        if case .generating = state {
            let waitID = beginWaiting(owner: owner)
            Task { @MainActor [weak self] in
                guard let self else {
                    onError?("Service unavailable")
                    onComplete(0)
                    return
                }
                var waited = 0
                while case .generating = self.state, waited < 40, self.isWaiting(waitID) {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    waited += 1
                }
                guard self.endWaiting(waitID) else {
                    onComplete(0)
                    return
                }
                guard case .ready = self.state else {
                    onError?("The model stayed busy; retry shortly")
                    onComplete(0)
                    return
                }
                self.generate(
                    messages: messages,
                    owner: owner,
                    maxTokensOverride: maxTokensOverride,
                    temperatureOverride: temperatureOverride,
                    topPOverride: topPOverride,
                    samplerConfig: samplerConfig,
                    jsonMode: jsonMode,
                    collectLogprobs: collectLogprobs,
                    forceNoThinking: forceNoThinking,
                    resumeTruncatedReply: resumeTruncatedReply,
                    allowAnswerCards: false, // `messages` already has them
                    audioInput: audioInput, generateSpeech: generateSpeech,
                    letModelChooseAudio: letModelChooseAudio, onAudio: onAudio, onAudioChunk: onAudioChunk,
                    batchesText: batchesText,
                    onToken: onToken,
                    onLogprobToken: onLogprobToken,
                    onComplete: onComplete,
                    onError: onError
                )
            }
            return
        }

        // Lazy load. The view layer no longer auto-loads on appear (that
        // path made every launch show a "Downloading X%" banner even when
        // the user wasn't planning to chat). The first send is the load
        // trigger now: we kick off the load, then re-enter generate once
        // the container is ready. onComplete still fires on failure so
        // the UI placeholder unfreezes either way.
        let hasRuntimeModel = activeModel.runtime == .llamaCpp
            ? hasGGUFRuntime
            : resolvedMLXContainer != nil
        if state != .ready || !hasRuntimeModel {
            let waitID = beginWaiting(owner: owner)
            Task { [weak self] in
                guard let self else {
                    onError?("Service unavailable")
                    onComplete(0)
                    return
                }
                if case .loading = state {
                    // Another caller is already loading — wait it out, with a
                    // deadline so a wedged load (network stall, HubApi hang)
                    // can't spin this poll forever and freeze the send.
                    let deadline = Date().addingTimeInterval(60)
                    while case .loading = self.state, self.isWaiting(waitID) {
                        if Date() >= deadline {
                            _ = self.endWaiting(waitID)
                            onError?("Timed out waiting for the model to load")
                            onComplete(0)
                            return
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                } else if state != .ready, self.isWaiting(waitID) {
                    // Keep the conversation's chosen model. Reloading through
                    // the saved default would revert a per-chat LFM3 selection
                    // after a vision tool or Lens handoff unloaded it.
                    await self.load(reselectFromSettings: false)
                }
                // The model stays loaded for the next message.
                guard self.endWaiting(waitID) else {
                    onComplete(0)
                    return
                }
                let isLoaded = self.activeModel.runtime == .llamaCpp
                    ? self.hasGGUFRuntime
                    : self.resolvedMLXContainer != nil
                if case .ready = self.state, isLoaded {
                    self.generate(
                        messages: messages,
                        owner: owner,
                        maxTokensOverride: maxTokensOverride,
                        temperatureOverride: temperatureOverride,
                        topPOverride: topPOverride,
                        samplerConfig: samplerConfig,
                        jsonMode: jsonMode,
                        collectLogprobs: collectLogprobs,
                        forceNoThinking: forceNoThinking,
                        resumeTruncatedReply: resumeTruncatedReply,
                        allowAnswerCards: false, // `messages` already has them
                        audioInput: audioInput, generateSpeech: generateSpeech,
                        letModelChooseAudio: letModelChooseAudio, onAudio: onAudio, onAudioChunk: onAudioChunk,
                        batchesText: batchesText,
                        onToken: onToken,
                        onLogprobToken: onLogprobToken,
                        onComplete: onComplete,
                        onError: onError
                    )
                } else {
                    onError?("Failed to load the active model")
                    onComplete(0)
                }
            }
            return
        }
        guard case .ready = state else {
            onError?("The active model is not ready")
            onComplete(0)
            return
        }

        // Device-safety gate — refuse to start a fresh generation only when
        // the device is genuinely at .critical thermal state or under
        // sustained memory pressure. Use the reason-specific message so a
        // memory warning isn't mislabelled as "too hot" (and vice versa).
        let safety = DeviceSafetyMonitor.shared
        if let reason = safety.stopReason {
            ToastCenter.shared.error(reason.title, detail: reason.detail)
            onError?("\(reason.title). \(reason.detail)")
            onComplete(0)
            return
        }

        generateTask?.cancel()
        state = .generating
        lastGenerationHitTokenLimit = false
        if !resumeTruncatedReply {
            canResumeFromCache = false
        }
        lastPromptTokens = 0
        lastOutputTokens = 0
        // User started inference — cancel any pending background
        // prefetch so it doesn't compete for disk bandwidth with
        // the active generate.
        ModelResidency.shared.cancelPrefetch()

        let s = AppSettings.shared
        // Clamp max output tokens by the user's setting and the thermal advisor.
        let executionProfile = sizedExecutionProfile()
        let lowMemoryPolicy = MLXLowMemoryPolicy.resolve(
            enabled: s.largeModelLowMemoryEnabled,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            processCeilingBytes: MemoryAdvisor.processMemoryCeiling
        )
        let modelSettings = AssistantModelSettingsStore.shared.settings(
            for: activeModel.repoID
        )
        let requestedMaxTokens = min(
            maxTokensOverride
                ?? modelSettings?.maxTokens
                ?? s.assistantMaxTokens,
            safety.recommendedMaxTokens
        )
        let safeMaxTokens = AssistantGenerationBudget.maxTokens(
            runtime: activeModel.runtime,
            requested: requestedMaxTokens,
            thermalCap: safety.recommendedMaxTokens,
            backendCap: executionProfile.outputCap(contextLimit: executionProfile.contextLimit(
                modelContextWindowTokens: activeModel.contextWindowTokens,
                deviceContextCap: Self.deviceContextCap))
        )

        // --- Full Sampler Control (Feature #1) ---
        // Resolution order: per-call samplerConfig > per-call overrides >
        // the active model's saved profile > preset from AppSettings >
        // AppSettings individual knobs > defaults.
        let sc = samplerConfig ?? SamplerConfig.default

        // If a preset is active and no per-call config was given, use preset values.
        let effectivePreset: SamplerPreset? = {
            if samplerConfig != nil { return nil }
            guard !s.samplerPresetID.isEmpty,
                  let p = SamplerPreset.preset(for: s.samplerPresetID)
            else { return nil }
            return p
        }()

        let temp = min(2.0, max(0.0,
            sc.temperature
            ?? temperatureOverride
            ?? modelSettings?.temperature
            ?? effectivePreset?.temperature
            ?? s.assistantTemperature
        ))
        let topP = min(1.0, max(0.0,
            sc.topP
            ?? topPOverride
            ?? modelSettings?.topP
            ?? effectivePreset?.topP
            ?? s.assistantTopP
        ))
        let topK = sc.topK
            ?? modelSettings?.topK
            ?? effectivePreset?.topK
            ?? s.assistantTopK
        let minP = sc.minP
            ?? modelSettings?.minP
            ?? effectivePreset?.minP
            ?? s.assistantMinP
        let repPenalty = sc.repetitionPenalty
            ?? modelSettings?.repetitionPenalty
            ?? effectivePreset?.repetitionPenalty
            ?? s.assistantRepetitionPenalty
        let freqPenalty = sc.frequencyPenalty
            ?? effectivePreset?.frequencyPenalty
            ?? s.assistantFrequencyPenalty
        let presPenalty = sc.presencePenalty
            ?? effectivePreset?.presencePenalty
            ?? s.assistantPresencePenalty
        let seed: UInt64? = {
            if let s = sc.seed { return s }
            if let s = effectivePreset?.seed { return s }
            let stored = s.assistantSeed
            return stored != 0 ? stored : nil
        }()

        // `let` (not `var`): every sampler knob this MLX build supports is set
        // in the initializer, so params is never mutated afterward — and an
        // immutable value is safe to capture in the concurrent generate closure
        // below (a captured `var` is a Swift 6 concurrency error).
        // The family profile owns KV precision/window and prefill chunking.
        // Normal models retain the previous 8-bit/unbounded behavior; Bonsai
        // 27B uses a rotating 2K 4-bit cache so text generation remains below
        // the iPhone process watermark.
        let params = GenerateParameters(
            maxTokens: safeMaxTokens,
            maxKVSize: executionProfile.maxKVSize,
            kvBits: executionProfile.kvBits,
            temperature: Float(temp),
            topP: Float(topP),
            topK: topK,
            minP: Float(minP),
            repetitionPenalty: Float(repPenalty),
            presencePenalty: Float(presPenalty),
            frequencyPenalty: Float(freqPenalty),
            prefillStepSize: executionProfile.prefillStepSize,
            seed: seed
        )

        // --- JSON Mode (Feature #2) ---
        // Inject JSON-output instructions into the last system message.
        var effectiveMessages = messages
        let useJSONMode = jsonMode || s.jsonModeEnabled
        if useJSONMode {
            let jsonHint = s.jsonSchemaHint.isEmpty
                ? "Respond with valid JSON only. No markdown fences, no commentary."
                : "Respond with valid JSON matching this schema. No markdown fences, no commentary:\n\(s.jsonSchemaHint)"
            if let sysIdx = effectiveMessages.lastIndex(where: { $0.role == .system }) {
                var updated = effectiveMessages[sysIdx]
                updated.content += "\n\n[JSON MODE] \(jsonHint)"
                effectiveMessages[sysIdx] = updated
            } else {
                effectiveMessages.insert(
                    ChatMessage(role: .system, content: "[JSON MODE] \(jsonHint)"),
                    at: 0
                )
            }
        }

        // Trim conversation history to fit within the model's practical context
        // window, capped by tier: an unclamped 28K-token prompt's KV cache
        // (~140 KB/token fp16 on a 4B model) adds multiple GB that the load
        // gate never accounted for. 8-bit KV quantization (above) halves the
        // per-token cost; this cap bounds the count.
        let isImportedGGUF = activeModel.runtime == .llamaCpp
        let messagesForRuntime = isImportedGGUF
            ? ggufProfile.messagesForRuntime(effectiveMessages)
            : effectiveMessages
        let deviceContextCap = Self.deviceContextCap
        let inputBudget = isImportedGGUF
            ? ggufProfile.inputBudget(
                requestedOutputTokens: safeMaxTokens,
                contextTokens: ggufContextTokens)
            : executionProfile.inputBudget(
                modelContextWindowTokens: activeModel.contextWindowTokens,
                deviceContextCap: deviceContextCap,
                requestedOutputTokens: safeMaxTokens
            )
        let trimmedMessages = Self.trimToInputBudget(messagesForRuntime, maxTokens: inputBudget)

        // Expose estimated input token count so the UI can render context-window bar.
        estimatedInputTokens = trimmedMessages.map {
            $0.contentForModel.count / 4 + 4
        }.reduce(0, +)

        // --- Chat Template Support (Feature #6) ---
        // Use the model's resolved chat template instead of hardcoded Qwen3 template.
        // Non-ChatML models (Llama, Gemma, Phi) now get proper formatting.
        let template = activeModel.chatTemplate
        let enableThinking = thinkingEnabled(forceNoThinking: forceNoThinking)
        let manualPrompt: String? = template.supportsThinking
            ? trimmedMessages.formattedWithTemplate(
                template,
                enableThinking: enableThinking,
                leaveLastAssistantOpen: resumeTruncatedReply,
                inputBudgetTokens: currentInputBudget
            )
            : trimmedMessages.formattedWithTemplate(
                template,
                leaveLastAssistantOpen: resumeTruncatedReply,
                inputBudgetTokens: currentInputBudget
            )

        // NOTE: the MLXLMCommon `[Chat.Message]` for the fallback path is built
        // INSIDE the generation closure (below), from `trimmedMessages`. That
        // app-owned `[ChatMessage]` is Sendable; the MLX `[Chat.Message]` is
        // not, so constructing it here and capturing it in the @Sendable gate
        // closure is a Swift 6 error. Building it at the use site captures only
        // the Sendable source — same result, no boundary violation.

        // --- Logprobs Collection (Feature #3) ---
        // This MLX build's `Generation` yields only `.chunk` / `.info` — no
        // per-token logprobs to accumulate or rank — so we stream each token
        // through onLogprobToken with neutral values (the documented
        // "unavailable → no-op" path) rather than keeping a write-only array.
        let shouldCollectLogprobs = collectLogprobs || s.logprobsEnabled

        // Capture model ID for the usage tracker.
        let trackerModelID = activeModel.id

        // Assistant image-viewing (when the loaded runtime is the dual-role
        // shared vision container): any user turn carrying imageThumbnails
        // is passed to the model via MLXVLM `.ciImage` inputs below. Text-only
        // runtimes — bounded text container (a dual-role model loaded with no
        // headroom for its vision envelope) or a GGUF assistant loaded without
        // an mmproj projector — were flagged `!isVisionChatCapable` at load
        // time, so the chat stays text-only and any attached thumbnails are
        // display-only in the chat bubble. This mirrors TokenAI's MLXEngine:
        // image thumbnails only become `UserInput.Image`s on user turns when
        // a vision runtime actually consumed them.
        let useVisionChat = isVisionChatCapable
            && trimmedMessages.contains {
                $0.role == .user && (!$0.imageThumbnails.isEmpty || $0.imageThumbnailData != nil)
            }

        if usesMetal4 {
            generateOnMetal4(
                Metal4LFM3Coordinator.ChatTurnRequest(
                    messages: trimmedMessages,
                    template: template,
                    enableThinking: enableThinking,
                    leaveLastAssistantOpen: resumeTruncatedReply,
                    inputBudgetTokens: currentInputBudget,
                    sampler: Metal4SamplingConfig(
                        temperature: Float(temp),
                        topK: topK,
                        topP: Float(topP),
                        repetitionPenalty: Float(repPenalty),
                        seed: seed.map { UInt32(truncatingIfNeeded: $0) },
                        maxTokens: ggufProfile.clampedOutputTokens(safeMaxTokens)
                    ),
                    parseLFM3ToolCalls: true
                ),
                batchesText: batchesText,
                onToken: onToken,
                onComplete: onComplete,
                onError: onError
            )
            return
        }

        if let ggufModel, activeModel.runtime == .llamaCpp {
            let service = self
            let generationID = UUID()
            activeGGUFGenerationID = generationID
            let loggedFirstToken = OSAllocatedUnfairLock(initialState: false)
            // Only the recurrent Gemma quants keep the hard 128-token output
            // cap; other imported GGUFs follow the user's setting (already
            // clamped by the thermal advisor in safeMaxTokens, and by the
            // remaining context inside the bridge).
            let ggufMaxTokens = ggufProfile.clampedOutputTokens(safeMaxTokens)
            let ggufPrompt = ggufProfile.prompt(
                from: trimmedMessages,
                template: template,
                enableThinking: enableThinking,
                leaveLastAssistantOpen: resumeTruncatedReply,
                inputBudgetTokens: currentInputBudget
            )
            let ggufSampler = LlamaCppVLM.GGUFSamplerSpec(
                temperature: Float(temp),
                topP: Float(topP),
                topK: Int32(clamping: topK),
                repetitionPenalty: Float(repPenalty),
                seed: seed.map { UInt32(truncatingIfNeeded: $0) }
            )
            let nativeAudio = activeModel.supportsNativeAudio
            // Audio-only checkpoints have an audio projector without vision.
            // Never forward an attached thumbnail to a runtime that would
            // reject it; Omni keeps image support through the same pipeline,
            // and non-audio vision GGUFs route through `generateVisionChat`.
            let nativeImage: UIImage? = {
                guard nativeAudio && ggufModel.supportsVision,
                      let lastUser = trimmedMessages.last(where: { $0.role == .user }) else {
                    return nil
                }
                if let firstData = lastUser.imageThumbnails.first?.data {
                    return UIImage(data: firstData)
                }
                return lastUser.imageThumbnailData.flatMap(UIImage.init(data:))
            }()
            let visionChatPayload: (prompt: String, images: [UIImage])? = {
                guard !nativeAudio, useVisionChat, ggufModel.supportsVision else { return nil }
                let marker = ggufModel.mediaMarker ?? "<__media__>"
                let (markedMessages, images) = LlamaCppVLM.messagesWithMediaMarkers(
                    trimmedMessages,
                    marker: marker
                )
                guard !images.isEmpty else { return nil }
                let formatted = ggufProfile.prompt(
                    from: markedMessages,
                    template: template,
                    enableThinking: enableThinking,
                    leaveLastAssistantOpen: resumeTruncatedReply,
                    inputBudgetTokens: currentInputBudget
                )
                return (formatted, images)
            }()
            let reuseGGUFContext = ggufProfile == .standard
            Diagnostics.shared.breadcrumb(
                "GGUF generation start · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
                category: "assistant"
            )
            // This branch returns before the MLX watcher is installed.
            // Read ProcessInfo directly to avoid observer-order races with
            // DeviceSafetyMonitor's asynchronously published thermal state.
            let ggufThermalTask = Task { @MainActor [weak self] in
                let events = NotificationCenter.default.notifications(
                    named: ProcessInfo.thermalStateDidChangeNotification
                ).map({ _ in () })
                try? await InferenceThermalGuard.monitor(events) { [weak self] in
                    guard let self, self.activeGGUFGenerationID == generationID else { return }
                    self.stopGeneration()
                    ToastCenter.shared.error(
                        "Stopped — device too hot",
                        detail: "Set the device down to cool, then continue."
                    )
                }
            }
            let inflightPrewarm = ggufPrewarmTask
            ggufPrewarmTask = nil
            inflightPrewarm?.cancel()
            ggufModel.cancelPrewarm()
            let currentMoERoutingBias = GGUFLoadPolicy.moeRoutingBias(forLevel: AppSettings.shared.moeRoutingBiasLevel)
            generateTask = Task.detached(priority: .userInitiated) {
                defer { ggufThermalTask.cancel() }
                if let inflightPrewarm {
                    await inflightPrewarm.value
                }
                ggufModel.setMoERoutingBias(currentMoERoutingBias)
                do {
                    let emitToken: (String) -> Void = { token in
                        let isFirst = loggedFirstToken.withLock { logged -> Bool in
                            guard !logged else { return false }
                            logged = true
                            return true
                        }
                        if isFirst {
                            Diagnostics.shared.breadcrumb(
                                "GGUF first token · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
                                category: "assistant"
                            )
                        }
                        onToken(token)
                    }
                    let resumeFromCache = resumeTruncatedReply
                        && reuseGGUFContext
                        && ggufModel.hasContinuableCache
                    let result = try {
                        if nativeAudio {
                            return try ggufModel.generateLFM3(
                                prompt: ggufPrompt, audio: audioInput, image: nativeImage,
                                generateSpeech: generateSpeech,
                                letModelChooseAudio: letModelChooseAudio,
                                template: template,
                                maxTokens: ggufMaxTokens,
                                sampler: ggufSampler, onToken: emitToken,
                                onAudioChunk: onAudioChunk)
                        }
                        if let visionChatPayload {
                            return try ggufModel.generateVisionChat(
                                prompt: visionChatPayload.prompt,
                                images: visionChatPayload.images,
                                addSpecial: !visionChatPayload.prompt.hasPrefix("<|startoftext|>"),
                                maxTokens: ggufMaxTokens,
                                sampler: ggufSampler,
                                onToken: emitToken
                            )
                        }
                        if resumeFromCache {
                            return try ggufModel.continueText(
                                maxTokens: ggufMaxTokens,
                                sampler: ggufSampler,
                                onToken: emitToken
                            )
                        }
                        return try ggufModel.generateText(
                            prompt: ggufPrompt,
                            maxTokens: ggufMaxTokens,
                            sampler: ggufSampler,
                            reuseContext: reuseGGUFContext,
                            onToken: emitToken
                        )
                    }()
                    // `generateText` has returned, so its prompt/decode batches
                    // and generation guard are fully released before the UI can
                    // initiate an automatic recovery/tool follow-up.
                    let rate = result.tokensPerSecond
                    Diagnostics.shared.breadcrumb(
                        "GGUF generation complete · rate=\(String(format: "%.2f", rate)) · hitTokenLimit=\(result.hitTokenLimit) · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
                        category: "assistant"
                    )
                    await MainActor.run {
                        let ownsState = service.activeGGUFGenerationID == generationID
                        if ownsState {
                            service.activeGGUFGenerationID = nil
                            service.generateTask = nil
                            if case .generating = service.state { service.state = .ready }
                        }
                        if ownsState {
                            service.recordResidentPeak()
                            service.tokenRate = rate
                            service.lastGenerationHitTokenLimit = result.hitTokenLimit
                            if !result.audioSamples.isEmpty { onAudio?(result.audioSamples, result.audioSampleRate) }
                            service.canResumeFromCache = reuseGGUFContext && result.hitTokenLimit
                            service.lastPromptTokens = result.promptTokens
                            service.lastOutputTokens = result.outputTokens
                            service.estimatedInputTokens = result.promptTokens
                            ModelUsageTracker.shared.recordGeneration(
                                modelID: trackerModelID,
                                tokens: result.outputTokens,
                                tokensPerSecond: rate
                            )
                        }
                        onComplete(rate)
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        if service.activeGGUFGenerationID == generationID {
                            service.activeGGUFGenerationID = nil
                            service.generateTask = nil
                            if case .generating = service.state { service.state = .ready }
                        }
                        onComplete(0)
                    }
                } catch LlamaCppError.cancelled {
                    await MainActor.run {
                        // User cancellation is an expected control flow, not a
                        // model failure. Keep the loaded runtime reusable and
                        // avoid exposing the retry path while it is resident.
                        if service.activeGGUFGenerationID == generationID {
                            service.activeGGUFGenerationID = nil
                            service.generateTask = nil
                            if case .generating = service.state { service.state = .ready }
                        }
                        Diagnostics.shared.breadcrumb(
                            "GGUF assistant generation cancelled",
                            category: "assistant"
                        )
                        onComplete(0)
                    }
                } catch {
                    await MainActor.run {
                        if service.activeGGUFGenerationID == generationID {
                            service.activeGGUFGenerationID = nil
                            service.generateTask = nil
                            service.state = .failed(error.localizedDescription)
                        }
                        Diagnostics.shared.error(
                            "GGUF assistant generation failed · \(error.localizedDescription)",
                            category: "assistant"
                        )
                        onError?(error.localizedDescription)
                        onComplete(0)
                    }
                }
            }
            return
        }

        guard let container = resolvedMLXContainer else {
            loadedModelID = nil
            state = .unloaded
            onError?("The active model is not loaded")
            onComplete(0)
            return
        }

        let activeVisionCaps: VLMCapabilities? = useVisionChat
            ? (self.container != nil ? containerVLMCapabilities : LensInferenceLoop.shared.capabilities)
            : nil
        let vlmExecutionProfile: MLXVLMExecutionProfile? = useVisionChat
            ? MLXVLMExecutionProfile.resolve(
                repoID: activeModel.repoID,
                architecture: activeVisionCaps?.architecture
            )
            : nil
        if useVisionChat {
            let footprintBefore = MemoryAdvisor.physFootprint
            let activationReserve = Int64(LensInferenceLoop.visionActivationReserveBytes(
                repoID: activeModel.repoID
            ))
            let inferenceNeeded = footprintBefore + activationReserve + MemoryAdvisor.loadHeadroomReserve
            let processCeiling = MemoryAdvisor.processMemoryCeiling
            if footprintBefore > 0, processCeiling > 0, inferenceNeeded > processCeiling {
                let message = String(
                    format: "Image analysis with %@ would exceed this device's safe memory budget (~%.1f GB needed, ~%.1f GB budget).",
                    activeModel.displayName,
                    Double(inferenceNeeded) / 1_000_000_000,
                    Double(processCeiling) / 1_000_000_000
                )
                Diagnostics.shared.warning(
                    "assistant vision inference refused · \(activeModel.repoID) · footprint=\(footprintBefore.formattedBytes) · activation=\(activationReserve.formattedBytes) · ceiling=\(processCeiling.formattedBytes)",
                    category: "assistant"
                )
                state = .ready
                onError?(message)
                onComplete(0)
                return
            }
        }
        let effectiveParams: GenerateParameters = {
            guard let vlmProfile = vlmExecutionProfile else { return params }
            let mergedKVSize: Int? = {
                switch (executionProfile.maxKVSize, vlmProfile.maxKVSize) {
                case (let a?, let b?): return min(a, b)
                case (let a?, nil):    return a
                case (nil, let b?):    return b
                case (nil, nil):       return nil
                }
            }()
            let mergedKVBits: Int = vlmProfile.kvBits.map { min(executionProfile.kvBits, $0) }
                ?? executionProfile.kvBits
            let mergedMaxTokens = min(safeMaxTokens, vlmProfile.maxOutputTokens ?? .max)
            return GenerateParameters(
                maxTokens: mergedMaxTokens,
                maxKVSize: mergedKVSize,
                kvBits: mergedKVBits,
                temperature: Float(temp),
                topP: Float(topP),
                topK: topK,
                minP: Float(minP),
                repetitionPenalty: Float(repPenalty),
                presencePenalty: Float(presPenalty),
                frequencyPenalty: Float(freqPenalty),
                prefillStepSize: min(executionProfile.prefillStepSize, vlmProfile.prefillStepSize),
                seed: seed
            )
        }()

        generateTask = Task { [self] in
            // Watch for iOS memory warnings — bail out gracefully instead of
            // getting Jetsam-killed silently.
            let memoryWarningTask = Task { @MainActor in
                let center = NotificationCenter.default
                for await _ in center.notifications(
                    named: UIApplication.didReceiveMemoryWarningNotification
                ).map({ _ in () }) {
                    Diagnostics.shared.breadcrumb(
                        "memory warning during generation — queueing GPU cache clear",
                        category: "assistant"
                    )
                    await MLXGenerationGate.shared.clearCacheWhenIdle()
                    // Keep generating; only stop on repeated rapid warnings.
                    break
                }
            }
            defer { memoryWarningTask.cancel() }

            // Watch for thermal escalation — if the device crosses into
            // .critical mid-stream, stop so we don't push it further into a
            // thermal shutdown. We deliberately do NOT stop at .serious: that
            // state is normal during prompt prefill / sustained inference on
            // modern silicon (iOS throttles clocks there on its own), and
            // stopping on it produced spurious "device too hot" interruptions
            // mid-reply. Matches DeviceSafetyMonitor's throttle-at-serious,
            // stop-at-critical schedule.
            let thermalTask = Task { @MainActor [weak self] in
                let center = NotificationCenter.default
                for await _ in center.notifications(
                    named: ProcessInfo.thermalStateDidChangeNotification
                ).map({ _ in () }) {
                    guard let self else { break }
                    let s = ProcessInfo.processInfo.thermalState
                    if s == .critical {
                        Diagnostics.shared.breadcrumb(
                            "thermal \(s.rawValue) mid-generation — stopping",
                            category: "assistant"
                        )
                        await BackgroundGPULeaseCoordinator.shared.revokeAllForSafety(reason: "thermal_critical")
                        self.stopGeneration()
                        ToastCenter.shared.error(
                            "Stopped — device too hot",
                            detail: "Set the device down to cool, then continue."
                        )
                        break
                    }
                }
            }
            defer { thermalTask.cancel() }

            let backgroundLease = await MainActor.run { [weak self] in
                BackgroundGPULeaseCoordinator.shared.beginLease(
                    kind: .assistantGeneration,
                    subtitle: self?.activeModel.displayName ?? "On-device model"
                ) { [weak self] in
                    self?.stopGeneration()
                }
            }
            var leaseSucceeded = false

            do {
                let start = Date()
                // Capture the final tokens/sec SYNCHRONOUSLY inside the loop.
                // The @Published `tokenRate` is updated via an unordered
                // `Task { @MainActor … }` hop, so reading it back after the
                // loop raced those hops and recorded a stale (often 0) rate.
                let finalRate = OSAllocatedUnfairLock<Double>(initialState: 0)
                let finalUsage = OSAllocatedUnfairLock(initialState: (prompt: 0, output: 0, hitLimit: false))
                let leaseProgressTotal = Int64(max(safeMaxTokens, 64))

                // Funnel through MLXGenerationGate to serialize against
                // FastVLM / MLXVision — concurrent submits to Metal's
                // command queue cause the C++ check_error abort.
                try await MLXGenerationGate.shared.run { [container, activeVisionCaps, vlmExecutionProfile, effectiveParams] in
                    let previousMemoryLimit = MLX.Memory.memoryLimit
                    let previousCacheLimit = MLX.Memory.cacheLimit
                    if let limit = lowMemoryPolicy.memoryLimitBytes {
                        MLX.Memory.memoryLimit = limit
                    }
                    let baseCacheLimit = lowMemoryPolicy.cacheLimitBytes
                        ?? executionProfile.cacheLimitBytes
                    MLX.Memory.cacheLimit = vlmExecutionProfile.map {
                        min(baseCacheLimit, $0.cacheLimitBytes)
                    } ?? baseCacheLimit
                    defer {
                        MLX.Memory.memoryLimit = previousMemoryLimit
                        MLX.Memory.cacheLimit = previousCacheLimit
                    }
                    // Inside the gate, this clear is ordered after all prior
                    // MLX operations and before this generation's first submit.
                    mlxClearCache()
                    try await container.perform { context in
                        // Use the manually-built prompt from the model's chat template.
                        // Previously only Qwen3 got a manual prompt; now ALL models do
                        // via ChatTemplate.format(). The fallback to UserInput(chat:)
                        // is kept for models where the template is .generic (ChatML),
                        // and is also forced ON when image inputs are attached —
                        // manualPrompt is text-only, so it can't carry pixels.
                        let useManualPrompt = resumeTruncatedReply
                            || (!template.format.hasPrefix("generic") && !useVisionChat)
                        let userInput: UserInput
                        if useManualPrompt, let manualPrompt {
                            userInput = UserInput(prompt: manualPrompt)
                        } else {
                            // Build the MLX chat array here (see note above) so
                            // the non-Sendable [Chat.Message] never crosses the
                            // @Sendable boundary. When `useVisionChat`, attach
                            // each user turn's `imageThumbnails` as MLXVLM
                            // `.ciImage` inputs so the vision container actually
                            // sees the pixels. Images ride ONLY user turns —
                            // Qwen-VL's chat template emits `<|image_pad|>` for
                            // user content, and an image in an assistant turn
                            // causes a placeholder-count mismatch.
                            let chatMessages: [Chat.Message] = trimmedMessages.compactMap { msg -> Chat.Message? in
                                switch msg.role {
                                case .system:    return .system(msg.contentForModel)
                                case .assistant: return .assistant(msg.contentForModel)
                                case .tool:      return .user("Tool result:\n\(msg.contentForModel)")
                                case .user:
                                    guard useVisionChat else { return .user(msg.contentForModel) }
                                    let imageDatas = !msg.imageThumbnails.isEmpty
                                        ? msg.imageThumbnails.map(\.data)
                                        : (msg.imageThumbnailData.map { [$0] } ?? [])
                                    let imgs: [UserInput.Image] = imageDatas.compactMap { data -> UserInput.Image? in
                                        guard let ui = UIImage(data: data),
                                              let ci = Self.ciImage(from: ui, capabilities: activeVisionCaps) else { return nil }
                                        return .ciImage(ci)
                                    }
                                    return .user(msg.contentForModel, images: imgs)
                                }
                            }
                            var built = UserInput(chat: chatMessages)
                            if useVisionChat {
                                let hintSide = activeVisionCaps.map(LensInferenceLoop.resizeHintSide(for:)) ?? 448
                                built.processing.resize = .init(width: hintSide, height: hintSide)
                            }
                            userInput = built
                        }
                        let lmInput = try await context.processor.prepare(input: userInput)
                        let cache = try context.model.newCache(parameters: effectiveParams)

                        var tokenIndex = 0
                        var emittedChunks: Int64 = 0
                        for await generation in try MLXLMCommon.generate(
                            input: lmInput,
                            cache: cache,
                            parameters: effectiveParams,
                            context: context
                        ) {
                            if Task.isCancelled { break }
                            if let chunk = generation.chunk {
                                onToken(chunk)
                                emittedChunks += 1
                                if emittedChunks == 1 || emittedChunks % 16 == 0 {
                                    let completed = emittedChunks
                                    Task { @MainActor in
                                        backgroundLease.updateProgress(
                                            completed: min(completed, leaseProgressTotal - 1),
                                            total: leaseProgressTotal
                                        )
                                    }
                                }

                                // Collect logprobs if enabled (Feature #3).
                                // MLX may not return logprobs natively; this is a
                                // best-effort collection from whatever the framework
                                // provides. When logprobs are unavailable, this is a
                                // no-op and the caller gets an empty array.
                                if shouldCollectLogprobs {
                                    let lp = TokenLogprob(
                                        tokenIndex: tokenIndex,
                                        token: chunk,
                                        logprob: 0,
                                        topAlternatives: []
                                    )
                                    onLogprobToken?(lp)
                                    tokenIndex += 1
                                }
                            }
                            if let info = generation.info {
                                let rate = info.tokensPerSecond
                                finalRate.withLock { $0 = rate }
                                finalUsage.withLock {
                                    let hitLimit: Bool
                                    if case .length = info.stopReason {
                                        hitLimit = true
                                    } else {
                                        hitLimit = false
                                    }
                                    $0 = (
                                        prompt: info.promptTokenCount,
                                        output: info.generationTokenCount,
                                        hitLimit: hitLimit
                                    )
                                }
                                Task { @MainActor [weak self] in self?.tokenRate = rate }
                            }
                        }

                        mlxClearCache()
                    }
                }

                let elapsed = Date().timeIntervalSince(start)
                let rate = elapsed > 0 ? finalRate.withLock({ $0 }) : 0
                let usage = finalUsage.withLock { $0 }
                let recordedTokens = usage.output > 0 ? usage.output : Int(rate * elapsed)
                await MainActor.run { [weak self] in
                    // Restore .ready only if still generating — unload() may
                    // have torn the container down mid-flight, and flipping
                    // back to .ready would show "ready" with nothing loaded.
                    if case .generating = self?.state { self?.state = .ready }
                    self?.recordResidentPeak()
                    self?.lastPromptTokens = usage.prompt
                    self?.lastOutputTokens = usage.output
                    self?.lastGenerationHitTokenLimit = usage.hitLimit
                    if usage.prompt > 0 {
                        self?.estimatedInputTokens = usage.prompt
                    }
                    ModelUsageTracker.shared.recordGeneration(
                        modelID: trackerModelID,
                        tokens: recordedTokens,
                        tokensPerSecond: rate
                    )
                    onComplete(rate)
                    // Do not start speculative disk I/O after every reply.
                    // Prefetch is scheduled only after an explicit model load;
                    // repeatedly warming the other model here made the phone
                    // keep working between messages and increased heat.
                }

                leaseSucceeded = true

            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    if case .generating = self?.state { self?.state = .ready }
                    onComplete(0)
                }

            } catch is MLXGenerationGate.Cancelled {
                // Gate drained — same UX as a user-initiated cancel.
                await MainActor.run { [weak self] in
                    if case .generating = self?.state { self?.state = .ready }
                    onComplete(0)
                }

            } catch {
                await MainActor.run { [weak self] in
                    // Like the exits above: an unload or a new load may own the
                    // state by now, and must not turn into this reply's error.
                    if case .generating = self?.state { self?.state = .failed(error.localizedDescription) }
                    onError?(error.localizedDescription)
                    onComplete(0)
                }
            }

            await backgroundLease.finish(success: leaseSucceeded)
        }
    }

    // MARK: - Apple Private Cloud generation

    private func generateWithCoreAI(
        messages: [ChatMessage],
        maxTokensOverride: Int?,
        temperatureOverride: Double?,
        jsonMode: Bool,
        forceNoThinking: Bool,
        onToken: @escaping @Sendable (String) -> Void,
        onComplete: @escaping @Sendable (Double) -> Void,
        onError: (@Sendable (String) -> Void)?
    ) {
        guard coreAIGenerateTask == nil else {
            onError?("Core AI is already generating")
            onComplete(0)
            return
        }

        coreAIGenerateTask = Task { [weak self] in
            guard let self else {
                onError?("Service unavailable")
                onComplete(0)
                return
            }

            // Core AI specialization and prompt prefill are heavy work too.
            // Apply the same admission policy used by MLX/GGUF before either
            // stage begins, rather than bypassing it through this early branch.
            if let reason = DeviceSafetyMonitor.shared.stopReason {
                ToastCenter.shared.error(reason.title, detail: reason.detail)
                self.coreAIGenerateTask = nil
                onError?("\(reason.title). \(reason.detail)")
                onComplete(0)
                return
            }

            // Same lazy-load contract as MLX/GGUF: selecting a pack is cheap;
            // the first Send performs specialization and then generation.
            if self.state != .ready
                || !CoreAIInferenceService.shared.isLoaded(as: self.activeModel.id) {
                await self.loadSelectedCoreAI()
            }
            guard !Task.isCancelled else {
                self.coreAIGenerateTask = nil
                onComplete(0)
                return
            }
            guard self.activeExecutionLocation == .localDownloaded && self.activeModel.runtime == .coreAI,
                  self.state == .ready,
                  CoreAIInferenceService.shared.isLoaded(as: self.activeModel.id) else {
                let message: String
                if case .failed(let detail) = self.state {
                    message = detail
                } else {
                    message = "The selected Core AI pack is not ready."
                }
                self.coreAIGenerateTask = nil
                onError?(message)
                onComplete(0)
                return
            }

            if let reason = DeviceSafetyMonitor.shared.stopReason {
                ToastCenter.shared.error(reason.title, detail: reason.detail)
                self.coreAIGenerateTask = nil
                onError?("\(reason.title). \(reason.detail)")
                onComplete(0)
                return
            }

            let appSettings = AppSettings.shared
            let maxTokens = self.coreAIOutputCap(requested: maxTokensOverride ?? self.effectiveOutputTokenCap)
            let temperature = min(
                2,
                max(0, temperatureOverride ?? self.effectiveGenerationSettings.temperature)
            )
            let catalogModel = CoreAIZooCatalog.model(forSelectionID: self.activeModel.id)
            let requiresThinking = catalogModel?.requiresThinking == true
            let wantsThinking = self.effectiveGenerationSettings.thinkingEnabled
                && !forceNoThinking
            let thinkingEnabled: Bool? = self.activeModel.supportsThinking
                ? (requiresThinking || wantsThinking)
                : nil
            let toolsEnabled = appSettings.toolsEnabled && self.activeModel.supportsTools
            var effectiveMessages = CoreAIConversationPlanner.applyingCompactPromptPolicy(
                to: messages,
                toolsEnabled: toolsEnabled
            )
            if forceNoThinking && !requiresThinking {
                effectiveMessages.insert(
                    ChatMessage(role: .system, content: "Answer directly. Do not include a hidden reasoning trace."),
                    at: 0
                )
            }
            if jsonMode || appSettings.jsonModeEnabled {
                let hint = appSettings.jsonSchemaHint.isEmpty
                    ? "Respond with valid JSON only. No markdown fences or commentary."
                    : "Respond with valid JSON matching this schema. No markdown fences or commentary:\n\(appSettings.jsonSchemaHint)"
                effectiveMessages.insert(
                    ChatMessage(role: .system, content: "[JSON MODE] \(hint)"),
                    at: 0
                )
            }
            let unboundedInputEstimate = CoreAIConversationPlanner.estimatedTokens(
                in: effectiveMessages
            )
            let trimmed = CoreAIConversationPlanner.boundedRuntimeMessages(
                effectiveMessages,
                maxTokens: max(128, self.coreAIContextTokens - maxTokens - 64)
            )
            self.estimatedInputTokens = trimmed.reduce(0) {
                $0 + $1.contentForModel.count / 4 + 4
            }
            self.lastPromptTokens = self.estimatedInputTokens
            self.lastOutputTokens = 0
            self.lastGenerationHitTokenLimit = false
            self.canResumeFromCache = false
            self.state = .generating
            self.tokenRate = 0
            let systemTokens = trimmed
                .filter { $0.role == .system }
                .reduce(0) { $0 + $1.contentForModel.count / 4 + 4 }
            Diagnostics.shared.breadcrumb(
                "Core AI prompt ready · input≈\(self.estimatedInputTokens)/\(self.currentInputBudget) · source≈\(unboundedInputEstimate) · bounded=\(unboundedInputEstimate > self.estimatedInputTokens) · system≈\(systemTokens) · turns=\(trimmed.filter { $0.role != .system }.count) · output=\(maxTokens)",
                category: "coreai"
            )

            struct CoreAIStreamMetrics {
                var outputTokens = 0
                var firstTokenAt: Date?
            }
            let streamMetrics = OSAllocatedUnfairLock(initialState: CoreAIStreamMetrics())
            let started = Date()
            // If thermal state escalates to critical while Core AI is inside
            // an SDK await, cancel its tracked session. The package-level
            // cancellation now reaches and drains the GPU producer.
            let thermalTask = Task { @MainActor in
                try? await InferenceThermalGuard.monitor(
                    NotificationCenter.default.notifications(named: ProcessInfo.thermalStateDidChangeNotification).map { _ in () },
                    onCritical: { CoreAIInferenceService.shared.cancel() }
                )
            }
            defer { thermalTask.cancel() }
            do {
                try await CoreAIInferenceService.shared.generate(
                    messages: trimmed,
                    maxTokens: maxTokens,
                    temperature: temperature,
                    thinkingEnabled: thinkingEnabled,
                    onToken: { delta in
                        streamMetrics.withLock {
                            if $0.firstTokenAt == nil { $0.firstTokenAt = Date() }
                            $0.outputTokens += max(1, delta.count / 4)
                        }
                        onToken(delta)
                    }
                )
                let finished = Date()
                let metrics = streamMetrics.withLock { $0 }
                let decodeStarted = metrics.firstTokenAt ?? started
                let decodeElapsed = max(0.001, finished.timeIntervalSince(decodeStarted))
                self.lastOutputTokens = metrics.outputTokens
                self.tokenRate = Double(metrics.outputTokens) / decodeElapsed
                Diagnostics.shared.breadcrumb(
                    "Core AI generation complete · ttft=\(String(format: "%.2f", decodeStarted.timeIntervalSince(started)))s · decode=\(String(format: "%.1f", self.tokenRate)) tok/s · output≈\(metrics.outputTokens)",
                    category: "coreai"
                )
                if case .generating = self.state {
                    self.state = CoreAIInferenceService.shared.isReady ? .ready : .unloaded
                }
                self.coreAIGenerateTask = nil
                onComplete(self.tokenRate)
            } catch is CancellationError {
                if case .generating = self.state {
                    self.state = CoreAIInferenceService.shared.isReady ? .ready : .unloaded
                }
                self.coreAIGenerateTask = nil
                onComplete(0)
            } catch {
                // The model remains resident after a generation rejection.
                // Treating this as a load failure replaced the Ready status
                // with a misleading Load button even though retry was safe.
                if case .generating = self.state {
                    self.state = CoreAIInferenceService.shared.isReady ? .ready : .unloaded
                }
                self.coreAIGenerateTask = nil
                ToastCenter.shared.error(
                    "Core AI generation failed",
                    detail: error.localizedDescription
                )
                onError?(error.localizedDescription)
                onComplete(0)
            }
        }
    }


    func refreshApplePrivateCloudStatus() async {
        guard ApplePrivateCloud.isSupportedOnCurrentOS else {
            applePrivateCloudStatus = .unsupportedOS
            applePrivateCloudContextSize = nil
            return
        }
        let status = await ApplePrivateCloud.currentStatus()
        applePrivateCloudStatus = status
        applePrivateCloudContextSize = status.canSend
            ? await ApplePrivateCloud.contextSize()
            : nil
    }

    /// Selects PCC without pretending it is a downloaded model. No prompt is
    /// sent here; the picker must collect versioned privacy consent first.
    @discardableResult
    func selectApplePrivateCloud(
        persistAsDefault: Bool = true,
        scopedToConversation: Bool = false
    ) async -> Bool {
        guard ApplePrivateCloud.isSupportedOnCurrentOS else {
            ToastCenter.shared.error(
                "Apple Private Cloud unavailable",
                detail: ApplePrivateCloud.unavailableError.localizedDescription
            )
            return false
        }
        if case .loading = state {
            ToastCenter.shared.info(
                "Model still loading",
                detail: "Wait for the current local model load to finish before switching."
            )
            return false
        }
        guard !isTransitioning else { return false }

        isTransitioning = true
        defer { isTransitioning = false }

        if activeExecutionLocation != .applePrivateCloud {
            stopGeneration()
            await unloadAndWaitForCleanup()
            activeExecutionLocation = .applePrivateCloud
        }
        if persistAsDefault {
            AppSettings.shared.hasPickedAssistantModel = true
            AppSettings.shared.assistantModelID = ApplePrivateCloud.modelID
        }
        isActiveModelConversationScoped = !persistAsDefault && scopedToConversation
        await refreshApplePrivateCloudStatus()
        return true
    }

    private func generateWithApplePrivateCloud(
        messages: [ChatMessage],
        maxTokensOverride: Int?,
        temperatureOverride: Double?,
        jsonMode: Bool,
        forceNoThinking: Bool,
        onToken: @escaping @Sendable (String) -> Void,
        onComplete: @escaping @Sendable (Double) -> Void,
        onError: (@Sendable (String) -> Void)? = nil
    ) {
        let settings = AppSettings.shared
        guard settings.hasCurrentApplePCCPrivacyConsent else {
            ToastCenter.shared.error(
                "Review privacy before using Apple Private Cloud",
                detail: "Choose Apple Private Cloud again to review and accept the disclosure."
            )
            onError?("Apple Private Cloud privacy consent has not been accepted")
            onComplete(0)
            return
        }
        guard applePrivateCloudGenerationState != .generating else {
            onError?("Apple Private Cloud is already generating")
            onComplete(0)
            return
        }

        pccGenerateTask?.cancel()
        let requestID = UUID()
        activePCCRequestID = requestID
        applePrivateCloudGenerationState = .generating
        tokenRate = 0

        pccGenerateTask = Task { [weak self] in
            guard let self else {
                onComplete(0)
                return
            }

            await self.refreshApplePrivateCloudStatus()
            guard self.applePrivateCloudStatus.canSend else {
                let error = self.applePrivateCloudError(
                    for: self.applePrivateCloudStatus
                )
                self.finishApplePrivateCloudRequest(
                    id: requestID,
                    result: .failure(error),
                    onComplete: onComplete,
                    onError: onError
                )
                return
            }
            guard let contextSize = self.applePrivateCloudContextSize else {
                self.finishApplePrivateCloudRequest(
                    id: requestID,
                    result: .failure(.temporary("Apple Private Cloud context information is unavailable.")),
                    onComplete: onComplete,
                    onError: onError
                )
                return
            }

            let maximumResponseTokens = max(
                1,
                min(maxTokensOverride ?? settings.assistantMaxTokens, max(1, contextSize / 2))
            )
            let inputBudget = ApplePrivateCloud.inputBudget(
                contextSize: contextSize,
                maximumResponseTokens: maximumResponseTokens
            )
            var effectiveMessages = messages
            if jsonMode || settings.jsonModeEnabled {
                let jsonHint = settings.jsonSchemaHint.isEmpty
                    ? "Respond with valid JSON only. No markdown fences or commentary."
                    : "Respond with valid JSON matching this schema. No markdown fences or commentary:\n\(settings.jsonSchemaHint)"
                effectiveMessages.insert(
                    ChatMessage(role: .system, content: "[JSON MODE] \(jsonHint)"),
                    at: 0
                )
            }
            let trimmedMessages = Self.trimToInputBudget(
                effectiveMessages,
                maxTokens: inputBudget
            )
            self.estimatedInputTokens = trimmedMessages.reduce(0) {
                $0 + $1.contentForModel.count / 4 + 4
            }
            let conversation = ApplePrivateCloudPromptBuilder.build(
                messages: trimmedMessages
            )
            let requestedReasoning: ApplePCCReasoningLevel =
                forceNoThinking ? .light : settings.applePCCReasoningLevel
            let temperature = min(
                2,
                max(0, temperatureOverride ?? settings.assistantTemperature)
            )
            let request = ApplePCCRequest(
                id: requestID,
                prompt: conversation.prompt,
                instructions: conversation.instructions,
                reasoning: requestedReasoning,
                maximumResponseTokens: maximumResponseTokens,
                temperature: temperature
            )

            do {
                let stream = await ApplePrivateCloud.stream(request)
                for try await delta in stream {
                    try Task.checkCancellation()
                    onToken(delta)
                }
                self.finishApplePrivateCloudRequest(
                    id: requestID,
                    result: .success(()),
                    onComplete: onComplete,
                    onError: onError
                )
            } catch is CancellationError {
                self.finishApplePrivateCloudRequest(
                    id: requestID,
                    result: .failure(.cancelled),
                    onComplete: onComplete,
                    onError: onError
                )
            } catch let error as ApplePCCError {
                self.finishApplePrivateCloudRequest(
                    id: requestID,
                    result: .failure(error),
                    onComplete: onComplete,
                    onError: onError
                )
            } catch {
                self.finishApplePrivateCloudRequest(
                    id: requestID,
                    result: .failure(.unknown(error.localizedDescription)),
                    onComplete: onComplete,
                    onError: onError
                )
            }
        }
    }

    private func finishApplePrivateCloudRequest(
        id: UUID,
        result: Result<Void, ApplePCCError>,
        onComplete: @escaping @Sendable (Double) -> Void,
        onError: (@Sendable (String) -> Void)? = nil
    ) {
        guard activePCCRequestID == id else { return }
        activePCCRequestID = nil
        pccGenerateTask = nil
        switch result {
        case .success:
            applePrivateCloudGenerationState = .idle
        case .failure(.cancelled):
            applePrivateCloudGenerationState = .idle
        case .failure(let error):
            applePrivateCloudGenerationState = .failed(error)
            ToastCenter.shared.error(
                "Apple Private Cloud unavailable",
                detail: error.localizedDescription
            )
            onError?(error.localizedDescription)
        }
        onComplete(0)
    }

    private func applePrivateCloudError(
        for status: ApplePCCStatus
    ) -> ApplePCCError {
        switch status {
        case .limitReached:
            return .quotaExceeded
        case .offline:
            return .offline
        case .unsupportedOS:
            return ApplePrivateCloud.unavailableError
        case .unsupportedDevice:
            return .unavailable("This device isn't eligible for Apple Private Cloud.")
        case .appleIntelligenceUnavailable:
            return .unavailable("Apple Intelligence isn't ready. Check Settings and try again.")
        case .temporarilyUnavailable, .entitlementUnavailable, .unknown:
            return .temporary("")
        case .ready, .approachingLimit:
            return .unknown("")
        }
    }

    // MARK: - Context window trimming

    /// Trims a conversation to fit within `maxTokens` of estimated input.
    /// Always preserves system messages and the most-recent turn pair.
    /// Drops the oldest non-system messages first (same strategy used by
    /// ChatGPT, Claude, and Gemini mobile apps to handle long conversations).
    ///
    /// Token estimate: 1 token ≈ 4 characters (conservative for code+English).
    nonisolated static func trimToInputBudget(
        _ messages: [ChatMessage],
        maxTokens: Int
    ) -> [ChatMessage] {
        let tokenEstimate: (ChatMessage) -> Int = { msg in
            // +4 for per-message overhead (role header, separators)
            msg.contentForModel.count / 4 + 4
        }

        let systemMessages   = messages.filter { $0.role == .system }
        let dialogMessages   = messages.filter { $0.role != .system }

        let systemBudgetUsed = systemMessages.map(tokenEstimate).reduce(0, +)
        var remaining        = maxTokens - systemBudgetUsed

        guard let latestIndex = dialogMessages.indices.last else {
            return systemMessages
        }

        // Reserve the newest message first. It is normally the user's current
        // prompt and must survive even if it alone exceeds the estimate.
        var keptByIndex: [Int: ChatMessage] = [
            latestIndex: dialogMessages[latestIndex]
        ]
        remaining = max(0, remaining - tokenEstimate(dialogMessages[latestIndex]))

        // A terse follow-up such as "Have you summarized all?" depends on the
        // complete prior turn: both the user's subject and the assistant's
        // response. Reserve the prior user message first so a long assistant
        // reply cannot consume the entire budget and erase what "all" means.
        let priorAssistantIndex = dialogMessages.indices
            .reversed()
            .first { index in
                index < latestIndex && dialogMessages[index].role == .assistant
            }
        let priorUserIndex = priorAssistantIndex.flatMap { assistantIndex in
            dialogMessages.indices
                .reversed()
                .first { index in
                    index < assistantIndex && dialogMessages[index].role == .user
                }
        }
        if let priorUserIndex, remaining > 4 {
            let priorUser = dialogMessages[priorUserIndex]
            let fullCost = tokenEstimate(priorUser)
            if fullCost <= remaining {
                keptByIndex[priorUserIndex] = priorUser
                remaining -= fullCost
            } else {
                // Grounding payloads can dwarf the visible request. When the
                // whole source no longer fits, preserve the displayed request
                // so pronouns and follow-up intent still have an antecedent.
                var visibleOnly = priorUser
                visibleOnly.modelContent = nil
                let visibleCost = tokenEstimate(visibleOnly)
                if visibleCost <= remaining {
                    keptByIndex[priorUserIndex] = visibleOnly
                    remaining -= visibleCost
                }
            }
        }

        // Preserve the prior assistant response next. If it does not fit
        // whole, retain its tail because models conventionally put conclusions
        // and proposed next actions at the end.
        if let priorAssistantIndex, remaining > 4 {
            let prior = dialogMessages[priorAssistantIndex]
            let priorCost = tokenEstimate(prior)
            if priorCost <= remaining {
                keptByIndex[priorAssistantIndex] = prior
                remaining -= priorCost
            } else {
                let truncationPrefix = "…\n"
                let characterBudget = max(
                    0,
                    (remaining - 4) * 4 - truncationPrefix.count
                )
                if characterBudget > 0 {
                    keptByIndex[priorAssistantIndex] = ChatMessage(
                        id: prior.id,
                        role: prior.role,
                        content: truncationPrefix
                            + String(prior.contentForModel.suffix(characterBudget)),
                        timestamp: prior.timestamp
                    )
                }
                remaining = 0
            }
        }

        // Fill any remaining budget newest → oldest, skipping the protected
        // immediate context above.
        if remaining > 0 {
            for index in dialogMessages.indices.reversed()
                where keptByIndex[index] == nil {
                let message = dialogMessages[index]
                let cost = tokenEstimate(message)
                guard cost <= remaining else { break }
                keptByIndex[index] = message
                remaining -= cost
            }
        }

        let kept = dialogMessages.indices.compactMap { keptByIndex[$0] }
        return systemMessages + kept
    }

    // MARK: - Vision input helper

    /// Safely convert a `UIImage` into a `CIImage` for MLX-VLM image input,
    /// applying architecture-aware still sizing when `capabilities` is
    /// available so large images don't overflow patch/tile budgets.
    nonisolated static func ciImage(
        from image: UIImage,
        capabilities: VLMCapabilities? = nil
    ) -> CIImage? {
        if let cg = image.cgImage {
            let sized = capabilities != nil
                ? LensInferenceLoop.sizedForStill(cg, capabilities: capabilities)
                : cg
            return CIImage(cgImage: sized)
        }
        if let ci = image.ciImage { return ci }
        return nil
    }

    /// Describes an image using the currently resident vision-capable
    /// assistant runtime (MLX VLM or GGUF+mmproj) without unloading it or
    /// touching SmolVLM2. Returns `nil` when the resident assistant is not
    /// ready or does not support vision.
    func describeImageWithResidentRuntime(
        image: UIImage,
        prompt: String,
        maxTokens: Int = 256,
        maxCharacters: Int = 800
    ) async -> String? {
        guard isVisionChatCapable, case .ready = state else { return nil }
        guard let jpeg = image.jpegData(compressionQuality: 0.85) else { return nil }

        let message = ChatMessage(
            role: .user,
            content: prompt,
            imageThumbnailData: jpeg,
            imageThumbnails: [ChatMessage.ImageAttachment(data: jpeg, caption: nil)]
        )
        let output = OSAllocatedUnfairLock(initialState: "")
        let text: String = await withCheckedContinuation { continuation in
            let finished = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable (String) -> Void = { value in
                let shouldResume = finished.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume { continuation.resume(returning: value) }
            }
            generate(
                messages: [message],
                maxTokensOverride: maxTokens,
                forceNoThinking: true,
                onToken: { chunk in
                    output.withLock { acc in
                        let remaining = max(0, maxCharacters - acc.count)
                        if remaining > 0 { acc += String(chunk.prefix(remaining)) }
                    }
                },
                onComplete: { _ in
                    resumeOnce(output.withLock { $0 })
                },
                onError: { _ in
                    resumeOnce(output.withLock { $0 })
                }
            )
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Pre-warms the static Turn-1 system prompt in the background once a
    /// standard text GGUF reaches `.ready`. Any completed chunks stay resident
    /// in KV/recurrent memory even if the user sends before pre-warm finishes.
    /// The warmed prompt opens with the thinking setting ("Reasoning effort is
    /// set to …" on Qwen 4), so a toggle after load wasted every warmed token
    /// (build 214). Warm the new variant while the user is still typing.
    func rewarmGGUFSystemPrompt() {
        guard state == .ready else { return }
        if usesMetal4 { return scheduleGGUFSystemPromptPrewarm(for: nil, template: activeModel.chatTemplate) }
        guard let model = ggufModel, activeModel.runtime == .llamaCpp,
              GGUFLoadPolicy.shouldPrewarmGGUFSystemPrompt(
                  isAudioModel: activeModel.supportsNativeAudio,
                  profile: ggufProfile
              )
        else { return }
        scheduleGGUFSystemPromptPrewarm(for: model, template: activeModel.chatTemplate)
    }

    /// `model` nil: LFM3 on the Metal 4 engine.
    private func scheduleGGUFSystemPromptPrewarm(for model: LlamaCppVLM?, template: ChatTemplate) {
        let previous = ggufPrewarmTask
        if model != nil {
            previous?.cancel()
            ggufPrewarmTask = nil
        }
        func skipped(_ reason: String) {
            Diagnostics.shared.breadcrumb("GGUF prewarm skipped · \(reason)", category: "assistant")
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard UIApplication.shared.applicationState == .active else { return skipped("app not active") }
        #endif
        guard LensInferenceLoop.shared.activeRepoID == nil else { return skipped("Lens model resident") }
        guard LlamaCppVLMService.shared.activeRepoID == nil else { return skipped("GGUF Lens model resident") }
        guard DeviceSafetyMonitor.shared.stopReason == nil else { return skipped("device safety stop") }
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal == .nominal || thermal == .fair else { return skipped("thermal \(thermal.rawValue)") }
        let persona = PersonaStore.shared.active
        var prompt = persona.systemPrompt
        prompt += "\n\n" + Self.groundingPrompt
        prompt += "\n\n" + Self.responseFormattingPrompt
        let memory = MemoryStore.shared.contextBlock(forPersonaID: persona.id)
        if !memory.isEmpty { prompt += "\n\n" + memory }
        if AppSettings.shared.toolsEnabled {
            prompt += ToolPromptBuilder.systemPromptAddendum(
                includeMCP: true,
                inputBudgetTokens: currentInputBudget
            )
        }
        let systemMessages = ConsumerContentPolicy.messagesWithSafetyInstructions([
            ChatMessage(role: .system, content: prompt)
        ])
        let prefix = template.formatSystemPrefix(
            messages: systemMessages,
            enableThinking: thinkingEnabled(),
            inputBudgetTokens: currentInputBudget
        ) ?? ""
        if prefix.isEmpty { return skipped("template has no system prefix") }
        guard let model else {
            // Reading the same prefix again would drop the chat that follows it.
            guard prefix != metal4WarmedPrefix, generateTask == nil else { return }
            metal4WarmedPrefix = prefix
            let request = Metal4LFM3Coordinator.ChatTurnRequest(
                messages: systemMessages,
                template: template,
                inputBudgetTokens: currentInputBudget,
                sampler: Metal4SamplingConfig(temperature: 0, topK: 1, repetitionPenalty: 1, maxTokens: 1),
                parseLFM3ToolCalls: false
            )
            if let previous {
                previous.cancel()
                Metal4LFM3Coordinator.shared.stopGeneration()
            }
            ggufPrewarmTask = Task {
                await previous?.value
                guard !Task.isCancelled else { return }
                UserDefaults.standard.set(true, forKey: Self.metal4AttemptKey)
                defer { UserDefaults.standard.set(false, forKey: Self.metal4AttemptKey) }
                do {
                    // The rows it reads stay in the engine, also when a message interrupts it.
                    let result = try await Metal4LFM3Coordinator.shared.generateChatTurn(request: request) { _ in }
                    Diagnostics.shared.breadcrumb(
                        "Metal4 prewarm \(result.wasCancelled ? "interrupted" : "complete") · tokens=\(result.stats.promptTokens) · reused=\(result.stats.reusedPrefixTokens) · ms=\(Int(result.stats.prefillMilliseconds))",
                        category: "assistant"
                    )
                } catch {
                    // The next message meets the same error and handles it.
                    Diagnostics.shared.warning("Metal4 prewarm failed · \(error.localizedDescription)", category: "assistant")
                }
            }
            return
        }
        model.armPrewarm()
        let scheduledAt = DispatchTime.now().uptimeNanoseconds
        Diagnostics.shared.breadcrumb("GGUF prewarm scheduled · characters=\(prefix.count)", category: "assistant")
        // userInitiated: at utility the task sat idle for seconds on iPhone
        // (build 213) and only ran once the user had already sent.
        ggufPrewarmTask = Task.detached(priority: .userInitiated) {
            Diagnostics.shared.breadcrumb(
                "GGUF prewarm task began · waitedMs=\((DispatchTime.now().uptimeNanoseconds - scheduledAt) / 1_000_000) · cancelled=\(Task.isCancelled)",
                category: "assistant"
            )
            model.prewarmPrefix(prefix)
        }
    }

    /// Raw kernel headroom below which opening a camera sheet (e.g. QR pairing)
    /// should proactively unload an idle model rather than risking Jetsam.
    static let cameraMinimumHeadroomBytes: Int64 = 600_000_000

    nonisolated static func shouldUnloadModelForCamera(
        processAvailableBytes: Int64,
        isGenerating: Bool
    ) -> Bool {
        !isGenerating && processAvailableBytes > 0 && processAvailableBytes < cameraMinimumHeadroomBytes
    }

    /// Cooperatively pauses background GGUF prewarm and trims discardable
    /// caches before opening a camera sheet (such as MCP or Mac Bridge QR
    /// pairing). Proactively unloads an idle model only when raw kernel
    /// headroom is critically tight on a physical iPhone.
    func pauseBackgroundWorkForCamera(reason: String) async {
        let inflightPrewarm = ggufPrewarmTask
        ggufPrewarmTask = nil
        inflightPrewarm?.cancel()
        ggufModel?.cancelPrewarm()
        ggufModel?.clearCheckpoints()
        Task { await MLXGenerationGate.shared.clearCacheWhenIdle() }

        if let inflightPrewarm {
            Diagnostics.shared.breadcrumb(
                "GGUF prewarm paused for camera · reason=\(reason)",
                category: "assistant"
            )
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await inflightPrewarm.value
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(4))
                }
                _ = await group.next()
                group.cancelAll()
            }
        }

        #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
        let kernelHeadroom = MemoryAdvisor.processAvailableMemory
        if (hasGGUFRuntime || container != nil),
           Self.shouldUnloadModelForCamera(
               processAvailableBytes: kernelHeadroom,
               isGenerating: generateTask != nil
           ) {
            Diagnostics.shared.breadcrumb(
                "assistant unload for camera · reason=\(reason) · headroom=\(kernelHeadroom)",
                category: "assistant"
            )
            await unloadAndWaitForCleanup()
        }
        #endif
    }

    // MARK: - Stop

    private func beginWaiting(owner: UUID?) -> UUID {
        let id = UUID()
        waitingReplies[id] = owner ?? id   // no owner: nobody else can drop it
        return id
    }

    private func isWaiting(_ id: UUID) -> Bool { waitingReplies[id] != nil }

    /// False when the reply was stopped while it waited, so it must not start.
    private func endWaiting(_ id: UUID) -> Bool {
        if waitingReplies.removeValue(forKey: id) != nil { return true }
        // Still set by the reply before it, and read by the caller's onComplete.
        lastGenerationHitTokenLimit = false
        return false
    }

    /// Stops the reply being written. With `owner`, also drops that caller's
    /// replies still waiting for the model. Leave `owner` out when the app stops
    /// by itself (a complete tool call, heat) or from a delayed cancel handler:
    /// a reply waiting then may be a newer one, or someone else's.
    func stopGeneration(owner: UUID? = nil) {
        if let owner { waitingReplies = waitingReplies.filter { $0.value != owner } }
        CoreAIInferenceService.shared.cancel()
        coreAIGenerateTask?.cancel()
        if Metal4LFM3Coordinator.shared.hasActiveWork {
            Metal4LFM3Coordinator.shared.stopGeneration(keepingLoad: true)
        }
        if let activePCCRequestID {
            ApplePrivateCloud.cancel(activePCCRequestID)
        }
        pccGenerateTask?.cancel()
        ggufPrewarmTask?.cancel()
        ggufPrewarmTask = nil
        ggufModel?.cancelCurrent()
        // Only Continue is off the table. The decoded tokens stay cached: the
        // chat also stops here after every tool call, and dropping them made
        // the follow-up read the whole prompt again.
        ggufModel?.disallowContinue()
        canResumeFromCache = false
        generateTask?.cancel()
        // Do not expose `.ready` until the native decode has observed the
        // cancellation and fully unwound. Starting another request while the
        // old context is still freeing is unsafe in llama.cpp.
    }

    /// Called during background transition. Cooperatively cancels the active
    /// generation and waits briefly for it to unwind. Does NOT block
    /// indefinitely — the background task expiration handler cancels the
    /// waiting Task.
    func cancelAndDrainInference() async {
        let inflight = generateTask
        let prewarmInflight = ggufPrewarmTask
        let pccInflight = pccGenerateTask
        let coreAIInflight = coreAIGenerateTask
        stopGeneration()
        Diagnostics.shared.breadcrumb(
            "assistant inference cancel requested · slot=assistant · model=\(activeModel.id)",
            category: "lifecycle"
        )
        // Holding the task and awaiting its value is the synchronization
        // boundary between decoding and teardown. Without it, background
        // cleanup could release an MLX/llama.cpp runtime while its final Metal
        // command buffer or native decode frame was still retiring.
        if let inflight {
            _ = await inflight.value
        }
        if let prewarmInflight {
            await prewarmInflight.value
        }
        if let pccInflight {
            _ = await pccInflight.value
        }
        if let coreAIInflight { _ = await coreAIInflight.value }
        await Metal4LFM3Coordinator.shared.cancelAndDrainInference()
        Diagnostics.shared.breadcrumb(
            "assistant inference drained · slot=assistant · model=\(activeModel.id)",
            category: "lifecycle"
        )
    }

    // MARK: - LFM3 on the Metal 4 engine

    /// Loads LFM3-1.7B with its drafter on the Metal 4 engine. False means the
    /// device, the files or the engine rule it out and llama.cpp should load.
    private func loadOnMetal4(_ model: AssistantModel, from directory: URL, loadID: UUID) async -> Bool {
        guard let drafter = model.companionDrafter,
              let target = LocalModelFileValidator.ggufLLM(in: directory, allowedFiles: model.downloadFiles),
              let draft = LocalModelFileValidator.ggufDFlashDrafter(
                  in: directory,
                  allowedFiles: drafter.allowedGGUFRelativePaths
              ) else { return false }
        let context = Self.deviceContextCap
        // Cleared right after the engine returns; a process that dies in here
        // leaves the flag set for metal4EndedLastLaunch() on the next launch.
        UserDefaults.standard.set(true, forKey: Self.metal4AttemptKey)
        let outcome = await Metal4LFM3Coordinator.shared.prepareOrFallback(
            request: Metal4SessionOpenRequest(
                modelID: model.id,
                repoID: model.repoID,
                modelDirectory: directory,
                targetGGUF: target,
                draftGGUF: draft,
                visionGGUF: nil,
                contextSize: context,
                maxPromptTokens: context,
                speculativeNodes: 15
            ),
            onProgress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.activeLoadID == loadID, case .loading = self.state,
                          fraction >= self.loadProgressFraction else { return }
                    self.loadProgressFraction = fraction
                    self.state = .loading("Preparing \(Int((fraction * 100).rounded()))%")
                }
            }
        )
        UserDefaults.standard.set(false, forKey: Self.metal4AttemptKey)
        if case .fallbackToLlamaCpp(.backendLoadFailed(let detail)) = outcome, detail != "cancelled" {
            metal4Failed = true
            Diagnostics.shared.warning("Metal4 engine off for this launch · \(detail)", category: "assistant")
        }
        return outcome.usesMetal4
    }

    private func generateOnMetal4(
        _ request: Metal4LFM3Coordinator.ChatTurnRequest,
        batchesText: Bool,
        onToken: @escaping @Sendable (String) -> Void,
        onComplete: @escaping @Sendable (Double) -> Void,
        onError: (@Sendable (String) -> Void)?
    ) {
        let generationID = UUID()
        activeGGUFGenerationID = generationID
        let modelID = activeModel.id
        let inflightPrewarm = ggufPrewarmTask
        ggufPrewarmTask = nil
        if let inflightPrewarm {
            inflightPrewarm.cancel()
            Metal4LFM3Coordinator.shared.stopGeneration()
        }
        generateTask = Task { [self] in
            await inflightPrewarm?.value
            var result: Metal4LFM3Coordinator.ChatTurnResult?
            var failure: String?
            // A crash inside the engine leaves the flag set for
            // metal4EndedLastLaunch() on the next launch; every path out of
            // this task, including an error, clears it first.
            UserDefaults.standard.set(true, forKey: Self.metal4AttemptKey)
            defer { UserDefaults.standard.set(false, forKey: Self.metal4AttemptKey) }
            let stream = Metal4StreamBatcher(interval: batchesText ? .milliseconds(33) : .zero, send: onToken)
            do {
                try Task.checkCancellation()
                result = try await Metal4LFM3Coordinator.shared.generateChatTurn(request: request, onToken: stream.add)
            } catch is CancellationError {
            } catch let error as Metal4LFM3Coordinator.CoordinatorError {
                if error.disablesEngineForLaunch {
                    metal4Failed = true
                    Diagnostics.shared.warning(
                        "Metal4 engine off for this launch · \(error.diagnosticText())",
                        category: "assistant"
                    )
                }
                failure = error.diagnosticText()
            } catch {
                // The engine itself failed. The retry loads llama.cpp.
                metal4Failed = true
                failure = error.localizedDescription
            }
            stream.flush()
            let finished = result.flatMap { $0.wasCancelled ? nil : $0 }
            let rate = finished?.stats.tokensPerSecond ?? 0
            if activeGGUFGenerationID == generationID {
                activeGGUFGenerationID = nil
                generateTask = nil
                if let failure {
                    state = .failed(failure)
                } else if case .generating = state {
                    state = .ready
                }
                if let stats = finished?.stats {
                    recordResidentPeak()
                    tokenRate = rate
                    lastGenerationHitTokenLimit = stats.hitTokenLimit
                    canResumeFromCache = false
                    lastPromptTokens = stats.promptTokens
                    lastOutputTokens = stats.outputTokens
                    estimatedInputTokens = stats.promptTokens
                    ModelUsageTracker.shared.recordGeneration(
                        modelID: modelID,
                        tokens: stats.outputTokens,
                        tokensPerSecond: rate
                    )
                    Diagnostics.shared.breadcrumb(
                        "Metal4 generation complete · rate=\(String(format: "%.2f", rate)) · tokens=\(stats.outputTokens) · prompt=\(stats.promptTokens) · reused=\(stats.reusedPrefixTokens) · prefillMs=\(Int(stats.prefillMilliseconds)) · cycles=\(stats.speculativeCycles) · decodeMs=\(Int(stats.decodeMilliseconds)) · gpuMs=\(Int(stats.gpuMilliseconds)) · footprint=\(MemoryAdvisor.physFootprint) · temp=\(String(format: "%.2f", request.sampler.temperature)) · topK=\(request.sampler.topK) · penalty=\(String(format: "%.2f", request.sampler.repetitionPenalty))",
                        category: "assistant"
                    )
                }
                if result?.stoppedForThermalCritical == true {
                    ToastCenter.shared.error(
                        "Stopped — device too hot",
                        detail: "Set the device down to cool, then continue."
                    )
                }
            }
            if let failure {
                Diagnostics.shared.error("Metal4 generation failed · \(failure)", category: "assistant")
                onError?(failure)
            }
            onComplete(rate)
        }
    }

    // MARK: - Shared LFM3 Omni runtime

    /// The resident GGUF when it is `repoID` and idle, for the Lens to borrow.
    func residentGGUF(for repoID: String) -> LlamaCppVLM? {
        guard state == .ready,
              generateTask == nil,
              activeModel.repoID.caseInsensitiveCompare(repoID) == .orderedSame else { return nil }
        return ggufModel
    }

    /// Synchronous so leaving the Lens can take its Omni before the Lens
    /// releases it. No-op unless both roles select it and nothing is running.
    func adoptLensRuntime() {
        let target = AssistantModelCatalog.currentSelection()
        guard activeExecutionLocation == .localDownloaded,
              target.runtime == .llamaCpp,
              !hasGGUFRuntime, container == nil, generateTask == nil,
              !CoreAIInferenceService.shared.isReady,
              DualRoleModelPolicy.sharesGGUFRuntime(repoID: target.repoID),
              let shared = LlamaCppVLMService.shared.residentModel(for: target.repoID) else { return }
        switch state {
        case .loading, .generating: return
        case .unloaded, .ready, .failed: break
        }
        activeModel = target
        attachSharedGGUF(shared)
    }

    private func attachSharedGGUF(_ model: LlamaCppVLM) {
        ggufModel = model
        loadedModelID = activeModel.id
        state = .ready
        refreshVisionChatCapability()
        Diagnostics.shared.breadcrumb(
            "assistant attached to shared GGUF runtime · \(activeModel.id)",
            category: "assistant"
        )
    }

    // MARK: - Unload

    /// Folds the resident model's latest kernel peak into its measurement.
    func recordResidentPeak() {
        guard let peakProbe, peakProbe.modelID == activeModel.id else { return }
        MemoryAdvisor.recordPeak(since: peakProbe)
    }

    func unload() {
        peakProbe = nil
        // Same drain-before-clear pattern as MLXVisionService.unload():
        // calling mlxClearCache() while a generate task is mid-Metal
        // command-buffer raced the completion handler into
        // `mlx::core::gpu::check_error` and SIGABRTed. Wait for the
        // in-flight task to actually end, THEN flush the buffer pool.
        activeLoadID = nil
        loadedModelID = nil
        state = .unloaded
        refreshVisionChatCapability()
        Task { @MainActor in
            await unloadAndWaitForCleanup()
        }
    }

    /// Async variant for callers that need deterministic memory
    /// reclamation before proceeding with another large model load.
    func unloadAndWaitForCleanup() async {
        let coreAIInflight = coreAIGenerateTask
        CoreAIInferenceService.shared.cancel()
        coreAIInflight?.cancel()
        if let coreAIInflight { _ = await coreAIInflight.value }
        await CoreAIInferenceService.shared.unload()
        if Metal4LFM3Coordinator.shared.hasActiveWork {
            await Metal4LFM3Coordinator.shared.unloadAndWaitForCleanup()
        }
        let footprintBefore = MemoryAdvisor.physFootprint
        let headroomBefore = MemoryAdvisor.availableMemoryForModel
        // A runtime the Lens still holds frees nothing; skip the settle wait.
        let releasedGGUF = ggufModel != nil
            && ggufModel !== LlamaCppVLMService.shared.residentModel(for: activeModel.repoID)
        Diagnostics.shared.breadcrumb(
            "assistant unload begin · gguf=\(releasedGGUF) · footprint=\(footprintBefore) · headroom=\(headroomBefore)",
            category: "assistant"
        )
        let inflight = generateTask
        let inflightGGUFLoad = ggufLoadTask
        let inflightGGUFPrewarm = ggufPrewarmTask
        activeLoadID = nil
        generateTask = nil
        ggufLoadTask = nil
        ggufPrewarmTask = nil
        inflight?.cancel()
        inflightGGUFLoad?.cancel()
        inflightGGUFPrewarm?.cancel()
        ggufModel?.cancelCurrent()
        if let inflight {
            _ = await inflight.value
        }
        if let inflightGGUFPrewarm {
            await inflightGGUFPrewarm.value
        }
        if let inflightGGUFLoad {
            _ = try? await inflightGGUFLoad.value
        }
        // Release runtime ownership only after the cancelled generation has
        // completely unwound. This ordering is required for both MLX Metal
        // command buffers and llama.cpp's native decode context.
        ggufModel = nil
        container = nil
        loadedModelID = nil
        containerSupportsVision = false
        containerVLMCapabilities = nil
        await MLXGenerationGate.shared.clearCacheWhenIdle()
        autoreleasepool { }

        // llama.cpp/Metal can retire residency-set allocations shortly after
        // the Swift owner is released. Give that accounting time to settle
        // before another multi-GB runtime starts allocating.
        if releasedGGUF {
            var previous = MemoryAdvisor.physFootprint
            var stableSamples = 0
            for _ in 0..<25 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                autoreleasepool { }
                let current = MemoryAdvisor.physFootprint
                if abs(current - previous) < 64 * 1_024 * 1_024 {
                    stableSamples += 1
                    if stableSamples >= 3 { break }
                } else {
                    stableSamples = 0
                }
                previous = current
            }
        }
        Diagnostics.shared.breadcrumb(
            "assistant unload complete · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
            category: "assistant"
        )
        state = .unloaded
        refreshVisionChatCapability()
    }

    /// Syncs `activeModel` with `AppSettings.shared.assistantModelID` when no
    /// model is actively loading, resident, or generating — so changing the
    /// default in Models takes effect immediately on the next Chat load.
    func syncDefaultSelectionFromSettings() {
        if ApplePrivateCloud.isSupportedOnCurrentOS,
           AppSettings.shared.assistantModelID == ApplePrivateCloud.modelID {
            return
        }
        let defaultModel = AssistantModelCatalog.currentSelection()
        isActiveModelConversationScoped = false
        if activeExecutionLocation == .applePrivateCloud {
            activeExecutionLocation = .localDownloaded
        }
        guard activeModel.id != defaultModel.id else { return }
        switch state {
        case .unloaded:
            activeModel = defaultModel
        case .failed:
            activeModel = defaultModel
            state = .unloaded
        case .loading, .ready, .generating:
            break
        }
    }

    // MARK: - Switch model

    /// Hot-swap the active model. Conversation-level switches leave the
    /// user's saved default unchanged; settings/model-management callers can
    /// opt into making the choice the default. No-op when already active.
    func switchTo(
        _ model: AssistantModel,
        persistAsDefault: Bool = true,
        allowDownload: Bool = true,
        scopedToConversation: Bool = false
    ) async {
        // MLX package loading is intentionally non-interruptible: invalidating
        // activeLoadID only prevents a late result from publishing; it does
        // not stop the loader from allocating the model. Starting a switch
        // while that work is active used to let a stale multi-GB load continue
        // behind the newly selected model and made background cleanup wait on
        // it. Keep the current selection stable until the load completes.
        if case .loading = state {
            ToastCenter.shared.info(
                "Model still loading",
                detail: "Wait for the current load to finish before choosing another model."
            )
            return
        }
        guard !isTransitioning else {
            ToastCenter.shared.info("Model already loading",
                                     detail: "Please wait for the current load to finish.")
            return
        }
        // Claim the latch synchronously, before the first suspension point,
        // so two concurrent switches can't both pass the guard and then
        // interleave unload/load across the awaits below.
        isTransitioning = true
        defer { isTransitioning = false }
        if activeExecutionLocation == .applePrivateCloud {
            let pccInflight = pccGenerateTask
            stopGeneration()
            if let pccInflight {
                _ = await pccInflight.value
            }
            activeExecutionLocation = .localDownloaded
            applePrivateCloudGenerationState = .idle
        }
        let hasLoadedModel = model.runtime == .coreAI
            ? CoreAIInferenceService.shared.isLoaded(as: model.id)
            : (loadedModelID == model.id && (model.runtime == .llamaCpp
                ? hasGGUFRuntime
                : resolvedMLXContainer != nil))
        if model.id == activeModel.id, hasLoadedModel {
            if persistAsDefault {
                AppSettings.shared.hasPickedAssistantModel = true
                AppSettings.shared.assistantModelID = model.id
            }
            if !scopedToConversation || persistAsDefault {
                isActiveModelConversationScoped = false
            }
            return
        }
        if let compatibility = model.platformCompatibility,
           !compatibility.supportsCurrentPlatform {
            ToastCenter.shared.error("Can't load \(model.displayName)",
                                     detail: compatibility.detail)
            return
        }

        if persistAsDefault {
            // Persist only explicit default choices. A conversation switch
            // must not silently replace what future chats use.
            AppSettings.shared.hasPickedAssistantModel = true
            AppSettings.shared.assistantModelID = model.id
        }
        isActiveModelConversationScoped = !persistAsDefault && scopedToConversation
        activeModel = model

        // Unload any active LoRA adapter when switching models.
        LoRAAdapterStore.shared.activeAdapterID = nil
        LoRAAdapterStore.shared.activeAdapterIDs = []

        // Fully reclaim the previous model's memory BEFORE loading the next
        // one. `unload()` returns immediately and (when a generate is still
        // in flight) defers `mlxClearCache()` to a detached task, so the old
        // weights + Metal buffers are still resident when `load()`'s memory
        // gate reads `os_proc_available_memory()`. That mismatch is the
        // "switch to a bigger model → 'only 2.0 GB available to the app'"
        // failure: the gate counts the model we're about to free. Awaiting the
        // synchronous-cleanup variant drains the in-flight task, frees the
        // GPU cache, and lets the per-process headroom recover first.
        await unloadAndWaitForCleanup()
        ToastCenter.shared.info("Loading \(model.displayName)…")
        // The caller supplied an explicit model. Conversation-level switches
        // intentionally do not persist that choice as the default, so a
        // settings reselect here would immediately replace `model` with the
        // saved default before loading it.
        await load(allowStorageFallback: allowDownload, reselectFromSettings: false, allowDownload: allowDownload)
    }

    /// Loads a small model for a one-shot background analysis without changing
    /// the user's persisted assistant choice. The caller must finish with
    /// `finishTemporaryAnalysis(restoring:)` so the temporary weights are
    /// reclaimed and the picker returns to the original selection unloaded.
    func prepareTemporaryAnalysisModel(_ model: AssistantModel) async -> AssistantModel? {
        let maximumSafeFootprint: Int64 = 1_600_000_000
        guard model.runtime == .mlx,
              model.approxRAMBytes <= maximumSafeFootprint,
              model.platformCompatibility?.supportsCurrentPlatform ?? true else {
            return nil
        }

        let original = activeModel
        await unloadAndWaitForCleanup()
        activeModel = model
        await load(allowStorageFallback: false, reselectFromSettings: false)
        guard case .ready = state else {
            activeModel = original
            return nil
        }
        return original
    }

    /// Reclaims a temporary analysis model and restores the user's assistant
    /// identity without reloading its weights. The next normal chat send keeps
    /// the existing lazy-load behavior.
    func finishTemporaryAnalysis(restoring model: AssistantModel) async {
        await unloadAndWaitForCleanup()
        activeModel = model
        state = .unloaded
    }

    /// Restore `model` as the active selection WITHOUT loading it.
    /// Voice-mode teardown uses this: ending a conversation shouldn't
    /// eagerly pull a multi-GB chat model back into memory just to put
    /// the picker back — generate()'s lazy-load path brings the model
    /// up on the next send instead.
    func adoptSelectionWithoutLoading(_ model: AssistantModel) async {
        activeModel = model
        await unloadAndWaitForCleanup()
    }

    // MARK: - LoRA Adapter Support (Feature #9)

    /// Whether a LoRA adapter is currently loaded alongside the base model.
    private(set) var loadedLoRAID: String? = nil

    /// Load a LoRA adapter onto the currently active base model.
    /// MLX must support LoRA loading via the adapter path.
    /// NOTE: LoRA support in mlx-swift is experimental. This method
    /// attempts to load adapter weights and gracefully falls back
    /// if the API is unavailable.
    func loadLoRA(adapterID: String) async {
        guard let adapter = LoRAAdapterStore.shared.adapter(for: adapterID) else {
            ToastCenter.shared.error("LoRA not found", detail: "Adapter \(adapterID) is not in the catalog.")
            return
        }
        guard adapter.baseModelID == activeModel.id || adapter.baseModelID.isEmpty else {
            ToastCenter.shared.error("Incompatible LoRA",
                                     detail: "\(adapter.name) targets \(adapter.baseModelID), but \(activeModel.displayName) is loaded.")
            return
        }
        guard case .ready = state, resolvedMLXContainer != nil else {
            ToastCenter.shared.error("No model loaded", detail: "Load a base model before attaching a LoRA.")
            return
        }

        // Determine adapter path: local > HF cache > repo download.
        let adapterPath: URL?
        if let local = adapter.localPath {
            adapterPath = URL(fileURLWithPath: local)
        } else if let repoID = adapter.repoID {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dashed = repoID.replacingOccurrences(of: "/", with: "--")
            adapterPath = docs.appendingPathComponent("huggingface/hub/models--\(dashed)")
        } else {
            adapterPath = nil
        }

        guard let path = adapterPath, FileManager.default.fileExists(atPath: path.path) else {
            ToastCenter.shared.error("LoRA weights missing",
                                     detail: "Download the adapter before loading it.")
            return
        }

        // LoRA support in mlx-swift is evolving. Attempt the load;
        // if the API isn't available yet, surface a clear message.
        // The container's LoRA methods will be available once
        // mlx-swift exposes them in a future release.
        ToastCenter.shared.info(
            "LoRA support coming soon",
            detail: "\(adapter.name) adapter weights found at \(path.lastPathComponent). Full LoRA loading will be available in a future mlx-swift update."
        )
    }

    /// Unload the currently active LoRA adapter, restoring the base model.
    func unloadLoRA() async {
        guard loadedLoRAID != nil else { return }
        loadedLoRAID = nil
        LoRAAdapterStore.shared.activeAdapterID = nil
        LoRAAdapterStore.shared.activeAdapterIDs = []
        ToastCenter.shared.info("LoRA removed")
    }
}

// MARK: - VisionRoutingPolicy live inventory

extension VisionRoutingPolicy {
    /// Builds the live list of runnable on-device vision candidates from the
    /// user's Lens selection, installed catalog VLMs, discovered GGUF+mmproj
    /// folders, and (as last-resort fallback) bundled SmolVLM2.
    @MainActor
    static func installedCandidates(
        includeFastVLMDefault: Bool
    ) -> [VisionCandidate] {
        let catalog = ModelDownloadCenter.shared.models
        let storedSelection = AppSettings.shared.cameraVisualModelID
        let selectionID = LocalModelRegistry.storedVisionSelectionID(storedSelection)
        let bundledID = BundledVLMInstaller.bundledRepoID
        var candidates: [VisionCandidate] = []

        func makeCandidate(
            repoID: String,
            runtime: ModelRuntime
        ) -> VisionCandidate? {
            guard !repoID.isEmpty, ConsumerModelPolicy.allows(repoID: repoID) else {
                return nil
            }
            let isBundled = repoID.caseInsensitiveCompare(bundledID) == .orderedSame
            let isSelected = !LocalModelRegistry.isDefaultVisionSelection(selectionID)
                && repoID.caseInsensitiveCompare(selectionID) == .orderedSame

            let requiredBytes: UInt64
            let isCompatible: Bool
            switch runtime {
            case .llamaCpp:
                let estimated = LlamaCppVLMService.estimatedWeightBytes(repoID: repoID)
                let peak = UInt64(Double(estimated) * MemoryAdvisor.loadSpikeMultiplier)
                requiredBytes = peak + UInt64(MemoryAdvisor.loadHeadroomReserve)
                isCompatible = true
            case .mlx:
                let staged = LensInferenceLoop.stagedDirectory(for: repoID)
                requiredBytes = LensInferenceLoop.requiredVisionLoadBytes(
                    repoID: repoID,
                    stagedDirectory: staged
                )
                let caps = VLMCapabilities.load(
                    modelDirectory: staged ?? URL(fileURLWithPath: "/"),
                    repoID: repoID
                )
                isCompatible = caps.isLensPipelineCompatible
            case .coreAI:
                return nil
            }
            return VisionCandidate(
                repoID: repoID,
                runtime: runtime,
                requiredBytes: requiredBytes,
                isBundledFallback: isBundled,
                isSelectedLensModel: isSelected,
                isFastVLMDefault: false,
                isMLXVLMCompatible: isCompatible
            )
        }

        // 1. User's stored Lens selection (if installed and runnable).
        if !LocalModelRegistry.isDefaultVisionSelection(selectionID) {
            let descriptor = LocalModelRegistry.visualDescriptor(
                forStoredSelectionID: storedSelection,
                catalog: catalog
            )
            let runtime = LocalModelRegistry.visionRuntime(
                forStoredSelectionID: storedSelection,
                catalog: catalog
            )
            let isInstalled: Bool = {
                switch runtime {
                case .llamaCpp:
                    return LlamaCppVLMService.stagedDirectory(for: descriptor.repoID) != nil
                case .mlx:
                    if let model = catalog.first(where: {
                        $0.id.caseInsensitiveCompare(descriptor.repoID) == .orderedSame
                            || $0.sourceRepoID.caseInsensitiveCompare(descriptor.repoID) == .orderedSame
                    }) {
                        return VisualModelInstallStatus.runStatus(for: model).isReady
                    }
                    return LensInferenceLoop.stagedDirectory(for: descriptor.repoID) != nil
                case .coreAI:
                    return false
                }
            }()
            if isInstalled, let candidate = makeCandidate(repoID: descriptor.repoID, runtime: runtime) {
                candidates.append(candidate)
            }
        }

        // 2. Installed catalog VLMs (Qwen3-VL, LFM3-VL, LFM3-Omni, Gemma 3, etc.).
        for model in catalog where model.supportsCategory(.vlm) && !model.isRequired {
            guard VisualModelInstallStatus.runStatus(for: model).isReady else { continue }
            let runtime: ModelRuntime
            switch VisualModelInstallStatus.backend(for: model) {
            case .gguf:    runtime = .llamaCpp
            case .mlx:     runtime = .mlx
            case .fastVLM: continue
            }
            if let candidate = makeCandidate(repoID: model.sourceRepoID, runtime: runtime) {
                candidates.append(candidate)
            }
        }

        // 3. Imported/copied GGUF+mmproj pairs discovered directly on disk.
        for discovered in LlamaCppVLMService.discoveredGGUFVLMDirectories() {
            guard !LocalModelRegistry.isAudioOnlyGGUF(repoID: discovered.repoID) else { continue }
            if let candidate = makeCandidate(repoID: discovered.repoID, runtime: .llamaCpp) {
                candidates.append(candidate)
            }
        }

        // 4. Bundled SmolVLM2 (last-resort VLM fallback).
        if BundledVLMInstaller.isInstalled
            || LlamaCppVLMService.stagedDirectory(for: bundledID) != nil,
           let candidate = makeCandidate(repoID: bundledID, runtime: .llamaCpp) {
            candidates.append(candidate)
        }

        // 5. Built-in FastVLM default (when opted in and requested).
        if includeFastVLMDefault && AppSettings.shared.fastVLMEnabled {
            candidates.append(VisionCandidate(
                repoID: LocalModelRegistry.defaultVisionSelectionID,
                runtime: .mlx,
                requiredBytes: 0,
                isBundledFallback: false,
                isSelectedLensModel: LocalModelRegistry.isDefaultVisionSelection(selectionID),
                isFastVLMDefault: true,
                isMLXVLMCompatible: true
            ))
        }

        return candidates
    }
}
