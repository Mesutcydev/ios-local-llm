import Foundation
import os

// MARK: - Metal4LFM3Coordinator
//
// Clean-room, public-API-only lifecycle, safety, residency, and multi-turn chat
// coordinator for an optional Metal 4 LFM3 backend.
//
// Invariants (matching ARCHITECTURE.md):
//  1. Zero private APIs — no `IOHIDEventSystemClient`, no PMU die sensors, no
//     private framework `dlopen`. Thermal and memory gating use public
//     `ProcessInfo.thermalState`, `DeviceSafetyMonitor`, `MemoryAdvisor`,
//     `ModelResidency`, and `LifecycleController` exclusively.
//  2. Deterministic fallback — any unsupported chip (< Apple10), older OS
//     (< iOS/macOS 27.0), simulator, missing backend provider, incompatible
//     GGUF, packing failure, or load failure returns `.fallbackToLlamaCpp` so
//     OnDevice LLM continues seamlessly on `llama.cpp`.
//  3. Coordinated residency — cancels background prefetch on start, records
//     `MemoryAdvisor` peak probes, drains in-flight work before unload, and
//     tears down cleanly on `.background` and critical memory pressure.

@MainActor
final class Metal4LFM3Coordinator: ObservableObject {

    static let shared = Metal4LFM3Coordinator()

    // MARK: - Public-API Safety Environment (injectable for unit tests)

    struct SafetyEnvironment: Sendable {
        let thermalState: @Sendable () -> ProcessInfo.ThermalState
        let stopReason: @MainActor () -> DeviceSafetyMonitor.StopReason?
        let recommendedMaxTokens: @MainActor () -> Int
        let safetyBlocker: @MainActor (_ modelID: String, _ allowTightFit: Bool) -> String?
        let availableMemoryBytes: @Sendable () -> Int64
        let pressureCooldownRemaining: @MainActor () -> TimeInterval?
        let beginPeakProbe: @Sendable (_ modelID: String) -> MemoryAdvisor.PeakProbe
        let recordPeak: @Sendable (_ probe: MemoryAdvisor.PeakProbe) -> Void
        let cancelPrefetch: @MainActor () -> Void
        let schedulePrefetch: @MainActor () -> Void

        static var live: SafetyEnvironment {
            SafetyEnvironment(
                thermalState: { ProcessInfo.processInfo.thermalState },
                stopReason: { DeviceSafetyMonitor.shared.stopReason },
                recommendedMaxTokens: { DeviceSafetyMonitor.shared.recommendedMaxTokens },
                safetyBlocker: { modelID, allowTightFit in
                    MemoryAdvisor.safetyBlocker(
                        for: modelID,
                        allowTightFit: allowTightFit,
                        runtime: .llamaCpp
                    )
                },
                availableMemoryBytes: { MemoryAdvisor.availableMemoryForModel },
                pressureCooldownRemaining: { MemoryAdvisor.pressureCooldownRemaining },
                beginPeakProbe: { MemoryAdvisor.beginPeakProbe(modelID: $0) },
                recordPeak: { MemoryAdvisor.recordPeak(since: $0) },
                cancelPrefetch: { ModelResidency.shared.cancelPrefetch() },
                schedulePrefetch: { ModelResidency.shared.schedulePrefetch(currentTab: .assistant) }
            )
        }
    }

    // MARK: - Chat Turn Request / Result

    struct ParsedToolCall: Equatable, Sendable {
        let name: String
        let argumentsJSON: String

        init(name: String, argumentsJSON: String) {
            self.name = name
            self.argumentsJSON = argumentsJSON
        }

        init(from call: LFM3ToolCodec.Call) {
            self.name = call.name
            if let data = try? JSONSerialization.data(
                withJSONObject: call.arguments,
                options: [.sortedKeys]
            ) {
                self.argumentsJSON = String(decoding: data, as: UTF8.self)
            } else {
                self.argumentsJSON = "{}"
            }
        }
    }

