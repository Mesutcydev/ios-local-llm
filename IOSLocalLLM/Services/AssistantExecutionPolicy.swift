import Foundation
import Metal
import MLX
import MLXLMCommon

// MARK: - Per-family Assistant execution policy

/// Text generation has a very different memory envelope from image analysis,
/// even when both roles come from one unified model package. Keep the large
/// families useful in Assistant by bounding their context/KV cache instead of
/// forcing every text load through Lens's much larger vision admission gate.
struct MLXAssistantExecutionProfile: Equatable, Sendable {
    let maxContextTokens: Int
    let maxOutputTokens: Int?
    let maxKVSize: Int?
    let kvBits: Int
    let prefillStepSize: Int
    let cacheLimitBytes: Int

    /// Prompt budget for this execution policy.
    ///
    /// A rotating KV cache bounds memory independently of total generation
    /// length. For profiles that intentionally leave output uncapped, do not
    /// subtract the user's entire response allowance from the prompt window;
    /// doing so reduced Qwen 3.5 to the 512-token floor and discarded the
    /// immediately preceding turn on ordinary follow-ups.
    func inputBudget(
        modelContextWindowTokens: Int,
        deviceContextCap: Int,
        requestedOutputTokens: Int
    ) -> Int {
        let contextLimit = contextLimit(
            modelContextWindowTokens: modelContextWindowTokens,
            deviceContextCap: deviceContextCap
        )
        if maxKVSize != nil, maxOutputTokens == nil {
            return max(512, contextLimit - 512)
        }
        let safeOutput = outputCap(contextLimit: contextLimit).map {
            min(requestedOutputTokens, $0)
        } ?? requestedOutputTokens
        return max(512, contextLimit - safeOutput - 256)
    }

    func contextLimit(modelContextWindowTokens: Int, deviceContextCap: Int) -> Int {
        min(modelContextWindowTokens, min(deviceContextCap, maxContextTokens))
    }

    /// Reply tokens the window allows. A rotating window doesn't grow with the
    /// reply; a growing cache must hold prompt + reply, so the reply gets at
    /// most half the window (an 8K "Full" reply can't overflow a 4K window).
    func outputCap(contextLimit: Int) -> Int? {
        if let maxOutputTokens { return maxOutputTokens }
        return maxKVSize == nil ? max(256, contextLimit / 2) : nil
    }

    static func resolve(repoID: String, architecture: String? = nil) -> Self {
        let identity = "\(repoID) \(architecture ?? "")".lowercased()
        if identity.contains("ornith") {
            // Ornith 9B fits the 12 GB Pro Max load envelope, but an unbounded
            // 16K 8-bit KV cache can push it back over the process budget on
            // the first long chat. Keep useful context while bounding both
            // cache growth and transient prefill allocations.
            //
            // Output length is uncapped for the same reason as Bonsai 27B and
            // Qwen 3.5: the rotating 4K KV cache bounds memory independently
            // of generation length, so the user's response-length setting and
            // the thermal advisor govern how long replies may run.
            return .init(
                maxContextTokens: 4_096,
                maxOutputTokens: nil,
                maxKVSize: 4_096,
                kvBits: 4,
                prefillStepSize: 128,
                cacheLimitBytes: 0
            )
        }
        if identity.contains("bonsai-27b") {
            // Bonsai 27B fits as a tightly-bounded text model on high-memory
            // iPhones, but its vision activations do not. A rotating 2K cache,
            // 4-bit KV, and small prefill chunks keep chat below the process
            // watermark while Lens independently chooses a smaller VLM.
            //
            // Output length is intentionally uncapped: because maxKVSize stays
            // fixed, longer replies rotate the cache instead of growing it, so
            // generation length does not change the memory envelope. The old
            // 128-token output cap truncated every substantive answer
            // mid-sentence ("cut off at limit") even though the model is a
            // thinking model that needs room for its reasoning trace plus the
            // visible reply. The user's response-length setting and the
            // thermal advisor still bound generation.
            return .init(
                maxContextTokens: 2_048,
                maxOutputTokens: nil,
                maxKVSize: 2_048,
                kvBits: 4,
                prefillStepSize: 128,
                cacheLimitBytes: 0
            )
        }
        if identity.contains("qwen3_5") || identity.contains("qwen3.5") {
            // Qwen 3.5 reasoning models need room for both their hidden
            // reasoning trace and the visible answer. Sharing Bonsai 27B's
            // 128-token output cap left only a few dozen visible tokens and
            // routinely stopped mid-sentence. Keep the same memory-bounded
            // rotating KV cache, but let the user's response-length setting
            // (and the thermal advisor) control generation length. Because
            // maxKVSize remains fixed, longer replies do not grow the KV cache
            // past this profile's 2K-token memory envelope.
            return .init(
                maxContextTokens: 2_048,
                maxOutputTokens: nil,
                maxKVSize: 2_048,
                kvBits: 4,
                prefillStepSize: 128,
                cacheLimitBytes: 0
            )
        }
        return .init(
            maxContextTokens: .max,
            maxOutputTokens: nil,
            maxKVSize: nil,
            kvBits: 8,
            prefillStepSize: 512,
            cacheLimitBytes: 64 * 1_024 * 1_024
        )
    }
}

// MARK: - Memory-sized context

/// Per-token KV-cache shape of a decoder, read from its config.json. Only
/// attention layers keep a KV cache; linear-attention / conv layers of hybrid
/// models (Qwen 3.5, LFM) hold a fixed state instead.
struct KVCacheShape: Equatable, Sendable {
    let attentionLayers: Int
    let kvHeads: Int
    let headDim: Int

    init(attentionLayers: Int, kvHeads: Int, headDim: Int) {
        self.attentionLayers = attentionLayers
        self.kvHeads = kvHeads
        self.headDim = headDim
    }

