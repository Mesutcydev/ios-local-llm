import Foundation
import os

// MARK: - Sampling & Generation Types

struct Metal4SamplingConfig: Equatable, Sendable {
    var temperature: Float = 0.1
    var topK: Int = 50
    var topP: Float = 0.95
    var repetitionPenalty: Float = 1.1
    var seed: UInt32? = nil
    var maxTokens: Int = 2048
    /// Maximum speculative draft-tree nodes (e.g. 15 when DFlash2 is active; 0 disables speculation).
    var speculativeNodes: Int = 15

    var isGreedy: Bool {
        temperature <= 0 && repetitionPenalty <= 1.0
    }
}

struct Metal4GenerationStats: Equatable, Sendable {
    let backendID: String
    let promptTokens: Int
    let reusedPrefixTokens: Int
    let outputTokens: Int
    let prefillMilliseconds: Double
    let decodeMilliseconds: Double
    let speculativeCycles: Int
    let speculativeAccepted: Int
    let hitTokenLimit: Bool
    /// The GPU's share of `decodeMilliseconds` when drafting; the rest is waiting on the CPU.
    var gpuMilliseconds: Double = 0

    var tokensPerSecond: Double {
        guard outputTokens > 0, decodeMilliseconds > 0 else { return 0 }
        return Double(outputTokens) / (decodeMilliseconds / 1000.0)
    }
}

/// Joins streamed pieces into one update per `interval` (zero: sends each one). The chat lays out the
/// whole reply again on every update, on the GPU the engine is using, and at
/// 200–500 tok/s one update per token is several per frame.
///
/// A piece that can end a tool call goes out at once: the chat stops the reply
/// on it (`stopAfterCompleteToolCallIfNeeded`).
struct Metal4StreamBatcher: Sendable {
    let interval: Duration
    let send: @Sendable (String) -> Void
    private let state: OSAllocatedUnfairLock<(text: String, sent: ContinuousClock.Instant?)>

    init(interval: Duration, send: @escaping @Sendable (String) -> Void) {
        self.interval = interval
        self.send = send
        state = OSAllocatedUnfairLock(initialState: ("", nil))
    }

    func add(_ piece: String) {
        let due = state.withLock { state -> String? in
            state.text += piece
            let now = ContinuousClock.now
            let endsToolCall = piece.utf8.contains { $0 == UInt8(ascii: "}") || $0 == UInt8(ascii: ">") || $0 == UInt8(ascii: "`") }
            if let sent = state.sent, now - sent < interval, !endsToolCall { return nil }
            defer { state = ("", now) }
            return state.text
        }
        if let due { send(due) }
    }

    /// Sends what is left. Call once the engine has returned.
    func flush() {
        let rest = state.withLock { state -> String in
            defer { state.text = "" }
            return state.text
        }
        if !rest.isEmpty { send(rest) }
    }
}

/// Opaque recurrent / sliding-window / attention state checkpoint captured at
/// a turn or system-prompt boundary for hybrid architectures (e.g. LFM3
/// ShortConv + Attention).
struct Metal4PrefixCheckpoint: Equatable, Sendable {
    let tokens: [Int32]
    let stateData: Data
}

/// Exact prefill instruction computed from the cached conversation token
/// sequence and any saved recurrent-state checkpoints.
enum Metal4PrefillPlan: Equatable, Sendable {
    /// No reusable prefix — reset cache and prefill all tokens from position 0.
    case fullPrefill(tokens: [Int32])
    /// Reuse `reusedCount` leading tokens already resident in the KV/conv state
    /// and prefill only `deltaTokens` starting at `reusedCount`.
    case appendFromCache(reusedCount: Int, deltaTokens: [Int32])
    /// Restore recurrent/conv state from checkpoint at `checkpointIndex` (length
    /// `reusedCount`), trim KV past `reusedCount`, and prefill `deltaTokens`.
    case restoreCheckpoint(checkpointIndex: Int, reusedCount: Int, deltaTokens: [Int32])

    var reusedPrefixCount: Int {
        switch self {
        case .fullPrefill:
            return 0
        case let .appendFromCache(reusedCount, _),
             let .restoreCheckpoint(_, reusedCount, _):
            return reusedCount
        }
    }

    var deltaTokens: [Int32] {
        switch self {
        case let .fullPrefill(tokens):
            return tokens
        case let .appendFromCache(_, delta),
             let .restoreCheckpoint(_, _, delta):
            return delta
        }
    }

    var totalPromptTokens: Int {
        reusedPrefixCount + deltaTokens.count
    }
}

