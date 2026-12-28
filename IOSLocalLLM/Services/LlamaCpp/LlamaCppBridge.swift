import Foundation
import UIKit
import CoreImage
import Accelerate
import os   // OSAllocatedUnfairLock

// MARK: - LlamaCppBridge
//
// Swift wrapper for llama.cpp + mtmd (multimodal) C APIs. Loads
// a GGUF LLM + mmproj pair and runs full image-prompt → tokens
// inference. The C calls below are bridged via
// IOSLocalLLM-Bridging-Header.h.
//
// Threading: this type isn't Sendable; the convention is that
// `LlamaCppVLMService` constructs and drives one instance from a
// background `Task.detached`. The cancellation flag is written from
// the MainActor and read from the inference thread, so it's guarded
// by an unfair lock.

/// Errors surfaced by the bridge.
enum LlamaCppError: Error, LocalizedError {
    case backendInitFailed
    case modelLoadFailed(String)
    case mmprojLoadFailed(String)
    case contextInitFailed
    case tokenizeFailed(Int32)
    case invalidToken(Int32)
    case decodeFailed(Int32)
    case bitmapInitFailed
    case visionUnsupported
    case promptTooLong(Int)
    case generationInProgress
    case noOutput
    case cancelled
    case samplerInitFailed

    var errorDescription: String? {
        switch self {
        case .backendInitFailed:           return "llama.cpp backend init failed"
        case .modelLoadFailed(let p):      return "Failed to load LLM at \(p)"
        case .mmprojLoadFailed(let p):     return "Failed to load mmproj at \(p)"
        case .contextInitFailed:           return "Failed to create llama context"
        case .samplerInitFailed:           return "Failed to create llama sampler"
        case .tokenizeFailed(let code):    return "mtmd_tokenize failed with code \(code)"
        case .invalidToken(let token):     return "Tokenizer produced invalid token id \(token)"
        case .decodeFailed(let code):      return "llama_decode failed with code \(code)"
        case .bitmapInitFailed:            return "Image RGB conversion failed (mtmd_bitmap_init)"
        case .visionUnsupported:           return "Loaded model does not support vision (mmproj mismatch?)"
        case .promptTooLong(let count):    return "Prompt is too long for the GGUF context (\(count) tokens)"
        case .generationInProgress:        return "A GGUF generation is already in progress"
        case .noOutput:                    return "Inference produced no output tokens"
        case .cancelled:                   return "Inference cancelled"
        }
    }
}

extension LlamaCppError: Equatable {
    static func == (lhs: LlamaCppError, rhs: LlamaCppError) -> Bool {
        switch (lhs, rhs) {
        case (.backendInitFailed, .backendInitFailed),
             (.contextInitFailed, .contextInitFailed),
             (.bitmapInitFailed, .bitmapInitFailed),
             (.visionUnsupported, .visionUnsupported),
             (.generationInProgress, .generationInProgress),
             (.noOutput, .noOutput),
             (.cancelled, .cancelled),
             (.samplerInitFailed, .samplerInitFailed):
            return true
        case (.modelLoadFailed(let a), .modelLoadFailed(let b)):     return a == b
        case (.mmprojLoadFailed(let a), .mmprojLoadFailed(let b)):   return a == b
        case (.tokenizeFailed(let a), .tokenizeFailed(let b)):       return a == b
        case (.invalidToken(let a), .invalidToken(let b)):           return a == b
        case (.decodeFailed(let a), .decodeFailed(let b)):           return a == b
        case (.promptTooLong(let a), .promptTooLong(let b)):         return a == b
        default: return false
        }
    }
}

/// One loaded VLM, ready for image + prompt → token streaming.
final class LlamaCppVLM: @unchecked Sendable {

    // MARK: - C handles

    private var model: OpaquePointer?      // llama_model *
    private var ctx: OpaquePointer?        // llama_context *
    private var mtmdCtx: OpaquePointer?    // mtmd_context *
    // Swift bridges `llama_sampler` as a named C struct, so the
    // pointer type Swift expects is `UnsafeMutablePointer<llama_sampler>`,
    // not `OpaquePointer`. Same applies to llama_batch (handled
    // inline in describe).
    private var sampler: UnsafeMutablePointer<llama_sampler>?
    private let configuredThreads: Int32
    private let configuredBatchThreads: Int32
    private let configuredBatchSize: UInt32
    private let configuredContextSize: UInt32
    /// 8-bit K/V cache with flash attention (text-only contexts).
    private let usesQuantizedKV: Bool
    /// True when the text context uses a 4-bit (`GGML_TYPE_Q4_0`) K/V cache.
    let usesQ4KV: Bool
    /// True once an embedded MTP draft context is initialized and ready.
    var usesMTP: Bool {
        tokenCacheLock.withLock { $0.mtpReady }
    }
    /// Draft tokens per speculative round (0 = speculative decoding disabled).
    private(set) var mtpDepth: Int
    /// Row width (`n_embd`) of the MTP `h_nextn` state embeddings.
    private var mtpEmbedDim: Int
    /// Embedded MTP draft context (`LLAMA_CONTEXT_TYPE_MTP`), single layer.
    private var mtpCtx: OpaquePointer?
    /// Reusable batches and softmax scratch buffer for the MTP hot loop.
    private var mtpDraftBatch: OpaquePointer?
    private var mtpCatchUpBatch: OpaquePointer?
    private var mtpVerifyBatch: llama_batch?
    private var mtpDraftScratch: [Float] = []
    /// Position whose token is currently committed in `mtpCtx` from the last
    /// `mtpDraftOne` call (avoids unconditional `seq_rm` + re-decode).
    private var mtpDraftCommittedPosition: Int? = nil
    /// True when an MTP draft context is eligible and deferred until post-ready
    /// background prewarm so "Preparing…" finishes as soon as the target is ready.
    private var mtpDraftPendingInit = false
    /// Target speculative depth and MoE cache budget for deferred MTP init.
    private let mtpDraftTargetDepth: Int
    private let mtpDraftMoECacheBytes: Int64
    /// Resolved MoE cache bytes and total routed expert bytes for coverage-aware DFlash2 caps.
    private let activeMoECacheBytes: Int64
    private let layoutMoEExpertBytes: Int64
    /// Optional external DFlash2 speculative drafter paired with `ctx` via `ctx_other`.
    private var dflashModel: OpaquePointer?
    private var dflashCtx: OpaquePointer?
    private var dflashDraftBatch: OpaquePointer?
    private var dflashInjectBatch: OpaquePointer?
    private var dflashTargetLayerIds: [Int32] = []
    private var dflashUseDevFeatures = false
    private var dflashBlockSize = 0
    private var dflashSelectorTopK = 0
    private var dflashEmbedDim = 0
    private var dflashTargetEmbedDim = 0
    private var dflashMaskToken: llama_token = LLAMA_TOKEN_NULL
    private var dflashSyncedTokens = 0
    private var dflashRunAvailable = true
    private static let dflashPMin: Float = 0.0
    /// Maximum DFlash2 draft tokens per speculative round (0 = inactive).
    private(set) var dflashMaxDraftTokens = 0
    /// True when the target context supports zero-copy 2-branch tree verification.
    private var dflashSupportsTwoBranch = false
    /// True once an external DFlash2 draft context is initialized and ready.
    var usesDFlash2: Bool { dflashCtx != nil }
    /// Per-run degrade flag: cleared when the draft context cannot be kept
    /// aligned (e.g. a restored checkpoint predates draft-state capture).
    private var mtpRunAvailable = true
    /// `h_nextn` row of the last position decoded on the target context —
    /// the state input for the next draft / catch-up step.
    private var pendingMTPState: [Float] = []
    /// Token count the draft context has caught up to. The draft lags the
    /// target by design; every target batch is mirrored into it.
    private var mtpSyncedTokens = 0
    /// Context window this runtime was created with.
    var contextSize: Int { Int(configuredContextSize) }
    /// GPU layers requested by the caller before any placement step-down.
    let requestedGPULayers: Int32
    /// False when Metal refused the placement and the load fell back to CPU.
    let usesGPU: Bool
    /// True when routed MoE experts (`ffn_*_exps.weight`) are streamed from
    /// clean mmap'd host storage while dense layers run on Metal.
    let streamsMoEExpertsFromStorage: Bool
    /// LFM3-VL needs the publisher's non-thinking vision prompt and its
    /// low-temperature sampler; the generic caption defaults are too loose.
    private var usesLFM3VisionTemplate = false
    private let textGenerationActive = OSAllocatedUnfairLock(initialState: false)
    private let pendingMoERoutingBias = OSAllocatedUnfairLock<Float>(initialState: 0)
    private struct PartialStateCheckpoint {
        let tokens: [llama_token]
        let data: [UInt8]
        /// `h_nextn` state row for the token following the checkpoint, so a
        /// restored draft context resumes drafting without a full re-sync.
        /// Nil for checkpoints captured before the draft context existed.
        let draftPending: [Float]?
        /// Draft-context token count at capture time (`draftPending`'s position).
        let draftSynced: Int
    }
    private struct TokenCacheState {
        var sequence: [llama_token] = []
        var usableForContinue: Bool = false
        var checkpoints: [PartialStateCheckpoint] = []
        /// Deferred MTP draft-context reset so `invalidateTokenCache()` stays
        /// safe to call from any thread (e.g. MainActor `stopGeneration()`)
        /// without racing an in-flight `llama_process(mtpCtx, ...)`.
        var mtpNeedsReset: Bool = false
        /// Thread-safe snapshot of whether the deferred MTP draft context is ready.
        var mtpReady: Bool = false
        /// Deferred DFlash2 draft-context reset (same thread-safety contract as MTP).
        var dflashNeedsReset: Bool = false
    }
    private let tokenCacheLock = OSAllocatedUnfairLock(initialState: TokenCacheState())

    private var hasLFM3AudioGenerator: Bool {
        mtmdCtx.map { mtmd_gen_audio_get_info($0).type == MTMD_GEN_AUDIO_TYPE_LFM3A } ?? false
    }

    var hasContinuableCache: Bool {
        let state = tokenCacheLock.withLock { $0 }
        return state.usableForContinue && ctx != nil && !state.sequence.isEmpty && !hasLFM3AudioGenerator
    }

    /// Rules out Continue but keeps the cached tokens for the next prompt.
    func disallowContinue() {
        tokenCacheLock.withLock { $0.usableForContinue = false }
    }

    /// Ends a cancelled run at a point where the KV holds exactly the prompt
    /// and the first `decoded` generated tokens, and keeps those cached. Falls
    /// back to dropping the cache when it doesn't describe this run's prompt
    /// (vision turns, or an invalidation from another thread).
    private func cancelKeepingCache(promptCount: Int, generated: [llama_token], decoded: Int) -> LlamaCppError {
        let kept = tokenCacheLock.withLock { state -> Bool in
            guard promptCount > 0, state.sequence.count == promptCount else { return false }
            state.sequence.append(contentsOf: generated.prefix(decoded))
            state.usableForContinue = false
            return true
        }
        if !kept { invalidateTokenCache() }
        return .cancelled
    }

    func invalidateTokenCache() {
        tokenCacheLock.withLock { state in
            state.sequence = []
            state.usableForContinue = false
            state.checkpoints = []
            state.mtpNeedsReset = true
            state.dflashNeedsReset = true
        }
    }

    /// Applies any deferred MTP draft reset on the thread that currently owns
    /// `textGenerationActive`. Must only be called while holding that slot.
    private func flushPendingMTPResetIfNeeded() {
        let needsReset = tokenCacheLock.withLock { state -> Bool in
            let pending = state.mtpNeedsReset
            state.mtpNeedsReset = false
            return pending
        }
        if needsReset {
            resetMTPDraft()
        }
    }

    /// Applies any deferred DFlash2 draft reset on the thread that currently owns
    /// `textGenerationActive`. Must only be called while holding that slot.
    private func flushPendingDFlashResetIfNeeded() {
        let needsReset = tokenCacheLock.withLock { state -> Bool in
            let pending = state.dflashNeedsReset
            state.dflashNeedsReset = false
            return pending
        }
        if needsReset {
            resetDFlashDraft()
        }
    }

    /// Drops stored hybrid recurrent/SWA checkpoints to reclaim dirty RAM
    /// without disturbing the active context's live KV/recurrent state.
    func clearCheckpoints() {
        tokenCacheLock.withLock { state in
            state.checkpoints = []
        }
    }

    var supportsVision: Bool { mtmdCtx.map { mtmd_support_vision($0) } ?? false }

    /// Media placeholder token expected by the loaded `mtmd` projector
    /// (typically `<__media__>`), or nil when no projector is loaded.
    var mediaMarker: String? { mtmdCtx.map { String(cString: mtmd_get_marker($0)) } }

    // MARK: - Cancellation

    private let cancelFlag = OSAllocatedUnfairLock(initialState: false)
    private let prewarmCancelFlag = OSAllocatedUnfairLock(initialState: false)

    /// Request the in-flight `describe` or generation call to exit at the next
    /// token boundary. Safe from any thread.
    func cancelCurrent() {
        cancelFlag.withLock { $0 = true }
        prewarmCancelFlag.withLock { $0 = true }
    }

    /// Cooperatively stop an in-flight background pre-warm at the next chunk
    /// boundary without discarding already-completed prefix chunks or setting
    /// the generation cancel flag.
    func cancelPrewarm() { prewarmCancelFlag.withLock { $0 = true } }

    /// Clears an earlier pre-warm cancel before scheduling a new pre-warm.
    /// The pre-warm itself must not clear it: one that starts late would
    /// undo the cancel a generation has just sent.
    func armPrewarm() { prewarmCancelFlag.withLock { $0 = false } }