    struct ChatTurnRequest: Sendable {
        let messages: [ChatMessage]
        let template: ChatTemplate
        let enableThinking: Bool
        let leaveLastAssistantOpen: Bool
        let inputBudgetTokens: Int?
        let sampler: Metal4SamplingConfig
        let reuseContext: Bool
        let parseLFM3ToolCalls: Bool
        let availableTools: [LocalAPIToolDefinition]

        init(
            messages: [ChatMessage],
            template: ChatTemplate = .lfm3,
            enableThinking: Bool = false,
            leaveLastAssistantOpen: Bool = false,
            inputBudgetTokens: Int? = nil,
            sampler: Metal4SamplingConfig = Metal4SamplingConfig(),
            reuseContext: Bool = true,
            parseLFM3ToolCalls: Bool = true,
            availableTools: [LocalAPIToolDefinition] = []
        ) {
            self.messages = messages
            self.template = template
            self.enableThinking = enableThinking
            self.leaveLastAssistantOpen = leaveLastAssistantOpen
            self.inputBudgetTokens = inputBudgetTokens
            self.sampler = sampler
            self.reuseContext = reuseContext
            self.parseLFM3ToolCalls = parseLFM3ToolCalls
            self.availableTools = availableTools
        }
    }

    struct ChatTurnResult: Equatable, Sendable {
        let text: String
        let generatedTokenIDs: [Int32]
        let toolCalls: [ParsedToolCall]
        let stats: Metal4GenerationStats
        let wasCancelled: Bool
        let stoppedForThermalCritical: Bool
    }

    enum PrepareOutcome: Sendable {
        case metal4Ready(backendID: String, artifacts: Metal4PackedArtifacts)
        case fallbackToLlamaCpp(reason: LFM3BackendRoute.FallbackReason)
        case refusedForSafety(String)

        var usesMetal4: Bool {
            if case .metal4Ready = self { return true }
            return false
        }
    }

    enum CoordinatorError: Error, Equatable {
        case noResidentSession
        case generationInProgress
        case refusedForSafety(String)
        case promptTooLong(Int)
        case cancelled

        func diagnosticText() -> String {
            switch self {
            case .noResidentSession:
                return "No Metal 4 session is currently loaded."
            case .generationInProgress:
                return "Another Metal 4 load or generation is already in progress."
            case let .refusedForSafety(reason):
                return reason
            case let .promptTooLong(count):
                return "Prompt (\(count) tokens) exceeds the active Metal 4 context window."
            case .cancelled:
                return "Generation was cancelled."
            }
        }

        /// True when the engine itself is unusable for the rest of this launch.
        /// Transient conditions (another turn in flight, a refused safety gate,
        /// an over-long prompt, a cancel) leave the engine enabled so the next
        /// message can retry it; a lost session means the worker is gone.
        var disablesEngineForLaunch: Bool {
            switch self {
            case .noResidentSession:
                return true
            case .cancelled, .generationInProgress, .refusedForSafety, .promptTooLong:
                return false
            }
        }
    }

    // MARK: - State

    @Published private(set) var isLoaded = false
    @Published private(set) var activeModelID: String?
    @Published private(set) var activeBackendID: String?
    @Published private(set) var lastFallbackReason: LFM3BackendRoute.FallbackReason?

    private let safety: SafetyEnvironment
    private let weightCache: Metal4PackedWeightCache
    private let capabilityProbe: @Sendable (Bool) -> Metal4AcceleratorCapability.Snapshot
    private let providerLookup: @Sendable () -> Metal4LFM3BackendProvider?

    private var session: Metal4LFM3EngineSession?
    private var prefixCache = Metal4PrefixCacheController()
    private var peakProbe: MemoryAdvisor.PeakProbe?
    private var pendingSessionCacheClear = false

    /// Monotonic epoch bumped on every load/unload transition so stale loads
    /// that finish after an unload or superseding load are closed and discarded.
    private var lifecycleEpoch: UInt64 = 0
    private var activeLoadID: UUID?
    private var activeCancellation: Metal4CancellationToken?
    private var activeLoadTask: Task<PrepareOutcome, Never>?
    private var activeGenerateTask: Task<ChatTurnResult, Error>?