/// Tracks tokenized prompt+reply history and hybrid recurrent checkpoints across
/// multi-turn chat sessions so Metal 4 backends reuse KV and ShortConv prefixes
/// with the same semantics as `LlamaCppBridge`.
struct Metal4PrefixCacheController: Equatable, Sendable {
    private(set) var cachedSequence: [Int32] = []
    private(set) var checkpoints: [Metal4PrefixCheckpoint] = []
    /// Cap stored checkpoints to bound RAM (typically system prompt + recent turns).
    let maxCheckpoints: Int

    init(maxCheckpoints: Int = 4) {
        self.maxCheckpoints = max(1, maxCheckpoints)
    }

    /// Computes how to prefill `nextTokens` against the currently resident state.
    ///
    /// - Parameters:
    ///   - nextTokens: Tokenized prompt for the upcoming turn (already clamped to context).
    ///   - supportsPartialRollback: True if the backend can trim KV/conv state at any offset;
    ///     false for hybrid recurrent/ShortConv engines that can only append strictly or restore
    ///     a saved checkpoint.
    ///   - reuseContext: False forces a clean full prefill.
    func makePlan(
        for nextTokens: [Int32],
        supportsPartialRollback: Bool,
        reuseContext: Bool = true
    ) -> Metal4PrefillPlan {
        guard reuseContext, !nextTokens.isEmpty else {
            return .fullPrefill(tokens: nextTokens)
        }
        let shared = GGUFPrefixCache.reuseOffset(
            cached: cachedSequence,
            next: nextTokens,
            reuseContext: true
        )
        guard shared > 0 else {
            return .fullPrefill(tokens: nextTokens)
        }

        // Exact strict extension of the current cached sequence needs no rollback:
        // both pure-attention and hybrid ShortConv/recurrent engines can append directly.
        if shared == cachedSequence.count && shared < nextTokens.count {
            return .appendFromCache(
                reusedCount: shared,
                deltaTokens: Array(nextTokens[shared...])
            )
        }

        if supportsPartialRollback && shared < nextTokens.count {
            return .appendFromCache(
                reusedCount: shared,
                deltaTokens: Array(nextTokens[shared...])
            )
        }

        // Hybrid recurrent/ShortConv engines cannot arbitrarily rewind past the
        // tail without a checkpoint. Restore the longest matching checkpoint.
        if let ckptIdx = GGUFPrefixCache.bestCheckpointIndex(
            checkpoints: checkpoints.map(\.tokens),
            cached: cachedSequence,
            next: nextTokens
        ) {
            let ckptCount = checkpoints[ckptIdx].tokens.count
            return .restoreCheckpoint(
                checkpointIndex: ckptIdx,
                reusedCount: ckptCount,
                deltaTokens: Array(nextTokens[ckptCount...])
            )
        }

        return .fullPrefill(tokens: nextTokens)
    }

    /// Updates the tracked resident sequence after a turn finishes cleanly.
    mutating func commitCompletedTurn(promptTokens: [Int32], generatedTokens: [Int32]) {
        cachedSequence = promptTokens + generatedTokens
        checkpoints.removeAll { ckpt in
            ckpt.tokens.count > cachedSequence.count || !cachedSequence.starts(with: ckpt.tokens)
        }
    }

    /// Records a backend state checkpoint (e.g. right after system prompt or turn boundary).
    mutating func recordCheckpoint(_ checkpoint: Metal4PrefixCheckpoint) {
        guard !checkpoint.tokens.isEmpty, !checkpoint.stateData.isEmpty else { return }
        checkpoints.removeAll { $0.tokens == checkpoint.tokens }
        checkpoints.append(checkpoint)
        if checkpoints.count > maxCheckpoints {
            // Always preserve the earliest (system-prompt) checkpoint when evicting.
            if checkpoints.count >= 2 {
                checkpoints.remove(at: 1)
            } else {
                checkpoints.removeFirst()
            }
        }
    }

    /// Clears all tracked sequence and checkpoint state (e.g. on cancellation,
    /// thermal abort, backend error, or unload).
    mutating func invalidate() {
        cachedSequence.removeAll(keepingCapacity: false)
        checkpoints.removeAll(keepingCapacity: false)
    }
}

// MARK: - Backend Provider & Engine Session Protocols

/// Result returned by a single backend generation call.
struct Metal4RunOutput: Equatable, Sendable {
    let generatedTokens: [Int32]
    let stats: Metal4GenerationStats
    /// Optional recurrent/ShortConv checkpoints captured by the backend at exact
    /// intermediate prefill boundaries (e.g. end of system prompt or prompt tail)
    /// before autoregressive decode mutates the recurrent state.
    let capturedCheckpoints: [Metal4PrefixCheckpoint]