    init?(modelDirectory: URL) {
        guard let data = try? Data(contentsOf: modelDirectory.appendingPathComponent("config.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        self.init(config: json)
    }

    init?(config root: [String: Any]) {
        let c = root["text_config"] as? [String: Any] ?? root
        func int(_ key: String) -> Int? { c[key] as? Int ?? root[key] as? Int }
        guard let layers = int("num_hidden_layers"), layers > 0,
              let heads = int("num_attention_heads"), heads > 0 else { return nil }
        let kvHeads = int("num_key_value_heads") ?? heads
        guard let headDim = int("head_dim") ?? int("hidden_size").map({ $0 / heads }),
              headDim > 0, kvHeads > 0 else { return nil }
        var attention = layers
        if let types = c["layer_types"] as? [String], !types.isEmpty {
            // Sliding-window layers are counted as full: conservative.
            attention = types.filter {
                let t = $0.lowercased()
                return t.contains("attention") && !t.contains("linear")
            }.count
        } else if let interval = int("full_attention_interval"), interval > 1 {
            attention = (layers + interval - 1) / interval
        }
        guard attention > 0 else { return nil }
        self.init(attentionLayers: attention, kvHeads: kvHeads, headDim: headDim)
    }

    /// K+V bytes per token. Quantized MLX caches add an fp16 scale and bias
    /// per 64-element group.
    func bytesPerToken(kvBits: Int?) -> Int {
        let perElement = kvBits.map { Double($0) / 8 + 4.0 / 64 } ?? 2
        return Int((Double(attentionLayers * kvHeads * headDim * 2) * perElement).rounded(.up))
    }
}

extension MLXAssistantExecutionProfile {
    /// Sizes the context window to the memory left after the model loaded,
    /// instead of fixed per-tier numbers: never larger than `contextCap`,
    /// never smaller than the profile's own window (or 2K). Drops to 4-bit KV
    /// only when 8-bit can't reach the cap. Without a known KV shape the
    /// profile is returned unchanged.
    func sized(shape: KVCacheShape?, headroomBytes: Int64, contextCap: Int) -> Self {
        guard let shape, contextCap > 0 else { return self }
        // Rotating profiles' windows are memory bounds, so they may grow too.
        let ceiling = maxKVSize == nil ? min(contextCap, maxContextTokens) : contextCap
        let floor = min(maxKVSize ?? 2_048, ceiling)
        func tokens(_ bits: Int) -> Int {
            Int(max(0, headroomBytes) / Int64(max(1, shape.bytesPerToken(kvBits: bits)))) / 256 * 256
        }
        var bits = kvBits
        var fitting = tokens(bits)
        if fitting < ceiling, bits > 4 {
            bits = 4
            fitting = tokens(bits)
        }
        let window = max(floor, min(ceiling, fitting))
        return .init(
            maxContextTokens: window,
            maxOutputTokens: maxOutputTokens,
            maxKVSize: maxKVSize == nil ? nil : window,
            kvBits: bits,
            prefillStepSize: prefillStepSize,
            cacheLimitBytes: cacheLimitBytes
        )
    }
}

/// TokenAI-style allocator policy for large MLX models. This is deliberately
/// separate from GGUF paging: MLX still loads every weight, but its allocator
/// is prevented from retaining a large reusable cache or exceeding the
/// entitlement-aware process ceiling.
struct MLXLowMemoryPolicy: Equatable, Sendable {
    let memoryLimitBytes: Int?
    let cacheLimitBytes: Int?

    static func resolve(
        enabled: Bool,
        physicalMemoryBytes: UInt64,
        processCeilingBytes: Int64
    ) -> Self {
        guard enabled else {
            return .init(memoryLimitBytes: nil, cacheLimitBytes: nil)
        }
        let tokenAISafeLimit = Int(Double(physicalMemoryBytes) * 0.74)
        let appCeiling = processCeilingBytes > 0
            ? Int(min(Int64(Int.max), processCeilingBytes))
            : tokenAISafeLimit
        return .init(
            memoryLimitBytes: max(0, min(tokenAISafeLimit, appCeiling)),
            cacheLimitBytes: 0
        )
    }
}

/// Header-derived tensor footprint breakdown for a GGUF model (single or split).
/// Separates lazy lookup tables (such as Qwen 4's Per-Layer N-gram Embedding,
/// which llama.cpp reads on demand from mmap'd storage) and routed MoE experts
/// (which can stream from clean mmap'd host pages while dense layers stay on
/// Metal) from dense backbone weights.
struct GGUFWeightLayout: Equatable, Sendable {
    let totalFileBytes: Int64
    let lazyTensorBytes: Int64
    let moeExpertBytes: Int64
    let denseNonExpertBytes: Int64
    /// `token_embd.weight` when the model has a separate `output.weight`:
    /// llama.cpp always keeps the input layer on the CPU (clean mmap pages),
    /// so it is inside `denseNonExpertBytes` but never on Metal. A tied
    /// embedding doubles as the GPU output head, so it stays 0 then.
    var cpuInputEmbeddingBytes: Int64 = 0
    /// 8-bit KV cache bytes per context token extracted from shard 1's header
    /// during `inspectWeightLayout`, avoiding a redundant second header open
    /// when sizing context growth in `memorySizedContext`.
    var kvBytesPerToken: Double = 0
    /// The file carries an embedded MTP (NextN) draft head, like Qwen 4.
    var hasMTPDraft: Bool = false

    /// Weight bytes that stay resident outside on-demand lazy tables.
    var residentWeightBytes: Int64 {
        max(0, totalFileBytes - lazyTensorBytes)
    }

    var hasLazyTables: Bool { lazyTensorBytes > 0 }
    var hasMoEExperts: Bool { moeExpertBytes > 0 }

    static func denseOnly(fileBytes: Int64) -> Self {
        .init(
            totalFileBytes: max(0, fileBytes),
            lazyTensorBytes: 0,
            moeExpertBytes: 0,
            denseNonExpertBytes: max(0, fileBytes)
        )
    }
}

/// Chooses between the normal accelerated GGUF path, hybrid Metal + SSD-streamed
/// MoE expert offload, and the opt-in full storage-backed path for models larger
/// than the process memory ceiling.
///
/// llama.cpp memory-maps GGUF weights in all modes. In MoE SSD-streaming mode,
/// dense attention / recurrent / shared-expert layers stay on Metal while routed
/// expert matrices (`ffn_*_exps.weight`) remain zero-copy clean mmap'd pages on
/// CPU host storage and PLE tables stream lazily on demand. In full paging mode,
/// every transformer layer stays off Metal so iOS can reclaim clean file-backed
/// pages instead of retaining a GPU copy of the weights.
struct GGUFLoadPolicy: Equatable, Sendable {
    let minimumAvailableBytes: Int64
    let gpuLayers: Int32
    let storageBacked: Bool
    let streamMoEExpertsFromStorage: Bool
    let lazyModeOn: Bool

    init(
        minimumAvailableBytes: Int64,
        gpuLayers: Int32,
        storageBacked: Bool,
        streamMoEExpertsFromStorage: Bool = false,
        lazyModeOn: Bool = false
    ) {
        self.minimumAvailableBytes = minimumAvailableBytes
        self.gpuLayers = gpuLayers
        self.storageBacked = storageBacked
        self.streamMoEExpertsFromStorage = streamMoEExpertsFromStorage
        self.lazyModeOn = lazyModeOn
    }

    /// Runtime, KV cache, sampler, and a bounded window of file-backed pages.
    /// The full GGUF size is deliberately excluded in storage-backed mode:
    /// clean mmap pages are reclaimable and do not need to remain resident.
    static let storageBackedHeadroom: Int64 = 1_500_000_000

    /// Zero headroom is a refusal, including when a memory query failed.
    func admits(availableBytes: Int64) -> Bool {
        availableBytes > 0 && availableBytes >= minimumAvailableBytes
    }

    /// 0.85 × the reported GPU working set. On a 12 GB iPhone (8.0 GiB
    /// reported) 6.84 GiB of Metal buffers ran and 7.75 GiB did not.
    static let metalBudget =
        Int64(Double(MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? 0) * 0.85)

    /// Bytes the KV cache may take. With every layer on Metal the cache shares
    /// the GPU budget with the weights: half of what the file leaves, the
    /// rest being compute buffers. Sized from process memory alone, a grown
    /// window pushed Metal past its residency cap, which only shows at the
    /// first decode.
    static func kvBudget(spareMemory: Int64, spareMetal: Int64?) -> Int64 {
        max(0, min(spareMemory, (spareMetal ?? .max) / 2))
    }

    /// Bounded Metal LRU cache (`llama_context_params.moe_cache_size`) for
    /// hot routed experts when MoE experts stream from clean mmap'd storage.
    /// Takes up to three-quarters of remaining Metal/dirty headroom plain
    /// (four-fifths with DFlash2's 8K Q4-KV context), capped at 3,328 MiB with
    /// DFlash2 / 3,584 MiB plain on 12 GB iOS devices (and 4,096 MiB on 16 GB+
    /// Macs/iPads) so KV cache, DFlash2 rollback states, and compute buffers
    /// stay safely inside the Metal working set.
    static func moeCacheBudget(
        spareMetal: Int64,
        hasDFlashDraft: Bool = false,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int64 {
        // Floor 1.0 GiB: below this the leftover share cannot hold the
        // compute buffers. NVFP4's round-1 missing cache was an accounting
        // bug (CPU-pinned embedding charged to Metal, see
        // `gpuResidentWeightBytes`), not this floor.
        guard spareMetal >= 1_000_000_000 else { return 0 }
        let cap: Int64
        if physicalMemoryBytes < 16_000_000_000 {
            cap = hasDFlashDraft ? 3_489_660_928 : 3_758_096_384 // 3,328 MiB DFlash2 / 3,584 MiB plain on 12 GB iOS
        } else {
            cap = 4_294_967_296 // 4,096 MiB on 16 GB+ Macs/iPads
        }
        let share = hasDFlashDraft ? (spareMetal * 4) / 5 : (spareMetal * 3) / 4
        return min(share, cap)
    }

    /// User override (`Settings → Advanced → Expert cache`, GiB; 0 = Auto).
    /// Replaces the 3/4-share auto formula with the user-chosen size, but the
    /// same hard ceilings still apply: the cache never exceeds the dirty RAM
    /// left after admission (`available − minimumNeeded`) nor the Metal budget
    /// left after GPU-resident weights, each minus a small compute reserve and
    /// any paired DFlash2 drafter reserve (`dflashReserve`).
    /// Returns nil when there is no usable override (0 or clamped to 0).
    static func moeCacheOverride(
        overrideGiB: Int, available: Int64, minimumNeeded: Int64,
        gpuWeightBytes: Int64, metalBudget: Int64,
        dflashReserve: Int64 = 0,
        dflashMetalReserve: Int64? = nil
    ) -> Int64? {
        guard overrideGiB > 0 else { return nil }
        let reserve: Int64 = 250_000_000
        let extraDirtyReserve = max(0, dflashReserve)
        let extraMetalReserve = max(0, dflashMetalReserve ?? dflashReserve)
        let dirtyCap = max(0, available - minimumNeeded - reserve - extraDirtyReserve)
        let metalCap = max(0, metalBudget - gpuWeightBytes - reserve - extraMetalReserve)
        let clamped = min(Int64(overrideGiB) * 1_073_741_824, dirtyCap, metalCap)
        return clamped > 0 ? clamped : nil
    }

    /// Selectable manual expert cache sizes (GiB) in Settings. Caps options at
    /// 2–4 GiB on <16 GB iOS devices (keeping 2–5 GiB on 16 GB+ Macs/iPads),
    /// while preserving an already-saved value so Picker tags stay valid.
    static func expertCacheOverrideOptionsGiB(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        selectedGiB: Int = 0
    ) -> [Int] {
        var options = physicalMemoryBytes < 16_000_000_000 ? [2, 3, 4] : [2, 3, 4, 5]
        if selectedGiB > 0 && !options.contains(selectedGiB) {
            options.append(selectedGiB)
            options.sort()
        }
        return options
    }

    /// Selection-only score bonus for cached MoE experts during decode
    /// (`Settings → Advanced → Cache-biased routing`). `0` disables routing
    /// bias completely (exact base-model routing).
    static func moeRoutingBias(forLevel level: Int) -> Float {
        switch level {
        case 1: return 0.015 // Gentle
        case 2: return 0.030 // Balanced
        case 3: return 0.060 // Fast
        default: return 0.0  // Off
        }
    }

    /// Use 4-bit quantized K/V (`GGML_TYPE_Q4_0`) for MoE-streaming contexts
    /// with Flash Attention enabled: halves KV footprint vs `q8_0` with
    /// negligible quality loss, freeing RAM for the Metal MoE expert cache
    /// and embedded MTP draft context.
    static func prefersQ4KV(streamMoEExpertsFromStorage: Bool, quantizedKV: Bool) -> Bool {
        streamMoEExpertsFromStorage && quantizedKV
    }

    /// Prefer FP16 K/V over quantized 8-bit K/V when running a GPU DFlash2
    /// speculative target (without MoE SSD streaming) and the full FP16 KV
    /// footprint (target + paired draft) fits within `kvBudgetBytes`.
    ///
    /// In llama.cpp Metal (`ggml_metal_op_flash_attn_ext_use_tensor`), Metal 4
    /// Tensor Flash Attention only executes for F16/BF16 KV caches; Q8_0 KV
    /// disables the tensor attention path on A19/M5, adds dequantization work
    /// on every verify and draft step, and quantizes projected target hidden
    /// states inside the draft context's KV cache.
    static func prefersFP16KV(
        hasDFlashDraft: Bool,
        usesGPU: Bool,
        streamMoEExpertsFromStorage: Bool,
        kvBudgetBytes: Int64,
        kvBytesPerTokenQ8: Double,
        targetContext: UInt32
    ) -> Bool {
        guard hasDFlashDraft,
              usesGPU,
              !streamMoEExpertsFromStorage,
              kvBudgetBytes > 0,
              targetContext > 0 else {
            return false
        }
        // Convert q8_0 per-token KV bytes (34/32 B/elem) to fp16 (2 B/elem)
        // and reserve 1.6x for the paired DFlash2 draft KV cache alongside the
        // target KV cache.
        let fp16PerToken: Double = kvBytesPerTokenQ8 > 0
            ? kvBytesPerTokenQ8 * (64.0 / 34.0)
            : 65_536.0
        let estimatedTotalBytes = Int64((fp16PerToken * Double(targetContext) * 1.6).rounded(.up))
        return estimatedTotalBytes <= kvBudgetBytes
    }

    /// Embedded MTP speculative draft depth (`LLAMA_CONTEXT_TYPE_MTP`).
    /// Enabled for single-head MTP models (e.g. Qwen 4) on GPU when spare
    /// headroom comfortably covers the 1-layer draft context. Depth 1 was
    /// the fastest configuration on Apple Metal in llama.cpp #33832
    /// (depth 2/3 measured slower); it needs `n_rs_seq = 1` on the target
    /// so a rejected draft rolls back with one recurrent-snapshot trim.
    static func mtpDraftDepth(
        nLayerNextN: Int,
        usesGPU: Bool,
        spareMemoryBytes: Int64
    ) -> Int {
        guard nLayerNextN == 1, usesGPU, spareMemoryBytes >= mtpMinimumSpareBytes else {
            return 0
        }
        return 1
    }

    /// Off until Qwen 4 drafting has been measured on an iPhone: it works on a
    /// Mac GPU, but its speed and memory with SSD-streamed experts are unknown.
    static let mtpDraftingEnabled = false
    /// Spare memory `mtpDraftDepth` asks for, on top of `mtpRuntimeReserveBytes`.
    static let mtpMinimumSpareBytes: Int64 = 1_800_000_000
    /// Kept out of the MTP decision for prefill and the rest of the app.
    static let mtpRuntimeReserveBytes: Int64 = 600_000_000

    /// Trims the expert cache just enough for the MTP draft to be allowed after
    /// the load. On a 12 GB iPhone, Qwen 4 ended up 30–80 MB short with the full
    /// cache (2.32–2.37 GB free, 2.4 GB needed). Leaves the cache alone when
    /// the draft fits anyway, or would cost more than 256 MiB of cache.
    static func moeCacheLeavingRoomForMTP(_ cacheBytes: Int64, availableBytes: Int64) -> Int64 {
        // KV, compute buffers and staging took 0.37–0.44 GB in those loads.
        let loadOverhead: Int64 = 500_000_000
        let room = availableBytes - mtpMinimumSpareBytes - mtpRuntimeReserveBytes - loadOverhead
        let cut = cacheBytes - room
        guard room > 0, cut > 0, cut <= 268_435_456 else { return cacheBytes }
        return room
    }

    /// Bounded Metal LRU cache exclusively for the single MTP layer (Layer 40
    /// on Qwen 4) when MoE experts stream from storage. Keeping ~192 MiB
    /// resident avoids SSD faults on every draft step.
    static func mtpMoECacheBudget(
        mainMoECacheBytes: Int64,
        streamMoEExpertsFromStorage: Bool
    ) -> Int64 {
        guard streamMoEExpertsFromStorage, mainMoECacheBytes >= 512 * 1024 * 1024 else {
            return 0
        }
        let cap: Int64 = 192 * 1024 * 1024
        return min(mainMoECacheBytes / 12, cap)
    }

    /// Cap DFlash2 speculative drafts at 7 tokens per round (1×8 block, fitting
    /// inside a single Metal `mul_mv_mma` 8-row tile). Adaptive verification
    /// picks between a chain up to 7 drafts or a 2-branch tree (2×4 = 8 tokens).
    static let dflashDefaultMaxDraftTokens: Int = 7

    /// Maximum parallel sequence branches verified in a single DFlash2 target
    /// forward pass (2×4 tree verification via `kv_unified` zero-copy branching).
    static let dflashMaxVerifyBranches: Int = 2

    /// Maximum DFlash2 draft depth when MoE experts stream from SSD storage
    /// and the Metal expert cache covers >= 25% of the expert pool (e.g.
    /// NVFP4 Fast / Pack of Pups: 6-token verify batches on hot streaks).
    static let dflashMoEStreamingMaxDraftTokens: Int = 5

    /// Tighter DFlash2 draft cap when the MoE cache covers < 25% of a large
    /// expert pool (e.g. 44 GB NVFP4 Q8T on 12 GB iOS), preventing 6-token
    /// verify batches from thrashing SSD.
    static let dflashMoEStreamingCompactMaxDraftTokens: Int = 4

    /// Selects the SSD-streamed MoE DFlash2 draft cap based on cache coverage:
    /// `5` when `moeCacheBytes >= 25%` of `moeExpertBytes` (or unknown),
    /// otherwise `4`.
    static func dflashMoEStreamingMaxDraftTokens(
        moeCacheBytes: Int64,
        moeExpertBytes: Int64
    ) -> Int {
        guard moeExpertBytes > 0 else { return dflashMoEStreamingMaxDraftTokens }
        return moeCacheBytes * 4 >= moeExpertBytes
            ? dflashMoEStreamingMaxDraftTokens
            : dflashMoEStreamingCompactMaxDraftTokens
    }

    /// Minimum per-step draft token probability (`q(x_i)`) when MoE experts
    /// stream from SSD storage; drops uncertain draft steps before paying
    /// multi-layer NVMe reads on likely rejections.
    static let dflashMoEStreamingPMin: Float = 0.40

    /// Minimum cumulative chain probability (`∏ q(x_j)`) when MoE experts
    /// stream from SSD storage; keeps full 4-draft chains on high-confidence
    /// streaks while trimming speculative tails early.
    static let dflashMoEStreamingCumulativePMin: Float = 0.25

    /// Headroom reserved out of the auto MoE expert cache budget when DFlash2
    /// is paired with a MoE-streaming target (~230–430 MB drafter weights,
    /// KV cache, 5-layer feature tap, and `n_rs_seq = 5` rollback states).
    static let dflashMoECacheReserveBytes: Int64 = 512 * 1_024 * 1_024

    /// Reserves headroom for the paired DFlash2 drafter weights, KV cache,
    /// 5-layer feature tap, and `n_rs_seq = 5` rollback states. Uses a 512 MiB
    /// floor on 12 GB iPhones to prevent Metal working-set jetsam kills.
    static func dflashMoECacheReserveBytes(draftFileBytes: Int64) -> Int64 {
        guard draftFileBytes > 0 else { return dflashMoECacheReserveBytes }
        let overhead: Int64 = 256 * 1_024 * 1_024
        let floorBytes: Int64 = 512 * 1_024 * 1_024
        return max(floorBytes, draftFileBytes + overhead)
    }

    /// Metal runtime reserve beyond the drafter weight bytes themselves, which
    /// `gpuResidentWeightBytes(for:)` already charges via `extraFiles`. Covers
    /// draft KV, the 5-layer feature tap, and `n_rs_seq = 6` rollback states.
    static func dflashMetalRuntimeReserveBytes(draftFileBytes: Int64) -> Int64 {
        224 * 1_024 * 1_024
    }

    /// Keeps MoE-streaming + DFlash2 contexts capped at 8,192 tokens on 12 GB
    /// iPhones so target KV + draft KV + `n_rs_seq = 8` rollback states stay
    /// inside the Metal working set. Returns `nil` on 16 GB+ devices.
    static func moeStreamingDFlashContextCap(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> UInt32? {
        physicalMemoryBytes < 16_000_000_000 ? 8_192 : nil
    }

    /// Maximum DFlash2 speculative draft tokens allowed for this target/drafter
    /// pair under live memory headroom. Returns 0 when the drafter should be
    /// skipped so the target model still loads normally.
    static func dflashDraftMaxTokens(
        blockSize: Int,
        nRsSeq: Int,
        usesGPU: Bool,
        spareMemoryBytes: Int64,
        draftFileBytes: Int64,
        streamMoEExpertsFromStorage: Bool = false,
        moeCacheBytes: Int64 = 0,
        moeExpertBytes: Int64 = 0
    ) -> Int {
        guard blockSize >= 2, draftFileBytes > 0 else { return 0 }
        let reserve: Int64 = !usesGPU
            ? 180_000_000
            : (streamMoEExpertsFromStorage ? 512 * 1_024 * 1_024 : 250_000_000)
        guard spareMemoryBytes >= draftFileBytes + reserve else { return 0 }
        var maxDraft = min(blockSize - 1, Self.dflashDefaultMaxDraftTokens)
        if streamMoEExpertsFromStorage {
            let streamingCap = Self.dflashMoEStreamingMaxDraftTokens(
                moeCacheBytes: moeCacheBytes,
                moeExpertBytes: moeExpertBytes
            )
            maxDraft = min(maxDraft, streamingCap)
        }
        if nRsSeq > 0 {
            maxDraft = min(maxDraft, nRsSeq)
        }
        return max(0, maxDraft)
    }

    /// Baseline sampled DFlash2 draft depth where skipping dead anchor row 0
    /// keeps the draft 128K `Q6_K` LM head in a single Metal `r1ptg = 5` pass
    /// (`ne11 = 5`) and target verification on `r1ptg = 3` (`ne11 = 6`).
    static let dflashBaseDraftTokens: Int = 5

    /// Maximum temperature at which lossless sampled `2×4` tree verification is
    /// enabled. Low-temperature sampling benefits from covering `{top1, top2}`
    /// inside a single 8-row Metal tile while preserving exact target `p`.
    static let dflashSampledTwoBranchMaxTemperature: Float = 0.4

    /// Selects per-round DFlash2 draft depth between `dflashBaseDraftTokens` (5)
    /// and `maxDraft` (up to 7). Greedy decoding and short contexts
    /// (`frontier < 512`) use `maxDraft` (7). On FP16/Metal-tensor full-block
    /// paths (`preferFullBlock`), `maxDraft` (7) is kept even on cold streaks
    /// because `4..7` drafts all share a single 8-row `rt = 1` Metal `mul_mv_mma`
    /// tile, so shrinking yields no GPU latency win while capping acceptance
    /// recovery. Quantized-KV sampled prose (`frontier >= 512`) defaults to `5`
    /// and expands to `maxDraft` on hot acceptance streaks.
    static func dflashAdaptiveRoundDraftCap(
        maxDraft: Int,
        frontier: Int,
        isSampled: Bool,
        lastAcceptedDrafts: Int,
        ewmaAcceptedDrafts: Double,
        preferFullBlock: Bool = false,
        streamMoEExpertsFromStorage: Bool = false
    ) -> Int {
        if streamMoEExpertsFromStorage {
            guard maxDraft > 2 else { return maxDraft }
            if lastAcceptedDrafts >= 4 || ewmaAcceptedDrafts >= 2.8 {
                return maxDraft
            }
            if lastAcceptedDrafts >= 3 || ewmaAcceptedDrafts >= 2.0 {
                return min(maxDraft, 4)
            }
            if lastAcceptedDrafts >= 2 || ewmaAcceptedDrafts >= 1.2 {
                return min(maxDraft, 3)
            }
            return min(maxDraft, 2)
        }
        guard maxDraft > Self.dflashBaseDraftTokens else { return maxDraft }
        if !isSampled || frontier < 512 {
            return maxDraft
        }
        if preferFullBlock {
            return maxDraft
        }
        if lastAcceptedDrafts >= 4 || ewmaAcceptedDrafts >= 1.6 {
            return maxDraft
        }
        return Self.dflashBaseDraftTokens
    }

    /// True when a standard GGUF assistant load should opportunistically warm
    /// its text system prompt right after reaching `.ready`. Includes pure
    /// vision GGUFs (e.g. LFM3-VL) so text Turn 1 skips ~1,150-token cold
    /// prefill; image requests clear KV and DFlash2 state as usual.
    static func shouldPrewarmGGUFSystemPrompt(
        isAudioModel: Bool,
        profile: GGUFGenerationProfile
    ) -> Bool {
        !isAudioModel && profile == .standard
    }

    /// Micro-batch size for DFlash2 draft context feature injection. Because
    /// the draft context shares the parent context's Metal compute buffers
    /// (`ctx_other = targetCtx`), matching up to 512 collapses 4×128
    /// submissions per 512-token prefill/prewarm chunk into 1 with zero extra
    /// compute-buffer RAM.
    static func dflashDraftUbatchSize(
        configuredBatch: UInt32,
        blockSize: Int
    ) -> UInt32 {
        max(UInt32(max(1, blockSize)), min(configuredBatch, 512))
    }

    static var defaultIsMacCatalyst: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }

    /// Physical performance-core count (`hw.perflevel0.physicalcpu`), or nil
    /// when unavailable on the host.
    static func performanceCoreCount() -> Int? {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0,
              count > 0 else {
            return nil
        }
        return Int(count)
    }

    /// Splits single-token decode threads from multi-token prefill batch
    /// threads so CPU-side PLE/MoE prefill scales to performance cores without
    /// oversubscribing decode on phones.
    static func threadCounts(
        activeProcessors: Int = ProcessInfo.processInfo.activeProcessorCount,
        performanceCores: Int? = performanceCoreCount(),
        isMacCatalyst: Bool = defaultIsMacCatalyst
    ) -> (decode: Int32, batch: Int32) {
        let active = max(1, activeProcessors)
        let pCores = performanceCores.flatMap { $0 > 0 ? $0 : nil } ?? active
        let decode: Int
        let batch: Int
        if isMacCatalyst {
            decode = min(max(4, min(pCores, active)), 8)
            batch = min(max(decode, min(pCores, active)), 12)
        } else {
            decode = min(4, active)
            batch = min(max(decode, active), 6)
        }
        return (Int32(decode), Int32(batch))
    }

    /// Logical/physical batch size (`n_batch`/`n_ubatch`) for standard GGUF
    /// text contexts: 512 on iOS by default, or 1024 on Mac Catalyst and on
    /// high-headroom iPhones streaming MoE experts from storage (where each
    /// chunk pays a fixed multi-layer flash sweep, so doubling `n_ubatch` cuts
    /// cold prefill chunks in half).
    static func preferredBatchSize(
        contextSize: UInt32,
        streamMoEExpertsFromStorage: Bool = false,
        spareMemoryBytes: Int64 = 0,
        isMacCatalyst: Bool = defaultIsMacCatalyst
    ) -> UInt32 {
        let wants1024 = isMacCatalyst
            || (streamMoEExpertsFromStorage && spareMemoryBytes >= 2_500_000_000)
        let target: UInt32 = wants1024 ? 1_024 : 512
        return max(64, min(contextSize, target))
    }

    /// Minimum raw kernel headroom required on physical iOS to start or
    /// continue opportunistic background system-prompt prewarm.
    static let prewarmMinimumHeadroomBytes: Int64 = 1_200_000_000

    /// Live spare memory left for compute buffers after subtracting the MoE
    /// hot-expert cache and KV budget about to be allocated in `llama_init_from_model`.
    static func postAllocationSpareMemory(
        availableBytes: Int64,
        moeCacheBytes: Int64,
        kvBudgetBytes: Int64
    ) -> Int64 {
        max(0, availableBytes - max(0, moeCacheBytes) - max(0, kvBudgetBytes))
    }

    /// Prefill chunk size for `LlamaCppVLM.generateText`. Aligns with the
    /// load-time `n_ubatch` so CPU-offloaded MoE models avoid multiplying
    /// routed-expert SSD sweeps across artificially tiny 128-token chunks.
    /// Keeps 64 strictly for the compact recurrent Gemma recreate path.
    static func prefillChunkSize(configuredBatch: UInt32, reuseContext: Bool) -> Int {
        guard reuseContext else { return 64 }
        return max(64, Int(configuredBatch))
    }

    /// Chunk size for background system-prompt prewarm. Keeps Mac Catalyst
    /// and MoE-streaming models at `configuredBatch` (reusing already-reserved
    /// `n_ubatch` compute buffers so background prewarm avoids multiplying
    /// 11.4 GB routed-expert SSD sweeps across 256-token chunks), and caps
    /// other iOS models at 512. Interactive sends still use `prefillChunkSize`.
    static func prewarmChunkSize(
        configuredBatch: UInt32,
        streamMoEExpertsFromStorage: Bool,
        isMacCatalyst: Bool = defaultIsMacCatalyst
    ) -> Int {
        let base = max(64, Int(configuredBatch))
        if isMacCatalyst || streamMoEExpertsFromStorage { return base }
        return min(base, 512)
    }

    /// Metal weight bytes expected on GPU under this policy.
    func gpuResidentWeightBytes(for layout: GGUFWeightLayout) -> Int64 {
        guard gpuLayers > 0 else { return 0 }
        // Streaming mode only: full-Metal admission keeps its device-calibrated
        // accounting. Counting the CPU-pinned BF16 input embedding of
        // Qwen4-35B-A3B NVFP4 (1.02 GB) left 1.497 GB of spare Metal on a
        // 12 GB iPhone, 3 MB under the hot-expert cache's floor, so every
        // routed expert streamed from flash (1.5 tok/s).
        return streamMoEExpertsFromStorage
            ? max(0, layout.denseNonExpertBytes - layout.cpuInputEmbeddingBytes)
            : layout.residentWeightBytes
    }

    static func resolve(fileBytes: Int64, pagingEnabled: Bool, metalBudget: Int64 = metalBudget) -> Self {
        resolve(
            layout: .denseOnly(fileBytes: fileBytes),
            pagingEnabled: pagingEnabled,
            allowsAutomaticMoEStreaming: false,
            metalBudget: metalBudget
        )
    }

    static func resolve(
        layout: GGUFWeightLayout,
        pagingEnabled: Bool,
        allowsAutomaticMoEStreaming: Bool = false,
        metalBudget: Int64 = metalBudget
    ) -> Self {
        let residentBytes = layout.residentWeightBytes
        let lazyOn = layout.hasLazyTables
        // 1. Entire resident backbone fits the GPU: every layer on Metal straight
        // from the mmap'd file, with any lazy PLE tables streamed on demand.
        // Clean file pages are not charged to the process footprint, so only
        // KV, compute and runtime need headroom (OnDeviceMax's rule; it is
        // what runs the 6 GB Bonsai 2.5 PTQ1_0 file on 12 GB iPhones).
        if residentBytes > 0 && residentBytes <= metalBudget {
            return .init(
                minimumAvailableBytes: storageBackedHeadroom,
                gpuLayers: 999,
                storageBacked: true,
                streamMoEExpertsFromStorage: false,
                lazyModeOn: lazyOn
            )
        }
        // 2. Hybrid Metal + SSD-streamed MoE experts: when the full MoE exceeds
        // Metal's residency cap (e.g. Qwen4-35B-A3B on a 12 GB iPhone) but its
        // dense attention / DeltaNet / shared-expert layers fit comfortably on
        // Metal, keep routed experts (`ffn_*_exps`) cleanly mmap'd on host
        // storage so iOS VM streams active experts from flash without blowing
        // Metal's working-set limit or Jetsam dirty footprint.
        if layout.hasMoEExperts,
           layout.denseNonExpertBytes > 0,
           layout.denseNonExpertBytes <= metalBudget,
           pagingEnabled || allowsAutomaticMoEStreaming {
            return .init(
                minimumAvailableBytes: storageBackedHeadroom,
                gpuLayers: 999,
                storageBacked: true,
                streamMoEExpertsFromStorage: true,
                lazyModeOn: lazyOn
            )
        }
        // 3. Full storage-backed CPU mmap paging.
        if pagingEnabled {
            return .init(
                minimumAvailableBytes: storageBackedHeadroom,
                gpuLayers: 0,
                storageBacked: true,
                streamMoEExpertsFromStorage: false,
                lazyModeOn: lazyOn
            )
        }

        let minimum = Int64(Double(residentBytes) * 1.15) + 500_000_000
        #if targetEnvironment(macCatalyst)
        // Mac Metal holds the whole model; 12 of 64 layers would leave a
        // 27B GGUF mostly on the CPU. The 12-layer cap is an iPhone limit.
        let gpuLayers: Int32 = 999
        #else
        let threeGiB = Int64(3 * 1_024 * 1_024 * 1_024)
        let gpuLayers: Int32 = residentBytes > threeGiB ? 12 : 999
        #endif
        return .init(
            minimumAvailableBytes: minimum,
            gpuLayers: gpuLayers,
            storageBacked: false,
            streamMoEExpertsFromStorage: false,
            lazyModeOn: lazyOn
        )
    }
}

// MARK: - GGUFGenerationProfile

/// Per-model context / output budget policy for imported llama.cpp GGUF
/// assistants.
///
/// Recurrent Gemma GGUF quants (Gemma 3n + Gemma 4 E2B/E4B) are only
/// stable on iOS with a deliberately compact context — they abort while
/// reserving larger ones — so they keep the 512 / 128 / 320 profile that
/// workaround was built for. Every OTHER imported GGUF (Qwen, Llama, Phi,
/// dense Gemma 4 12B/31B, …) runs fine with a normal bounded 4K window;
/// applying the compact profile to them truncated every reply to ~128
/// tokens mid-sentence.
enum GGUFPrefixCache {
    static func commonPrefixLength<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        let limit = min(a.count, b.count)
        var index = 0
        while index < limit, a[index] == b[index] {
            index += 1
        }
        return index
    }

    /// How many leading tokens of `next` are already in the KV cache.
    /// Compact / recreate runtimes always return 0 so they full-prefill.
    /// When `next` strictly extends `cached`, returns `cached.count` with no
    /// holdback (so hybrid recurrent models append without rollback). Only
    /// holds back 1 token when `next` is identical to `cached` so the final
    /// token's logits are freshly computed.
    static func reuseOffset<T: Equatable>(cached: [T], next: [T], reuseContext: Bool) -> Int {
        guard reuseContext, !cached.isEmpty, !next.isEmpty else { return 0 }
        let shared = commonPrefixLength(cached, next)
        if shared == next.count {
            return max(0, shared - 1)
        }
        return shared
    }

    /// Selects the longest stored partial-state checkpoint whose token prefix
    /// is still present in both the live attention KV (`cached`) and the new
    /// prompt (`next`), leaving at least one token to decode for fresh logits.
    static func bestCheckpointIndex<T: Equatable>(
        checkpoints: [[T]],
        cached: [T],
        next: [T]
    ) -> Int? {
        guard !cached.isEmpty, next.count > 1 else { return nil }
        var bestIndex: Int?
        var bestLength = 0
        for (idx, ckpt) in checkpoints.enumerated() {
            let count = ckpt.count
            guard count > bestLength,
                  count < next.count,
                  count <= cached.count,
                  cached.starts(with: ckpt),
                  next.starts(with: ckpt) else { continue }
            bestIndex = idx
            bestLength = count
        }
        return bestIndex
    }

    /// The first token sampled after a cached sequence is decoded at the
    /// sequence length, not at `length - 1` (the latter is the position of
    /// the last token already present in the KV cache).
    static func continuationDecodePosition(
        cachedTokenCount: Int,
        generatedSinceResume: Int
    ) -> Int {
        max(0, cachedTokenCount + generatedSinceResume)
    }

    /// Prompt tokens the window keeps. The prompt is cut only when it would
    /// leave the reply less than an eighth of the window (or less than the
    /// caller asked for, when that is smaller).
    static func promptTokenLimit(contextSize: Int, maxTokens: Int) -> Int {
        max(1, contextSize - max(1, min(maxTokens, contextSize / 8)) - 1)
    }

    static func continuationLimit(
        contextSize: Int,
        cachedTokenCount: Int,
        requested: Int
    ) -> Int {
        guard contextSize > 0, requested > 0 else { return 0 }
        return min(requested, max(0, contextSize - cachedTokenCount - 1))
    }
}

/// Applies only the cap owned by the selected backend. MLX family profiles
/// describe MLX allocator/KV behavior; they must never silently shorten a
/// llama.cpp GGUF request merely because both models share a display name.
enum AssistantGenerationBudget {
    static func maxTokens(
        runtime: ModelRuntime,
        requested: Int,
        thermalCap: Int,
        backendCap: Int?
    ) -> Int {
        let thermalLimited = min(max(1, requested), max(1, thermalCap))
        guard runtime == .mlx, let backendCap else { return thermalLimited }
        return min(thermalLimited, max(1, backendCap))
    }
}

enum GGUFGenerationProfile: Equatable, Sendable {
    case compact   // recurrent Gemma 3n / Gemma 4 E-series
    case standard  // every other imported GGUF

    static let compactContextTokens = 512
    // The 512 context is the stability bound; the reply isn't. The bridge
    // reserves half the window for the reply and lets a short prompt's slack
    // go to it too, so replies run 256–448 tokens instead of stopping at 128.
    static let compactMaxOutputTokens = 448
    static let compactInputBudget = 240
    /// Bounded window for standard imports: large enough for real
    /// conversations, small enough to keep the KV cache modest on iOS.
    static let standardContextTokens = 4_096

    /// Picks the profile from the imported model's identity (repo ID or
    /// display name) so `local_gemma-4-e4b-…`-style imports are covered
    /// regardless of how the user named the folder.
    static func resolve(repoID: String, displayName: String) -> Self {
        isRecurrentGemma("\(repoID) \(displayName)") ? .compact : .standard
    }

    /// Gemma 3n (all sizes) and Gemma 4 E2B/E4B share the recurrent /
    /// sliding-window path that aborts on a 4K iOS context. Dense Gemma 4
    /// 12B/26B/31B do not, so they keep the standard window.
    static func isRecurrentGemma(_ identity: String) -> Bool {
        let id = identity.lowercased()
        if id.contains("gemma-3n") || id.contains("gemma3n") { return true }
        let isGemma4 = id.contains("gemma-4") || id.contains("gemma4")
        guard isGemma4 else { return false }
        let isDenseOrLarge = id.contains("12b")
            || id.contains("26b")
            || id.contains("31b")
        return !isDenseOrLarge
    }

    var contextTokens: Int {
        switch self {
        case .compact:  return Self.compactContextTokens
        case .standard: return Self.standardContextTokens
        }
    }

    /// Prompt budget for message-level trimming. The bridge re-clamps with
    /// exact tokenizer counts, so this estimate only steers trimming.
    func inputBudget(requestedOutputTokens: Int, contextTokens: Int? = nil) -> Int {
        switch self {
        case .compact:
            return Self.compactInputBudget
        case .standard:
            // The loaded runtime may have a memory-sized window above 4K.
            let context = max(Self.standardContextTokens, contextTokens ?? 0)
            let outputReserve = min(requestedOutputTokens, context / 2)
            return max(256, context - outputReserve - 16)
        }
    }

    /// Clamps a requested output budget to what the profile allows.
    func clampedOutputTokens(_ requested: Int) -> Int {
        switch self {
        case .compact:  return min(requested, Self.compactMaxOutputTokens)
        case .standard: return requested
        }
    }

    /// Combines the user setting, GGUF profile, and thermal advisor into
    /// the output budget the UI should advertise.
    static func outputTokenCap(
        isGGUF: Bool,
        profile: GGUFGenerationProfile,
        requested: Int,
        thermalCap: Int
    ) -> Int {
        let profileCap = isGGUF ? profile.clampedOutputTokens(requested) : requested
        return min(requested, thermalCap, profileCap)
    }

    /// Compact / recurrent Gemma templates reject system turns. Recast only
    /// our bounded conversation-memory record as ordinary chat context so
    /// long-thread memory survives; persona and tool-use instructions stay
    /// excluded. Standard-profile GGUFs (Qwen, Llama, Phi, …) handle system
    /// turns and keep them via their chat template.
    func messagesForRuntime(_ messages: [ChatMessage]) -> [ChatMessage] {
        switch self {
        case .standard:
            return messages
        case .compact:
            return messages.compactMap { message in
                guard message.role == .system else { return message }
                guard message.content.hasPrefix("[CONVERSATION MEMORY]") else {
                    return nil
                }
                return ChatMessage(
                    id: message.id,
                    role: .user,
                    content: message.content,
                    timestamp: message.timestamp
                )
            }
        }
    }

    /// Builds the string the llama.cpp tokenizer actually sees.
    /// Standard imports get their real chat template (ChatML, Llama 3, …)
    /// including the generation cue. Compact / recurrent Gemma stays on
    /// plain `role: text` plus an `assistant:` cue — their embedded
    /// tool-oriented special tokens can be invalid for the quantized
    /// embedding table.
    func prompt(
        from messages: [ChatMessage],
        template: ChatTemplate,
        enableThinking: Bool,
        leaveLastAssistantOpen: Bool = false,
        inputBudgetTokens: Int? = nil
    ) -> String {
        switch self {
        case .standard:
            return messages.formattedWithTemplate(
                template,
                enableThinking: enableThinking,
                leaveLastAssistantOpen: leaveLastAssistantOpen,
                inputBudgetTokens: inputBudgetTokens
            )
        case .compact:
            let body = messages
                .filter { $0.role != .system }
                .map { "\($0.role.rawValue): \($0.contentForModel)" }
                .joined(separator: "\n\n")
            let grounded = body.isEmpty
                ? ConsumerContentPolicy.safetyInstructions + "\n\n" + CodingAssistantService.compactGroundingPrompt
                : ConsumerContentPolicy.safetyInstructions + "\n\n" + CodingAssistantService.compactGroundingPrompt + "\n\n" + body
            if leaveLastAssistantOpen, messages.last?.role == .assistant {
                return grounded
            }
            return grounded + "\n\nassistant:"
        }
    }
}

// MARK: - Vision Routing Policy

/// Centralized routing decisions for vision-capable assistant models, chat
/// image grounding, and Lens memory fallbacks. Keeps native multimodal models
/// on their own vision runtime and treats bundled SmolVLM2 as a true fallback
/// rather than the default path when a more capable vision model fits.
enum VisionRoutingPolicy {
    enum ChatImageRoute: Equatable, Sendable {
        /// Resident assistant runtime already accepts native image inputs.
        case nativeActiveModel
        /// Local assistant supports vision but is unloaded; load it first and
        /// re-check `isVisionChatCapable` before considering external grounding.
        case loadActiveModelFirst
        /// Active assistant cannot consume pixels directly (text-only model,
        /// cloud/Core AI backend, or vision model loaded in bounded text-only
        /// mode due to memory limits). Ground the image with a fitting VLM first.
        case externalGrounding
    }

    struct VisionCandidate: Equatable, Hashable, Sendable {
        let repoID: String
        let runtime: ModelRuntime
        /// Total estimated bytes needed to load and run vision safely (0 = unknown).
        let requiredBytes: UInt64
        /// True for the bundled SmolVLM2 fallback model.
        let isBundledFallback: Bool
        /// True when this candidate matches the user's current Lens selection.
        let isSelectedLensModel: Bool
        /// True when this candidate represents the built-in FastVLM default.
        let isFastVLMDefault: Bool
        /// False for MLX architectures known to crash upstream (e.g. MLX SmolVLM/Idefics3).
        let isMLXVLMCompatible: Bool

        init(
            repoID: String,
            runtime: ModelRuntime,
            requiredBytes: UInt64 = 0,
            isBundledFallback: Bool = false,
            isSelectedLensModel: Bool = false,
            isFastVLMDefault: Bool = false,
            isMLXVLMCompatible: Bool = true
        ) {
            self.repoID = repoID
            self.runtime = runtime
            self.requiredBytes = requiredBytes
            self.isBundledFallback = isBundledFallback
            self.isSelectedLensModel = isSelectedLensModel
            self.isFastVLMDefault = isFastVLMDefault
            self.isMLXVLMCompatible = isMLXVLMCompatible
        }
    }

    static func chatImageRoute(
        isVisionChatCapable: Bool,
        isLocalDownloaded: Bool,
        isResident: Bool,
        activeModelSupportsVision: Bool
    ) -> ChatImageRoute {
        if isVisionChatCapable {
            return .nativeActiveModel
        }
        if isLocalDownloaded && !isResident && activeModelSupportsVision {
            return .loadActiveModelFirst
        }
        return .externalGrounding
    }

    /// Orders on-device vision candidates when external visual grounding or
    /// one-shot image analysis is needed:
    ///   1. Selected non-SmolVLM Lens VLM (if it fits available memory)
    ///   2. Other installed non-SmolVLM VLMs that fit available memory
    ///      (highest-capacity fitting model first, then unmeasured imports)
    ///   3. Bundled SmolVLM2 as the last-resort VLM fallback
    ///   4. Built-in FastVLM default (when included)
    static func orderedGroundingCandidates(
        candidates: [VisionCandidate],
        availableBytes: UInt64?,
        excludedRepoID: String? = nil
    ) -> [VisionCandidate] {
        let budget = (availableBytes ?? 0) > 0 ? availableBytes : nil

        // Merge duplicates case-insensitively by repoID so catalog entries and
        // directory scans don't run the same model twice.
        var mergedByKey: [String: VisionCandidate] = [:]
        var keyOrder: [String] = []
        for candidate in candidates {
            let key = candidate.isFastVLMDefault
                ? "__fastvlm_default__"
                : candidate.repoID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if let existing = mergedByKey[key] {
                mergedByKey[key] = VisionCandidate(
                    repoID: existing.repoID,
                    runtime: existing.runtime,
                    requiredBytes: max(existing.requiredBytes, candidate.requiredBytes),
                    isBundledFallback: existing.isBundledFallback || candidate.isBundledFallback,
                    isSelectedLensModel: existing.isSelectedLensModel || candidate.isSelectedLensModel,
                    isFastVLMDefault: existing.isFastVLMDefault || candidate.isFastVLMDefault,
                    isMLXVLMCompatible: existing.isMLXVLMCompatible && candidate.isMLXVLMCompatible
                )
            } else {
                mergedByKey[key] = candidate
                keyOrder.append(key)
            }
        }

        let excludedLower = excludedRepoID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let eligible = keyOrder.compactMap { mergedByKey[$0] }.filter { candidate in
            if let excludedLower, !excludedLower.isEmpty,
               !candidate.isFastVLMDefault,
               candidate.repoID.lowercased() == excludedLower {
                return false
            }
            if candidate.runtime == .mlx && !candidate.isFastVLMDefault && !candidate.isMLXVLMCompatible {
                return false
            }
            if let budget, candidate.requiredBytes > 0, candidate.requiredBytes > budget {
                return false
            }
            return true
        }

        func bucket(for candidate: VisionCandidate) -> Int {
            if candidate.isFastVLMDefault { return 3 }
            if candidate.isBundledFallback { return 2 }
            if candidate.isSelectedLensModel { return 0 }
            return 1
        }

        return eligible.sorted { lhs, rhs in
            let lb = bucket(for: lhs)
            let rb = bucket(for: rhs)
            if lb != rb { return lb < rb }

            // Within the same bucket, prefer models with a known fitting
            // memory envelope, higher capacity first (higher visual quality
            // within the safe memory budget).
            let lhsKnown = lhs.requiredBytes > 0
            let rhsKnown = rhs.requiredBytes > 0
            if lhsKnown != rhsKnown { return lhsKnown }
            if lhs.requiredBytes != rhs.requiredBytes {
                return lhs.requiredBytes > rhs.requiredBytes
            }
            return lhs.repoID.localizedCaseInsensitiveCompare(rhs.repoID) == .orderedAscending
        }
    }

    /// Chooses the safest, highest-capability installed fallback when the
    /// Lens's currently selected MLX model does not fit live memory.
    static func lensMemoryFallbackSelection(
        requestedRepoID: String,
        candidates: [VisionCandidate],
        availableBytes: UInt64,
        defaultVisionSelectionID: String
    ) -> String {
        let ordered = orderedGroundingCandidates(
            candidates: candidates.filter { !$0.isFastVLMDefault },
            availableBytes: availableBytes,
            excludedRepoID: requestedRepoID
        )
        return ordered.first?.repoID ?? defaultVisionSelectionID
    }
}