    var hasResidentSession: Bool { session != nil }
    var residentContextSize: Int? { session?.contextSize }
    var hasActiveWork: Bool { session != nil || activeLoadTask != nil || activeGenerateTask != nil }
    var cachedPrefixTokenCount: Int { prefixCache.cachedSequence.count }
    var savedCheckpointCount: Int { prefixCache.checkpoints.count }

    convenience init() {
        self.init(
            safety: .live,
            weightCache: Metal4PackedWeightCache(),
            capabilityProbe: { hasLib in
                Metal4AcceleratorCapability.probe(hasCompiledMetal4Library: hasLib)
            },
            providerLookup: { Metal4LFM3BackendRegistry.shared.currentProvider }
        )
    }

    init(
        safety: SafetyEnvironment,
        weightCache: Metal4PackedWeightCache = Metal4PackedWeightCache(),
        capabilityProbe: @escaping @Sendable (Bool) -> Metal4AcceleratorCapability.Snapshot,
        providerLookup: @escaping @Sendable () -> Metal4LFM3BackendProvider?
    ) {
        self.safety = safety
        self.weightCache = weightCache
        self.capabilityProbe = capabilityProbe
        self.providerLookup = providerLookup
    }

    // MARK: - Public-API Safety Admission

    /// Evaluates public thermal, memory-pressure, cooldown, and per-process
    /// headroom gates before heavy packing or model allocation begins.
    func evaluateSafetyAdmission(
        modelID: String,
        estimatedResidentBytes: Int64? = nil,
        allowTightFit: Bool = false
    ) -> String? {
        if safety.thermalState() == .critical {
            return DeviceSafetyMonitor.StopReason.thermal.detail
        }
        if let stopReason = safety.stopReason() {
            return stopReason.detail
        }
        if let remaining = safety.pressureCooldownRemaining() {
            let avail = safety.availableMemoryBytes()
            let needed = (estimatedResidentBytes ?? MemoryAdvisor.unknownFootprintFloor)
                + MemoryAdvisor.loadHeadroomReserve
            if avail < needed {
                let secs = max(1, Int(remaining.rounded(.up)))
                return "iOS recently reported memory pressure. Wait ~\(secs)s before loading."
            }
        }
        if let blocker = safety.safetyBlocker(modelID, allowTightFit) {
            return blocker
        }
        if let estimatedResidentBytes, estimatedResidentBytes > 0 {
            let reserve = allowTightFit
                ? MemoryAdvisor.edgeHeadroomReserve
                : MemoryAdvisor.loadHeadroomReserve
            let needed = MemoryAdvisor.requiredLoadMemory(
                footprint: estimatedResidentBytes,
                reserve: reserve
            )
            let avail = safety.availableMemoryBytes()
            if avail > 0 && avail < needed {
                return String(
                    format: "Not enough memory for Metal 4 backend (~%.1f GB needed, ~%.1f GB available).",
                    Double(needed) / 1_000_000_000,
                    Double(avail) / 1_000_000_000
                )
            }
        }
        return nil
    }

    // MARK: - Capability Probe & Routing (Non-Mutating)

    /// Fast, side-effect-free route evaluation for diagnostics or pre-load routing.
    func previewRoute(
        modelArchitecture: String?,
        primaryQuantization: String?,
        isMetal4Enabled: Bool = true
    ) -> LFM3BackendRoute {
        let provider = providerLookup()
        let hasLib = provider?.isMetal4LibraryAvailable() ?? false
        let cap = capabilityProbe(hasLib)
        return LFM3BackendRoutingPolicy.resolve(
            capability: cap,
            providerID: provider?.identifier,
            supportedArchitectures: provider?.supportedArchitectures ?? LFM3BackendRoutingPolicy.eligibleArchitectures,
            supportedQuantizations: provider?.supportedQuantizations ?? LFM3BackendRoutingPolicy.eligibleQuantizations,
            modelArchitecture: modelArchitecture,
            primaryQuantization: primaryQuantization,
            isMetal4Enabled: isMetal4Enabled
        )
    }

    // MARK: - Prepare / Load with Deterministic Fallback to llama.cpp