    init(
        generatedTokens: [Int32],
        stats: Metal4GenerationStats,
        capturedCheckpoints: [Metal4PrefixCheckpoint] = []
    ) {
        self.generatedTokens = generatedTokens
        self.stats = stats
        self.capturedCheckpoints = capturedCheckpoints
    }
}

/// Low-level Metal 4 inference session implemented by a licensed backend
/// (e.g. an optional Obj-C++ / Metal 4 runtime). The coordinator owns safety,
/// memory/thermal gates, chat templates, tool formatting, prefix tracking,
/// cancellation, and background teardown.
protocol Metal4LFM3EngineSession: AnyObject, Sendable {
    var backendIdentifier: String { get }
    var contextSize: Int { get }
    var usesSpeculativeDrafter: Bool { get }
    var supportsVision: Bool { get }
    /// False for hybrid ShortConv/recurrent runtimes that require checkpoints for rollback.
    var supportsPartialStateRollback: Bool { get }
    var estimatedResidentBytes: UInt64 { get }
    var eosTokenIDs: Set<Int32> { get }

    func tokenize(_ text: String, addSpecial: Bool) throws -> [Int32]
    func detokenize(_ tokens: [Int32]) -> String

    /// Executes prefill + decode for `plan`, streaming each decoded token ID via
    /// `onToken`. Must check `cancellation.isCancelled` on every decode step and
    /// throw `CancellationError` when cancelled.
    func runGeneration(
        plan: Metal4PrefillPlan,
        checkpoints: [Metal4PrefixCheckpoint],
        sampler: Metal4SamplingConfig,
        cancellation: Metal4CancellationToken,
        onToken: @Sendable (Int32, String) -> Void
    ) throws -> Metal4RunOutput

    /// Captures a compact recurrent/conv checkpoint at the session's CURRENT
    /// sequence position (after generation completes), or returns nil if
    /// checkpointing is unavailable.
    func captureRecurrentCheckpoint(for tokens: [Int32]) -> Data?

    /// Clears KV and recurrent/conv caches while keeping model weights resident.
    /// Guaranteed by the coordinator to be called only when no `runGeneration`
    /// call is in flight.
    func clearPrefixCache()

    /// Releases GPU buffers, command queues, and mmap'd weight files.
    /// Guaranteed by the coordinator to be called only after all in-flight work
    /// has unwound.
    func close()
}

/// Configuration for opening a Metal 4 engine session.
struct Metal4SessionOpenRequest: Equatable, Sendable {
    let modelID: String
    let repoID: String
    let modelDirectory: URL
    let targetGGUF: URL
    let draftGGUF: URL?
    let visionGGUF: URL?
    let contextSize: Int
    let maxPromptTokens: Int
    let speculativeNodes: Int
}

/// Pluggable backend provider registered at app startup when a licensed
/// Metal 4 runtime module is linked. When no provider is registered,
/// `LFM3BackendRoutingPolicy` deterministically routes every request to `llama.cpp`.
protocol Metal4LFM3BackendProvider: Sendable {
    var identifier: String { get }
    var supportedArchitectures: Set<String> { get }
    var supportedQuantizations: Set<String> { get }
    var packingLayout: Metal4WeightPackingLayout { get }

    /// Verifies that the iOS 27.0+ compiled Metal 4 shader library is present
    /// and loadable on the current device.
    func isMetal4LibraryAvailable() -> Bool

    /// Opens an engine session over prepared (pre-packed or on-device converted)
    /// `.bin` artifacts.
    func openSession(
        artifacts: Metal4PackedArtifacts,
        request: Metal4SessionOpenRequest,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws -> Metal4LFM3EngineSession
}

// MARK: - Thread-Safe Provider Registry

/// Holds the active optional Metal 4 backend provider. Defaults to `nil` in
/// the open-source MIT build so all LFM3 models run on `llama.cpp` until a
/// licensed Metal 4 backend is explicitly registered.
final class Metal4LFM3BackendRegistry: @unchecked Sendable {
    static let shared = Metal4LFM3BackendRegistry()

    private let lock = OSAllocatedUnfairLock<Metal4LFM3BackendProvider?>(initialState: nil)

    private init() {}

    var currentProvider: Metal4LFM3BackendProvider? {
        lock.withLock { $0 }
    }

    func register(_ provider: Metal4LFM3BackendProvider) {
        lock.withLock { $0 = provider }
    }

    func unregister() {
        lock.withLock { $0 = nil }
    }
}