    /// Blocks until no other decode owns this context. A cancelled describe
    /// can still be inside mtmd prefill, which is not interruptible; a retry
    /// decoding the same context meanwhile crashed in ggml_metal_synchronize
    /// (build 144, LFM3-VL). The old run exits at its next token boundary.
    private func waitForGenerationSlot(claim: Bool) throws {
        while !textGenerationActive.withLock({ active -> Bool in
            if active { return false }
            if claim { active = true }
            return true
        }) {
            if Task.isCancelled { throw LlamaCppError.cancelled }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    // MARK: - Backend init (one-shot per process)

    private static var backendInitDone = false
    private static let backendInitLock = NSLock()

    /// Test-only reference evaluator running the exact `llama_sampler_chain`
    /// (`penalties -> top_k -> top_p -> temp -> softmax`) for parity checks
    /// against `DFlash2Selector.fastTargetDistribution`.
    static func samplerChainProbabilitiesForTesting(
        logits: [Float],
        acceptedTokens: [Int32],
        repetitionPenalty: Float,
        topK: Int32,
        topP: Float,
        temperature: Float
    ) -> [(token: Int32, probability: Float)] {
        guard !logits.isEmpty,
              let chain = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            return []
        }
        defer { llama_sampler_free(chain) }
        if repetitionPenalty != 1.0 {
            llama_sampler_chain_add(chain, llama_sampler_init_penalties(
                Int32(logits.count), Self.repetitionWindow, repetitionPenalty, 0.0, 0.0
            ))
        }
        if topK > 0 {
            llama_sampler_chain_add(chain, llama_sampler_init_top_k(topK))
        }
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(topP, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_temp(temperature))
        for token in acceptedTokens {
            llama_sampler_accept(chain, token)
        }
        var data = logits.enumerated().map {
            llama_token_data(id: Int32($0.offset), logit: $0.element, p: 0)
        }
        return data.withUnsafeMutableBufferPointer { buf in
            var arr = llama_token_data_array(
                data: buf.baseAddress,
                size: buf.count,
                selected: -1,
                sorted: false
            )
            llama_sampler_apply(chain, &arr)
            let slice = UnsafeBufferPointer(start: arr.data, count: arr.size)
            return DFlash2Selector.softmaxProbabilities(logits: slice)
        }
    }

    /// Starts llama.cpp's backends before the first GGUF load needs them.
    /// Registering the Metal backend compiles the shader libraries embedded
    /// in the framework, which otherwise lands inside "Preparing". Safe to
    /// call more than once; a load that arrives mid-way waits on the lock.
    static func warmUpBackend() { ensureBackendInit(reason: "warmup") }

    private static func ensureBackendInit(reason: String = "load") {
        backendInitLock.lock(); defer { backendInitLock.unlock() }
        if !backendInitDone {
            let start = DispatchTime.now().uptimeNanoseconds
            // Upstream debug logs can contain rendered prompts. Keep content
            // out of logs; the app records only its own bounded diagnostics.
            llama_log_set({ _, _, _ in }, nil)
            ggml_log_set({ _, _, _ in }, nil)
            mtmd_helper_log_set({ _, _, _ in }, nil)
            llama_backend_init()
            backendInitDone = true
            Diagnostics.shared.breadcrumb(
                "GGUF backend init · ms=\((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000) · reason=\(reason)",
                category: "assistant"
            )
        }
    }

    /// Normalize the model's file path or metadata name so imported and
    /// renamed LFM3-VL files still select the publisher's vision prompt.
    private static func isLFM3VisionIdentity(_ identity: String) -> Bool {
        let normalized = identity.lowercased().filter {
            $0.isASCII && ($0.isLetter || $0.isNumber)
        }
        return normalized.contains("lfm3vl2b")
    }

    private static func modelName(_ model: OpaquePointer) -> String? {
        metaString(model, "general.name")
    }

    private static func metaString(_ model: OpaquePointer, _ key: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 128)
        let length = buffer.withUnsafeMutableBufferPointer { ptr in
            llama_model_meta_val_str(model, key, ptr.baseAddress, ptr.count)
        }
        guard length > 0 else { return nil }
        return String(
            decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }

    // MARK: - Context sizing

    private static func contextParams(
        nCtx: UInt32,
        batch: UInt32,
        threads: Int32,
        batchThreads: Int32? = nil,
        quantizedKV: Bool,
        q4KV: Bool = false,
        nRsSeq: UInt32 = 0,
        nOutputsMax: UInt32 = 0,
        nSeqMax: UInt32 = 1,
        kvUnified: Bool = false,
        ctxType: llama_context_type = LLAMA_CONTEXT_TYPE_DEFAULT,
        moeCacheBytes: Int64 = 0,
        moeRoutingBias: Float = 0
    ) -> llama_context_params {
        var params = llama_context_default_params()
        params.n_ctx = nCtx
        params.n_batch = batch
        params.n_ubatch = batch
        params.n_threads = threads
        params.n_threads_batch = max(threads, batchThreads ?? threads)
        params.n_rs_seq = nRsSeq
        params.n_seq_max = nSeqMax
        params.kv_unified = kvUnified
        if nOutputsMax > 0 {
            params.n_outputs_max = nOutputsMax
            params.n_outputs_max_per_seq = nOutputsMax
        }
        params.ctx_type = ctxType
        if moeCacheBytes > 0 {
            params.moe_cache_size = Int(moeCacheBytes)
            params.moe_cache_routing_bias = moeRoutingBias
        }
        if quantizedKV {
            // 4-bit halves the KV footprint again vs q8_0 (negligible quality
            // loss per llama.cpp #33832) on MoE-streaming text contexts.
            params.type_k = q4KV ? GGML_TYPE_Q4_0 : GGML_TYPE_Q8_0
            params.type_v = q4KV ? GGML_TYPE_Q4_0 : GGML_TYPE_Q8_0
            params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        }
        return params
    }

    /// Largest KV context the budget holds, from the GGUF's real key /
    /// value head sizes. Sliding-window layers count as full ones, so those
    /// models get a conservative (smaller) answer.
    private static func memorySizedContext(
        model m: OpaquePointer, path: String, floor: UInt32, ceiling: UInt32, kvBudgetBytes: Int64,
        quantizedKV: Bool = true, reserveDraftKV: Bool = false,
        precomputedKVBytesPerToken: Double = 0
    ) -> UInt32 {
        var perToken = precomputedKVBytesPerToken > 0 ? precomputedKVBytesPerToken : kvBytesPerToken(path: path)
        if !quantizedKV {
            perToken *= (64.0 / 34.0)
        }
        if reserveDraftKV {
            perToken *= 1.6
        }
        return kvSizedContext(
            perTokenBytes: perToken,
            kvBudgetBytes: kvBudgetBytes, floor: floor, ceiling: ceiling,
            trainedContext: llama_model_n_ctx_train(m))
    }

    /// 8-bit KV bytes for one context token (q8_0 keeps 32 values in 34
    /// bytes). Layers without attention report zero heads.
    static func kvBytesPerToken(kvHeadsPerLayer: [Int], keyLength: Int, valueLength: Int) -> Double {
        Double(kvHeadsPerLayer.reduce(0, +) * (keyLength + valueLength)) * 34 / 32
    }

    /// KV bytes per context token from the GGUF's own header; 0 if a key is
    /// missing or oddly typed, which keeps the floor. Read with ggml's reader
    /// because the llama API returns one KV head count for the whole model:
    /// LFM3 stores one per layer (zero for its convolution blocks, layer 0
    /// among them), so it read as zero and LFM3 never grew past the floor.
    private static func kvBytesPerToken(path: String) -> Double {
        guard let gguf = gguf_init_from_file(path, gguf_init_params(no_alloc: true, ctx: nil)) else {
            return 0
        }
        defer { gguf_free(gguf) }
        return kvBytesPerToken(from: gguf)
    }

    private static func kvBytesPerToken(from gguf: OpaquePointer) -> Double {
        let archID = gguf_find_key(gguf, "general.architecture")
        guard archID >= 0, gguf_get_kv_type(gguf, archID) == GGUF_TYPE_STRING,
              let arch = gguf_get_val_str(gguf, archID).map({ String(cString: $0) })
        else { return 0 }
        // A scalar, or one value per layer.
        func numbers(_ suffix: String) -> [Int] {
            let id = gguf_find_key(gguf, "\(arch).\(suffix)")
            guard id >= 0 else { return [] }
            let type = gguf_get_kv_type(gguf, id)
            if type == GGUF_TYPE_UINT32 { return [Int(gguf_get_val_u32(gguf, id))] }
            if type == GGUF_TYPE_INT32 { return [max(0, Int(gguf_get_val_i32(gguf, id)))] }
            guard type == GGUF_TYPE_ARRAY,
                  let data = gguf_get_arr_data(gguf, id)
            else { return [] }
            let count = gguf_get_arr_n(gguf, id)
            let arrType = gguf_get_arr_type(gguf, id)
            if arrType == GGUF_TYPE_UINT32 {
                return (0..<count).map { idx in
                    Int(data.loadUnaligned(fromByteOffset: idx * MemoryLayout<UInt32>.stride, as: UInt32.self))
                }
            }
            if arrType == GGUF_TYPE_INT32 {
                return (0..<count).map { idx in
                    max(0, Int(data.loadUnaligned(fromByteOffset: idx * MemoryLayout<Int32>.stride, as: Int32.self)))
                }
            }
            return []
        }
        guard let layers = numbers("block_count").first, layers > 0,
              let heads = numbers("attention.head_count").max(), heads > 0,
              let embedding = numbers("embedding_length").first
        else { return 0 }
        var kvHeads = numbers("attention.head_count_kv")
        if kvHeads.isEmpty { kvHeads = [heads] }
        if kvHeads.count == 1 {
            // Hybrid linear + full attention architectures (e.g. Qwen 4 with
            // full_attention_interval = 4) allocate KV cache only for full
            // attention layers; linear DeltaNet layers keep fixed recurrent state.
            let attentionLayers: Int
            if let interval = numbers("full_attention_interval").first, interval > 1 {
                attentionLayers = max(1, (layers + interval - 1) / interval)
            } else {
                attentionLayers = layers
            }
            kvHeads = Array(repeating: kvHeads[0], count: attentionLayers)
        }
        let headLength = embedding / heads
        return kvBytesPerToken(
            kvHeadsPerLayer: kvHeads,
            keyLength: numbers("attention.key_length").first ?? headLength,
            valueLength: numbers("attention.value_length").first ?? headLength)
    }

    /// Pure sizing rule: tokens the budget holds, rounded down to 256, within
    /// [floor, min(ceiling, trained)]. Never below `floor` (the old fixed size).
    static func kvSizedContext(
        perTokenBytes: Double, kvBudgetBytes: Int64,
        floor: UInt32, ceiling: UInt32, trainedContext: Int32
    ) -> UInt32 {
        let cap = trainedContext > 0 ? min(ceiling, UInt32(trainedContext)) : ceiling
        guard perTokenBytes > 0, cap > floor else { return floor }
        let fitting = UInt32(clamping: Int64(Double(max(0, kvBudgetBytes)) / perTokenBytes)) / 256 * 256
        return max(floor, min(cap, fitting))
    }

    /// False when a GGUF's tensor data runs past the end of the file, as in a
    /// cut-off copy. llama.cpp only refuses that at load time, long after an
    /// import has reported success. An unreadable header also counts as incomplete.
    static func ggufFileIsComplete(_ url: URL) -> Bool {
        guard let gguf = gguf_init_from_file(url.path, gguf_init_params(no_alloc: true, ctx: nil)) else {
            return false
        }
        defer { gguf_free(gguf) }
        let dataStart = UInt64(gguf_get_data_offset(gguf))
        var dataEnd = dataStart
        for idx in 0..<gguf_get_n_tensors(gguf) {
            let offset = UInt64(gguf_get_tensor_offset(gguf, idx))
            let size = UInt64(gguf_get_tensor_size(gguf, idx))
            let (withOffset, overflow1) = dataStart.addingReportingOverflow(offset)
            guard !overflow1 else { return false }
            let (end, overflow2) = withOffset.addingReportingOverflow(size)
            guard !overflow2 else { return false }
            if end > dataEnd { dataEnd = end }
        }
        guard let rawSize = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value,
              rawSize >= 0 else {
            return false
        }
        return UInt64(rawSize) >= dataEnd
    }

    /// Header-only inspection across all shards of `llmPath` (plus any extra
    /// files like a projector) that separates on-demand lazy tables (e.g.
    /// Qwen 4's `per_layer_token_embd.weight`) and routed MoE experts
    /// (`*.ffn_*_exps.weight`) from dense backbone weights without reading any
    /// tensor payloads from disk.
    static func inspectWeightLayout(llmPath: String, extraFiles: [URL] = []) -> GGUFWeightLayout {
        let modelURL = URL(fileURLWithPath: llmPath)
        let shardURLs = LocalModelFileValidator.ggufSplitShards(for: modelURL)
        let allURLs = shardURLs + extraFiles
        let totalFileBytes = allURLs.reduce(Int64(0)) { total, url in
            total + (((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        var lazyBytes: Int64 = 0
        var moeExpertBytes: Int64 = 0
        var denseTensorBytes: Int64 = 0
        var tokenEmbeddingBytes: Int64 = 0
        var hasOutputHead = false
        var kvBytesPerToken: Double = 0
        var hasMTPDraft = false
        var inspectedAny = false

        for url in shardURLs {
            guard let gguf = gguf_init_from_file(url.path, gguf_init_params(no_alloc: true, ctx: nil)) else {
                continue
            }
            defer { gguf_free(gguf) }
            inspectedAny = true
            if kvBytesPerToken == 0 {
                kvBytesPerToken = Self.kvBytesPerToken(from: gguf)
            }
            let count = gguf_get_n_tensors(gguf)
            for idx in 0..<count {
                guard let namePtr = gguf_get_tensor_name(gguf, idx) else { continue }
                let name = String(cString: namePtr)
                let size = Int64(gguf_get_tensor_size(gguf, idx))
                if name == "token_embd.weight" { tokenEmbeddingBytes = size }
                if name == "output.weight" { hasOutputHead = true }
                if name.hasSuffix(".nextn.eh_proj.weight") { hasMTPDraft = true }
                if name == "per_layer_token_embd.weight" {
                    lazyBytes += size
                } else if Self.isRoutedMoEExpertTensorName(name) {
                    moeExpertBytes += size
                } else {
                    denseTensorBytes += size
                }
            }
        }
        guard inspectedAny else {
            return .denseOnly(fileBytes: totalFileBytes)
        }
        let extraBytes = extraFiles.reduce(Int64(0)) { total, url in
            total + (((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let residentFileBytes = max(0, totalFileBytes - lazyBytes)
        let denseBytes: Int64
        if moeExpertBytes > 0 {
            denseBytes = min(residentFileBytes, denseTensorBytes + extraBytes)
        } else {
            denseBytes = residentFileBytes
        }
        return GGUFWeightLayout(
            totalFileBytes: totalFileBytes,
            lazyTensorBytes: lazyBytes,
            moeExpertBytes: moeExpertBytes,
            denseNonExpertBytes: denseBytes,
            cpuInputEmbeddingBytes: hasOutputHead ? tokenEmbeddingBytes : 0,
            kvBytesPerToken: kvBytesPerToken,
            hasMTPDraft: hasMTPDraft
        )
    }

    static func isRoutedMoEExpertTensorName(_ name: String) -> Bool {
        name.contains(".ffn_") && name.contains("_exps.")
    }

    private final class ModelLoadProgressBridge {
        let onProgress: (@Sendable (Double) -> Void)?
        let shouldCancel: (@Sendable () -> Bool)?
        var lastReported: Float = -1

        init(onProgress: (@Sendable (Double) -> Void)?, shouldCancel: (@Sendable () -> Bool)?) {
            self.onProgress = onProgress
            self.shouldCancel = shouldCancel
        }
    }

    /// Loads the model (mmap, so iOS can page weights out under pressure) and
    /// creates its context; frees the model again if the context fails.
    private static func loadModelAndContext(
        llmPath: String, gpuLayers: Int32, nThreads: Int32, nThreadsBatch: Int32,
        contextSize: UInt32, batchSize: UInt32?,
        maxContextSize: UInt32?, kvBudgetBytes: Int64, quantizedKV wantsQuantizedKV: Bool,
        enableAudio: Bool, streamMoEExpertsFromStorage: Bool, lazyModeOn: Bool,
        moeCacheBytes: Int64, moeRoutingBias: Float = 0, loadMTP: Bool = false, q4KV: Bool = false,
        nRsSeq: Int32 = 0, nSeqMax: UInt32 = 1, kvUnified: Bool = false,
        precomputedKVBytesPerToken: Double = 0,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) throws -> (model: OpaquePointer, ctx: OpaquePointer, nCtx: UInt32, nBatch: UInt32, quantizedKV: Bool, usedQ4KV: Bool) {
        if shouldCancel?() == true { throw LlamaCppError.cancelled }
        var modelParams = llama_model_default_params()
        modelParams.load_mode = LLAMA_LOAD_MODE_MMAP
        modelParams.lazy_mode = lazyModeOn ? LLAMA_LAZY_MODE_ON : LLAMA_LAZY_MODE_AUTO
        modelParams.n_gpu_layers = gpuLayers
        // Map the embedded MTP/NextN draft weights too (lazily — they stay
        // SSD-backed until the draft context first touches them).
        modelParams.load_mtp = loadMTP
        // Storage-backed CPU layers and SSD-streamed MoE experts must stay
        // zero-copy clean file-backed mmap pages — never repacked into dirty
        // anonymous RAM or GPU host staging buffers.
        if gpuLayers == 0 || streamMoEExpertsFromStorage {
            modelParams.use_extra_bufts = false
            modelParams.no_host = true
        }
        let progressBridge = (onProgress != nil || shouldCancel != nil)
            ? ModelLoadProgressBridge(onProgress: onProgress, shouldCancel: shouldCancel)
            : nil
        if let progressBridge {
            modelParams.progress_callback_user_data = Unmanaged.passUnretained(progressBridge).toOpaque()
            modelParams.progress_callback = { progress, userData -> Bool in
                guard let userData else { return true }
                let bridge = Unmanaged<ModelLoadProgressBridge>.fromOpaque(userData).takeUnretainedValue()
                if bridge.shouldCancel?() == true { return false }
                let clamped = min(max(progress, 0), 1)
                if clamped >= 1 || clamped - bridge.lastReported >= 0.02 {
                    bridge.lastReported = clamped
                    bridge.onProgress?(Double(clamped) * 0.85)
                }
                return true
            }
        }
        let modelLoadStart = DispatchTime.now().uptimeNanoseconds
        let loadedModel: OpaquePointer?
        if streamMoEExpertsFromStorage && gpuLayers > 0 {
            let pattern = strdup(#"\.ffn_(gate|up|down|gate_up)_exps\.weight$"#)
            defer { free(pattern) }
            let overrides = [
                llama_model_tensor_buft_override(
                    pattern: pattern,
                    buft: ggml_backend_cpu_buffer_type()
                ),
                llama_model_tensor_buft_override(pattern: nil, buft: nil),
            ]
            loadedModel = overrides.withUnsafeBufferPointer { buf in
                modelParams.tensor_buft_overrides = buf.baseAddress
                return llama_model_load_from_file(llmPath, modelParams)
            }
        } else {
            loadedModel = llama_model_load_from_file(llmPath, modelParams)
        }
        if shouldCancel?() == true {
            if let m = loadedModel { llama_model_free(m) }
            throw LlamaCppError.cancelled
        }
        guard let m = loadedModel else {
            throw LlamaCppError.modelLoadFailed(llmPath)
        }
        let modelLoadMs = (DispatchTime.now().uptimeNanoseconds - modelLoadStart) / 1_000_000
        onProgress?(0.88)
        if let arch = metaString(m, "general.architecture"),
           LocalModelFileValidator.isNonStandaloneGGUFArchitecture(arch) {
            llama_model_free(m)
            let name = URL(fileURLWithPath: llmPath).lastPathComponent
            throw LlamaCppError.modelLoadFailed("\(name) (\(arch) companion draft or projector, not a standalone LLM)")
        }
        // n_batch is the max tokens per llama_decode call; image embeddings
        // can arrive in larger batches than typical text, so we bump above
        // the 32-token default.
        // A text-only assistant context (maxContextSize set) sizes KV to the
        // caller's KV budget — using FP16 KV when a GPU DFlash2 target fits
        // comfortably (unlocking Metal 4 Tensor Flash Attention and full
        // precision draft cross-attention) or 8-bit K/V otherwise.
        var quantizedKV = wantsQuantizedKV
        var nCtx = contextSize
        if let maxContextSize {
            nCtx = memorySizedContext(
                model: m, path: llmPath, floor: contextSize,
                ceiling: maxContextSize, kvBudgetBytes: kvBudgetBytes,
                quantizedKV: quantizedKV,
                reserveDraftKV: !quantizedKV && nRsSeq > 1,
                precomputedKVBytesPerToken: precomputedKVBytesPerToken
            )
        }
        let activeMoECache = (streamMoEExpertsFromStorage && gpuLayers > 0) ? moeCacheBytes : 0
        let postAllocationSpare = GGUFLoadPolicy.postAllocationSpareMemory(
            availableBytes: MemoryAdvisor.availableMemoryForModel,
            moeCacheBytes: activeMoECache,
            kvBudgetBytes: kvBudgetBytes
        )
        let effectiveBatch = min(
            nCtx,
            max(64, batchSize ?? GGUFLoadPolicy.preferredBatchSize(
                contextSize: nCtx,
                streamMoEExpertsFromStorage: streamMoEExpertsFromStorage && gpuLayers > 0,
                spareMemoryBytes: postAllocationSpare
            ))
        )
        let targetOutputsMax: UInt32 = enableAudio
            ? 0
            : UInt32(max(1, 1 + max(Int(nRsSeq), loadMTP ? 1 : 0)))
        var activeQ4KV = quantizedKV && q4KV
        var ctxParams = contextParams(
            nCtx: nCtx, batch: effectiveBatch, threads: nThreads, batchThreads: nThreadsBatch,
            quantizedKV: quantizedKV, q4KV: activeQ4KV, nRsSeq: UInt32(max(0, nRsSeq)),
            nOutputsMax: targetOutputsMax, nSeqMax: nSeqMax, kvUnified: kvUnified,
            moeCacheBytes: activeMoECache, moeRoutingBias: moeRoutingBias
        )
        if enableAudio {
            ctxParams.embeddings = true
            ctxParams.pooling_type = LLAMA_POOLING_TYPE_NONE
        }
        let contextStart = DispatchTime.now().uptimeNanoseconds
        var created = llama_init_from_model(m, ctxParams)
        if created == nil, activeQ4KV {
            // Some architectures lack a q4_0 flash-attention path; retry at
            // 8-bit in the same context before halving anything.
            activeQ4KV = false
            ctxParams = contextParams(
                nCtx: nCtx, batch: effectiveBatch, threads: nThreads, batchThreads: nThreadsBatch,
                quantizedKV: quantizedKV, q4KV: false, nRsSeq: UInt32(max(0, nRsSeq)),
                nOutputsMax: targetOutputsMax, nSeqMax: nSeqMax, kvUnified: kvUnified,
                moeCacheBytes: activeMoECache, moeRoutingBias: moeRoutingBias
            )
            created = llama_init_from_model(m, ctxParams)
        }
        if created == nil, quantizedKV {
            // 8-bit V needs flash attention, which some architectures lack.
            // Retry with the f16 cache in the same memory: half the context.
            quantizedKV = false
            activeQ4KV = false
            nCtx = max(contextSize, nCtx / 2 / 256 * 256)
            let retryBatch = min(nCtx, effectiveBatch)
            ctxParams = contextParams(
                nCtx: nCtx, batch: retryBatch, threads: nThreads, batchThreads: nThreadsBatch,
                quantizedKV: false, nRsSeq: UInt32(max(0, nRsSeq)),
                nOutputsMax: targetOutputsMax, nSeqMax: nSeqMax, kvUnified: kvUnified,
                moeCacheBytes: activeMoECache, moeRoutingBias: moeRoutingBias
            )
            created = llama_init_from_model(m, ctxParams)
        }
        guard let c = created else {
            llama_model_free(m)
            throw LlamaCppError.contextInitFailed
        }
        Diagnostics.shared.breadcrumb(
            "GGUF load phases · mapMs=\(modelLoadMs) · contextMs=\((DispatchTime.now().uptimeNanoseconds - contextStart) / 1_000_000) · ctx=\(nCtx) · batch=\(ctxParams.n_batch) · moeCache=\(activeMoECache)",
            category: "assistant"
        )
        return (m, c, nCtx, ctxParams.n_batch, quantizedKV, activeQ4KV)
    }

    /// Runs one token through every weight, KV and compute buffer, which is
    /// when Metal makes them resident, then verifies the backend isn't in
    /// error state (`ctx->has_error` set by `ggml_metal_synchronize`). Reusing
    /// the exact same `(bos, pos = 0)` token with `logits = 0` on the check
    /// pass hits 100% hot MoE cache on SSD-streamed models instead of faulting
    /// a second cold set of experts from flash, while failing immediately if
    /// pass 1 tripped Metal residency.
    private static func decodesOneToken(ctx: OpaquePointer, model: OpaquePointer) -> Bool {
        var batch = llama_batch_init(1, 0, 1)
        defer { llama_batch_free(batch) }
        batch.n_tokens = 1
        batch.token[0] = max(0, llama_vocab_bos(llama_model_get_vocab(model)))
        batch.pos[0] = 0
        batch.n_seq_id[0] = 1
        batch.seq_id[0]?.pointee = 0
        batch.logits[0] = 1
        var ok = llama_decode(ctx, batch) == 0
        let mem = llama_get_memory(ctx)
        if ok {
            llama_synchronize(ctx)
            llama_memory_clear(mem, false)
            batch.pos[0] = 0
            batch.logits[0] = 0
            ok = llama_decode(ctx, batch) == 0
        }
        llama_memory_clear(mem, false)
        return ok
    }

    // MARK: - Init / deinit

    /// Exercises the full MTP draft path (weights, Metal residency, MoE cache,
    /// state-embedding batch plumbing) with one zero-state token, then clears
    /// the draft memory. Mirrors `decodesOneToken`'s placement proof.
    private static func mtpDraftWarmup(model: OpaquePointer, ctx: OpaquePointer, embedDim: Int) -> Bool {
        guard embedDim > 0, let batch = llama_batch_ext_init(ctx) else { return false }
        defer { llama_batch_ext_free(batch) }
        llama_batch_ext_clear(batch)
        let bos = max(0, llama_vocab_bos(llama_model_get_vocab(model)))
        var zeros = [Float](repeating: 0, count: embedDim)
        let positions: [llama_pos] = [0]
        let ok = zeros.withUnsafeMutableBufferPointer { state -> Bool in
            guard llama_batch_ext_add_token(batch, 0, bos) >= 0 else { return false }
            let embd = llama_embd(data: state.baseAddress, n_rows: 1, n_embd: embedDim)
            guard llama_batch_ext_set_embd_state(batch, 0, embd) else { return false }
            guard llama_batch_ext_set_pos(batch, 0, positions) else { return false }
            llama_batch_ext_set_output_logits(batch, 0, true)
            guard llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { return false }
            return llama_get_logits_ith(ctx, 0) != nil
        }
        llama_memory_clear(llama_get_memory(ctx), false)
        return ok
    }

    /// Loads LLM + mmproj into RAM/Metal, creates the inference
    /// context, prepares the sampler chain. Heavy — caller should
    /// dispatch on a background Task. Throws and cleans up on any
    /// step's failure.
    /// Reads `dflash.block_size` from a draft GGUF header without loading weights.
    private static func readDFlashBlockSize(path: String) -> Int? {
        guard let gguf = gguf_init_from_file(path, gguf_init_params(no_alloc: true, ctx: nil)) else {
            return nil
        }
        defer { gguf_free(gguf) }
        let keyID = gguf_find_key(gguf, "dflash.block_size")
        guard keyID >= 0 else { return nil }
        switch gguf_get_kv_type(gguf, keyID) {
        case GGUF_TYPE_UINT32:
            return Int(gguf_get_val_u32(gguf, keyID))
        case GGUF_TYPE_INT32:
            return Int(gguf_get_val_i32(gguf, keyID))
        default:
            return nil
        }
    }

    init(
        llmPath: String,
        mmprojPath: String? = nil,
        draftModelPath: String? = nil,
        nThreads: Int32 = Int32(ProcessInfo.processInfo.activeProcessorCount),
        nThreadsBatch: Int32? = nil,
        contextSize: UInt32 = 4096,
        batchSize: UInt32? = nil,
        gpuLayers: Int32 = 999,
        enableAudio: Bool = false,
        maxContextSize: UInt32? = nil,
        kvBudgetBytes: Int64 = 0,
        streamMoEExpertsFromStorage: Bool = false,
        lazyModeOn: Bool = false,
        moeCacheBytes: Int64 = 0,
        moeRoutingBias: Float = 0,
        precomputedLayout: GGUFWeightLayout? = nil,
        onLoadProgress: (@Sendable (Double) -> Void)? = nil,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) throws {
        let resolvedBatchThreads = max(nThreads, nThreadsBatch ?? nThreads)
        self.configuredThreads = nThreads
        self.configuredBatchThreads = resolvedBatchThreads
        let clampedBias: Float = (moeRoutingBias.isFinite && moeRoutingBias > 0) ? min(moeRoutingBias, 1.0) : 0
        self.pendingMoERoutingBias.withLock { $0 = clampedBias }
        Self.ensureBackendInit()

        // 1–2. Load the text LLM and create the inference context.
        var layers = gpuLayers
        var streamMoE = streamMoEExpertsFromStorage
        var moeCache = moeCacheBytes
        let weightLayout = precomputedLayout ?? Self.inspectWeightLayout(llmPath: llmPath)
        let useLazyOn = lazyModeOn || weightLayout.hasLazyTables
        let effectiveDraftPath: String? = (!enableAudio) ? draftModelPath : nil
        let requestedDFlashDraft: Int = {
            guard let draftPath = effectiveDraftPath else { return 0 }
            let blockSize = Self.readDFlashBlockSize(path: draftPath) ?? 16
            let cap = streamMoE
                ? GGUFLoadPolicy.dflashMoEStreamingMaxDraftTokens(
                    moeCacheBytes: moeCache,
                    moeExpertBytes: weightLayout.moeExpertBytes
                )
                : GGUFLoadPolicy.dflashDefaultMaxDraftTokens
            return max(0, min(blockSize - 1, cap))
        }()
        #if targetEnvironment(simulator)
        // The simulator's Metal driver traps while llama.cpp sets up the
        // 8-bit KV cache (MTLSimDevice newBufferWithLength → _xpc_api_misuse),
        // so text contexts run on the CPU there, like audio.
        if enableAudio || (maxContextSize != nil && mmprojPath == nil) { layers = 0 }
        #endif
        var kvBudget = kvBudgetBytes
        var batchOverride = batchSize
        var allowFP16ForDFlash = true
        // Text-only GPU contexts may carry an embedded MTP draft (loaded
        // lazily with the trunk) and use a 4-bit K/V cache while routed MoE
        // experts stream from storage. `n_rs_seq = 1` lets a rejected MTP draft
        // roll back with one recurrent-snapshot trim; DFlash2 requests
        // `requestedDFlashDraft + 1` snapshots (8 for maxDraft 7) for LFM3
        // ShortConv rollback with one slot of margin.
        func load() throws -> (model: OpaquePointer, ctx: OpaquePointer, nCtx: UInt32, nBatch: UInt32, quantizedKV: Bool, usedQ4KV: Bool) {
            let textEligible = mmprojPath == nil && !enableAudio && layers > 0
            let useFP16ForDFlash = allowFP16ForDFlash && GGUFLoadPolicy.prefersFP16KV(
                hasDFlashDraft: requestedDFlashDraft > 0,
                usesGPU: layers > 0,
                streamMoEExpertsFromStorage: streamMoE,
                kvBudgetBytes: kvBudget,
                kvBytesPerTokenQ8: weightLayout.kvBytesPerToken,
                targetContext: maxContextSize ?? contextSize
            )
            let wantsQuantizedKV = maxContextSize != nil && mmprojPath == nil && !enableAudio && !useFP16ForDFlash
            let wantsMTP = GGUFLoadPolicy.mtpDraftingEnabled
                && textEligible
                && effectiveDraftPath == nil
            let nRsSeq: Int32 = requestedDFlashDraft > 0
                ? Int32(requestedDFlashDraft + 1)
                : (wantsMTP ? 1 : 0)
            return try Self.loadModelAndContext(
                llmPath: llmPath, gpuLayers: layers, nThreads: nThreads,
                nThreadsBatch: resolvedBatchThreads,
                contextSize: contextSize, batchSize: batchOverride,
                maxContextSize: maxContextSize, kvBudgetBytes: kvBudget,
                quantizedKV: wantsQuantizedKV,
                enableAudio: enableAudio,
                streamMoEExpertsFromStorage: streamMoE,
                lazyModeOn: useLazyOn,
                moeCacheBytes: moeCache,
                moeRoutingBias: clampedBias,
                loadMTP: wantsMTP,
                q4KV: GGUFLoadPolicy.prefersQ4KV(
                    streamMoEExpertsFromStorage: streamMoE && layers > 0,
                    quantizedKV: wantsQuantizedKV),
                nRsSeq: nRsSeq,
                nSeqMax: (requestedDFlashDraft > 0 && !streamMoE)
                    ? UInt32(GGUFLoadPolicy.dflashMaxVerifyBranches)
                    : 1,
                kvUnified: requestedDFlashDraft > 0 && !streamMoE,
                precomputedKVBytesPerToken: weightLayout.kvBytesPerToken,
                onProgress: onLoadProgress,
                shouldCancel: shouldCancel)
        }
        func stepDownPlacement(grownContext: Bool, usedBatch: UInt32 = 512) -> Bool {
            if usedBatch > 512 && batchOverride == nil {
                batchOverride = 512
                return true
            } else if moeCache > 2_147_483_648 {
                moeCache = 2_147_483_648
                return true
            } else if moeCache > 1_024 * 1024 * 1024 {
                moeCache = 1_024 * 1024 * 1024
                return true
            } else if moeCache > 0 {
                moeCache = 0
                return true
            } else if allowFP16ForDFlash && requestedDFlashDraft > 0 && mmprojPath == nil && !enableAudio && maxContextSize != nil {
                allowFP16ForDFlash = false
                return true
            } else if grownContext && kvBudget > 0 {
                kvBudget = 0
                return true
            } else if layers > 0 && !streamMoE && weightLayout.hasMoEExperts {
                streamMoE = true
                return true
            } else if layers > 0 {
                layers = 0
                streamMoE = false
                kvBudget = 0
                return true
            }
            return false
        }
        // Metal enforces its residency cap either during context creation
        // (`moe_cache` / grown KV allocation) or asynchronously when a command
        // buffer runs. Prove the placement with one decode; on failure step
        // down: 1024→512 batch → release the MoE device cache → shrink KV to
        // the 4K floor → stream routed MoE experts from clean mmap'd storage →
        // fall back to CPU.
        var loaded: (model: OpaquePointer, ctx: OpaquePointer, nCtx: UInt32, nBatch: UInt32, quantizedKV: Bool, usedQ4KV: Bool)
        while true {
            do {
                let candidate = try load()
                onLoadProgress?(0.93)
                let proofStart = DispatchTime.now().uptimeNanoseconds
                let proven = layers == 0 || Self.decodesOneToken(ctx: candidate.ctx, model: candidate.model)
                Diagnostics.shared.breadcrumb(
                    "GGUF residency proof · ok=\(proven) · ms=\((DispatchTime.now().uptimeNanoseconds - proofStart) / 1_000_000)",
                    category: "assistant"
                )
                if proven {
                    loaded = candidate
                    break
                }
                llama_free(candidate.ctx)
                llama_model_free(candidate.model)
                if !stepDownPlacement(grownContext: candidate.nCtx > contextSize, usedBatch: candidate.nBatch) {
                    throw LlamaCppError.contextInitFailed
                }
            } catch LlamaCppError.contextInitFailed {
                let activeMoE = (streamMoE && layers > 0) ? moeCache : 0
                let postAllocationSpare = GGUFLoadPolicy.postAllocationSpareMemory(
                    availableBytes: MemoryAdvisor.availableMemoryForModel,
                    moeCacheBytes: activeMoE,
                    kvBudgetBytes: kvBudget
                )
                let attemptedBatch = batchOverride ?? GGUFLoadPolicy.preferredBatchSize(
                    contextSize: maxContextSize ?? contextSize,
                    streamMoEExpertsFromStorage: streamMoE && layers > 0,
                    spareMemoryBytes: postAllocationSpare
                )
                if !stepDownPlacement(grownContext: kvBudget > 0, usedBatch: attemptedBatch) {
                    throw LlamaCppError.contextInitFailed
                }
            }
        }
        let m = loaded.model
        let c = loaded.ctx
        self.requestedGPULayers = gpuLayers
        self.usesGPU = layers > 0
        self.streamsMoEExpertsFromStorage = layers > 0 && streamMoE
        self.activeMoECacheBytes = (layers > 0 && streamMoE) ? moeCache : 0
        self.layoutMoEExpertBytes = weightLayout.moeExpertBytes
        self.configuredContextSize = loaded.nCtx
        self.configuredBatchSize = loaded.nBatch
        self.usesQuantizedKV = loaded.quantizedKV
        self.usesQ4KV = loaded.usedQ4KV
        // Record MTP eligibility now, but defer `LLAMA_CONTEXT_TYPE_MTP`
        // creation + 192 MiB cache allocation + Layer-40 warmup until the
        // post-ready background prewarm so "Preparing…" finishes as soon as
        // the target context is proven ready.
        var resolvedDepth = 0
        var draftMoECache: Int64 = 0
        if GGUFLoadPolicy.mtpDraftingEnabled, mmprojPath == nil, !enableAudio,
           maxContextSize != nil, layers > 0, effectiveDraftPath == nil {
            resolvedDepth = GGUFLoadPolicy.mtpDraftDepth(
                nLayerNextN: Int(llama_model_n_layer_nextn(m)),
                usesGPU: true,
                spareMemoryBytes: MemoryAdvisor.availableMemoryForModel - GGUFLoadPolicy.mtpRuntimeReserveBytes
            )
            if resolvedDepth > 0 {
                draftMoECache = GGUFLoadPolicy.mtpMoECacheBudget(
                    mainMoECacheBytes: (streamMoE && layers > 0) ? moeCache : 0,
                    streamMoEExpertsFromStorage: streamMoE && layers > 0
                )
            }
        }
        self.mtpCtx = nil
        self.mtpDepth = 0
        self.mtpEmbedDim = 0
        self.mtpDraftTargetDepth = resolvedDepth
        self.mtpDraftMoECacheBytes = draftMoECache
        self.mtpDraftPendingInit = resolvedDepth > 0
        self.model = m
        self.ctx = c
        self.usesLFM3VisionTemplate = Self.isLFM3VisionIdentity(llmPath)
            || Self.modelName(m).map(Self.isLFM3VisionIdentity) == true

        // A standalone text GGUF is complete without an mmproj. Keep the
        // llama context and build the normal sampler, then return before the
        // multimodal setup. This chain serves describe()-less text fallback
        // paths; per-request chains with user settings are built in
        // generateText().
        guard let mmprojPath else {
            let samplerParams = llama_sampler_chain_default_params()
            guard let chain = llama_sampler_chain_init(samplerParams) else {
                llama_free(c)
                llama_model_free(m)
                self.ctx = nil; self.model = nil
                throw LlamaCppError.samplerInitFailed
            }
            llama_sampler_chain_add(chain, llama_sampler_init_temp(0.7))
            llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.9, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_dist(UInt32.random(in: 1...UInt32.max)))
            self.sampler = chain
            if let draftPath = effectiveDraftPath {
                setupDFlash2Draft(
                    path: draftPath,
                    targetModel: m,
                    targetCtx: c,
                    gpuLayers: usesGPU ? layers : 0
                )
            }
            onLoadProgress?(1.0)
            return
        }

        onLoadProgress?(0.95)

        // 3. Load the multimodal projector. mtmd_init_from_file
        //    binds it to the LLM and returns a context that
        //    handles tokenization + image-to-embedding as one unit.
        var mtmdParams = mtmd_context_params_default()
        // Keep the projector on the same device as the backbone: if the LLM
        // fell back to CPU (`usesGPU == false`), forcing Metal for mmproj can
        // fail prefill on low-memory devices.
        mtmdParams.use_gpu = usesGPU
        #if targetEnvironment(simulator)
        if enableAudio || usesLFM3VisionTemplate { mtmdParams.use_gpu = false }
        #endif
        mtmdParams.print_timings = false
        mtmdParams.n_threads = nThreads
        mtmdParams.image_marker = nil           // deprecated; use media_marker
        mtmdParams.media_marker = mtmd_default_marker()
        mtmdParams.warmup = true                // run a dummy encode to flush Metal pipelines
        guard let mc = mtmd_init_from_file(mmprojPath, m, mtmdParams) else {
            llama_free(c)
            llama_model_free(m)
            self.ctx = nil; self.model = nil
            throw LlamaCppError.mmprojLoadFailed(mmprojPath)
        }
        self.mtmdCtx = mc
        onLoadProgress?(1.0)

        // 4. Vision-support sanity check — catches the case where
        //    the user paired a wrong mmproj (e.g. audio) with the
        //    LLM. Better to fail load than to hit a confusing
        //    decode error later.
        guard enableAudio ? mtmd_support_audio(mc) : mtmd_support_vision(mc) else {
            mtmd_free(mc)
            llama_free(c)
            llama_model_free(m)
            self.mtmdCtx = nil; self.ctx = nil; self.model = nil
            throw LlamaCppError.visionUnsupported
        }

        // 5. Sampler chain: temperature 0.7 + top-p 0.9 + dist
        //    seeding (random per-instance). Mirrors mtmd-cli's
        //    defaults — produces grounded, low-repetition captions
        //    without runaway top-k weirdness.
        let samplerParams = llama_sampler_chain_default_params()
        guard let chain = llama_sampler_chain_init(samplerParams) else {
            mtmd_free(mc)
            llama_free(c)
            llama_model_free(m)
            self.mtmdCtx = nil; self.ctx = nil; self.model = nil
            throw LlamaCppError.samplerInitFailed
        }
        if usesLFM3VisionTemplate {
            llama_sampler_chain_add(chain, llama_sampler_init_penalties(
                llama_vocab_n_tokens(llama_model_get_vocab(m)), 64, 1.1, 0, 0
            ))
            llama_sampler_chain_add(chain, llama_sampler_init_top_k(50))
            llama_sampler_chain_add(chain, llama_sampler_init_top_p(1.0, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_temp(0.1))
        } else {
            llama_sampler_chain_add(chain, llama_sampler_init_temp(0.7))
            llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.9, 1))
        }
        llama_sampler_chain_add(chain, llama_sampler_init_dist(UInt32.random(in: 1...UInt32.max)))
        self.sampler = chain
        if let draftPath = effectiveDraftPath {
            setupDFlash2Draft(
                path: draftPath,
                targetModel: m,
                targetCtx: c,
                gpuLayers: usesGPU ? layers : 0
            )
        }
    }

    deinit {
        if let s = sampler { llama_sampler_free(s) }
        if let mc = mtmdCtx { mtmd_free(mc) }
        // Free batches before their owning contexts, and `dflashCtx` before `ctx`
        // because it holds `ctx_other = ctx`.
        if let db = dflashDraftBatch { llama_batch_ext_free(db) }
        if let ib = dflashInjectBatch { llama_batch_ext_free(ib) }
        if let dc = dflashCtx { llama_free(dc) }
        if let dm = dflashModel { llama_model_free(dm) }
        if let mb = mtpDraftBatch { llama_batch_ext_free(mb) }
        if let cb = mtpCatchUpBatch { llama_batch_ext_free(cb) }
        if let vb = mtpVerifyBatch { llama_batch_free(vb) }
        if let d = mtpCtx { llama_free(d) }
        if let c = ctx { llama_free(c) }
        if let m = model { llama_model_free(m) }
    }

    // MARK: - Text generation

    /// Sampler settings for one text-generation request. Built into a fresh
    /// llama.cpp chain per call in the canonical order (penalties → top-k →
    /// top-p → temp → dist), so the user's settings actually reach imported
    /// GGUF models — the previous init-time chain hardcoded temp 0.7 /
    /// top-p 0.9 and silently ignored every sampler knob.
    struct GGUFSamplerSpec: Sendable {
        var temperature: Float = 0.7
        var topP: Float = 0.9
        var topK: Int32 = 0                // 0 = disabled
        var repetitionPenalty: Float = 1.0 // 1.0 = disabled
        var seed: UInt32? = nil            // nil = random per request
    }

    /// Tokens the repetition penalty looks back over (llama.cpp's default).
    /// This was -1, which `llama_sampler_init_penalties` clamps to 0 and
    /// treats as "disabled" (only llama.cpp's CLI layer reads -1 as the whole
    /// context), so the setting never reached a GGUF chat and a looping
    /// model ran to the token limit.
    private static let repetitionWindow: Int32 = 64

    /// Result of a text-generation run.
    struct GGUFTextResult: Sendable {
        let tokensPerSecond: Double
        /// True when the run ended because the output/context budget ran out
        /// rather than at an end-of-generation token — the reply is truncated
        /// and the UI should say so instead of presenting it as complete.
        let hitTokenLimit: Bool
        let promptTokens: Int
        let outputTokens: Int
        var audioSamples: [Float] = []
        var audioSampleRate: Double = 24_000
    }

    /// Captures a bounded `PARTIAL_ONLY` state checkpoint (recurrent DeltaNet /
    /// SWA state, excluding full-attention KV) so hybrid models can roll back
    /// cleanly on later turns without re-prefilling from token 0. Pure-KV
    /// models return size 0 and skip checkpointing automatically.
    private func capturePartialCheckpoint(ctx: OpaquePointer, tokens: [llama_token]) {
        guard !tokens.isEmpty else { return }
        let flags = llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
        let stateSize = llama_state_seq_get_size_ext(ctx, 0, flags)
        let maxSingleCheckpointBytes = 96 * 1024 * 1024
        guard stateSize > 0, stateSize <= maxSingleCheckpointBytes else { return }
        let available = MemoryAdvisor.availableMemoryForModel
        guard available >= Int64(stateSize) + 1_200_000_000 else { return }
        var buffer = [UInt8](repeating: 0, count: stateSize)
        let written = buffer.withUnsafeMutableBufferPointer { ptr in
            llama_state_seq_get_data_ext(ctx, ptr.baseAddress, ptr.count, 0, flags)
        }
        guard written > 0, written <= stateSize else { return }
        if written < stateSize {
            buffer.removeSubrange(written..<stateSize)
        }
        let maxStored = available >= Int64(written) * 2 + 1_500_000_000 ? 2 : 1
        let checkpoint = PartialStateCheckpoint(
            tokens: tokens,
            data: buffer,
            draftPending: mtpCtx != nil ? pendingMTPState : nil,
            draftSynced: mtpSyncedTokens
        )
        tokenCacheLock.withLock { state in
            state.checkpoints.removeAll { $0.tokens.count == tokens.count }
            state.checkpoints.append(checkpoint)
            if state.checkpoints.count > maxStored {
                if maxStored == 2, let first = state.checkpoints.first, let last = state.checkpoints.last {
                    state.checkpoints = [first, last]
                } else if let last = state.checkpoints.last {
                    state.checkpoints = [last]
                }
            }
        }
    }

    /// Initializes the optional embedded MTP draft context on the exclusive
    /// decode thread (after `state = .ready`), keeping initial model load fast.
    private func prepareMTPDraftIfNeeded() {
        guard mtpDraftPendingInit, mtpCtx == nil, mtmdCtx == nil,
              let m = model, let c = ctx, mtpDraftTargetDepth > 0 else { return }
        if Task.isCancelled || prewarmCancelFlag.withLock({ $0 }) || cancelFlag.withLock({ $0 }) {
            return
        }
        mtpDraftPendingInit = false
        var draftParams = llama_context_default_params()
        draftParams.ctx_type = LLAMA_CONTEXT_TYPE_MTP
        draftParams.n_ctx = configuredContextSize
        draftParams.n_batch = 512
        draftParams.n_ubatch = 512
        draftParams.n_threads = configuredThreads
        draftParams.n_threads_batch = configuredBatchThreads
        draftParams.n_rs_seq = 0
        if usesQuantizedKV {
            draftParams.type_k = usesQ4KV ? GGML_TYPE_Q4_0 : GGML_TYPE_Q8_0
            draftParams.type_v = draftParams.type_k
            draftParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        }
        draftParams.moe_cache_size = Int(mtpDraftMoECacheBytes)
        guard let draft = llama_init_from_model(m, draftParams) else {
            Diagnostics.shared.breadcrumb(
                "GGUF MTP draft context unavailable · falling back to standard decoding",
                category: "assistant"
            )
            return
        }
        llama_set_embeddings_nextn(draft, true, false)
        // The width the draft context reads, not `n_embd_out`: Qwen 4 hands its
        // MTP head every hyper-connection stream (hc × n_embd), and llama.cpp
        // refuses a state row of any other size.
        let embedDim = Int(llama_model_n_embd_nextn(m))
        if Self.mtpDraftWarmup(model: m, ctx: draft, embedDim: embedDim) {
            llama_set_embeddings_nextn(c, true, false)
            mtpCtx = draft
            mtpDraftBatch = llama_batch_ext_init(draft)
            mtpCatchUpBatch = llama_batch_ext_init(draft)
            if mtpVerifyBatch == nil {
                mtpVerifyBatch = llama_batch_init(2, 0, 1)
            }
            mtpDepth = mtpDraftTargetDepth
            mtpEmbedDim = embedDim
            mtpDraftCommittedPosition = nil
            tokenCacheLock.withLock { $0.mtpReady = true }
            Diagnostics.shared.breadcrumb(
                "GGUF MTP draft ready · depth=\(mtpDraftTargetDepth) · q4kv=\(usesQ4KV) · moeCache=\(mtpDraftMoECacheBytes)",
                category: "assistant"
            )
        } else {
            llama_free(draft)
            Diagnostics.shared.breadcrumb(
                "GGUF MTP draft warmup failed · falling back to standard decoding",
                category: "assistant"
            )
        }
    }

    /// Pre-prefills a static prompt prefix (e.g. the system prompt) in the
    /// background right after model load so Turn 1 only evaluates the user's
    /// tokens. Also initializes the deferred MTP draft context first so the
    /// warmed prefix populates both target and draft in one pass.
    func prewarmPrefix(_ prefixPrompt: String) {
        guard !hasLFM3AudioGenerator, let m = model, let c = ctx else { return }
        let acquired = textGenerationActive.withLock { active -> Bool in
            guard !active else { return false }
            active = true
            return true
        }
        guard acquired else { return Self.prewarmSkipped("context busy") }
        defer { textGenerationActive.withLock { $0 = false } }
        if Task.isCancelled || prewarmCancelFlag.withLock({ $0 }) || cancelFlag.withLock({ $0 }) {
            return Self.prewarmSkipped("cancelled before start")
        }
        prepareMTPDraftIfNeeded()
        guard !prefixPrompt.isEmpty else { return }
        if Task.isCancelled || prewarmCancelFlag.withLock({ $0 }) || cancelFlag.withLock({ $0 }) {
            return
        }

        let vocab = llama_model_get_vocab(m)
        let promptCString = prefixPrompt.utf8CString
        let promptByteCount = Int32(promptCString.count - 1)
        let required: Int32 = promptCString.withUnsafeBufferPointer { ptr in
            llama_tokenize(vocab, ptr.baseAddress, promptByteCount, nil, 0, true, true)
        }
        guard required < 0 else { return }
        var tokens = [llama_token](repeating: 0, count: Int(-required))
        let written: Int32 = promptCString.withUnsafeBufferPointer { ptr in
            tokens.withUnsafeMutableBufferPointer { buffer in
                llama_tokenize(
                    vocab, ptr.baseAddress, promptByteCount, buffer.baseAddress,
                    Int32(buffer.count), true, true
                )
            }
        }
        guard written > 0 else { return }
        tokens.removeSubrange(Int(written)..<tokens.count)
        let maxWarmTokens = Int(configuredContextSize) / 2
        guard !tokens.isEmpty, tokens.count <= maxWarmTokens else {
            return Self.prewarmSkipped("prefix \(tokens.count) tokens > \(maxWarmTokens)")
        }
        let vocabularySize = llama_vocab_n_tokens(vocab)
        guard tokens.allSatisfy({ $0 >= 0 && $0 < vocabularySize }) else { return Self.prewarmSkipped("token out of vocabulary") }

        let alreadyWarm = tokenCacheLock.withLock { $0.sequence.starts(with: tokens) }
        if alreadyWarm { return }

        func currentPrewarmHeadroom() -> Int64 {
            #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
            return MemoryAdvisor.processAvailableMemory
            #else
            return Int64.max
            #endif
        }
        let startHeadroom = currentPrewarmHeadroom()
        if startHeadroom > 0 && startHeadroom < GGUFLoadPolicy.prewarmMinimumHeadroomBytes {
            return Self.prewarmSkipped("low headroom · \(startHeadroom.formattedBytes)")
        }

        let chunkLimit = GGUFLoadPolicy.prewarmChunkSize(
            configuredBatch: configuredBatchSize,
            streamMoEExpertsFromStorage: streamsMoEExpertsFromStorage
        )
        Diagnostics.shared.breadcrumb(
            "GGUF prewarm start · tokens=\(tokens.count) · chunk=\(chunkLimit) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
            category: "assistant"
        )

        let mem = llama_get_memory(c)
        llama_memory_clear(mem, false)
        invalidateTokenCache()
        flushPendingMTPResetIfNeeded()
        flushPendingDFlashResetIfNeeded()

        var promptBatch = llama_batch_init(Int32(chunkLimit), 0, 1)
        defer { llama_batch_free(promptBatch) }

        llama_reset_moe_cache_stats(c)
        let prewarmStart = DispatchTime.now().uptimeNanoseconds
        var promptOffset = 0
        var chunkIndex = 0
        let chunkCount = (tokens.count + chunkLimit - 1) / chunkLimit
        while promptOffset < tokens.count {
            if Task.isCancelled || prewarmCancelFlag.withLock({ $0 }) || cancelFlag.withLock({ $0 }) {
                break
            }
            let liveHeadroom = currentPrewarmHeadroom()
            if liveHeadroom > 0 && liveHeadroom < GGUFLoadPolicy.prewarmMinimumHeadroomBytes {
                Diagnostics.shared.breadcrumb(
                    "GGUF prewarm paused · low headroom · tokens=\(promptOffset)/\(tokens.count) · headroom=\(liveHeadroom)",
                    category: "assistant"
                )
                break
            }
            let count = min(chunkLimit, tokens.count - promptOffset)
            promptBatch.n_tokens = Int32(count)
            for localIndex in 0..<count {
                let globalIndex = promptOffset + localIndex
                promptBatch.token[localIndex] = tokens[globalIndex]
                promptBatch.pos[localIndex] = llama_pos(globalIndex)
                promptBatch.n_seq_id[localIndex] = 1
                promptBatch.seq_id[localIndex]?.pointee = 0
                promptBatch.logits[localIndex] = 0
            }
            let status = llama_decode(c, promptBatch)
            guard status == 0 else {
                llama_memory_clear(mem, false)
                invalidateTokenCache()
                return Self.prewarmSkipped("decode failed · status=\(status) · chunk=\(chunkIndex + 1)/\(chunkCount)")
            }
            if mtpActive {
                // Keep the draft context aligned chunk-by-chunk so its
                // h_nextn state rows are consumed while still addressable.
                _ = mtpCatchUp(
                    target: c,
                    tokensInRange: Array(tokens[promptOffset..<(promptOffset + count)]),
                    positionBase: promptOffset,
                    firstState: promptOffset == 0
                        ? [Float](repeating: 0, count: mtpEmbedDim)
                        : nil
                )
            }
            if dflashActive {
                let positions = (0..<count).map { llama_pos(promptOffset + $0) }
                _ = dflashInjectFromTarget(target: c, rowStart: 0, positions: positions)
            }
            promptOffset += count
            chunkIndex += 1
            let warmed = Array(tokens[0..<promptOffset])
            tokenCacheLock.withLock { state in
                state.sequence = warmed
                state.usableForContinue = false
            }
        }
        if promptOffset == tokens.count {
            capturePartialCheckpoint(ctx: c, tokens: tokens)
            if dflashActive,
               let anchorToken = tokens.last,
               !Task.isCancelled && !prewarmCancelFlag.withLock({ $0 }) && !cancelFlag.withLock({ $0 }) {
                var warmRNG: DFlash2RNG? = nil
                let baseWarm = min(dflashMaxDraftTokens, GGUFLoadPolicy.dflashBaseDraftTokens)
                if baseWarm >= 1, promptOffset + baseWarm + 1 <= Int(configuredContextSize) {
                    _ = dflashDraft(
                        anchor: anchorToken,
                        position: promptOffset,
                        maxDraft: baseWarm,
                        temperature: 0,
                        allowTwoBranch: false,
                        rng: &warmRNG
                    )
                }
                if dflashMaxDraftTokens > baseWarm,
                   promptOffset + dflashMaxDraftTokens + 1 <= Int(configuredContextSize),
                   !Task.isCancelled && !prewarmCancelFlag.withLock({ $0 }) && !cancelFlag.withLock({ $0 }) {
                    _ = dflashDraft(
                        anchor: anchorToken,
                        position: promptOffset,
                        maxDraft: dflashMaxDraftTokens,
                        temperature: 0,
                        allowTwoBranch: false,
                        rng: &warmRNG
                    )
                }
            }
            logMoECacheStats(context: c, label: "prewarm")
            Diagnostics.shared.breadcrumb(
                "GGUF prewarm complete · tokens=\(tokens.count) · chunks=\(chunkCount) · ms=\((DispatchTime.now().uptimeNanoseconds - prewarmStart) / 1_000_000)",
                category: "assistant"
            )
        } else if promptOffset > 0 {
            logMoECacheStats(context: c, label: "prewarm")
            Diagnostics.shared.breadcrumb(
                "GGUF prewarm partial · tokens=\(promptOffset)/\(tokens.count) · chunks=\(chunkIndex)/\(chunkCount) · ms=\((DispatchTime.now().uptimeNanoseconds - prewarmStart) / 1_000_000)",
                category: "assistant"
            )
        }
    }

    private static func prewarmSkipped(_ reason: String) {
        Diagnostics.shared.breadcrumb("GGUF prewarm skipped · \(reason)", category: "assistant")
    }

    // MARK: - Embedded MTP speculative decoding

    /// True while the draft context can accelerate this generation.
    private var mtpActive: Bool {
        mtpCtx != nil && mtpRunAvailable && mtpDepth > 0 && mtmdCtx == nil
    }

    /// Clears the draft context's memory and sync bookkeeping. Called whenever
    /// the target's own history is dropped so the catch-up rebuilds in
    /// lockstep from the next full prefill.
    private func resetMTPDraft() {
        guard let draft = mtpCtx else { return }
        llama_memory_clear(llama_get_memory(draft), true)
        mtpSyncedTokens = 0
        mtpDraftCommittedPosition = nil
        pendingMTPState = []
        mtpRunAvailable = true
    }

    /// Advances `pendingMTPState` and `mtpSyncedTokens` when `mtpDraftOne`
    /// already committed the current token into `mtpCtx` at `frontier`.
    private func mtpAdvanceCommittedState(
        target: OpaquePointer,
        targetRowIndex: Int,
        newSyncedTokens: Int
    ) -> Bool {
        guard let row = llama_get_embeddings_nextn_ith(target, Int32(targetRowIndex)) else {
            mtpDraftCommittedPosition = nil
            mtpRunAvailable = false
            return false
        }
        pendingMTPState = Array(UnsafeBufferPointer(start: row, count: mtpEmbedDim))
        mtpSyncedTokens = newSyncedTokens
        mtpDraftCommittedPosition = nil
        return true
    }

    /// Mirrors one target-decoded token range into the draft context
    /// (`llama_batch_ext` + `llama_process`), pairing each token with the
    /// target's unmasked `h_nextn` row of the preceding position — the exact
    /// pattern of `common_speculative_impl_draft_mtp::process()` in
    /// llama.cpp. `positionBase` is both the draft's sync point and the
    /// position of the first token. Returns false and degrades the run when
    /// the draft cannot be kept aligned; the target is never touched.
    private func mtpCatchUp(
        target: OpaquePointer,
        tokensInRange: [llama_token],
        positionBase: Int,
        firstState: [Float]?,
        targetRowOffset: Int = 0
    ) -> Bool {
        guard let draft = mtpCtx, mtpRunAvailable, !tokensInRange.isEmpty else {
            return tokensInRange.isEmpty
        }
        if let committed = mtpDraftCommittedPosition {
            if positionBase <= committed {
                _ = llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(positionBase), -1)
            }
            mtpDraftCommittedPosition = nil
        }
        if positionBase == 0 {
            if mtpSyncedTokens > 0 { resetMTPDraft() }
        } else if positionBase < mtpSyncedTokens {
            // Truncate the stale draft tail (rejected rounds, rollbacks).
            guard llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(positionBase), -1) else {
                mtpRunAvailable = false
                return false
            }
        } else if positionBase > mtpSyncedTokens {
            // Gap: some target tokens were never mirrored and their h_nextn
            // rows are gone. Standard decoding until a from-zero prefill.
            mtpRunAvailable = false
            return false
        }
        let state = firstState ?? pendingMTPState
        guard state.count == mtpEmbedDim else {
            mtpRunAvailable = false
            return false
        }
        let count = tokensInRange.count
        var flat = [Float](repeating: 0, count: count * mtpEmbedDim)
        flat.replaceSubrange(0..<mtpEmbedDim, with: state)
        for k in 1..<count {
            guard let row = llama_get_embeddings_nextn_ith(target, Int32(targetRowOffset + k - 1)) else {
                mtpRunAvailable = false
                return false
            }
            flat.replaceSubrange((k * mtpEmbedDim)..<((k + 1) * mtpEmbedDim),
                                 with: UnsafeBufferPointer(start: row, count: mtpEmbedDim))
        }
        let ownedBatch: OpaquePointer?
        let batch: OpaquePointer
        if let reusable = mtpCatchUpBatch {
            ownedBatch = nil
            batch = reusable
        } else {
            guard let fresh = llama_batch_ext_init(draft) else {
                mtpRunAvailable = false
                return false
            }
            ownedBatch = fresh
            batch = fresh
        }
        defer { if let ownedBatch { llama_batch_ext_free(ownedBatch) } }
        llama_batch_ext_clear(batch)
        let decoded = flat.withUnsafeMutableBufferPointer { buf -> Bool in
            let base = buf.baseAddress!
            for k in 0..<count {
                let idx = llama_batch_ext_add_token(batch, 0, tokensInRange[k])
                guard idx >= 0 else { return false }
                let embd = llama_embd(data: base + k * mtpEmbedDim, n_rows: 1, n_embd: mtpEmbedDim)
                guard llama_batch_ext_set_embd_state(batch, idx, embd) else { return false }
                var positions: [llama_pos] = [llama_pos(positionBase + k)]
                guard llama_batch_ext_set_pos(batch, idx, positions) else { return false }
            }
            return llama_process(draft, LLAMA_PROCESS_TYPE_DECODE, batch) == 0
        }
        guard decoded else {
            mtpRunAvailable = false
            return false
        }
        // The pending state for the next draft step is the target's h_nextn
        // row of the last token in this range (llama.cpp accept()/process()).
        guard let lastRow = llama_get_embeddings_nextn_ith(target, Int32(targetRowOffset + count - 1)) else {
            mtpRunAvailable = false
            return false
        }
        pendingMTPState = Array(UnsafeBufferPointer(start: lastRow, count: mtpEmbedDim))
        mtpSyncedTokens = positionBase + count
        return true
    }

    /// Greedy draft gate — skip low-confidence drafts like llama.cpp's
    /// `--spec-p-min`, since a rejected verification costs a rollback.
    private static let mtpDraftPMin: Float = 0.55

    /// Computes the greedy top-1 token and exact softmax probability using a
    /// single scan + exact top1-top2 margin early-reject + Accelerate vDSP/vvexpf.
    static func greedyTopTokenProbability(
        logits: UnsafePointer<Float>,
        count: Int,
        pMin: Float
    ) -> (token: Int32, probability: Float)? {
        var scratch: [Float] = []
        return greedyTopTokenProbability(logits: logits, count: count, pMin: pMin, scratch: &scratch)
    }

    static func greedyTopTokenProbability(
        logits: UnsafePointer<Float>,
        count: Int,
        pMin: Float,
        scratch: inout [Float]
    ) -> (token: Int32, probability: Float)? {
        guard count > 0 else { return nil }
        var top1Idx = 0
        var top1Val = logits[0]
        var top2Val = -Float.infinity
        for i in 1..<count {
            let v = logits[i]
            if v > top1Val {
                top2Val = top1Val
                top1Val = v
                top1Idx = i
            } else if v > top2Val {
                top2Val = v
            }
        }
        guard top1Val.isFinite else { return nil }
        if count == 1 {
            return (0, 1.0)
        }
        // Exact early reject: p1 <= 1 / (1 + exp(top2 - top1)).
        if pMin > 0 && pMin < 1 {
            let margin = logf(pMin / (1.0 - pMin))
            if (top1Val - top2Val) < margin {
                return nil
            }
        }
        if scratch.count < count {
            scratch = [Float](repeating: 0, count: count)
        }
        var negMax = -top1Val
        var n = Int32(count)
        var sum: Float = 0
        scratch.withUnsafeMutableBufferPointer { buf in
            guard let dst = buf.baseAddress else { return }
            vDSP_vsadd(logits, 1, &negMax, dst, 1, vDSP_Length(count))
            vvexpf(dst, dst, &n)
            vDSP_sve(dst, 1, &sum, vDSP_Length(count))
        }
        guard sum > 0 && sum.isFinite else { return nil }
        let prob = 1.0 / sum
        guard prob >= pMin else { return nil }
        return (Int32(top1Idx), prob)
    }

    /// One speculative draft step: decode (`token` at `position`) with the
    /// pending `h_nextn` state on the MTP context and take the greedy top
    /// candidate. Keeps `position` committed in `mtpCtx` on success so the
    /// loop avoids re-decoding `current` on reject/skip and only decodes
    /// `draft.token` on accept.
    private func mtpDraftOne(
        token: llama_token,
        position: Int,
        vocab: OpaquePointer
    ) -> (token: llama_token, probability: Float)? {
        guard let draft = mtpCtx, mtpRunAvailable,
              pendingMTPState.count == mtpEmbedDim else { return nil }
        if let committed = mtpDraftCommittedPosition {
            _ = llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(committed), -1)
            mtpDraftCommittedPosition = nil
        }
        let ownedBatch: OpaquePointer?
        let batch: OpaquePointer
        if let reusable = mtpDraftBatch {
            ownedBatch = nil
            batch = reusable
        } else {
            guard let fresh = llama_batch_ext_init(draft) else { return nil }
            ownedBatch = fresh
            batch = fresh
        }
        defer { if let ownedBatch { llama_batch_ext_free(ownedBatch) } }
        llama_batch_ext_clear(batch)
        var state = pendingMTPState
        return state.withUnsafeMutableBufferPointer { buf -> (token: llama_token, probability: Float)? in
            guard llama_batch_ext_add_token(batch, 0, token) >= 0 else { return nil }
            let embd = llama_embd(data: buf.baseAddress, n_rows: 1, n_embd: mtpEmbedDim)
            guard llama_batch_ext_set_embd_state(batch, 0, embd) else { return nil }
            var positions: [llama_pos] = [llama_pos(position)]
            guard llama_batch_ext_set_pos(batch, 0, positions) else { return nil }
            llama_batch_ext_set_output_logits(batch, 0, true)
            guard llama_process(draft, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else {
                _ = llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(position), -1)
                mtpDraftCommittedPosition = nil
                return nil
            }
            // Keep `position` committed even if confidence falls below pMin;
            // the caller advances `pendingMTPState` in place or trims on rollback.
            mtpDraftCommittedPosition = position
            guard let logits = llama_get_logits_ith(draft, 0) else { return nil }
            let nVocab = Int(llama_vocab_n_tokens(vocab))
            guard let drafted = Self.greedyTopTokenProbability(
                logits: logits,
                count: nVocab,
                pMin: Self.mtpDraftPMin,
                scratch: &mtpDraftScratch
            ) else {
                return nil
            }
            return (llama_token(drafted.token), drafted.probability)
        }
    }

    /// Speculative decode loop for a context whose KV already ends at
    /// `frontierStart` tokens with fresh logits for the next position.
    /// Emits the exact sampler sequence through `onToken`; end-of-generation
    /// tokens are excluded from the returned ids, matching the plain loop.
    /// Each round decodes the pending token together with one draft in a
    /// single target pass; a rejected draft is trimmed with one
    /// recurrent-snapshot rollback (`n_rs_seq = 1`).
    private func runMTPFrontierLoop(
        target c: OpaquePointer,
        sampler samp: UnsafeMutablePointer<llama_sampler>,
        vocab: OpaquePointer,
        frontierStart: Int,
        generationLimit: Int,
        onToken: (String) -> Void
    ) throws -> (generated: [llama_token], hitTokenLimit: Bool) {
        defer {
            if let draft = mtpCtx, let committed = mtpDraftCommittedPosition {
                _ = llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(committed), -1)
                mtpDraftCommittedPosition = nil
            }
        }
        var ownedVerifyBatch: llama_batch? = nil
        var verifyBatch: llama_batch
        if let reusable = mtpVerifyBatch {
            verifyBatch = reusable
        } else {
            let fresh = llama_batch_init(2, 0, 1)
            ownedVerifyBatch = fresh
            verifyBatch = fresh
        }
        defer { if let ownedVerifyBatch { llama_batch_free(ownedVerifyBatch) } }

        var pendingUTF8: [UInt8] = []
        func emit(_ id: llama_token) {
            let pieceBytes = Self.tokenPieceBytes(vocab: vocab, token: id)
            guard !pieceBytes.isEmpty else { return }
            pendingUTF8.append(contentsOf: pieceBytes)
            let (piece, tail) = Self.splitCompleteUTF8Prefix(pendingUTF8)
            pendingUTF8 = tail
            if !piece.isEmpty { onToken(piece) }
        }
        var stats = (drafted: 0, accepted: 0, rejected: 0, plain: 0)
        var generated: [llama_token] = []
        var frontier = frontierStart
        var hitTokenLimit = true
        // The frontier token: sampled from the current logits, emitted, and
        // decoded by the round that follows it.
        var pending: llama_token?
        var pendingDecoded = true
        if Task.isCancelled || cancelFlag.withLock({ $0 }) {
            throw cancelKeepingCache(promptCount: frontierStart, generated: [], decoded: 0)
        }
        let first = llama_sampler_sample(samp, c, -1)
        if llama_vocab_is_eog(vocab, first) {
            hitTokenLimit = false
        } else {
            emit(first)
            generated.append(first)
            pending = first
            pendingDecoded = false
        }
        while let current = pending, hitTokenLimit, generated.count < generationLimit {
            if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                throw cancelKeepingCache(
                    promptCount: frontierStart, generated: generated, decoded: frontier - frontierStart)
            }
            let canDraft = mtpActive
                && frontier + 1 < Int(configuredContextSize)
                && generated.count + 1 < generationLimit
            let drafted = canDraft
                ? mtpDraftOne(token: current, position: frontier, vocab: vocab)
                : nil
            if let draft = drafted {
                stats.drafted += 1
                verifyBatch.n_tokens = 2
                verifyBatch.token[0] = current
                verifyBatch.pos[0] = llama_pos(frontier)
                verifyBatch.n_seq_id[0] = 1
                verifyBatch.seq_id[0]?.pointee = 0
                verifyBatch.logits[0] = 1
                verifyBatch.token[1] = draft.token
                verifyBatch.pos[1] = llama_pos(frontier + 1)
                verifyBatch.n_seq_id[1] = 1
                verifyBatch.seq_id[1]?.pointee = 0
                verifyBatch.logits[1] = 1
                let status = llama_decode(c, verifyBatch)
                guard status == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(status)
                }
                let t0 = llama_sampler_sample(samp, c, 0)
                if t0 == draft.token {
                    if mtpDraftCommittedPosition == frontier,
                       let row0 = llama_get_embeddings_nextn_ith(c, 0) {
                        let row0Copy = Array(UnsafeBufferPointer(start: row0, count: mtpEmbedDim))
                        mtpDraftCommittedPosition = nil
                        mtpSyncedTokens = frontier + 1
                        _ = mtpCatchUp(
                            target: c,
                            tokensInRange: [draft.token],
                            positionBase: frontier + 1,
                            firstState: row0Copy,
                            targetRowOffset: 1
                        )
                    } else {
                        _ = mtpCatchUp(target: c, tokensInRange: [current, draft.token],
                                       positionBase: frontier, firstState: nil)
                    }
                    stats.accepted += 1
                    if llama_vocab_is_eog(vocab, t0) {
                        hitTokenLimit = false
                        pending = nil
                    } else {
                        let t1 = llama_sampler_sample(samp, c, 1)
                        emit(t0)
                        generated.append(t0)
                        if llama_vocab_is_eog(vocab, t1) {
                            hitTokenLimit = false
                            pending = nil
                        } else {
                            frontier += 2
                            if generated.count < generationLimit {
                                emit(t1)
                                generated.append(t1)
                                pending = t1
                                pendingDecoded = false
                            } else {
                                pending = nil
                                pendingDecoded = true
                            }
                        }
                    }
                } else {
                    // Rejected: trim the drafted cell from the target so the
                    // true token re-decodes over a clean position.
                    guard llama_memory_seq_rm(llama_get_memory(c), 0, llama_pos(frontier + 1), -1) else {
                        invalidateTokenCache()
                        throw LlamaCppError.decodeFailed(-1)
                    }
                    if mtpDraftCommittedPosition == frontier {
                        _ = mtpAdvanceCommittedState(
                            target: c,
                            targetRowIndex: 0,
                            newSyncedTokens: frontier + 1
                        )
                    } else {
                        _ = mtpCatchUp(target: c, tokensInRange: [current],
                                       positionBase: frontier, firstState: nil)
                    }
                    stats.rejected += 1
                    if llama_vocab_is_eog(vocab, t0) {
                        hitTokenLimit = false
                        pending = nil
                    } else {
                        emit(t0)
                        generated.append(t0)
                        frontier += 1
                        pending = t0
                        pendingDecoded = false
                    }
                }
            } else {
                // Plain round — drafting was skipped or unavailable.
                stats.plain += 1
                verifyBatch.n_tokens = 1
                verifyBatch.token[0] = current
                verifyBatch.pos[0] = llama_pos(frontier)
                verifyBatch.n_seq_id[0] = 1
                verifyBatch.seq_id[0]?.pointee = 0
                verifyBatch.logits[0] = 1
                let status = llama_decode(c, verifyBatch)
                guard status == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(status)
                }
                if mtpActive {
                    if mtpDraftCommittedPosition == frontier {
                        _ = mtpAdvanceCommittedState(
                            target: c,
                            targetRowIndex: 0,
                            newSyncedTokens: frontier + 1
                        )
                    } else {
                        _ = mtpCatchUp(target: c, tokensInRange: [current],
                                       positionBase: frontier, firstState: nil)
                    }
                }
                frontier += 1
                pendingDecoded = true
                if generated.count < generationLimit {
                    let next = llama_sampler_sample(samp, c, -1)
                    if llama_vocab_is_eog(vocab, next) {
                        hitTokenLimit = false
                        pending = nil
                    } else {
                        emit(next)
                        generated.append(next)
                        pending = next
                        pendingDecoded = false
                    }
                } else {
                    pending = nil
                }
            }
        }
        // Flush: when the output budget ran out mid-round, decode the final
        // frontier token so the target KV ends exactly at prompt + generated
        // (the continuation-cache contract).
        if hitTokenLimit, let current = pending, !pendingDecoded {
            verifyBatch.n_tokens = 1
            verifyBatch.token[0] = current
            verifyBatch.pos[0] = llama_pos(frontier)
            verifyBatch.n_seq_id[0] = 1
            verifyBatch.seq_id[0]?.pointee = 0
            verifyBatch.logits[0] = 1
            let status = llama_decode(c, verifyBatch)
            guard status == 0 else {
                invalidateTokenCache()
                throw LlamaCppError.decodeFailed(status)
            }
            if mtpActive {
                _ = mtpCatchUp(target: c, tokensInRange: [current],
                               positionBase: frontier, firstState: nil)
            }
        }
        if !pendingUTF8.isEmpty {
            onToken(String(decoding: pendingUTF8, as: UTF8.self))
        }
        Diagnostics.shared.breadcrumb(
            "GGUF MTP generation · drafted=\(stats.drafted) · accepted=\(stats.accepted) · rejected=\(stats.rejected) · plain=\(stats.plain) · tokens=\(generated.count)",
            category: "assistant"
        )
        return (generated, hitTokenLimit)
    }

    // MARK: - DFlash2 speculative decoding

    private var dflashActive: Bool {
        dflashCtx != nil && dflashRunAvailable && dflashMaxDraftTokens > 0
    }

    private func resetDFlashDraft() {
        guard let draft = dflashCtx else { return }
        llama_memory_clear(llama_get_memory(draft), true)
        dflashSyncedTokens = 0
        dflashRunAvailable = true
    }

    /// Releases the external DFlash2 draft context and model before `ctx` is
    /// freed so `ctx_other` can never dangle.
    private func teardownDFlashDraft() {
        if let db = dflashDraftBatch {
            llama_batch_ext_free(db)
            dflashDraftBatch = nil
        }
        if let ib = dflashInjectBatch {
            llama_batch_ext_free(ib)
            dflashInjectBatch = nil
        }
        if let dc = dflashCtx {
            llama_free(dc)
            dflashCtx = nil
        }
        if let dm = dflashModel {
            llama_model_free(dm)
            dflashModel = nil
        }
        dflashTargetLayerIds = []
        dflashUseDevFeatures = false
        dflashBlockSize = 0
        dflashSelectorTopK = 0
        dflashEmbedDim = 0
        dflashTargetEmbedDim = 0
        dflashMaskToken = LLAMA_TOKEN_NULL
        dflashSyncedTokens = 0
        dflashMaxDraftTokens = 0
        dflashSupportsTwoBranch = false
        dflashRunAvailable = false
    }

    /// Best-effort initialization of an external DFlash2 drafter bound to the
    /// already-loaded target context via `ctx_other`. Any admission or setup
    /// failure logs a breadcrumb and leaves the target model running normally.
    private func setupDFlash2Draft(
        path: String,
        targetModel: OpaquePointer,
        targetCtx: OpaquePointer,
        gpuLayers: Int32
    ) {
        let draftBytes = (((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value) ?? 0
        let blockHint = Self.readDFlashBlockSize(path: path) ?? 16
        let targetRS = Int(llama_n_rs_seq(targetCtx))
        let admittedMax = GGUFLoadPolicy.dflashDraftMaxTokens(
            blockSize: blockHint,
            nRsSeq: targetRS,
            usesGPU: gpuLayers > 0,
            spareMemoryBytes: MemoryAdvisor.availableMemoryForModel,
            draftFileBytes: draftBytes,
            streamMoEExpertsFromStorage: streamsMoEExpertsFromStorage,
            moeCacheBytes: activeMoECacheBytes,
            moeExpertBytes: layoutMoEExpertBytes
        )
        guard admittedMax > 0 else {
            Diagnostics.shared.breadcrumb(
                "GGUF DFlash2 skipped · insufficient headroom or unsupported rollback · bytes=\(draftBytes) · rs=\(targetRS) · gpu=\(gpuLayers > 0)",
                category: "assistant"
            )
            return
        }

        var draftModelParams = llama_model_default_params()
        draftModelParams.load_mode = LLAMA_LOAD_MODE_MMAP
        draftModelParams.n_gpu_layers = gpuLayers
        draftModelParams.use_extra_bufts = gpuLayers > 0
        draftModelParams.no_host = gpuLayers == 0
        guard let dm = llama_model_load_from_file(path, draftModelParams) else {
            Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · draft model load failed", category: "assistant")
            return
        }

        let variant = llama_model_dflash_variant(dm)
        let selectorTopK = Int(llama_model_dflash_selector_top_k(dm))
        let layerCount = Int(llama_model_target_layer_ids_n(dm))
        let nEmbdDec = Int(llama_model_n_embd(dm))
        let nEmbdTgt = Int(llama_model_n_embd(targetModel))
        let targetLayerCount = Int32(llama_model_n_layer(targetModel))
        guard variant == LLAMA_DFLASH_VARIANT_DFLASH2,
              selectorTopK > 0,
              layerCount > 0,
              let layerPtr = llama_model_target_layer_ids(dm),
              nEmbdDec >= selectorTopK * (selectorTopK + 1),
              let draftVocab = llama_model_get_vocab(dm),
              let targetVocab = llama_model_get_vocab(targetModel),
              llama_vocab_n_tokens(draftVocab) == llama_vocab_n_tokens(targetVocab) else {
            llama_model_free(dm)
            Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · incompatible drafter metadata", category: "assistant")
            return
        }

        let layerIds = Array(UnsafeBufferPointer(start: layerPtr, count: layerCount))
        guard layerIds.allSatisfy({ $0 >= 0 && $0 <= targetLayerCount }) else {
            llama_model_free(dm)
            Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · target layer id out of range", category: "assistant")
            return
        }

        let maskToken = llama_vocab_mask(draftVocab)
        guard maskToken >= 0 else {
            llama_model_free(dm)
            Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · missing mask token", category: "assistant")
            return
        }

        if let tap = Self.metaString(dm, "dflash.target_feature_tap") {
            if tap == "attn_input" {
                guard llama_set_embeddings_layer_inp_attn(targetCtx, true) else {
                    llama_model_free(dm)
                    Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · target model lacks attn_input tap", category: "assistant")
                    return
                }
            } else if tap != "layer_input" {
                llama_model_free(dm)
                Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · unsupported target_feature_tap=\(tap)", category: "assistant")
                return
            }
        }

        let blockSize = Self.metaString(dm, "dflash.block_size").flatMap(Int.init) ?? blockHint
        let causalMeta = Self.metaString(dm, "dflash.attention.causal")?.lowercased()
        let causalAttn = causalMeta == "true" || causalMeta == "1"
        let maxDraft = GGUFLoadPolicy.dflashDraftMaxTokens(
            blockSize: blockSize,
            nRsSeq: targetRS,
            usesGPU: gpuLayers > 0,
            spareMemoryBytes: MemoryAdvisor.availableMemoryForModel,
            draftFileBytes: draftBytes,
            streamMoEExpertsFromStorage: streamsMoEExpertsFromStorage,
            moeCacheBytes: activeMoECacheBytes,
            moeExpertBytes: layoutMoEExpertBytes
        )
        guard maxDraft > 0 else {
            llama_model_free(dm)
            Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · draft block too small", category: "assistant")
            return
        }

        let draftUbatch = GGUFLoadPolicy.dflashDraftUbatchSize(
            configuredBatch: configuredBatchSize,
            blockSize: blockSize
        )
        func makeDraftContextParams(quantizedKV: Bool) -> llama_context_params {
            var params = llama_context_default_params()
            params.n_ctx = configuredContextSize
            params.n_batch = draftUbatch
            params.n_ubatch = draftUbatch
            params.n_threads = configuredThreads
            params.n_threads_batch = configuredBatchThreads
            params.n_rs_seq = 0
            params.ctx_other = targetCtx
            params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
            if quantizedKV {
                params.type_k = GGML_TYPE_Q8_0
                params.type_v = GGML_TYPE_Q8_0
            }
            return params
        }

        let wantDraftQuantKV = usesQuantizedKV
        var dc = llama_init_from_model(dm, makeDraftContextParams(quantizedKV: wantDraftQuantKV))
        if dc == nil, wantDraftQuantKV {
            dc = llama_init_from_model(dm, makeDraftContextParams(quantizedKV: false))
        }
        guard let draftCtx = dc else {
            llama_model_free(dm)
            Diagnostics.shared.breadcrumb("GGUF DFlash2 skipped · draft context init failed", category: "assistant")
            return
        }

        for lid in layerIds {
            llama_set_embeddings_layer_inp(targetCtx, UInt32(lid), true)
        }

        let isStrictlyAscending = zip(layerIds, layerIds.dropFirst()).allSatisfy { $0 < $1 }
        var useDevFeatures = false
        if isStrictlyAscending {
            llama_set_embeddings_layer_inp_dev(targetCtx, true)
            useDevFeatures = llama_supports_embd_row(draftCtx)
            if !useDevFeatures {
                llama_set_embeddings_layer_inp_dev(targetCtx, false)
            }
        }

        llama_set_embeddings_nextn(draftCtx, true, false)
        llama_set_causal_attn(draftCtx, causalAttn)

        self.dflashModel = dm
        self.dflashCtx = draftCtx
        self.dflashDraftBatch = llama_batch_ext_init(draftCtx)
        self.dflashInjectBatch = llama_batch_ext_init(draftCtx)
        self.dflashTargetLayerIds = layerIds
        self.dflashUseDevFeatures = useDevFeatures
        self.dflashBlockSize = blockSize
        self.dflashSelectorTopK = selectorTopK
        self.dflashEmbedDim = nEmbdDec
        self.dflashTargetEmbedDim = nEmbdTgt
        self.dflashMaskToken = maskToken
        self.dflashSyncedTokens = 0
        self.dflashMaxDraftTokens = maxDraft
        self.dflashSupportsTwoBranch = !streamsMoEExpertsFromStorage && llama_n_seq_max(targetCtx) >= 2 && maxDraft >= 3
        self.dflashRunAvailable = true

        Diagnostics.shared.breadcrumb(
            "GGUF DFlash2 draft ready · maxDraft=\(maxDraft) · rs=\(targetRS) · qkv=\(usesQuantizedKV) · tree=\(self.dflashSupportsTwoBranch) · topK=\(selectorTopK) · devFeatures=\(useDevFeatures) · layers=\(layerIds.count) · block=\(blockSize) · gpu=\(gpuLayers > 0)",
            category: "assistant"
        )
    }

    /// Injects target layer-input features for `positions` (corresponding to
    /// rows `rowStart ..< rowStart + positions.count` of the last target
    /// decode) into `dflashCtx`. Uses the zero-copy device buffer when
    /// supported and falls back to host layer-input copies otherwise.
    @discardableResult
    private func dflashInjectFromTarget(
        target: OpaquePointer,
        rowStart: Int,
        positions: [llama_pos]
    ) -> Bool {
        guard let draft = dflashCtx, dflashRunAvailable, !positions.isEmpty else {
            return positions.isEmpty
        }
        let ownedBatch: OpaquePointer?
        let batch: OpaquePointer
        if let reusable = dflashInjectBatch {
            ownedBatch = nil
            batch = reusable
        } else {
            guard let fresh = llama_batch_ext_init(draft) else {
                dflashRunAvailable = false
                return false
            }
            ownedBatch = fresh
            batch = fresh
        }
        defer {
            if let ownedBatch { llama_batch_ext_free(ownedBatch) }
        }

        let nUbatch = max(1, Int(llama_n_ubatch(draft)))
        let layerCount = dflashTargetLayerIds.count
        let nEmbdTgt = dflashTargetEmbedDim
        let nEmbdEnc = layerCount * nEmbdTgt

        var offset = 0
        while offset < positions.count {
            let nChunk = min(nUbatch, positions.count - offset)
            llama_batch_ext_clear(batch)
            if dflashUseDevFeatures {
                for i in 0..<nChunk {
                    let row = Int32(rowStart + offset + i)
                    let idx = llama_batch_ext_add_embd_row(batch, 0, row)
                    guard idx >= 0 else {
                        dflashRunAvailable = false
                        return false
                    }
                    let p = positions[offset + i]
                    let posArr: [llama_pos] = [p, p, p, 0]
                    guard posArr.withUnsafeBufferPointer({ llama_batch_ext_set_pos(batch, idx, $0.baseAddress) }) else {
                        dflashRunAvailable = false
                        return false
                    }
                }
                guard llama_process(draft, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else {
                    dflashRunAvailable = false
                    return false
                }
            } else {
                var features = [Float](repeating: 0, count: nChunk * nEmbdEnc)
                for (k, lid) in dflashTargetLayerIds.enumerated() {
                    guard let layerPtr = llama_get_embeddings_layer_inp(target, UInt32(lid)) else {
                        dflashRunAvailable = false
                        return false
                    }
                    for i in 0..<nChunk {
                        let dstOffset = i * nEmbdEnc + k * nEmbdTgt
                        let srcPtr = layerPtr.advanced(by: (rowStart + offset + i) * nEmbdTgt)
                        features.replaceSubrange(
                            dstOffset..<(dstOffset + nEmbdTgt),
                            with: UnsafeBufferPointer(start: srcPtr, count: nEmbdTgt)
                        )
                    }
                }
                let ok = features.withUnsafeMutableBufferPointer { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    for i in 0..<nChunk {
                        let embd = llama_embd(data: base.advanced(by: i * nEmbdEnc), n_rows: 1, n_embd: nEmbdEnc)
                        let idx = llama_batch_ext_add_embd(batch, 0, embd)
                        guard idx >= 0 else { return false }
                        let p = positions[offset + i]
                        let posArr: [llama_pos] = [p, p, p, 0]
                        guard posArr.withUnsafeBufferPointer({ llama_batch_ext_set_pos(batch, idx, $0.baseAddress) }) else {
                            return false
                        }
                    }
                    return llama_process(draft, LLAMA_PROCESS_TYPE_DECODE, batch) == 0
                }
                guard ok else {
                    dflashRunAvailable = false
                    return false
                }
            }
            offset += nChunk
        }

        if let lastPos = positions.last {
            dflashSyncedTokens = Int(lastPos) + 1
        }
        return true
    }

    /// Runs one parallel DFlash2 block decode `[anchor, mask * maxDraft]` and
    /// walks the selector lattice to produce a draft chain (plus proposal
    /// distributions when sampling). Always removes the temporary noise block
    /// from `dflashCtx` KV before returning.
    private func dflashDraft(
        anchor: llama_token,
        position: Int,
        maxDraft: Int,
        temperature: Float,
        pMin: Float = 0.0,
        minCumulativeProbability: Float = 0.0,
        topP: Float = 1.0,
        repetitionPenalty: Float = 1.0,
        recentTokenCounts: [Int32: Int] = [:],
        allowTwoBranch: Bool,
        rng: inout DFlash2RNG?
    ) -> DFlash2VerifyPlan? {
        guard let draft = dflashCtx, dflashActive, maxDraft >= 1 else { return nil }
        let nBlock = maxDraft + 1
        guard position + nBlock <= Int(configuredContextSize) else { return nil }
        let ownedBatch: OpaquePointer?
        let batch: OpaquePointer
        if let reusable = dflashDraftBatch {
            ownedBatch = nil
            batch = reusable
        } else {
            guard let fresh = llama_batch_ext_init(draft) else { return nil }
            ownedBatch = fresh
            batch = fresh
        }
        defer {
            if let ownedBatch { llama_batch_ext_free(ownedBatch) }
        }

        llama_batch_ext_clear(batch)
        for i in 0..<nBlock {
            let token = (i == 0) ? anchor : dflashMaskToken
            let idx = llama_batch_ext_add_token(batch, 0, token)
            guard idx >= 0 else { return nil }
            let posArr: [llama_pos] = [llama_pos(position + i), 0, 0, 0]
            guard posArr.withUnsafeBufferPointer({ llama_batch_ext_set_pos(batch, idx, $0.baseAddress) }) else {
                return nil
            }
            llama_batch_ext_set_output_logits(batch, idx, false)
        }

        defer {
            _ = llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(position), -1)
        }

        guard llama_process(draft, LLAMA_PROCESS_TYPE_DECODE, batch) == 0,
              let lattice = llama_get_embeddings_nextn(draft) else {
            dflashRunAvailable = false
            return nil
        }

        let plan = DFlash2Selector.planVerification(
            lattice: lattice,
            nBlockTokens: nBlock,
            embedDim: dflashEmbedDim,
            topK: dflashSelectorTopK,
            temperature: temperature,
            pMin: pMin,
            minCumulativeProbability: minCumulativeProbability,
            maxDraftTokens: maxDraft,
            allowTwoBranch: allowTwoBranch,
            topP: topP,
            repetitionPenalty: repetitionPenalty,
            recentTokenCounts: recentTokenCounts,
            rng: &rng
        )
        switch plan {
        case .chain(let draftResult):
            return draftResult.tokens.isEmpty ? nil : plan
        case .twoBranch:
            return plan
        }
    }

    /// Speculative decode loop for a target context whose KV already ends at
    /// `frontierStart` tokens with fresh logits for the next position.
    /// Supports both greedy matching (`temp <= 0`) and exact Leviathan
    /// rejection sampling (`temp > 0`), injecting ONLY surviving verified rows
    /// back into `dflashCtx`.
    private func runDFlash2FrontierLoop(
        target c: OpaquePointer,
        vocab: OpaquePointer,
        samplerSpec spec: GGUFSamplerSpec,
        greedySampler: UnsafeMutablePointer<llama_sampler>?,
        frontierStart: Int,
        generationLimit: Int,
        flushTrailingToken: Bool,
        deferredPrefillInject: (offset: Int, count: Int)? = nil,
        deferredCheckpointTokens: [llama_token]? = nil,
        onToken: (String) -> Void
    ) throws -> (generated: [llama_token], hitTokenLimit: Bool) {
        let isSampled = spec.temperature > 0
        let useFastSampler = isSampled && spec.topK > 0 && spec.repetitionPenalty >= 1.0
        let nVocab = Int(llama_vocab_n_tokens(vocab))
        guard nVocab > 0 else { throw LlamaCppError.contextInitFailed }

        var distChain: UnsafeMutablePointer<llama_sampler>?
        var tokenDataBuffer: [llama_token_data] = []
        var draftRNG: DFlash2RNG?
        var verifyRNG = DFlash2RNG(seed: spec.seed)
        let repWindow = Int(Self.repetitionWindow)
        var recentRing: [Int32] = []
        var recentTokenCounts: [Int32: Int] = [:]

        let trackRepetitionWindow = spec.repetitionPenalty > 1.0 && repWindow > 0
        if trackRepetitionWindow {
            recentRing.reserveCapacity(repWindow)
            recentTokenCounts.reserveCapacity(repWindow)
        }

        if isSampled {
            draftRNG = DFlash2RNG(seed: spec.seed)
            if !useFastSampler {
                guard let chain = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
                    throw LlamaCppError.samplerInitFailed
                }
                if spec.repetitionPenalty != 1.0 {
                    llama_sampler_chain_add(chain, llama_sampler_init_penalties(
                        Int32(nVocab), Self.repetitionWindow, spec.repetitionPenalty, 0.0, 0.0
                    ))
                }
                if spec.topK > 0 {
                    llama_sampler_chain_add(chain, llama_sampler_init_top_k(spec.topK))
                }
                llama_sampler_chain_add(chain, llama_sampler_init_top_p(spec.topP, 1))
                llama_sampler_chain_add(chain, llama_sampler_init_temp(spec.temperature))
                distChain = chain
                tokenDataBuffer = Array(repeating: llama_token_data(id: 0, logit: 0, p: 0), count: nVocab)
            }
        }
        defer {
            if let distChain { llama_sampler_free(distChain) }
        }

        var recentRingHead = 0
        func recordAcceptedToken(_ token: llama_token) {
            if trackRepetitionWindow {
                if recentRing.count < repWindow {
                    recentRing.append(token)
                } else {
                    let evicted = recentRing[recentRingHead]
                    if let c = recentTokenCounts[evicted] {
                        if c <= 1 {
                            recentTokenCounts.removeValue(forKey: evicted)
                        } else {
                            recentTokenCounts[evicted] = c - 1
                        }
                    }
                    recentRing[recentRingHead] = token
                    recentRingHead = (recentRingHead + 1) % repWindow
                }
                recentTokenCounts[token, default: 0] += 1
            }
            if isSampled, !useFastSampler, let chain = distChain {
                llama_sampler_accept(chain, token)
            }
        }

        func targetDistribution(at batchIndex: Int32) -> [(token: Int32, probability: Float)] {
            guard let logits = llama_get_logits_ith(c, batchIndex) else { return [] }
            if useFastSampler {
                return DFlash2Selector.fastTargetDistribution(
                    logits: logits,
                    vocabSize: nVocab,
                    recentTokenCounts: recentTokenCounts,
                    repetitionPenalty: spec.repetitionPenalty,
                    topK: Int(spec.topK),
                    topP: spec.topP,
                    temperature: spec.temperature
                )
            }
            guard let chain = distChain else { return [] }
            for id in 0..<nVocab {
                tokenDataBuffer[id] = llama_token_data(id: Int32(id), logit: logits[id], p: 0)
            }
            return tokenDataBuffer.withUnsafeMutableBufferPointer { buf in
                var arr = llama_token_data_array(
                    data: buf.baseAddress,
                    size: buf.count,
                    selected: -1,
                    sorted: false
                )
                llama_sampler_apply(chain, &arr)
                let slice = UnsafeBufferPointer(start: arr.data, count: arr.size)
                return DFlash2Selector.softmaxProbabilities(logits: slice)
            }
        }

        func sampleSingleToken(at batchIndex: Int32) -> llama_token {
            if isSampled {
                let candidates = targetDistribution(at: batchIndex)
                var u = verifyRNG.nextUnitFloat()
                let chosen = candidates.first(where: { entry in
                    u -= entry.probability
                    return u <= 0
                })?.token ?? candidates.last?.token ?? 0
                recordAcceptedToken(chosen)
                return chosen
            } else if spec.repetitionPenalty == 1.0,
                      let logits = llama_get_logits_ith(c, batchIndex) {
                return DFlash2Selector.fastGreedyArgmax(logits: logits, vocabSize: nVocab)
            } else if let greedySampler {
                let token = llama_sampler_sample(greedySampler, c, batchIndex)
                recordAcceptedToken(token)
                return token
            }
            return 0
        }

        var pendingUTF8: [UInt8] = []
        func emit(_ id: llama_token) {
            let pieceBytes = Self.tokenPieceBytes(vocab: vocab, token: id)
            guard !pieceBytes.isEmpty else { return }
            pendingUTF8.append(contentsOf: pieceBytes)
            let (piece, tail) = Self.splitCompleteUTF8Prefix(pendingUTF8)
            pendingUTF8 = tail
            if !piece.isEmpty { onToken(piece) }
        }

        var stats = (rounds: 0, drafted: 0, accepted: 0, plain: 0, forkRounds: 0, branch1Wins: 0)
        var draftNs: UInt64 = 0
        var verifyNs: UInt64 = 0
        var sampleNs: UInt64 = 0
        var injectNs: UInt64 = 0
        var rmNs: UInt64 = 0
        var generated: [llama_token] = []
        var frontier = frontierStart
        var hitTokenLimit = true
        var pending: llama_token?
        var pendingDecoded = true

        // The drafter still needs the last prompt chunk, and hybrid models may
        // defer partial checkpoint capture until token 0 is emitted. Every way
        // out of here completes both before the first verify batch mutates KV.
        func finishDeferredPrefill() {
            if let ckptTokens = deferredCheckpointTokens {
                capturePartialCheckpoint(ctx: c, tokens: ckptTokens)
            }
            guard let deferred = deferredPrefillInject, dflashActive else { return }
            let injectStart = DispatchTime.now().uptimeNanoseconds
            let positions = (0..<deferred.count).map { llama_pos(deferred.offset + $0) }
            _ = dflashInjectFromTarget(target: c, rowStart: 0, positions: positions)
            injectNs &+= DispatchTime.now().uptimeNanoseconds - injectStart
        }

        if Task.isCancelled || cancelFlag.withLock({ $0 }) {
            finishDeferredPrefill()
            throw cancelKeepingCache(promptCount: frontierStart, generated: [], decoded: 0)
        }

        let firstSampleStart = DispatchTime.now().uptimeNanoseconds
        let first = sampleSingleToken(at: -1)
        sampleNs &+= DispatchTime.now().uptimeNanoseconds - firstSampleStart
        if llama_vocab_is_eog(vocab, first) {
            finishDeferredPrefill()
            hitTokenLimit = false
        } else {
            emit(first)
            generated.append(first)
            pending = first
            pendingDecoded = false
            finishDeferredPrefill()
        }

        let roundLimit = dflashMaxDraftTokens
        let effectivePMin: Float = streamsMoEExpertsFromStorage
            ? GGUFLoadPolicy.dflashMoEStreamingPMin
            : Self.dflashPMin
        let effectiveCumPMin: Float = streamsMoEExpertsFromStorage
            ? GGUFLoadPolicy.dflashMoEStreamingCumulativePMin
            : 0.0
        var lastAcceptedDrafts = 0
        var ewmaAcceptedDrafts = 1.0
        let maxBatchCap = max(8, roundLimit + 1)
        var verifyBatch = llama_batch_init(Int32(maxBatchCap), 0, 1)
        defer { llama_batch_free(verifyBatch) }

        while let current = pending, hitTokenLimit, generated.count < generationLimit {
            if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                throw cancelKeepingCache(
                    promptCount: frontierStart, generated: generated, decoded: frontier - frontierStart)
            }

            let adaptiveCap = GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: roundLimit,
                frontier: frontier,
                isSampled: isSampled,
                lastAcceptedDrafts: lastAcceptedDrafts,
                ewmaAcceptedDrafts: ewmaAcceptedDrafts,
                preferFullBlock: !usesQuantizedKV && usesGPU,
                streamMoEExpertsFromStorage: streamsMoEExpertsFromStorage
            )
            let roundMaxDraft = min(
                adaptiveCap,
                Int(configuredContextSize) - frontier - 1,
                generationLimit - generated.count - 1
            )
            let canForkThisRound = dflashSupportsTwoBranch
                && roundMaxDraft >= 3
                && (!isSampled || spec.temperature <= GGUFLoadPolicy.dflashSampledTwoBranchMaxTemperature)
            let draftStart = DispatchTime.now().uptimeNanoseconds
            let planned = (dflashActive && roundMaxDraft >= 1)
                ? dflashDraft(
                    anchor: current,
                    position: frontier,
                    maxDraft: roundMaxDraft,
                    temperature: spec.temperature,
                    pMin: effectivePMin,
                    minCumulativeProbability: effectiveCumPMin,
                    topP: spec.topP,
                    repetitionPenalty: spec.repetitionPenalty,
                    recentTokenCounts: recentTokenCounts,
                    allowTwoBranch: canForkThisRound,
                    rng: &draftRNG
                )
                : nil
            draftNs &+= DispatchTime.now().uptimeNanoseconds - draftStart

            if case .chain(let draft) = planned, !draft.tokens.isEmpty {
                let k = draft.tokens.count
                stats.rounds += 1
                stats.drafted += k

                verifyBatch.n_tokens = Int32(1 + k)
                verifyBatch.token[0] = current
                verifyBatch.pos[0] = llama_pos(frontier)
                verifyBatch.n_seq_id[0] = 1
                verifyBatch.seq_id[0]?.pointee = 0
                verifyBatch.logits[0] = 1
                for i in 0..<k {
                    let row = i + 1
                    verifyBatch.token[row] = draft.tokens[i]
                    verifyBatch.pos[row] = llama_pos(frontier + row)
                    verifyBatch.n_seq_id[row] = 1
                    verifyBatch.seq_id[row]?.pointee = 0
                    verifyBatch.logits[row] = 1
                }

                let verifyStart = DispatchTime.now().uptimeNanoseconds
                let status = llama_decode(c, verifyBatch)
                guard status == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(status)
                }
                llama_synchronize(c)
                verifyNs &+= DispatchTime.now().uptimeNanoseconds - verifyStart

                let sampleStart = DispatchTime.now().uptimeNanoseconds
                var acceptedNonEOGDraftCount = 0
                var newTokens: [llama_token] = []
                var hitEOG = false
                var matchedAll = true

                for i in 0..<k {
                    let draftToken = draft.tokens[i]
                    let chosen: llama_token
                    let accepted: Bool
                    if isSampled,
                       let dists = draft.distributions,
                       i < dists.count {
                        let targetProbs = targetDistribution(at: Int32(i))
                        let step = DFlash2Selector.verifyRejectionStep(
                            draftToken: draftToken,
                            draftDistribution: dists[i],
                            targetCandidates: targetProbs,
                            uniformDraw: verifyRNG.nextUnitFloat(),
                            residualDraw: verifyRNG.nextUnitFloat()
                        )
                        recordAcceptedToken(step.chosenToken)
                        accepted = step.accepted
                        chosen = step.chosenToken
                    } else {
                        chosen = sampleSingleToken(at: Int32(i))
                        accepted = (chosen == draftToken)
                    }

                    if llama_vocab_is_eog(vocab, chosen) {
                        hitEOG = true
                        matchedAll = false
                        break
                    }
                    newTokens.append(chosen)
                    if accepted {
                        acceptedNonEOGDraftCount += 1
                    } else {
                        matchedAll = false
                        break
                    }
                }

                if matchedAll && !hitEOG {
                    let bonus = sampleSingleToken(at: Int32(k))
                    if llama_vocab_is_eog(vocab, bonus) {
                        hitEOG = true
                    } else {
                        newTokens.append(bonus)
                    }
                }
                sampleNs &+= DispatchTime.now().uptimeNanoseconds - sampleStart

                // Inject ONLY the surviving rows (anchor + accepted non-EOG
                // draft tokens) so `dflashCtx` never caches rejected tokens.
                let survivingRows = 1 + acceptedNonEOGDraftCount
                stats.accepted += acceptedNonEOGDraftCount
                lastAcceptedDrafts = acceptedNonEOGDraftCount
                ewmaAcceptedDrafts = ewmaAcceptedDrafts * 0.75 + Double(acceptedNonEOGDraftCount) * 0.25
                if dflashActive {
                    let injectStart = DispatchTime.now().uptimeNanoseconds
                    let positions = (0..<survivingRows).map { llama_pos(frontier + $0) }
                    _ = dflashInjectFromTarget(target: c, rowStart: 0, positions: positions)
                    injectNs &+= DispatchTime.now().uptimeNanoseconds - injectStart
                }

                if survivingRows < 1 + k {
                    let rmStart = DispatchTime.now().uptimeNanoseconds
                    let removed = llama_memory_seq_rm(llama_get_memory(c), 0, llama_pos(frontier + survivingRows), -1)
                    rmNs &+= DispatchTime.now().uptimeNanoseconds - rmStart
                    guard removed else {
                        invalidateTokenCache()
                        throw LlamaCppError.decodeFailed(-1)
                    }
                }

                frontier += survivingRows
                for token in newTokens where generated.count < generationLimit {
                    emit(token)
                    generated.append(token)
                }

                // The round's last token is sampled but not decoded yet, also when it
                // spends the output budget: the flush below decodes it, so the KV ends
                // at prompt + generated and Continue can resume there.
                if hitEOG { hitTokenLimit = false }
                pending = hitEOG ? nil : newTokens.last
                pendingDecoded = pending == nil
            } else if case .twoBranch(let forkDepth, let branch0, let branch1, let forkQ2) = planned {
                let mem = llama_get_memory(c)
                llama_memory_seq_cp(mem, 0, 1, -1, -1)

                stats.rounds += 1
                stats.forkRounds += 1
                stats.drafted += 3

                verifyBatch.n_tokens = 8
                for row in 0..<4 {
                    verifyBatch.token[row] = (row == 0) ? current : branch0.tokens[row - 1]
                    verifyBatch.pos[row] = llama_pos(frontier + row)
                    verifyBatch.n_seq_id[row] = 1
                    verifyBatch.seq_id[row]?.pointee = 0
                    verifyBatch.logits[row] = 1
                }
                for row in 0..<4 {
                    let bIdx = 4 + row
                    verifyBatch.token[bIdx] = (row == 0) ? current : branch1.tokens[row - 1]
                    verifyBatch.pos[bIdx] = llama_pos(frontier + row)
                    verifyBatch.n_seq_id[bIdx] = 1
                    verifyBatch.seq_id[bIdx]?.pointee = 1
                    verifyBatch.logits[bIdx] = (row > forkDepth) ? 1 : 0
                }

                let verifyStart = DispatchTime.now().uptimeNanoseconds
                let status = llama_decode(c, verifyBatch)
                guard status == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(status)
                }
                llama_synchronize(c)
                verifyNs &+= DispatchTime.now().uptimeNanoseconds - verifyStart

                func logitsRow(branch: Int, step: Int) -> Int32 {
                    if branch == 0 || step <= forkDepth {
                        return Int32(step)
                    }
                    return Int32(4 + step)
                }

                let sampleStart = DispatchTime.now().uptimeNanoseconds
                var winner = 0
                var acceptedNonEOGDraftCount = 0
                var newTokens: [llama_token] = []
                var hitEOG = false
                var matchedAll = true

                for i in 0..<3 {
                    let chosen: llama_token
                    let accepted: Bool
                    if i == forkDepth {
                        if isSampled,
                           let q1 = branch0.distributions?[i],
                           let q2 = forkQ2 {
                            let targetProbs = targetDistribution(at: logitsRow(branch: 0, step: i))
                            let step = DFlash2Selector.verifyTwoBranchRejectionStep(
                                primaryToken: branch0.tokens[i],
                                primaryDistribution: q1,
                                secondaryToken: branch1.tokens[i],
                                secondaryDistribution: q2,
                                targetCandidates: targetProbs,
                                uniform1: verifyRNG.nextUnitFloat(),
                                uniform2: verifyRNG.nextUnitFloat(),
                                residualDraw: verifyRNG.nextUnitFloat()
                            )
                            recordAcceptedToken(step.chosenToken)
                            winner = step.branch
                            accepted = step.accepted
                            chosen = step.chosenToken
                        } else {
                            chosen = sampleSingleToken(at: logitsRow(branch: 0, step: i))
                            if chosen == branch0.tokens[i] {
                                winner = 0
                                accepted = true
                            } else if chosen == branch1.tokens[i] {
                                winner = 1
                                accepted = true
                            } else {
                                winner = 0
                                accepted = false
                            }
                        }
                    } else {
                        let activeBranch = (i < forkDepth) ? branch0 : ((winner == 0) ? branch0 : branch1)
                        let draftToken = activeBranch.tokens[i]
                        let rowIdx = logitsRow(branch: winner, step: i)
                        if isSampled,
                           let dists = activeBranch.distributions,
                           i < dists.count {
                            let targetProbs = targetDistribution(at: rowIdx)
                            let step = DFlash2Selector.verifyRejectionStep(
                                draftToken: draftToken,
                                draftDistribution: dists[i],
                                targetCandidates: targetProbs,
                                uniformDraw: verifyRNG.nextUnitFloat(),
                                residualDraw: verifyRNG.nextUnitFloat()
                            )
                            recordAcceptedToken(step.chosenToken)
                            accepted = step.accepted
                            chosen = step.chosenToken
                        } else {
                            chosen = sampleSingleToken(at: rowIdx)
                            accepted = (chosen == draftToken)
                        }
                    }

                    if llama_vocab_is_eog(vocab, chosen) {
                        hitEOG = true
                        matchedAll = false
                        break
                    }
                    newTokens.append(chosen)
                    if accepted {
                        acceptedNonEOGDraftCount += 1
                    } else {
                        matchedAll = false
                        break
                    }
                }

                if matchedAll && !hitEOG {
                    let bonus = sampleSingleToken(at: logitsRow(branch: winner, step: 3))
                    if llama_vocab_is_eog(vocab, bonus) {
                        hitEOG = true
                    } else {
                        newTokens.append(bonus)
                    }
                }
                sampleNs &+= DispatchTime.now().uptimeNanoseconds - sampleStart

                if winner == 1 { stats.branch1Wins += 1 }
                let survivingRows = 1 + acceptedNonEOGDraftCount
                stats.accepted += acceptedNonEOGDraftCount
                lastAcceptedDrafts = acceptedNonEOGDraftCount
                ewmaAcceptedDrafts = ewmaAcceptedDrafts * 0.75 + Double(acceptedNonEOGDraftCount) * 0.25
                if dflashActive {
                    let injectStart = DispatchTime.now().uptimeNanoseconds
                    let positions = (0..<survivingRows).map { llama_pos(frontier + $0) }
                    _ = dflashInjectFromTarget(target: c, rowStart: winner * 4, positions: positions)
                    injectNs &+= DispatchTime.now().uptimeNanoseconds - injectStart
                }

                let rmStart = DispatchTime.now().uptimeNanoseconds
                llama_memory_seq_keep(mem, llama_seq_id(winner))
                if survivingRows < 4 {
                    guard llama_memory_seq_rm(mem, llama_seq_id(winner), llama_pos(frontier + survivingRows), -1) else {
                        invalidateTokenCache()
                        throw LlamaCppError.decodeFailed(-1)
                    }
                }
                if winner != 0 {
                    llama_memory_seq_cp(mem, llama_seq_id(winner), 0, -1, -1)
                    llama_memory_seq_keep(mem, 0)
                }
                rmNs &+= DispatchTime.now().uptimeNanoseconds - rmStart

                frontier += survivingRows
                for token in newTokens where generated.count < generationLimit {
                    emit(token)
                    generated.append(token)
                }

                // The round's last token is sampled but not decoded yet, also when it
                // spends the output budget: the flush below decodes it, so the KV ends
                // at prompt + generated and Continue can resume there.
                if hitEOG { hitTokenLimit = false }
                pending = hitEOG ? nil : newTokens.last
                pendingDecoded = pending == nil
            } else {
                stats.plain += 1
                verifyBatch.n_tokens = 1
                verifyBatch.token[0] = current
                verifyBatch.pos[0] = llama_pos(frontier)
                verifyBatch.n_seq_id[0] = 1
                verifyBatch.seq_id[0]?.pointee = 0
                verifyBatch.logits[0] = 1
                let verifyStart = DispatchTime.now().uptimeNanoseconds
                let status = llama_decode(c, verifyBatch)
                guard status == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(status)
                }
                llama_synchronize(c)
                verifyNs &+= DispatchTime.now().uptimeNanoseconds - verifyStart
                if dflashActive {
                    let injectStart = DispatchTime.now().uptimeNanoseconds
                    _ = dflashInjectFromTarget(target: c, rowStart: 0, positions: [llama_pos(frontier)])
                    injectNs &+= DispatchTime.now().uptimeNanoseconds - injectStart
                }
                frontier += 1
                pendingDecoded = true
                if generated.count < generationLimit {
                    let sampleStart = DispatchTime.now().uptimeNanoseconds
                    let next = sampleSingleToken(at: -1)
                    sampleNs &+= DispatchTime.now().uptimeNanoseconds - sampleStart
                    if llama_vocab_is_eog(vocab, next) {
                        hitTokenLimit = false
                        pending = nil
                    } else {
                        emit(next)
                        generated.append(next)
                        pending = next
                        pendingDecoded = false
                    }
                } else {
                    pending = nil
                }
            }
        }

        if flushTrailingToken, hitTokenLimit, let current = pending, !pendingDecoded {
            verifyBatch.n_tokens = 1
            verifyBatch.token[0] = current
            verifyBatch.pos[0] = llama_pos(frontier)
            verifyBatch.n_seq_id[0] = 1
            verifyBatch.seq_id[0]?.pointee = 0
            verifyBatch.logits[0] = 1
            let verifyStart = DispatchTime.now().uptimeNanoseconds
            let status = llama_decode(c, verifyBatch)
            guard status == 0 else {
                invalidateTokenCache()
                throw LlamaCppError.decodeFailed(status)
            }
            llama_synchronize(c)
            verifyNs &+= DispatchTime.now().uptimeNanoseconds - verifyStart
            if dflashActive {
                let injectStart = DispatchTime.now().uptimeNanoseconds
                _ = dflashInjectFromTarget(target: c, rowStart: 0, positions: [llama_pos(frontier)])
                injectNs &+= DispatchTime.now().uptimeNanoseconds - injectStart
            }
        }

        if !pendingUTF8.isEmpty {
            onToken(String(decoding: pendingUTF8, as: UTF8.self))
        }

        let meanPerVerify = stats.rounds > 0
            ? Double(stats.rounds + stats.accepted) / Double(stats.rounds)
            : 0
        let cumPSuffix = effectiveCumPMin > 0
            ? " · cumP=\(String(format: "%.2f", effectiveCumPMin))"
            : ""
        Diagnostics.shared.breadcrumb(
            "GGUF DFlash2 generation · rounds=\(stats.rounds) · drafted=\(stats.drafted) · accepted=\(stats.accepted) · plain=\(stats.plain) · forks=\(stats.forkRounds) · b1=\(stats.branch1Wins) · mean=\(String(format: "%.2f", meanPerVerify)) · tokens=\(generated.count) · draftMs=\(draftNs / 1_000_000) · verifyMs=\(verifyNs / 1_000_000) · sampleMs=\(sampleNs / 1_000_000) · injectMs=\(injectNs / 1_000_000) · rmMs=\(rmNs / 1_000_000) · sampled=\(isSampled) · fast=\(useFastSampler) · qkv=\(usesQuantizedKV) · maxD=\(roundLimit) · pMin=\(String(format: "%.2f", effectivePMin))\(cumPSuffix) · temp=\(String(format: "%.2f", spec.temperature)) · topP=\(String(format: "%.2f", spec.topP)) · rep=\(String(format: "%.2f", spec.repetitionPenalty))",
            category: "assistant"
        )
        return (generated, hitTokenLimit)
    }

    private final class MTMDImageDFlashCallbackBox {
        let bridge: LlamaCppVLM
        let target: OpaquePointer
        init(bridge: LlamaCppVLM, target: OpaquePointer) {
            self.bridge = bridge
            self.target = target
        }
    }

    /// Evaluates `mtmd` chunks while mirroring target layer inputs into
    /// `dflashCtx` after every text batch and image sub-batch.
    private func evalMTMDChunksForDFlash(
        mc: OpaquePointer,
        ctx c: OpaquePointer,
        chunks: OpaquePointer,
        evalBatch: Int32,
        nPast: inout llama_pos
    ) -> Int32 {
        let chunkCount = mtmd_input_chunks_size(chunks)
        guard chunkCount > 0 else { return -1 }

        // Chat prompts always end with a text turn header; if a caller passes a
        // trailing non-text chunk, fall back cleanly to the plain helper.
        if let lastChunk = mtmd_input_chunks_get(chunks, chunkCount - 1),
           mtmd_input_chunk_get_type(lastChunk) != MTMD_INPUT_CHUNK_TYPE_TEXT {
            dflashRunAvailable = false
            return mtmd_helper_eval_chunks(mc, c, chunks, 0, 0, evalBatch, true, &nPast)
        }
        for i in 0..<chunkCount {
            if let chunk = mtmd_input_chunks_get(chunks, i) {
                let kind = mtmd_input_chunk_get_type(chunk)
                if kind != MTMD_INPUT_CHUNK_TYPE_TEXT && kind != MTMD_INPUT_CHUNK_TYPE_IMAGE {
                    dflashRunAvailable = false
                    return mtmd_helper_eval_chunks(mc, c, chunks, 0, 0, evalBatch, true, &nPast)
                }
            }
        }

        let batchLimit = max(1, Int(evalBatch))
        var textBatch = llama_batch_init(Int32(batchLimit), 0, 1)
        defer { llama_batch_free(textBatch) }

        let box = MTMDImageDFlashCallbackBox(bridge: self, target: c)
        let userData = Unmanaged.passUnretained(box).toOpaque()
        let imageCallback: mtmd_helper_post_decode_callback = { embdBatchPtr, rawData in
            guard let embdBatch = embdBatchPtr?.pointee, let rawData else { return 0 }
            let ctxBox = Unmanaged<MTMDImageDFlashCallbackBox>.fromOpaque(rawData).takeUnretainedValue()
            let count = Int(embdBatch.n_tokens)
            guard count > 0, let posPtr = embdBatch.pos else { return 0 }
            // Skip M-RoPE images pinned to a single position (same guard as upstream llama.cpp).
            if count > 1 && posPtr[0] == posPtr[count - 1] {
                return 0
            }
            let positions = (0..<count).map { posPtr[$0] }
            _ = ctxBox.bridge.dflashInjectFromTarget(target: ctxBox.target, rowStart: 0, positions: positions)
            return 0
        }

        for i in 0..<chunkCount {
            guard let chunk = mtmd_input_chunks_get(chunks, i) else { return -1 }
            let isLastChunk = (i == chunkCount - 1)
            switch mtmd_input_chunk_get_type(chunk) {
            case MTMD_INPUT_CHUNK_TYPE_TEXT:
                var nTokens = 0
                guard let tokensPtr = mtmd_input_chunk_get_tokens_text(chunk, &nTokens) else { return -1 }
                var offset = 0
                while offset < nTokens {
                    let count = min(batchLimit, nTokens - offset)
                    textBatch.n_tokens = Int32(count)
                    var positions: [llama_pos] = []
                    positions.reserveCapacity(count)
                    for localIndex in 0..<count {
                        let globalIndex = offset + localIndex
                        let pos = nPast + llama_pos(localIndex)
                        textBatch.token[localIndex] = tokensPtr[globalIndex]
                        textBatch.pos[localIndex] = pos
                        textBatch.n_seq_id[localIndex] = 1
                        textBatch.seq_id[localIndex]?.pointee = 0
                        textBatch.logits[localIndex] = (isLastChunk && globalIndex == nTokens - 1) ? 1 : 0
                        positions.append(pos)
                    }
                    let rc = llama_decode(c, textBatch)
                    guard rc == 0 else { return rc }
                    if dflashActive {
                        _ = dflashInjectFromTarget(target: c, rowStart: 0, positions: positions)
                    }
                    nPast += llama_pos(count)
                    offset += count
                }
            case MTMD_INPUT_CHUNK_TYPE_IMAGE:
                let encodeStatus = mtmd_encode_chunk(mc, chunk)
                guard encodeStatus == 0, let embd = mtmd_get_output_embd(mc) else { return encodeStatus != 0 ? encodeStatus : -1 }
                var newPast: llama_pos = nPast
                let decodeStatus = mtmd_helper_decode_image_chunk(
                    mc,
                    c,
                    chunk,
                    embd,
                    nPast,
                    0,
                    evalBatch,
                    &newPast,
                    imageCallback,
                    userData
                )
                guard decodeStatus == 0 else { return decodeStatus }
                nPast = newPast
            default:
                return -1
            }
        }
        return 0
    }

    /// Runs an already chat-formatted prompt through a standalone text GGUF.
    ///
    /// - parameter reuseContext: standard (non-recurrent) models clear and
    ///   reuse the load-time context instead of freeing/recreating it per
    ///   request. The recreate exists only for the recurrent Gemma quants
    ///   whose per-layer input path aborts on physical batches above 64.
    func generateText(
        prompt: String,
        maxTokens: Int,
        sampler spec: GGUFSamplerSpec = .init(),
        reuseContext: Bool = false,
        onToken: @escaping (String) -> Void
    ) throws -> GGUFTextResult {
        guard !hasLFM3AudioGenerator, let m = model else {
            throw LlamaCppError.contextInitFailed
        }
        let acquired = textGenerationActive.withLock { active -> Bool in
            guard !active else { return false }
            active = true
            return true
        }
        guard acquired else { throw LlamaCppError.generationInProgress }
        defer { textGenerationActive.withLock { $0 = false } }
        cancelFlag.withLock { $0 = false }
        // Swift task cancellation stays sticky even if a queued request starts
        // after Stop has set (and this entry point has reset) the native flag.
        if Task.isCancelled { throw LlamaCppError.cancelled }

        // Per-request sampler chain in llama.cpp's canonical order
        // (penalties → top-k → top-p → temp → dist).
        guard let samp = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            throw LlamaCppError.samplerInitFailed
        }
        defer { llama_sampler_free(samp) }
        if spec.repetitionPenalty != 1.0 {
            llama_sampler_chain_add(samp, llama_sampler_init_penalties(
                llama_vocab_n_tokens(llama_model_get_vocab(m)),
                Self.repetitionWindow, spec.repetitionPenalty, 0.0, 0.0
            ))
        }
        if spec.topK > 0 {
            llama_sampler_chain_add(samp, llama_sampler_init_top_k(spec.topK))
        }
        llama_sampler_chain_add(samp, llama_sampler_init_top_p(spec.topP, 1))
        llama_sampler_chain_add(samp, llama_sampler_init_temp(spec.temperature))
        llama_sampler_chain_add(samp, llama_sampler_init_dist(spec.seed ?? LLAMA_DEFAULT_SEED))

        let vocab = llama_model_get_vocab(m)
        // The caller supplies the fully chat-formatted prompt (template or
        // plain role prefixes, depending on the model profile);
        // add_special=true below still supplies BOS.
        let formattedPrompt = prompt

        // utf8CString + explicit byte count: withCString/strlen would
        // silently truncate a prompt containing an embedded NUL.
        let promptCString = formattedPrompt.utf8CString
        let promptByteCount = Int32(promptCString.count - 1)
        let required: Int32 = promptCString.withUnsafeBufferPointer { ptr in
            llama_tokenize(vocab, ptr.baseAddress, promptByteCount, nil, 0, true, true)
        }
        guard required < 0 else { throw LlamaCppError.tokenizeFailed(required) }
        var tokens = [llama_token](repeating: 0, count: Int(-required))
        let written: Int32 = promptCString.withUnsafeBufferPointer { ptr in
            tokens.withUnsafeMutableBufferPointer { buffer in
                llama_tokenize(
                    vocab, ptr.baseAddress, promptByteCount, buffer.baseAddress,
                    Int32(buffer.count), true, true
                )
            }
        }
        guard written > 0 else { throw LlamaCppError.tokenizeFailed(written) }
        tokens.removeSubrange(Int(written)..<tokens.count)
        let tokenizedPromptCount = tokens.count
        Diagnostics.shared.breadcrumb(
            "GGUF tokenized · characters=\(formattedPrompt.count) · tokens=\(tokenizedPromptCount) · context=\(configuredContextSize)",
            category: "assistant"
        )

        // Retain the newest conversational tokens when an existing thread is
        // longer than this bounded context. Message-level trimming in the
        // service keeps normal requests small; this tokenizer-exact clamp is
        // the final guard because character estimates vary substantially by
        // language and community tokenizer.
        //
        // Reserve up to half the context for the reply (the caller's
        // maxTokens permitting) rather than a flat quarter — with the old /4
        // policy a 4K-context GGUF could never emit more than 1024 tokens,
        // even when the user asked for more and the prompt was tiny, so
        // answers stopped mid-sentence. When trimming is needed, preserve the
        // first special token (BOS), then take the newest prompt suffix.
        //
        // A prompt that fits is never cut: `generationLimit` below gives the
        // reply what is left. Cutting used to start at half the window, which
        // sliced the system header off a 2.2K-token prompt in a 4K context.
        let requestedOutputTokens = max(1, min(maxTokens, Int(configuredContextSize) / 2))
        let promptTokenLimit = GGUFPrefixCache.promptTokenLimit(
            contextSize: Int(configuredContextSize), maxTokens: maxTokens)
        if tokens.count > promptTokenLimit {
            if promptTokenLimit > 1, let firstToken = tokens.first {
                tokens = [firstToken] + tokens.suffix(promptTokenLimit - 1)
            } else {
                tokens = Array(tokens.suffix(promptTokenLimit))
            }
            Diagnostics.shared.breadcrumb(
                "GGUF prompt trimmed · before=\(tokenizedPromptCount) · after=\(tokens.count) · outputReserve=\(requestedOutputTokens)",
                category: "assistant"
            )
        }
        let vocabularySize = llama_vocab_n_tokens(vocab)
        if let invalid = tokens.first(where: { $0 < 0 || $0 >= vocabularySize }) {
            throw LlamaCppError.invalidToken(invalid)
        }
        // The user's output preference may equal/exceed this GGUF's bounded
        // runtime context (for example 4096). Clamp output to the space left
        // after prompt tokenization instead of failing every first send —
        // and when the prompt is shorter than the reserve, let the reply use
        // the slack (still bounded by the caller's maxTokens).
        let generationLimit = min(maxTokens, Int(configuredContextSize) - tokens.count - 1)
        guard generationLimit > 0 else { throw LlamaCppError.promptTooLong(tokens.count) }

        // Context strategy per model family:
        //  • Standard models reuse the load-time context and align prefill
        //    chunks with the already-allocated `n_ubatch` (512 on iOS, 1024
        //    on Mac). Capping chunks below `n_ubatch` multiplies routed-expert
        //    SSD/mmap sweeps across every layer when MoE experts stream from
        //    storage.
        //  • Recurrent Gemma quants recreate the cheap context per request
        //    with n_batch/n_ubatch capped at 64: their per-layer input path
        //    aborts inside ggml_backend_blas_graph_compute on larger
        //    physical batches, before Swift can catch it.
        let physicalBatchSize = GGUFLoadPolicy.prefillChunkSize(
            configuredBatch: configuredBatchSize,
            reuseContext: reuseContext
        )
        if !reuseContext {
            invalidateTokenCache()
        }
        flushPendingMTPResetIfNeeded()
        flushPendingDFlashResetIfNeeded()
        let c: OpaquePointer
        var decodeFrom = 0
        if reuseContext, let existing = ctx {
            let cacheState = tokenCacheLock.withLock { $0 }
            let cachedSnapshot = cacheState.sequence
            let shared = GGUFPrefixCache.reuseOffset(
                cached: cachedSnapshot,
                next: tokens,
                reuseContext: true
            )
            let mem = llama_get_memory(existing)
            func logMiss(_ reason: String) {
                Diagnostics.shared.breadcrumb(
                    "GGUF prefix miss · \(reason) · cached=\(cachedSnapshot.count) · shared=\(shared) · next=\(tokens.count) · checkpoints=\(cacheState.checkpoints.count)",
                    category: "assistant"
                )
            }
            if shared > 0, llama_memory_seq_rm(mem, 0, llama_pos(shared), -1) {
                c = existing
                decodeFrom = shared
                if let draft = dflashCtx {
                    if dflashSyncedTokens >= shared,
                       llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(shared), -1) {
                        dflashSyncedTokens = shared
                    } else {
                        dflashRunAvailable = false
                    }
                }
                tokenCacheLock.withLock { state in
                    state.checkpoints.removeAll { $0.tokens.count > shared }
                }
                Diagnostics.shared.breadcrumb(
                    "GGUF prefix reuse · shared=\(shared) · next=\(tokens.count)",
                    category: "assistant"
                )
            } else if shared > 0,
                      let ckptIdx = GGUFPrefixCache.bestCheckpointIndex(
                          checkpoints: cacheState.checkpoints.map(\.tokens),
                          cached: cachedSnapshot,
                          next: tokens
                      ) {
                // Hybrid recurrent architectures (e.g. Qwen 4 DeltaNet) refuse
                // partial `seq_rm` trims. Restore the recurrent/SWA partial
                // state to a saved turn/system checkpoint first, then trim the
                // attention KV + indexer tail past that checkpoint.
                let ckpt = cacheState.checkpoints[ckptIdx]
                let restoredBytes = ckpt.data.withUnsafeBufferPointer { buf in
                    llama_state_seq_set_data_ext(
                        existing,
                        buf.baseAddress,
                        buf.count,
                        0,
                        llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
                    )
                }
                if restoredBytes == ckpt.data.count,
                   llama_memory_seq_rm(mem, 0, llama_pos(ckpt.tokens.count), -1) {
                    c = existing
                    decodeFrom = ckpt.tokens.count
                    if let draft = mtpCtx {
                        if let draftState = ckpt.draftPending,
                           draftState.count == mtpEmbedDim,
                           llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(ckpt.tokens.count), -1) {
                            // Resume the draft context from the checkpoint's
                            // pending h_nextn row; the prefill catch-up from
                            // here keeps it aligned token-for-token.
                            pendingMTPState = draftState
                            mtpSyncedTokens = ckpt.tokens.count
                        } else {
                            // Checkpoint predates draft-state capture — the
                            // draft cannot resume from mid-history without
                            // the missing h_nextn row. Standard decoding for
                            // this turn; the next full prefill rebuilds it.
                            mtpRunAvailable = false
                        }
                    }
                    if let draft = dflashCtx {
                        if dflashSyncedTokens >= ckpt.tokens.count,
                           llama_memory_seq_rm(llama_get_memory(draft), 0, llama_pos(ckpt.tokens.count), -1) {
                            dflashSyncedTokens = ckpt.tokens.count
                        } else {
                            dflashRunAvailable = false
                        }
                    }
                    tokenCacheLock.withLock { state in
                        state.checkpoints.removeAll { $0.tokens.count > ckpt.tokens.count }
                    }
                    Diagnostics.shared.breadcrumb(
                        "GGUF hybrid checkpoint reuse · restored=\(decodeFrom) · next=\(tokens.count)",
                        category: "assistant"
                    )
                } else {
                    logMiss("checkpoint restore failed")
                    llama_memory_clear(mem, false)
                    invalidateTokenCache()
                    flushPendingMTPResetIfNeeded()
                    flushPendingDFlashResetIfNeeded()
                    c = existing
                    decodeFrom = 0
                }
            } else {
                logMiss(shared > 0 ? "trim refused" : "no shared prefix")
                llama_memory_clear(mem, false)
                invalidateTokenCache()
                flushPendingMTPResetIfNeeded()
                flushPendingDFlashResetIfNeeded()
                c = existing
                decodeFrom = 0
            }
        } else {
            // Tear down any paired DFlash2 draft context before freeing `oldContext`.
            if dflashCtx != nil || dflashModel != nil {
                teardownDFlashDraft()
            }
            if let oldContext = ctx {
                llama_free(oldContext)
                ctx = nil
            }
            let requestParams = Self.contextParams(
                nCtx: configuredContextSize, batch: UInt32(physicalBatchSize),
                threads: configuredThreads, batchThreads: configuredBatchThreads,
                quantizedKV: usesQuantizedKV, nOutputsMax: 1)
            guard let fresh = llama_init_from_model(m, requestParams) else {
                throw LlamaCppError.contextInitFailed
            }
            ctx = fresh
            c = fresh
        }

        var generatedIDs: [llama_token] = []
        var deferredDFlashInject: (offset: Int, count: Int)? = nil
        var deferredCheckpointTokens: [llama_token]? = nil
        let targetRoutingBias = pendingMoERoutingBias.withLock { $0 }
        llama_set_moe_cache_routing_bias(c, targetRoutingBias)
        if decodeFrom < tokens.count {
            var promptBatch = llama_batch_init(Int32(physicalBatchSize), 0, 1)
            defer { llama_batch_free(promptBatch) }
            let remaining = tokens.count - decodeFrom
            let chunkCount = (remaining + physicalBatchSize - 1) / physicalBatchSize
            Diagnostics.shared.breadcrumb(
                "GGUF prefill start · tokens=\(tokens.count) · from=\(decodeFrom) · batch=\(physicalBatchSize) · chunks=\(chunkCount)",
                category: "assistant"
            )
            llama_reset_moe_cache_stats(c)
            let prefillStart = DispatchTime.now().uptimeNanoseconds
            var promptOffset = decodeFrom
            var chunkIndex = 0
            while promptOffset < tokens.count {
                if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                    invalidateTokenCache()
                    throw LlamaCppError.cancelled
                }
                let count = min(physicalBatchSize, tokens.count - promptOffset)
                promptBatch.n_tokens = Int32(count)
                for localIndex in 0..<count {
                    let globalIndex = promptOffset + localIndex
                    promptBatch.token[localIndex] = tokens[globalIndex]
                    promptBatch.pos[localIndex] = llama_pos(globalIndex)
                    promptBatch.n_seq_id[localIndex] = 1
                    promptBatch.seq_id[localIndex]?.pointee = 0
                    promptBatch.logits[localIndex] = globalIndex == tokens.count - 1 ? 1 : 0
                }
                chunkIndex += 1
                Diagnostics.shared.breadcrumb(
                    "GGUF prefill chunk · index=\(chunkIndex)/\(chunkCount) · tokens=\(count) · offset=\(promptOffset)",
                    category: "assistant"
                )
                let promptStatus = llama_decode(c, promptBatch)
                guard promptStatus == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(promptStatus)
                }
                if mtpActive {
                    // Mirror the freshly decoded chunk into the draft context
                    // while its h_nextn rows are still addressable.
                    _ = mtpCatchUp(
                        target: c,
                        tokensInRange: Array(tokens[promptOffset..<(promptOffset + count)]),
                        positionBase: promptOffset,
                        firstState: promptOffset == 0
                            ? [Float](repeating: 0, count: mtpEmbedDim)
                            : nil
                    )
                }
                if dflashActive {
                    if promptOffset + count == tokens.count {
                        // Defer final-chunk drafter injection until after token 0 emits for faster TTFT.
                        deferredDFlashInject = (offset: promptOffset, count: count)
                    } else {
                        let positions = (0..<count).map { llama_pos(promptOffset + $0) }
                        _ = dflashInjectFromTarget(target: c, rowStart: 0, positions: positions)
                    }
                }
                promptOffset += count
            }
            if deferredDFlashInject != nil {
                llama_synchronize(c)
            }
            logMoECacheStats(context: c, label: "prefill")
            Diagnostics.shared.breadcrumb(
                "GGUF prefill complete · tokens=\(tokens.count) · reused=\(decodeFrom) · chunks=\(chunkCount) · ms=\((DispatchTime.now().uptimeNanoseconds - prefillStart) / 1_000_000)",
                category: "assistant"
            )
            if reuseContext {
                if dflashActive {
                    deferredCheckpointTokens = tokens
                } else {
                    capturePartialCheckpoint(ctx: c, tokens: tokens)
                }
            }
        } else {
            Diagnostics.shared.breadcrumb(
                "GGUF prefill skipped · prefix already resident · tokens=\(tokens.count)",
                category: "assistant"
            )
        }

        // The KV now holds exactly this prompt; a cancelled reply builds on it.
        let decodedPrompt = tokens
        tokenCacheLock.withLock { state in
            state.sequence = decodedPrompt
            state.usableForContinue = false
        }

        let startTime = Date()
        llama_reset_moe_cache_stats(c)
        defer { logMoECacheStats(context: c, label: "gen") }
        var tokensGenerated = 0
        var hitTokenLimit = true
        if dflashActive {
            let result = try runDFlash2FrontierLoop(
                target: c,
                vocab: vocab!,
                samplerSpec: spec,
                greedySampler: spec.temperature <= 0 ? samp : nil,
                frontierStart: tokens.count,
                generationLimit: generationLimit,
                flushTrailingToken: true,
                deferredPrefillInject: deferredDFlashInject,
                deferredCheckpointTokens: deferredCheckpointTokens,
                onToken: onToken)
            generatedIDs = result.generated
            hitTokenLimit = result.hitTokenLimit
            tokensGenerated = generatedIDs.count
        } else if mtpActive {
            let result = try runMTPFrontierLoop(
                target: c,
                sampler: samp,
                vocab: vocab!,
                frontierStart: tokens.count,
                generationLimit: generationLimit,
                onToken: onToken)
            generatedIDs = result.generated
            hitTokenLimit = result.hitTokenLimit
            tokensGenerated = generatedIDs.count
        } else {
            var pendingUTF8: [UInt8] = []
            var batch = llama_batch_init(1, 0, 1)
            defer { llama_batch_free(batch) }

            for _ in 0..<generationLimit {
                if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                    throw cancelKeepingCache(
                        promptCount: tokens.count, generated: generatedIDs, decoded: generatedIDs.count)
                }
                let tokenID = llama_sampler_sample(samp, c, -1)
                if llama_vocab_is_eog(vocab, tokenID) {
                    hitTokenLimit = false
                    break
                }

                let pieceBytes = Self.tokenPieceBytes(vocab: vocab, token: tokenID)
                if !pieceBytes.isEmpty {
                    pendingUTF8.append(contentsOf: pieceBytes)
                    let (piece, tail) = Self.splitCompleteUTF8Prefix(pendingUTF8)
                    pendingUTF8 = tail
                    if !piece.isEmpty { onToken(piece) }
                }
                tokensGenerated += 1
                generatedIDs.append(tokenID)

                batch.n_tokens = 1
                batch.token[0] = tokenID
                batch.pos[0] = llama_pos(tokens.count + tokensGenerated - 1)
                batch.n_seq_id[0] = 1
                batch.seq_id[0]?.pointee = 0
                batch.logits[0] = 1
                let status = llama_decode(c, batch)
                guard status == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(status)
                }
            }

            if !pendingUTF8.isEmpty {
                onToken(String(decoding: pendingUTF8, as: UTF8.self))
            }
        }
        let updatedSequence = tokens + generatedIDs
        let canContinue = reuseContext && hitTokenLimit
        tokenCacheLock.withLock { state in
            state.sequence = updatedSequence
            state.usableForContinue = canContinue
        }
        return GGUFTextResult(
            tokensPerSecond: Self.tokensPerSec(tokens: tokensGenerated, start: startTime),
            hitTokenLimit: hitTokenLimit,
            promptTokens: tokens.count,
            outputTokens: tokensGenerated
        )
    }

    func setMoERoutingBias(_ bias: Float) {
        let clamped: Float = (bias.isFinite && bias > 0) ? min(bias, 1.0) : 0
        pendingMoERoutingBias.withLock { $0 = clamped }
    }

    private func logMoECacheStats(context c: OpaquePointer, label: String) {
        var stats = llama_moe_cache_stats()
        guard llama_get_moe_cache_stats(c, &stats) else { return }
        let total = stats.hits + stats.misses
        let pleTotal = stats.ple_hits + stats.ple_misses
        guard total > 0 || stats.copy_hits > 0 || stats.seed_slots > 0 || stats.bytes_direct_io > 0 || pleTotal > 0 else { return }
        let hitRate = total > 0 ? 100.0 * Double(stats.hits) / Double(total) : 0
        let readMB = Double(stats.bytes_direct_io) / 1_048_576.0
        let copySeedSuffix = (stats.copy_hits > 0 || stats.seed_slots > 0)
            ? " · copyHits=\(stats.copy_hits) · seeded=\(stats.seed_slots)"
            : ""
        let biasSuffix = stats.routing_bias > 0
            ? " · rbias=\(String(format: "%.3f", stats.routing_bias))"
            : ""
        Diagnostics.shared.breadcrumb(
            "GGUF MoE cache (\(label)) · hits=\(stats.hits) · misses=\(stats.misses) · hitRate=\(String(format: "%.1f", hitRate))% · lesHit=\(stats.les_hits) · lesMiss=\(stats.les_misses) · ioMs=\(stats.io_us / 1000) · pfMs=\(stats.pf_wait_us / 1000) · syncMs=\(stats.sync_us / 1000) · pleMs=\(stats.ple_us / 1000) · pleHit=\(stats.ple_hits)/\(pleTotal) · readMB=\(String(format: "%.1f", readMB))\(copySeedSuffix)\(biasSuffix) · dio=\(stats.direct_io_ok) · uma=\(stats.direct_uma) · les=\(stats.les_active)",
            category: "assistant"
        )
    }

    /// Resume decoding from the KV left by the last `generateText` that hit
    /// the output budget. Compact / recreate runtimes never expose this.
    func continueText(
        maxTokens: Int,
        sampler spec: GGUFSamplerSpec = .init(),
        onToken: @escaping (String) -> Void
    ) throws -> GGUFTextResult {
        guard !hasLFM3AudioGenerator, let m = model, let c = ctx, hasContinuableCache else {
            throw LlamaCppError.contextInitFailed
        }
        let acquired = textGenerationActive.withLock { active -> Bool in
            guard !active else { return false }
            active = true
            return true
        }
        guard acquired else { throw LlamaCppError.generationInProgress }
        defer { textGenerationActive.withLock { $0 = false } }
        cancelFlag.withLock { $0 = false }
        // Swift task cancellation stays sticky even if a queued request starts
        // after Stop has set (and this entry point has reset) the native flag.
        if Task.isCancelled { throw LlamaCppError.cancelled }
        flushPendingMTPResetIfNeeded()
        flushPendingDFlashResetIfNeeded()
        let promptTokenCount = tokenCacheLock.withLock { state -> Int in
            state.usableForContinue = false
            return state.sequence.count
        }

        guard let samp = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            throw LlamaCppError.samplerInitFailed
        }
        defer { llama_sampler_free(samp) }
        if spec.repetitionPenalty != 1.0 {
            llama_sampler_chain_add(samp, llama_sampler_init_penalties(
                llama_vocab_n_tokens(llama_model_get_vocab(m)),
                Self.repetitionWindow, spec.repetitionPenalty, 0.0, 0.0
            ))
        }
        if spec.topK > 0 {
            llama_sampler_chain_add(samp, llama_sampler_init_top_k(spec.topK))
        }
        llama_sampler_chain_add(samp, llama_sampler_init_top_p(spec.topP, 1))
        llama_sampler_chain_add(samp, llama_sampler_init_temp(spec.temperature))
        llama_sampler_chain_add(samp, llama_sampler_init_dist(spec.seed ?? LLAMA_DEFAULT_SEED))

        let vocab = llama_model_get_vocab(m)
        let generationLimit = GGUFPrefixCache.continuationLimit(
            contextSize: Int(configuredContextSize),
            cachedTokenCount: promptTokenCount,
            requested: maxTokens
        )
        guard generationLimit > 0 else { throw LlamaCppError.promptTooLong(promptTokenCount) }

        Diagnostics.shared.breadcrumb(
            "GGUF continue · n_past=\(promptTokenCount) · limit=\(generationLimit)",
            category: "assistant"
        )

        let startTime = Date()
        llama_reset_moe_cache_stats(c)
        defer { logMoECacheStats(context: c, label: "cont") }
        var tokensGenerated = 0
        var generatedIDs: [llama_token] = []
        var hitTokenLimit = true
        if dflashActive {
            let result = try runDFlash2FrontierLoop(
                target: c,
                vocab: vocab!,
                samplerSpec: spec,
                greedySampler: spec.temperature <= 0 ? samp : nil,
                frontierStart: promptTokenCount,
                generationLimit: generationLimit,
                flushTrailingToken: true,
                onToken: onToken)
            generatedIDs = result.generated
            hitTokenLimit = result.hitTokenLimit
            tokensGenerated = generatedIDs.count
        } else if mtpActive {
            let result = try runMTPFrontierLoop(
                target: c,
                sampler: samp,
                vocab: vocab!,
                frontierStart: promptTokenCount,
                generationLimit: generationLimit,
                onToken: onToken)
            generatedIDs = result.generated
            hitTokenLimit = result.hitTokenLimit
            tokensGenerated = generatedIDs.count
        } else {
            var pendingUTF8: [UInt8] = []
            var batch = llama_batch_init(1, 0, 1)
            defer { llama_batch_free(batch) }
            for _ in 0..<generationLimit {
                if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                    throw cancelKeepingCache(
                        promptCount: promptTokenCount, generated: generatedIDs, decoded: generatedIDs.count)
                }
                let tokenID = llama_sampler_sample(samp, c, -1)
                if llama_vocab_is_eog(vocab, tokenID) {
                    hitTokenLimit = false
                    break
                }
                let pieceBytes = Self.tokenPieceBytes(vocab: vocab, token: tokenID)
                if !pieceBytes.isEmpty {
                    pendingUTF8.append(contentsOf: pieceBytes)
                    let (piece, tail) = Self.splitCompleteUTF8Prefix(pendingUTF8)
                    pendingUTF8 = tail
                    if !piece.isEmpty { onToken(piece) }
                }
                tokensGenerated += 1
                generatedIDs.append(tokenID)
                batch.n_tokens = 1
                batch.token[0] = tokenID
                batch.pos[0] = llama_pos(
                    GGUFPrefixCache.continuationDecodePosition(
                        cachedTokenCount: promptTokenCount,
                        generatedSinceResume: tokensGenerated - 1
                    )
                )
                batch.n_seq_id[0] = 1
                batch.seq_id[0]?.pointee = 0
                batch.logits[0] = 1
                let status = llama_decode(c, batch)
                guard status == 0 else {
                    invalidateTokenCache()
                    throw LlamaCppError.decodeFailed(status)
                }
            }
            if !pendingUTF8.isEmpty {
                onToken(String(decoding: pendingUTF8, as: UTF8.self))
            }
        }
        let appendedIDs = generatedIDs
        let canContinueMore = hitTokenLimit
        tokenCacheLock.withLock { state in
            state.sequence.append(contentsOf: appendedIDs)
            state.usableForContinue = canContinueMore
        }
        return GGUFTextResult(
            tokensPerSecond: Self.tokensPerSec(tokens: tokensGenerated, start: startTime),
            hitTokenLimit: hitTokenLimit,
            promptTokens: promptTokenCount,
            outputTokens: tokensGenerated
        )
    }

    // MARK: - Describe

    /// Splits a rendered LFM3 prompt into the prefix to evaluate and the raw
    /// text the audio helper continues: everything from the final assistant
    /// header on (the generation cue, or an open turn being continued after a
    /// token limit). Media markers go into the last user turn, never into a
    /// later tool response.
    static func splitLFM3Prompt(
        _ prompt: String, template: ChatTemplate, mediaMarkers: String
    ) -> (body: String, cue: String)? {
        guard let open = prompt.range(of: template.assistantPrefix, options: .backwards) else { return nil }
        var body = String(prompt[..<open.lowerBound])
        if !mediaMarkers.isEmpty {
            let userStart = body.range(of: template.userPrefix, options: .backwards)?.upperBound ?? body.startIndex
            guard let end = body.range(of: "<|im_end|>", range: userStart..<body.endIndex) else { return nil }
            body.insert(contentsOf: mediaMarkers, at: end.lowerBound)
        }
        return (body, String(prompt[open.lowerBound...]))
    }

    /// Shared Audio/Omni path. All loads still belong to the assistant's
    /// residency owner; this method only runs its already-admitted context.
    func generateLFM3(
        prompt: String, audio: [Float]? = nil, image: UIImage? = nil,
        generateSpeech: Bool = false, letModelChooseAudio: Bool = false,
        template: ChatTemplate = .lfm3Audio,
        maxTokens: Int,
        sampler spec: GGUFSamplerSpec = .init(), onToken: @escaping (String) -> Void,
        onAudioChunk: (([Float], Double) -> Void)? = nil
    ) throws -> GGUFTextResult {
        guard let mc = mtmdCtx, let c = ctx, let m = model,
              mtmd_gen_audio_get_info(mc).type == MTMD_GEN_AUDIO_TYPE_LFM3A else { throw LlamaCppError.contextInitFailed }
        let acquired = textGenerationActive.withLock { active -> Bool in
            guard !active else { return false }; active = true; return true
        }
        guard acquired else { throw LlamaCppError.generationInProgress }
        defer { textGenerationActive.withLock { $0 = false } }
        cancelFlag.withLock { $0 = false }
        func checkCancellation() throws {
            if Task.isCancelled || cancelFlag.withLock({ $0 }) { throw LlamaCppError.cancelled }
        }
        try checkCancellation()
        guard (audio?.count ?? 0) <= 480_000,
              (audio?.allSatisfy({ $0.isFinite }) ?? true) else { throw LlamaCppError.promptTooLong(audio?.count ?? 0) }
        llama_memory_clear(llama_get_memory(c), false)
        invalidateTokenCache()
        var bitmaps: [OpaquePointer?] = []
        defer { bitmaps.compactMap { $0 }.forEach(mtmd_bitmap_free) }
        if let image {
            guard mtmd_support_vision(mc) else { throw LlamaCppError.visionUnsupported }
            let rgb = try Self.makeRGBBitmap(from: image)
            let bitmap = rgb.rgb.withUnsafeBufferPointer { mtmd_bitmap_init(UInt32(rgb.width), UInt32(rgb.height), $0.baseAddress) }
            guard let bitmap else { throw LlamaCppError.bitmapInitFailed }
            bitmaps.append(bitmap)
        }
        if let audio, !audio.isEmpty {
            guard mtmd_support_audio(mc), mtmd_get_audio_sample_rate(mc) == 16_000 else { throw LlamaCppError.contextInitFailed }
            let bitmap = audio.withUnsafeBufferPointer { mtmd_bitmap_init_from_audio($0.count, $0.baseAddress) }
            guard let bitmap else { throw LlamaCppError.bitmapInitFailed }
            bitmaps.append(bitmap)
        }
        let markers = String(repeating: "\n" + String(cString: mtmd_get_marker(mc)), count: bitmaps.count)
        guard let split = Self.splitLFM3Prompt(prompt, template: template, mediaMarkers: markers) else {
            throw LlamaCppError.tokenizeFailed(-1)
        }
        let body = split.body, cue = split.cue
        guard let chunks = mtmd_input_chunks_init() else { throw LlamaCppError.bitmapInitFailed }
        defer { mtmd_input_chunks_free(chunks) }
        let tokenized = body.withCString { ptr -> Int32 in
            var text = mtmd_input_text(text: ptr, text_len: body.utf8.count, add_special: false, parse_special: true)
            return bitmaps.withUnsafeMutableBufferPointer { mtmd_tokenize(mc, chunks, &text, $0.baseAddress, $0.count) }
        }
        guard tokenized == 0 else { throw LlamaCppError.tokenizeFailed(tokenized) }
        var positions = 0
        for index in 0..<mtmd_input_chunks_size(chunks) {
            if let chunk = mtmd_input_chunks_get(chunks, index) { positions += Int(mtmd_input_chunk_get_n_pos(chunk)) }
        }
        guard positions > 0, positions + 32 < Int(configuredContextSize) else { throw LlamaCppError.promptTooLong(positions) }
        var past: llama_pos = 0
        try checkCancellation()
        let evaluated = mtmd_helper_eval_chunks(mc, c, chunks, 0, 0, 128, true, &past)
        guard evaluated == 0 else { throw LlamaCppError.decodeFailed(evaluated) }
        try checkCancellation()
        guard let generator = mtmd_helper_gen_audio_init(c, mc) else { throw LlamaCppError.contextInitFailed }
        defer { mtmd_helper_gen_audio_free(generator) }
        var input = mtmd_helper_gen_audio_inp_default()
        input.n_past = past
        // AUTO lets the model choose between a tool call, text, and speech.
        // That is the documented mode for spoken tool requests; MIXED is the
        // documented prefill when a voice answer must contain speech.
        input.out_mode = generateSpeech
            ? (letModelChooseAudio ? MTMD_HELPER_GEN_AUDIO_OUT_AUTO : MTMD_HELPER_GEN_AUDIO_OUT_MIXED)
            : MTMD_HELPER_GEN_AUDIO_OUT_TEXT
        input.stream = true
        input.out_type = MTMD_HELPER_GEN_AUDIO_OUTTYPE_PCM
        input.seed = spec.seed ?? UInt32.max
        let setStatus = cue.withCString { ptr -> Int32 in
            input.prompt = ptr; input.prompt_len = cue.utf8.count
            return mtmd_helper_gen_audio_set_input(generator, &input)
        }
        guard setStatus == 0 else { throw LlamaCppError.decodeFailed(setStatus) }
        while true {
            try checkCancellation()
            let remaining = mtmd_helper_gen_audio_step_prompt(generator, 128)
            guard remaining >= 0 else { throw LlamaCppError.decodeFailed(remaining) }
            if remaining == 0 { break }
        }
        guard let sampling = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { throw LlamaCppError.samplerInitFailed }
        defer { llama_sampler_free(sampling) }
        let vocab = llama_model_get_vocab(m)
        if spec.repetitionPenalty != 1.0 {
            llama_sampler_chain_add(sampling, llama_sampler_init_penalties(
                llama_vocab_n_tokens(vocab),
                Self.repetitionWindow, spec.repetitionPenalty, 0.0, 0.0
            ))
        }
        var biasCount = 0
        if let biases = mtmd_helper_gen_audio_get_logit_bias(generator, &biasCount), biasCount > 0 {
            llama_sampler_chain_add(sampling, llama_sampler_init_logit_bias(llama_vocab_n_tokens(vocab), Int32(clamping: biasCount), biases))
        }
        llama_sampler_chain_add(sampling, llama_sampler_init_top_k(spec.topK))
        llama_sampler_chain_add(sampling, llama_sampler_init_top_p(spec.topP, 1))
        llama_sampler_chain_add(sampling, llama_sampler_init_temp(spec.temperature))
        llama_sampler_chain_add(sampling, llama_sampler_init_dist(spec.seed ?? UInt32.max))
        var hidden = llama_get_embeddings_ith(c, -1).map { UnsafePointer<Float>($0) }
        guard hidden != nil else { throw LlamaCppError.contextInitFailed }
        var samples: [Float] = []
        var sampleRate: Int32 = 24_000
        var pending: [UInt8] = []
        var stopped = false
        var count = 0
        let remainingCtx = Int(configuredContextSize) - Int(past) - 32
        guard remainingCtx > 0 else { throw LlamaCppError.promptTooLong(Int(past)) }
        let budget = min(max(1, maxTokens), remainingCtx)
        let started = Date()
        // ponytail: 60 s of 24 kHz speech per reply; a longer answer stops
        // like a token-limited one instead of discarding text and audio.
        let maxSamples = 1_440_000
        func collectAudio() throws {
            var bytes: UnsafePointer<CChar>?
            var size = 0
            let status = mtmd_helper_gen_audio_get_output(generator, &sampleRate, &bytes, &size, nil)
            guard status == 0 else { throw LlamaCppError.decodeFailed(status) }
            if let bytes, size > 0 {
                guard size % MemoryLayout<Float>.size == 0 else { throw LlamaCppError.decodeFailed(-1) }
                let floats = UnsafeRawPointer(bytes).assumingMemoryBound(to: Float.self)
                let kept = min(size / MemoryLayout<Float>.size, maxSamples - samples.count)
                let chunk = UnsafeBufferPointer(start: floats, count: kept)
                samples.append(contentsOf: chunk)
                if kept > 0 { onAudioChunk?(Array(chunk), Double(sampleRate)) }
            }
        }
        for _ in 0..<budget {
            try checkCancellation()
            let isText = mtmd_helper_gen_audio_next_is_text(generator)
            let token = isText ? llama_sampler_sample(sampling, c, -1) : LLAMA_TOKEN_NULL
            var next: UnsafePointer<Float>?
            let status = mtmd_helper_gen_audio_step_gen(generator, token, hidden, &next, &stopped)
            guard status == 0 else { throw LlamaCppError.decodeFailed(status) }
            if stopped { break }
            guard let next else { throw LlamaCppError.decodeFailed(-1) }
            hidden = next
            count += 1
            if isText {
                let piece = Self.tokenPieceBytes(vocab: vocab, token: token)
                let text = String(decoding: piece, as: UTF8.self)
                if !piece.isEmpty, !["<|mixed_start|>", "<|audio_start|>", "<|audio_end|>", "<|text_end|>", "<|text_start|>"].contains(text) {
                    pending.append(contentsOf: piece)
                    let (complete, tail) = Self.splitCompleteUTF8Prefix(pending)
                    pending = tail
                    if !complete.isEmpty { onToken(complete) }
                }
            }
            if generateSpeech {
                try collectAudio()
                if samples.count >= maxSamples { break }
            }
        }
        try checkCancellation()
        if generateSpeech {
            let status = mtmd_helper_gen_audio_flush(generator)
            guard status == 0 else { throw LlamaCppError.decodeFailed(status) }
            try collectAudio()
        }
        if !pending.isEmpty { onToken(String(decoding: pending, as: UTF8.self)) }
        return GGUFTextResult(tokensPerSecond: Double(count) / max(0.001, Date().timeIntervalSince(started)),
            hitTokenLimit: !stopped, promptTokens: Int(past), outputTokens: count,
            audioSamples: samples, audioSampleRate: Double(sampleRate))
    }

    /// Injects exact `mtmd` media markers into user messages carrying attached
    /// images and returns the paired `[UIImage]` sequence in exact prompt order.
    /// Any accidental literal `marker` text in user content is stripped first so
    /// the marker count passed to `mtmd_tokenize` always equals `images.count`.
    static func messagesWithMediaMarkers(
        _ messages: [ChatMessage],
        marker: String
    ) -> (messages: [ChatMessage], images: [UIImage]) {
        guard !marker.isEmpty else { return (messages, []) }
        var collectedImages: [UIImage] = []
        let updatedMessages: [ChatMessage] = messages.map { message in
            guard message.role == .user else { return message }
            let rawDatas = !message.imageThumbnails.isEmpty
                ? message.imageThumbnails.map(\.data)
                : (message.imageThumbnailData.map { [$0] } ?? [])
            let turnImages = rawDatas.compactMap(UIImage.init(data:))
            var copy = message
            let sanitizedContent = copy.contentForModel.replacingOccurrences(of: marker, with: "")
            guard !turnImages.isEmpty else {
                if sanitizedContent != copy.contentForModel {
                    copy.modelContent = sanitizedContent
                }
                return copy
            }
            collectedImages.append(contentsOf: turnImages)
            let prefix = String(repeating: "\(marker)\n", count: turnImages.count)
            copy.modelContent = prefix + sanitizedContent
            return copy
        }
        return (updatedMessages, collectedImages)
    }

    /// Multi-turn multimodal chat generation for any non-audio vision GGUF
    /// loaded with a vision `mmproj`. Expects `prompt` to contain exactly
    /// `images.count` occurrences of `mediaMarker` (produced via
    /// `messagesWithMediaMarkers`).
    func generateVisionChat(
        prompt: String,
        images: [UIImage],
        addSpecial: Bool = true,
        maxTokens: Int,
        sampler spec: GGUFSamplerSpec = .init(),
        onToken: @escaping (String) -> Void
    ) throws -> GGUFTextResult {
        guard let mc = mtmdCtx, let c = ctx, let m = model else {
            throw LlamaCppError.contextInitFailed
        }
        guard mtmd_support_vision(mc) else {
            throw LlamaCppError.visionUnsupported
        }
        guard !images.isEmpty else {
            return try generateText(
                prompt: prompt,
                maxTokens: maxTokens,
                sampler: spec,
                reuseContext: true,
                onToken: onToken
            )
        }
        let acquired = textGenerationActive.withLock { active -> Bool in
            guard !active else { return false }
            active = true
            return true
        }
        guard acquired else { throw LlamaCppError.generationInProgress }
        defer { textGenerationActive.withLock { $0 = false } }
        cancelFlag.withLock { $0 = false }
        if Task.isCancelled { throw LlamaCppError.cancelled }

        let targetRoutingBias = pendingMoERoutingBias.withLock { $0 }
        llama_set_moe_cache_routing_bias(c, targetRoutingBias)

        llama_memory_clear(llama_get_memory(c), false)
        invalidateTokenCache()
        flushPendingDFlashResetIfNeeded()

        var bitmaps: [OpaquePointer?] = []
        defer { bitmaps.compactMap { $0 }.forEach(mtmd_bitmap_free) }
        for image in images {
            if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                throw LlamaCppError.cancelled
            }
            let rgb = try Self.makeRGBBitmap(from: image)
            let bitmap = rgb.rgb.withUnsafeBufferPointer { buf -> OpaquePointer? in
                guard let base = buf.baseAddress else { return nil }
                return mtmd_bitmap_init(UInt32(rgb.width), UInt32(rgb.height), base)
            }
            guard let bitmap else { throw LlamaCppError.bitmapInitFailed }
            bitmaps.append(bitmap)
        }

        guard let chunks = mtmd_input_chunks_init() else {
            throw LlamaCppError.contextInitFailed
        }
        defer { mtmd_input_chunks_free(chunks) }

        let tokenizeStatus: Int32 = prompt.withCString { ptr -> Int32 in
            var inputText = mtmd_input_text(
                text: ptr,
                text_len: prompt.utf8.count,
                add_special: addSpecial,
                parse_special: true
            )
            return bitmaps.withUnsafeMutableBufferPointer { bp -> Int32 in
                mtmd_tokenize(mc, chunks, &inputText, bp.baseAddress, bp.count)
            }
        }
        guard tokenizeStatus == 0 else {
            throw LlamaCppError.tokenizeFailed(tokenizeStatus)
        }

        var totalPositions = 0
        for index in 0..<mtmd_input_chunks_size(chunks) {
            if let chunk = mtmd_input_chunks_get(chunks, index) {
                totalPositions += Int(mtmd_input_chunk_get_n_pos(chunk))
            }
        }
        guard totalPositions > 0, totalPositions < Int(configuredContextSize) - 1 else {
            throw LlamaCppError.promptTooLong(totalPositions)
        }
        if Task.isCancelled || cancelFlag.withLock({ $0 }) {
            throw LlamaCppError.cancelled
        }

        var nPast: llama_pos = 0
        let evalBatch = Int32(max(1, min(configuredBatchSize, 512)))
        let evalStatus: Int32
        if dflashActive {
            evalStatus = evalMTMDChunksForDFlash(
                mc: mc,
                ctx: c,
                chunks: chunks,
                evalBatch: evalBatch,
                nPast: &nPast
            )
        } else {
            evalStatus = mtmd_helper_eval_chunks(
                mc,
                c,
                chunks,
                /* n_past */ 0,
                /* seq_id */ 0,
                /* n_batch */ evalBatch,
                /* logits_last */ true,
                &nPast
            )
        }
        guard evalStatus == 0 else {
            throw LlamaCppError.decodeFailed(evalStatus)
        }

        let availableOutputSlots = Int(configuredContextSize) - Int(nPast) - 1
        guard availableOutputSlots > 0 else {
            throw LlamaCppError.promptTooLong(Int(nPast))
        }
        let generationLimit = min(max(1, maxTokens), availableOutputSlots)

        guard let samp = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            throw LlamaCppError.samplerInitFailed
        }
        defer { llama_sampler_free(samp) }
        let vocab = llama_model_get_vocab(m)
        if spec.repetitionPenalty != 1.0 {
            llama_sampler_chain_add(samp, llama_sampler_init_penalties(
                llama_vocab_n_tokens(vocab),
                Self.repetitionWindow, spec.repetitionPenalty, 0.0, 0.0
            ))
        }
        if spec.topK > 0 {
            llama_sampler_chain_add(samp, llama_sampler_init_top_k(spec.topK))
        }
        llama_sampler_chain_add(samp, llama_sampler_init_top_p(spec.topP, 1))
        llama_sampler_chain_add(samp, llama_sampler_init_temp(spec.temperature))
        llama_sampler_chain_add(samp, llama_sampler_init_dist(spec.seed ?? LLAMA_DEFAULT_SEED))

        let startTime = Date()
        var tokensGenerated = 0
        var hitTokenLimit = true
        if dflashActive, let vocab {
            let result = try runDFlash2FrontierLoop(
                target: c,
                vocab: vocab,
                samplerSpec: spec,
                greedySampler: spec.temperature <= 0 ? samp : nil,
                frontierStart: Int(nPast),
                generationLimit: generationLimit,
                flushTrailingToken: false,
                onToken: onToken
            )
            tokensGenerated = result.generated.count
            hitTokenLimit = result.hitTokenLimit
        } else {
            var pendingUTF8: [UInt8] = []
            var batch = llama_batch_init(1, 0, 1)
            defer { llama_batch_free(batch) }

            for _ in 0..<generationLimit {
                if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                    throw LlamaCppError.cancelled
                }
                let tokenID = llama_sampler_sample(samp, c, -1)
                if llama_vocab_is_eog(vocab, tokenID) {
                    hitTokenLimit = false
                    break
                }

                let pieceBytes = Self.tokenPieceBytes(vocab: vocab, token: tokenID)
                if !pieceBytes.isEmpty {
                    pendingUTF8.append(contentsOf: pieceBytes)
                    let (piece, tail) = Self.splitCompleteUTF8Prefix(pendingUTF8)
                    pendingUTF8 = tail
                    if !piece.isEmpty { onToken(piece) }
                }
                tokensGenerated += 1

                batch.n_tokens = 1
                batch.token[0] = tokenID
                batch.pos[0] = nPast
                batch.n_seq_id[0] = 1
                batch.seq_id[0]?.pointee = 0
                batch.logits[0] = 1
                let status = llama_decode(c, batch)
                guard status == 0 else {
                    throw LlamaCppError.decodeFailed(status)
                }
                nPast += 1
            }

            if !pendingUTF8.isEmpty {
                onToken(String(decoding: pendingUTF8, as: UTF8.self))
            }
        }

        return GGUFTextResult(
            tokensPerSecond: Self.tokensPerSec(tokens: tokensGenerated, start: startTime),
            hitTokenLimit: hitTokenLimit,
            promptTokens: Int(nPast),
            outputTokens: tokensGenerated
        )
    }

    /// Encode the image, prepend the prompt, stream tokens via
    /// `onToken`, finish via `onComplete(tokensPerSec)`. Cancellable
    /// via `cancelCurrent()`. On error, throws and `onComplete`
    /// is NOT called.
    func describe(
        image: UIImage,
        prompt: String,
        maxTokens: Int = 256,
        onToken: @escaping (String) -> Void,
        onComplete: @escaping (Double) -> Void
    ) throws {
        guard let mc = mtmdCtx, let c = ctx, let samp = sampler, let m = model else {
            throw LlamaCppError.contextInitFailed
        }
        if mtmd_gen_audio_get_info(mc).type == MTMD_GEN_AUDIO_TYPE_LFM3A {
            let template: ChatTemplate = mtmd_support_vision(mc) ? .lfm3Omni : .lfm3Audio
            try waitForGenerationSlot(claim: false)   // generateLFM3 claims it
            let result = try generateLFM3(
                prompt: template.format(messages: [
                    ChatMessage(role: .system, content: "Respond in text."),
                    ChatMessage(role: .user, content: prompt),
                ]), image: image, template: template, maxTokens: maxTokens, onToken: onToken)
            onComplete(result.tokensPerSecond)
            return
        }
        try waitForGenerationSlot(claim: true)
        defer { textGenerationActive.withLock { $0 = false } }
        cancelFlag.withLock { $0 = false }
        // Swift task cancellation stays sticky even if a queued request starts
        // after Stop has set (and this entry point has reset) the native flag.
        if Task.isCancelled { throw LlamaCppError.cancelled }

        // Reset the KV cache from the previous describe() call. mtmd_helper_
        // eval_chunks below feeds tokens starting at n_past = 0, but llama_
        // decode tracks the highest position it saw for each sequence and
        // refuses to accept a batch whose starting position isn't
        // (last_pos + 1). Without this clear, the second call fails with:
        //   "init: the tokens of sequence 0 in the input batch have
        //    inconsistent sequence positions … X = N, Y = 0"
        // and the caller is forced to tear down and reload the whole 780+ MB
        // model just to get a working context — observed in the crash log
        // before this fix. data: false drops only the position-tracking
        // metadata; the underlying KV tensor storage is reused.
        llama_memory_clear(llama_get_memory(c), false)
        invalidateTokenCache()
        flushPendingDFlashResetIfNeeded()

        // 1. Convert UIImage → RGB-packed bytes for mtmd_bitmap.
        let bitmap = try Self.makeRGBBitmap(from: image)
        let mtmdBitmap: OpaquePointer? = bitmap.rgb.withUnsafeBufferPointer { buf -> OpaquePointer? in
            guard let base = buf.baseAddress else { return nil }
            return mtmd_bitmap_init(UInt32(bitmap.width), UInt32(bitmap.height), base)
        }
        guard let mb = mtmdBitmap else { throw LlamaCppError.bitmapInitFailed }
        defer { mtmd_bitmap_free(mb) }

        // 2. Build a chat-template-shaped prompt with the media marker
        //    mtmd will replace with image-token placeholders during
        //    tokenize. SmolVLM2's GGUF weights carry a chat template
        //    (`<|im_start|>User: ...<end_of_utterance>\nAssistant:`).
        //    Feeding only "<__media__>\n<prompt>" used to limp along, but
        //    newer mtmd/template handling expects the real role wrapper.
        let marker = String(cString: mtmd_get_marker(mc))
        let fullPrompt = Self.formatPrompt(
            prompt,
            marker: marker,
            model: m
        )

        // 3. Tokenize text + bitmap into a chunks list.
        guard let chunks = mtmd_input_chunks_init() else {
            throw LlamaCppError.contextInitFailed
        }
        defer { mtmd_input_chunks_free(chunks) }

        let tokenizeStatus: Int32 = fullPrompt.withCString { cstr -> Int32 in
            var inputText = mtmd_input_text()
            inputText.text = cstr
            inputText.text_len = fullPrompt.utf8.count
            inputText.add_special = true
            inputText.parse_special = true
            var bitmaps: [OpaquePointer?] = [mb]
            return bitmaps.withUnsafeMutableBufferPointer { bp -> Int32 in
                mtmd_tokenize(mc, chunks, &inputText, bp.baseAddress, 1)
            }
        }
        guard tokenizeStatus == 0 else {
            throw LlamaCppError.tokenizeFailed(tokenizeStatus)
        }

        // 4. Eval the chunks. mtmd-helper handles the text+image
        //    interleave + non-causal attention setup for image
        //    chunks. n_past starts at 0 (fresh KV cache).
        var nPast: llama_pos = 0
        let evalBatch = Int32(max(1, min(configuredBatchSize, 512)))
        let evalStatus: Int32
        if dflashActive {
            evalStatus = evalMTMDChunksForDFlash(
                mc: mc,
                ctx: c,
                chunks: chunks,
                evalBatch: evalBatch,
                nPast: &nPast
            )
        } else {
            evalStatus = mtmd_helper_eval_chunks(
                mc,
                c,
                chunks,
                /* n_past */ 0,
                /* seq_id */ 0,
                /* n_batch */ 512,
                /* logits_last */ true,
                &nPast
            )
        }
        guard evalStatus == 0 else {
            throw LlamaCppError.decodeFailed(evalStatus)
        }
        let availableOutputSlots = Int(configuredContextSize) - Int(nPast) - 1
        guard availableOutputSlots > 0 else {
            throw LlamaCppError.promptTooLong(Int(nPast))
        }
        let effectiveMaxTokens = min(max(1, maxTokens), availableOutputSlots)

        // 5. Generate. One sample → decode → advance n_past per
        //    iteration. EOS or maxTokens or cancel ends the loop.
        let startTime = Date()
        var tokensGenerated = 0
        let vocab = llama_model_get_vocab(m)
        if dflashActive, let vocab {
            let describeSpec: GGUFSamplerSpec = usesLFM3VisionTemplate
                ? .init(temperature: 0.1, topP: 1.0, topK: 50, repetitionPenalty: 1.1)
                : .init(temperature: 0.7, topP: 0.9, topK: 0, repetitionPenalty: 1.0)
            let result = try runDFlash2FrontierLoop(
                target: c,
                vocab: vocab,
                samplerSpec: describeSpec,
                greedySampler: nil,
                frontierStart: Int(nPast),
                generationLimit: effectiveMaxTokens,
                flushTrailingToken: false,
                onToken: onToken
            )
            tokensGenerated = result.generated.count
            onComplete(Self.tokensPerSec(tokens: tokensGenerated, start: startTime))
            return
        }
        var batch = llama_batch_init(1, 0, 1)
        defer { llama_batch_free(batch) }

        // Raw UTF-8 bytes carried across tokens. A multi-byte character
        // (emoji, CJK) is routinely split across two pieces; decoding each
        // piece in isolation corrupts it. We accumulate bytes here, emit
        // the longest complete-UTF-8 prefix per token, and retain the
        // partial tail for the next piece.
        var pendingUTF8: [UInt8] = []

        for _ in 0..<effectiveMaxTokens {
            if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                // Contract (see doc-comment above): on throw, onComplete
                // is NOT called — the caller's catch handler owns the
                // finalisation in that case. Calling onComplete here
                // AND throwing caused a double-fire that crashed the
                // AnalysisService continuation ("SWIFT TASK CONTINUATION
                // MISUSE: tried to resume its continuation more than once").
                throw LlamaCppError.cancelled
            }

            let tokenID = llama_sampler_sample(samp, c, -1)

            if llama_vocab_is_eog(vocab, tokenID) {
                break
            }

            let pieceBytes = Self.tokenPieceBytes(vocab: vocab, token: tokenID)
            if !pieceBytes.isEmpty {
                pendingUTF8.append(contentsOf: pieceBytes)
                let (piece, tail) = Self.splitCompleteUTF8Prefix(pendingUTF8)
                pendingUTF8 = tail
                if !piece.isEmpty { onToken(piece) }
            }
            tokensGenerated += 1

            // Next batch: single token at position nPast, logits
            // requested on this position so the next iteration
            // can sample from them.
            batch.n_tokens = 1
            batch.token[0] = tokenID
            batch.pos[0] = nPast
            batch.n_seq_id[0] = 1
            batch.seq_id[0]?.pointee = 0
            batch.logits[0] = 1

            let decRet = llama_decode(c, batch)
            if decRet != 0 {
                throw LlamaCppError.decodeFailed(decRet)
            }
            nPast += 1
        }

        // Flush whatever bytes are still held back (a trailing split
        // sequence that never completed) — decode lossily so nothing is
        // silently dropped.
        if !pendingUTF8.isEmpty {
            let tail = String(decoding: pendingUTF8, as: UTF8.self)
            pendingUTF8.removeAll()
            if !tail.isEmpty { onToken(tail) }
        }

        onComplete(Self.tokensPerSec(tokens: tokensGenerated, start: startTime))
    }

    // MARK: - Helpers

    /// Splits `bytes` into the longest prefix that ends on a complete
    /// UTF-8 character and the trailing bytes of an incomplete multi-byte
    /// sequence (0–3 bytes). llama.cpp tokens routinely split a character
    /// across pieces, so the tail is carried over to the next piece.
    static func splitCompleteUTF8Prefix(_ bytes: [UInt8]) -> (String, [UInt8]) {
        guard !bytes.isEmpty else { return ("", []) }
        // Walk back over at most 3 trailing continuation bytes to find the
        // lead byte of the final character, then check whether the sequence
        // it starts is complete.
        var cut = bytes.count
        var i = bytes.count - 1
        var continuations = 0
        while i >= 0, continuations < 3, bytes[i] & 0b1100_0000 == 0b1000_0000 {
            continuations += 1
            i -= 1
        }
        if i >= 0 {
            let lead = bytes[i]
            let expected: Int
            if lead & 0b1000_0000 == 0 { expected = 1 }
            else if lead & 0b1110_0000 == 0b1100_0000 { expected = 2 }
            else if lead & 0b1111_0000 == 0b1110_0000 { expected = 3 }
            else if lead & 0b1111_1000 == 0b1111_0000 { expected = 4 }
            else { expected = 1 }   // invalid lead — let lossy decoding handle it
            if continuations + 1 < expected {
                cut = i   // final character incomplete — hold it back
            }
        }
        let prefix = String(decoding: bytes[..<cut], as: UTF8.self)
        return (prefix, Array(bytes[cut...]))
    }

    private static func tokensPerSec(tokens: Int, start: Date) -> Double {
        let elapsed = Date().timeIntervalSince(start)
        return elapsed > 0 ? Double(tokens) / elapsed : 0
    }

    /// Apply the GGUF's own chat template around the user turn, keeping the
    /// mtmd media marker inside the user content. This mirrors
    /// llama-mtmd-cli's single-turn path and is especially important for
    /// SmolVLM/SmolVLM2, whose `<|im_start|>` token is BOS rather than ChatML.
    private static func formatPrompt(
        _ prompt: String,
        marker: String,
        model: OpaquePointer
    ) -> String {
        let userContent: String = {
            if prompt.contains(marker) { return prompt }
            if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return marker
            }
            return "\(marker)\n\(prompt)"
        }()

        // The lightweight C template renderer treats LFM3 and Qwen 4 as generic
        // ChatML, omitting their reasoning cue (and BOS for LFM3). Read
        // architecture metadata so renamed/imported files work as well.
        if let arch = metaString(model, "general.architecture") {
            if arch == "lfm3" {
                return ChatTemplate.lfm3.format(
                    messages: [ChatMessage(role: .user, content: userContent)],
                    enableThinking: false
                )
            }
            if arch == "qwen4exp" || arch == "qwen4" {
                return ChatTemplate.qwen4.format(
                    messages: [ChatMessage(role: .user, content: userContent)],
                    enableThinking: false
                )
            }
            if arch == "minicpm5_moe" || arch == "minicpm5" {
                return ChatTemplate.minicpm5.format(
                    messages: [ChatMessage(role: .user, content: userContent)],
                    enableThinking: false
                )
            }
        }

        guard let template = llama_model_chat_template(model, nil),
              let rendered = applyChatTemplate(template, userContent: userContent) else {
            return userContent
        }
        return rendered
    }

    private static func applyChatTemplate(
        _ template: UnsafePointer<CChar>,
        userContent: String
    ) -> String? {
        "user".withCString { rolePtr in
            userContent.withCString { contentPtr in
                var message = llama_chat_message(role: rolePtr, content: contentPtr)
                let required = llama_chat_apply_template(
                    template,
                    &message,
                    1,
                    true,
                    nil,
                    0
                )
                guard required >= 0 else { return nil }

                var buffer = [CChar](repeating: 0, count: Int(required) + 1)
                let written = buffer.withUnsafeMutableBufferPointer { buf in
                    llama_chat_apply_template(
                        template,
                        &message,
                        1,
                        true,
                        buf.baseAddress,
                        Int32(buf.count)
                    )
                }
                guard written >= 0 else { return nil }
                let byteCount = min(Int(written), buffer.count - 1)
                let bytes = buffer.prefix(byteCount).map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
        }
    }

    /// UIImage → row-major RGB bytes (3 bytes per pixel) at the
    /// image's native pixel dimensions. mtmd resizes internally
    /// per the mmproj's metadata, so we don't pre-resize. We
    /// rasterize through a CGContext to flatten orientation and
    /// drop any alpha channel — mtmd_bitmap_init expects exactly
    /// `width * height * 3` bytes with no padding.
    ///
    /// Path: render into a 32bpp BGRA bitmap, then repack down to
    /// 24bpp RGB. We CANNOT render directly into 24bpp RGB —
    /// CGBitmapContext on iOS rejects packed 8-bit-per-component
    /// formats without an alpha channel and logs
    ///   "CGBitmapContextCreate: unsupported parameter combination:
    ///    RGB | 8 bits/component, integer | <N> bytes/row.
    ///    kCGImageAlphaNone | kCGImageByteOrderDefault | kCGImagePixelFormatPacked"
    /// before returning nil. The repack step is one O(w*h) pass over
    /// already-resident bytes, cheaper than even a single Metal upload.
    private struct RGBBitmap {
        let rgb: [UInt8]
        let width: Int
        let height: Int
    }

    /// Converts a token into its raw UTF-8 byte piece, growing the buffer
    /// dynamically when `llama_token_to_piece` returns a negative required length.
    static func tokenPieceBytes(vocab: OpaquePointer?, token: llama_token) -> [UInt8] {
        guard let vocab else { return [] }
        var buffer = [Int8](repeating: 0, count: 256)
        var n = buffer.withUnsafeMutableBufferPointer { buf in
            llama_token_to_piece(vocab, token, buf.baseAddress, Int32(buf.count), 0, true)
        }
        if n < 0 {
            let needed = Int(-n)
            guard needed > 0, needed <= 65_536 else { return [] }
            buffer = [Int8](repeating: 0, count: needed)
            n = buffer.withUnsafeMutableBufferPointer { buf in
                llama_token_to_piece(vocab, token, buf.baseAddress, Int32(buf.count), 0, true)
            }
        }
        guard n > 0 else { return [] }
        return buffer.prefix(Int(n)).map { UInt8(bitPattern: $0) }
    }

    private static func makeRGBBitmap(from image: UIImage) throws -> RGBBitmap {
        // Normalize EXIF orientation before extracting CGImage so portrait
        // iPhone camera photos aren't passed rotated 90° to GGUF VLMs.
        let orientedImage: UIImage
        if image.imageOrientation != .up, image.size.width > 0, image.size.height > 0 {
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
            orientedImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
        } else {
            orientedImage = image
        }
        let cg: CGImage
        if let cgImage = orientedImage.cgImage {
            cg = cgImage
        } else if let ciImage = orientedImage.ciImage {
            let renderCtx = CIContext()
            guard let made = renderCtx.createCGImage(ciImage, from: ciImage.extent) else {
                throw LlamaCppError.bitmapInitFailed
            }
            cg = made
        } else {
            throw LlamaCppError.bitmapInitFailed
        }

        let width = cg.width
        let height = cg.height
        let bgraBytesPerRow = width * 4
        var bgra = [UInt8](repeating: 0, count: bgraBytesPerRow * height)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok: Bool = bgra.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: bgraBytesPerRow,
                space: cs,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                            CGImageAlphaInfo.premultipliedFirst.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        if !ok { throw LlamaCppError.bitmapInitFailed }

        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        rgb.withUnsafeMutableBufferPointer { rgbBuf in
            bgra.withUnsafeBufferPointer { bgraBuf in
                guard let rgbBase = rgbBuf.baseAddress,
                      let bgraBase = bgraBuf.baseAddress else { return }
                for i in 0..<(width * height) {
                    let s = bgraBase + i * 4
                    let d = rgbBase + i * 3
                    d[0] = s[2]   // R (from B-position in little-endian BGRA)
                    d[1] = s[1]   // G
                    d[2] = s[0]   // B
                }
            }
        }
        return RGBBitmap(rgb: rgb, width: width, height: height)
    }
}