    /// Attempts to prepare packed weights (reusing pre-packed `.bin` files or
    /// converting GGUF -> `.bin` atomically on device) and open the Metal 4
    /// backend session. Any hardware/OS/provider/format/pack/load incompatibility
    /// returns `.fallbackToLlamaCpp` cleanly so the caller proceeds on `llama.cpp`.
    func prepareOrFallback(
        request: Metal4SessionOpenRequest,
        allowTightFit: Bool = false,
        isMetal4Enabled: Bool = true,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async -> PrepareOutcome {
        let provider = providerLookup()
        let hasLib = provider?.isMetal4LibraryAvailable() ?? false
        let capability = capabilityProbe(hasLib)

        // 1. Cheap environment-only gate (policy, simulator, OS 27.0+, Apple10,
        //    provider, metallib) BEFORE touching disk or unloading prior state.
        let envRoute = LFM3BackendRoutingPolicy.resolveEnvironment(
            capability: capability,
            providerID: provider?.identifier,
            isMetal4Enabled: isMetal4Enabled
        )
        if case let .llamaCppFallback(reason) = envRoute {
            lastFallbackReason = reason
            return .fallbackToLlamaCpp(reason: reason)
        }
        guard let provider else {
            lastFallbackReason = .noRegisteredProvider
            return .fallbackToLlamaCpp(reason: .noRegisteredProvider)
        }

        // 2. Refuse immediately on critical thermal or sustained memory pressure
        //    before doing any teardown or disk I/O.
        if safety.thermalState() == .critical {
            let reason = DeviceSafetyMonitor.StopReason.thermal.detail
            lastFallbackReason = .unsafeDeviceState(reason)
            return .refusedForSafety(reason)
        }
        if let stopReason = safety.stopReason() {
            lastFallbackReason = .unsafeDeviceState(stopReason.detail)
            return .refusedForSafety(stopReason.detail)
        }

        // 3. Single-resident invariant: drain and release any prior Metal 4 work
        //    BEFORE measuring live memory headroom so switching models doesn't
        //    double-count the old session's footprint.
        if hasActiveWork {
            await unloadAndWaitForCleanup()
        }

        // 4. Estimate resident footprint from source GGUF sizes (1.3x working set
        //    overhead, matching MemoryAdvisor.workingSetOverhead) and run full
        //    public-API memory & cooldown admission.
        let estimatedBytes = Self.estimatedResidentBytes(for: request)
        if let safetyRefusal = evaluateSafetyAdmission(
            modelID: request.modelID,
            estimatedResidentBytes: estimatedBytes,
            allowTightFit: allowTightFit
        ) {
            lastFallbackReason = .unsafeDeviceState(safetyRefusal)
            return .refusedForSafety(safetyRefusal)
        }

        // Stop speculative background prefetch so disk & GPU bandwidth go to this load.
        safety.cancelPrefetch()

        lifecycleEpoch &+= 1
        let loadEpoch = lifecycleEpoch
        let loadID = UUID()
        activeLoadID = loadID
        let token = Metal4CancellationToken()
        activeCancellation = token
        let loadPeakProbe = safety.beginPeakProbe(request.modelID)
        let cache = self.weightCache

        let loadTask = Task.detached(priority: .userInitiated) { () -> (PrepareOutcome, Metal4LFM3EngineSession?) in
            do {
                try token.throwIfCancelled()

                // Inspect the target GGUF header (streaming, low RAM) to verify
                // actual architecture & dominant matrix quantization.
                let summary = try GGUFStructureInspector.inspect(
                    url: request.targetGGUF,
                    cancellation: token
                )
                let verifiedRoute = LFM3BackendRoutingPolicy.resolve(
                    capability: capability,
                    providerID: provider.identifier,
                    supportedArchitectures: provider.supportedArchitectures,
                    supportedQuantizations: provider.supportedQuantizations,
                    modelArchitecture: summary.architecture,
                    primaryQuantization: summary.dominantMatrixQuantization,
                    isMetal4Enabled: isMetal4Enabled
                )
                if case let .llamaCppFallback(reason) = verifiedRoute {
                    return (.fallbackToLlamaCpp(reason: reason), nil)
                }

                // Discover valid pre-packed `.bin` or convert GGUF -> `.bin` atomically.
                let artifacts: Metal4PackedArtifacts
                do {
                    artifacts = try cache.prepareArtifacts(
                        modelDirectory: request.modelDirectory,
                        targetGGUF: request.targetGGUF,
                        draftGGUF: request.draftGGUF,
                        visionGGUF: request.visionGGUF,
                        layout: provider.packingLayout,
                        cancellation: token
                    ) { fraction in
                        onProgress(fraction * 0.65)
                    }
                } catch is CancellationError {
                    return (.fallbackToLlamaCpp(reason: .weightPackingFailed("cancelled")), nil)
                } catch {
                    let detail = (error as? Metal4WeightPackerError)?.diagnosticText()
                        ?? (error as? GGUFInspectorError)?.diagnosticText()
                        ?? error.localizedDescription
                    return (.fallbackToLlamaCpp(reason: .weightPackingFailed(detail)), nil)
                }

                try token.throwIfCancelled()

                // Open the Metal 4 session over the prepared artifacts.
                let opened: Metal4LFM3EngineSession
                do {
                    opened = try provider.openSession(
                        artifacts: artifacts,
                        request: request,
                        cancellation: token
                    ) { fraction in
                        onProgress(0.65 + min(1.0, max(0.0, fraction)) * 0.35)
                    }
                } catch is CancellationError {
                    return (.fallbackToLlamaCpp(reason: .backendLoadFailed("cancelled")), nil)
                } catch {
                    let detail = (error as? Metal4WeightPackerError)?.diagnosticText()
                        ?? (error as? GGUFInspectorError)?.diagnosticText()
                        ?? error.localizedDescription
                    return (.fallbackToLlamaCpp(reason: .backendLoadFailed(detail)), nil)
                }

                try token.throwIfCancelled()
                onProgress(1.0)
                return (.metal4Ready(backendID: opened.backendIdentifier, artifacts: artifacts), opened)
            } catch is CancellationError {
                return (.fallbackToLlamaCpp(reason: .backendLoadFailed("cancelled")), nil)
            } catch {
                let detail = (error as? Metal4WeightPackerError)?.diagnosticText()
                    ?? (error as? GGUFInspectorError)?.diagnosticText()
                    ?? error.localizedDescription
                return (.fallbackToLlamaCpp(reason: .backendLoadFailed(detail)), nil)
            }
        }

        let wrapperTask = Task { () -> PrepareOutcome in
            let (outcome, openedSession) = await loadTask.value
            // Discard any session that completed after a cancel, unload, or
            // superseding load so we never leak or stack two GPU runtimes.
            guard !token.isCancelled,
                  self.lifecycleEpoch == loadEpoch,
                  self.activeLoadID == loadID else {
                openedSession?.close()
                return .fallbackToLlamaCpp(reason: .backendLoadFailed("cancelled"))
            }
            if let openedSession, case .metal4Ready = outcome {
                self.session = openedSession
                self.activeModelID = request.modelID
                self.activeBackendID = openedSession.backendIdentifier
                self.isLoaded = true
                self.lastFallbackReason = nil
                self.pendingSessionCacheClear = false
                self.prefixCache.invalidate()
                self.peakProbe = loadPeakProbe
                self.safety.recordPeak(loadPeakProbe)
                self.safety.schedulePrefetch()
                Diagnostics.shared.breadcrumb(
                    "Metal4 backend loaded · id=\(openedSession.backendIdentifier) · context=\(openedSession.contextSize) · draft=\(openedSession.usesSpeculativeDrafter)",
                    category: "assistant"
                )
            } else {
                openedSession?.close()
                if case let .fallbackToLlamaCpp(reason) = outcome {
                    self.lastFallbackReason = reason
                    Diagnostics.shared.breadcrumb(
                        "Metal4 backend falling back to llama.cpp · reason=\(reason.diagnosticCode)",
                        category: "assistant"
                    )
                }
            }
            return outcome
        }

        activeLoadTask = wrapperTask
        let result = await wrapperTask.value
        if activeLoadID == loadID {
            activeLoadID = nil
            activeLoadTask = nil
        }
        if activeCancellation === token {
            activeCancellation = nil
        }
        return result
    }

    private static func estimatedResidentBytes(for request: Metal4SessionOpenRequest) -> Int64? {
        let urls = [request.targetGGUF, request.draftGGUF, request.visionGGUF].compactMap { $0 }
        var rawBytes: Int64 = 0
        for url in urls {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value > 0 else { continue }
            let (sum, overflow) = rawBytes.addingReportingOverflow(size.int64Value)
            rawBytes = overflow ? Int64.max : sum
        }
        guard rawBytes > 0 else { return nil }
        // Attention caches: 32 KB per token over LFM3-1.7B's 11 attention layers
        // and the drafter's 5 (4 key/value heads of 128, fp16).
        let caches = Double(request.contextSize) * 32_768
        return Int64(min(Double(Int64.max), Double(rawBytes) * MemoryAdvisor.workingSetOverhead + caches))
    }

    // MARK: - Multi-Turn Chat Generation (Templates, Tools, Prefix Reuse, Thermal Guard)

    /// Formats a multi-turn conversation using `ChatTemplate` (including LFM3
    /// thinking cues and native tool definitions/responses), computes an exact
    /// incremental KV/ShortConv prefill plan via `Metal4PrefixCacheController`,
    /// monitors public `ProcessInfo.thermalState` for `.critical` aborts, and
    /// streams decoded tokens.
    func generateChatTurn(
        request: ChatTurnRequest,
        thermalEvents: AsyncStream<Void>? = nil,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> ChatTurnResult {
        guard let session else {
            throw CoordinatorError.noResidentSession
        }
        guard activeGenerateTask == nil, activeLoadTask == nil else {
            throw CoordinatorError.generationInProgress
        }

        if let stopReason = safety.stopReason() {
            throw CoordinatorError.refusedForSafety(stopReason.detail)
        }
        if safety.thermalState() == .critical {
            throw CoordinatorError.refusedForSafety(DeviceSafetyMonitor.StopReason.thermal.detail)
        }

        // Flush any deferred cache clear safely before starting a new turn.
        if pendingSessionCacheClear {
            session.clearPrefixCache()
            pendingSessionCacheClear = false
        }

        // Cancel speculative prefetch during active inference.
        safety.cancelPrefetch()

        // Apply public thermal token cap (`.serious` clamps gently, `.nominal`/`.fair` uncapped).
        let thermalCap = max(1, safety.recommendedMaxTokens())
        var effectiveSampler = request.sampler
        effectiveSampler.maxTokens = min(max(1, request.sampler.maxTokens), thermalCap)

        // Format prompt with OnDevice LLM's existing ChatTemplate (preserving LFM3
        // `<|startoftext|>`, `<think>`/`<think></think>`, and native tool formatting).
        let formattedPrompt = request.template.format(
            messages: request.messages,
            enableThinking: request.enableThinking,
            leaveLastAssistantOpen: request.leaveLastAssistantOpen,
            inputBudgetTokens: request.inputBudgetTokens
        )

        // Tokenize and clamp to the backend's context window using `GGUFPrefixCache`.
        let addSpecial = !formattedPrompt.hasPrefix("<|startoftext|>")
        var promptTokens = try session.tokenize(formattedPrompt, addSpecial: addSpecial)
        let promptLimit = GGUFPrefixCache.promptTokenLimit(
            contextSize: session.contextSize,
            maxTokens: effectiveSampler.maxTokens
        )
        if promptTokens.count > promptLimit {
            if promptLimit > 1, let first = promptTokens.first {
                promptTokens = [first] + promptTokens.suffix(promptLimit - 1)
            } else {
                promptTokens = Array(promptTokens.suffix(promptLimit))
            }
        }
        let availableOutput = session.contextSize - promptTokens.count - 1
        guard availableOutput > 0 else {
            throw CoordinatorError.promptTooLong(promptTokens.count)
        }
        effectiveSampler.maxTokens = min(effectiveSampler.maxTokens, availableOutput)

        // Compute multi-turn prefix reuse plan (strict append, partial rollback,
        // or recurrent checkpoint restore).
        let plan = prefixCache.makePlan(
            for: promptTokens,
            supportsPartialRollback: session.supportsPartialStateRollback,
            reuseContext: request.reuseContext
        )
        let checkpointsSnapshot = prefixCache.checkpoints

        let token = Metal4CancellationToken()
        activeCancellation = token
        let thermalAborted = OSAllocatedUnfairLock(initialState: false)
        let readThermal = safety.thermalState

        // Public-API live thermal guard (replaces any private die-sensor polling).
        let thermalGuardTask = Task { @MainActor in
            if let thermalEvents {
                try? await InferenceThermalGuard.monitor(
                    thermalEvents,
                    readState: readThermal
                ) {
                    thermalAborted.withLock { $0 = true }
                    token.cancel()
                }
            } else {
                let events = NotificationCenter.default.notifications(
                    named: ProcessInfo.thermalStateDidChangeNotification
                ).map { _ in () }
                try? await InferenceThermalGuard.monitor(
                    events,
                    readState: readThermal
                ) {
                    thermalAborted.withLock { $0 = true }
                    token.cancel()
                }
            }
        }

        let samplerSnapshot = effectiveSampler
        let finalPromptTokens = promptTokens
        let parseTools = request.parseLFM3ToolCalls
        let toolsSnapshot = request.availableTools
        let shouldCaptureCheckpoint = !session.supportsPartialStateRollback

        let runTask = Task.detached(priority: .userInitiated) { () throws -> (ChatTurnResult, [Metal4PrefixCheckpoint]) in
            defer { thermalGuardTask.cancel() }

            let bufferLock = OSAllocatedUnfairLock(initialState: "")
            do {
                let output = try session.runGeneration(
                    plan: plan,
                    checkpoints: checkpointsSnapshot,
                    sampler: samplerSnapshot,
                    cancellation: token
                ) { _, piece in
                    bufferLock.withLock { $0.append(piece) }
                    onToken(piece)
                }

                let fullText = bufferLock.withLock { $0 }
                let parsedTools: [ParsedToolCall] = {
                    guard parseTools else { return [] }
                    let activeTools = toolsSnapshot.isEmpty ? LFM3ToolCodec.localTools : toolsSnapshot
                    return LFM3ToolCodec.parse(fullText, tools: activeTools).map(ParsedToolCall.init(from:))
                }()

                let turnResult = ChatTurnResult(
                    text: fullText,
                    generatedTokenIDs: output.generatedTokens,
                    toolCalls: parsedTools,
                    stats: output.stats,
                    wasCancelled: false,
                    stoppedForThermalCritical: false
                )
                return (turnResult, output.capturedCheckpoints)
            } catch is CancellationError {
                let partial = bufferLock.withLock { $0 }
                let wasThermal = thermalAborted.withLock { $0 }
                let emptyStats = Metal4GenerationStats(
                    backendID: session.backendIdentifier,
                    promptTokens: finalPromptTokens.count,
                    reusedPrefixTokens: plan.reusedPrefixCount,
                    outputTokens: 0,
                    prefillMilliseconds: 0,
                    decodeMilliseconds: 0,
                    speculativeCycles: 0,
                    speculativeAccepted: 0,
                    hitTokenLimit: false
                )
                let cancelledResult = ChatTurnResult(
                    text: partial,
                    generatedTokenIDs: [],
                    toolCalls: [],
                    stats: emptyStats,
                    wasCancelled: true,
                    stoppedForThermalCritical: wasThermal
                )
                return (cancelledResult, [])
            }
        }

        let exposedTask = Task { () throws -> ChatTurnResult in
            try await runTask.value.0
        }
        activeGenerateTask = exposedTask
        defer {
            if activeGenerateTask == exposedTask {
                activeGenerateTask = nil
            }
            if activeCancellation === token {
                activeCancellation = nil
            }
            thermalGuardTask.cancel()
        }

        let result: ChatTurnResult
        let midTurnCheckpoints: [Metal4PrefixCheckpoint]
        do {
            (result, midTurnCheckpoints) = try await runTask.value
        } catch {
            // Backend failure can leave KV/ShortConv state half-written; reset
            // cleanly now that the worker task has unwound.
            prefixCache.invalidate()
            if self.session === session {
                session.clearPrefixCache()
                pendingSessionCacheClear = false
            }
            throw error
        }

        // The worker task has fully unwound; apply any deferred cache clear now.
        if result.wasCancelled || result.stoppedForThermalCritical || pendingSessionCacheClear {
            prefixCache.invalidate()
            if self.session === session {
                session.clearPrefixCache()
                pendingSessionCacheClear = false
            }
        } else if self.session === session {
            prefixCache.commitCompletedTurn(
                promptTokens: finalPromptTokens,
                generatedTokens: result.generatedTokenIDs
            )
            // Record any exact mid-prefill checkpoints the engine captured before
            // autoregressive decode mutated recurrent state, plus the live post-turn
            // state at the engine's actual current sequence position.
            if shouldCaptureCheckpoint {
                for ckpt in midTurnCheckpoints where prefixCache.cachedSequence.starts(with: ckpt.tokens) {
                    prefixCache.recordCheckpoint(ckpt)
                }
                let fullSeq = prefixCache.cachedSequence
                if !fullSeq.isEmpty,
                   let turnState = session.captureRecurrentCheckpoint(for: fullSeq) {
                    prefixCache.recordCheckpoint(
                        Metal4PrefixCheckpoint(tokens: fullSeq, stateData: turnState)
                    )
                }
            }
            if let peakProbe {
                safety.recordPeak(peakProbe)
            }
        }

        return result
    }

    // MARK: - Prefix Cache, Cooperative Cancellation & Background Cleanup

    /// Invalidates cached prefix tracking. Never touches the GPU session while a
    /// worker thread is inside `runGeneration`; defers `clearPrefixCache()` until
    /// generation unwinds to prevent GPU/buffer races.
    func invalidatePrefixCache() {
        prefixCache.invalidate()
        if activeGenerateTask == nil {
            session?.clearPrefixCache()
            pendingSessionCacheClear = false
        } else {
            pendingSessionCacheClear = true
        }
    }

    /// Signals cooperative cancellation immediately without blocking the main actor
    /// or touching the GPU session while the worker thread is still active.
    /// `keepingLoad` is for stopping a reply: while LFM3 loads, the token belongs
    /// to the load, and cancelling that would leave the model on llama.cpp.
    /// Leaving the app has to cancel the load too.
    func stopGeneration(keepingLoad: Bool = false) {
        if !(keepingLoad && activeLoadTask != nil) { activeCancellation?.cancel() }
        activeGenerateTask?.cancel()
        invalidatePrefixCache()
    }

    /// Cooperatively cancels active generation/loading and awaits full task unwind
    /// before GPU teardown (matching `LifecycleController`'s drain contract).
    func cancelAndDrainInference() async {
        let inflightGen = activeGenerateTask
        let inflightLoad = activeLoadTask
        activeCancellation?.cancel()
        inflightGen?.cancel()
        inflightLoad?.cancel()

        if let inflightGen {
            _ = try? await inflightGen.value
        }
        if let inflightLoad {
            _ = await inflightLoad.value
        }
        if activeGenerateTask == inflightGen {
            activeGenerateTask = nil
        }
        if activeLoadTask == inflightLoad {
            activeLoadTask = nil
        }
        if activeGenerateTask == nil && activeLoadTask == nil {
            activeCancellation = nil
        }
    }

    /// Non-blocking unload entry point for memory-pressure callbacks. Bumps the
    /// lifecycle epoch synchronously so an in-flight load cannot attach after this call.
    func unload() {
        lifecycleEpoch &+= 1
        activeLoadID = nil
        activeCancellation?.cancel()
        Task { @MainActor in
            await unloadAndWaitForCleanup()
        }
    }

    /// Deterministic drain-then-close teardown for backgrounding, model switch,
    /// and critical memory pressure.
    func unloadAndWaitForCleanup() async {
        lifecycleEpoch &+= 1
        activeLoadID = nil
        await cancelAndDrainInference()
        if let resident = session {
            resident.close()
            session = nil
        }
        pendingSessionCacheClear = false
        prefixCache.invalidate()
        peakProbe = nil
        activeModelID = nil
        activeBackendID = nil
        isLoaded = false
    }
}
