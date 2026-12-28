import Foundation

// MARK: - CompanionDrafterSpec

/// Pinned external speculative-decoding drafter paired with a base GGUF preset
/// (for example Liquid AI's DFlash2 drafters stored under `DFlash2/` inside the
/// shared target folder so the target weights are never duplicated on disk).
struct CompanionDrafterSpec: Hashable, Codable, Sendable {
    let repoID: String
    let revision: String
    let files: [String]
    let subdirectory: String
    var alternateGGUFRelativePaths: [String] = []

    var primaryGGUFRelativePath: String {
        let gguf = files.first { $0.lowercased().hasSuffix(".gguf") } ?? ""
        guard !gguf.isEmpty else { return "" }
        return subdirectory.isEmpty ? gguf : "\(subdirectory)/\(gguf)"
    }

    var allowedGGUFRelativePaths: [String] {
        guard !primaryGGUFRelativePath.isEmpty else { return alternateGGUFRelativePaths }
        return [primaryGGUFRelativePath] + alternateGGUFRelativePaths
    }
}

/// Single source of truth for the official Liquid AI LFM3 DFlash2 GGUF drafters.
enum LFM3DFlash2Catalog {
    /// The assistant entry that loads on Liquid AI's Metal 4 engine
    /// (`ThirdParty/lfm3-metal`). Its packed-weight cache lives in the shared
    /// LFM3 1.7B folder and is only useful while this entry stays installed.
    static let metal4ModelID = "lfm3-1.7b-dflash2-gguf"

    static let textSpec = CompanionDrafterSpec(
        repoID: "LiquidAI/LFM3-1.7B-DFlash2-GGUF",
        revision: "d061c25fbbc1c516a1e0ff077e0195bf860d2277",
        files: ["LFM3-1.7B-DFlash2-Q4_0.gguf", "LICENSE"],
        subdirectory: "DFlash2"
    )

    static let visionSpec = CompanionDrafterSpec(
        repoID: "LiquidAI/LFM3-VL-2B-DFlash2-GGUF",
        revision: "029d22bdaef815fd6ec44e9a6b01521b947a1729",
        files: ["LFM3-VL-2B-DFlash2-Q4_0.gguf", "LICENSE"],
        subdirectory: "DFlash2"
    )

    static let visionModelID = "LiquidAI/LFM3-VL-2B-DFlash2-GGUF"
    static let visionBaseRepoID = "LiquidAI/LFM3-VL-2B-GGUF"
    static let visionBaseRevision = "7c3b4a43c9023e80bf234fec5e826a3365c8dda8"
    static let visionBaseFiles = [
        "LFM3-VL-2B-QAD-Q4_0.gguf",
        "mmproj-LFM3-VL-2B-Q8_0.gguf",
        "LICENSE",
    ]

    static func visionSpec(for selectionOrRepoID: String) -> CompanionDrafterSpec? {
        guard selectionOrRepoID.caseInsensitiveCompare(visionModelID) == .orderedSame else {
            return nil
        }
        return visionSpec
    }
}

/// Single source of truth for Qwen4-35B-A3B DFlash2 GGUF drafters.
/// Defaults to the compact Apache-2.0 `Q4_K_M` drafter (240 MB — 191 MB smaller
/// and faster to run on iPhone 12 GB+ GPUs) while continuing to detect any
/// already-downloaded `Q8_0` drafter seamlessly.
enum Qwen4DFlash2Catalog {
    static let repoID = "maternion/Qwen4-35B-A3B-DFlash2-GGUF"
    static let drafterBytes: Int64 = 240_361_587 // Q4_K_M (240,358,912 B) + README.md (2,675 B)

    /// Compact Q4_K_M weights (240 MB). Build 240 downloaded the 431 MB Q8_0
    /// drafter from `agentionai/Qwen4-35B-A3B-DFlash2-GGUF`; installs that
    /// already have it keep using it.
    static let spec = CompanionDrafterSpec(
        repoID: repoID,
        revision: "7be07e1b0043b6de7365249638ff8444041f6c9c",
        files: ["Qwen4-35B-A3B-DFlash2-Q4_K_M.gguf", "README.md"],
        subdirectory: "DFlash2",
        alternateGGUFRelativePaths: ["DFlash2/Qwen4-35B-A3B-DFlash2-Q8_0.gguf"]
    )
}

// MARK: - AssistantModel
// One picker entry for a swappable on-device LLM. Each model carries its
// HuggingFace repo ID, a friendly display name, and rough RAM footprint.
// The active selection is stored in AppSettings.assistantModelID.

struct AssistantModel: Identifiable, Hashable, Codable {
    let id: String            // stable key, used as picker tag
    let repoID: String        // HuggingFace repo ID
    let displayName: String   // e.g. "Qwen3-4B Instruct"
    let subtitle: String      // e.g. "4-bit · 2.3 GB"
    let approxRAMBytes: Int64 // working-set estimate for MemoryAdvisor
    /// Free-form tag list shown in the picker (`["code", "fast"]`).
    let tags: [String]
    /// Practical context window in tokens. The KV cache for these on-device
    /// models limits how many input tokens are usable before OOM. Trim the
    /// conversation history to stay under this budget.
    let contextWindowTokens: Int

    /// Approximate bytes fetched for this preset. Low-bit families such as
    /// Bonsai do not follow the catalog's usual `RAM × 0.6` 4-bit heuristic,
    /// so they provide their published package size explicitly.
    var downloadSizeBytes: Int64? = nil

    /// Curated GGUF repositories contain multiple full quantizations.
    /// Pin the reviewed revision and fetch only the selected artifacts.
    var downloadRevision: String? = nil
    var downloadFiles: [String]? = nil

    /// Optional paired speculative drafter downloaded into a subdirectory of
    /// the target model's folder (e.g. LFM3 DFlash2).
    var companionDrafter: CompanionDrafterSpec? = nil

    /// Explicit platform support when the publisher documents a constraint
    /// that RAM-fit inference alone cannot represent. Nil means the normal
    /// live `MemoryAdvisor` result is authoritative.
    var platformCompatibility: ModelPlatformCompatibility? = nil

    // MARK: - Structured capability metadata
    //
    // Typed replacements for the old free-form `tags` heuristics. These
    // power capability pills in the picker, device-aware filtering, and
    // the agent's tool-gating — one source of truth instead of substring
    // matching on display names scattered across the app. All have
    // defaults so the memberwise init keeps every existing call site
    // (downloaded / imported / custom / voice models) compiling unchanged;
    // those synthesize an entry on the fly and don't know capabilities.

    /// Semantic capability markers rendered as colored pills (vision,
    /// thinking, best, recommended, new). Status markers (recommended/
    /// best) are curated per preset, "new" follows the release date in
    /// `ModelReleaseCatalog`; capability markers (vision/
    /// thinking) reflect what the model can actually do.
    var capabilities: Set<ModelCapability> = []

    /// Whether the model reliably emits/consumes tool-call JSON. Drives
    /// which models the MacBridge agent will offer Mac tools to. Not a
    /// `ModelCapability` case because it has no catalog pill — surfaced
    /// as a plain "tools" tag where relevant.
    var supportsTools: Bool = false

    /// Inference engine that executes this model (MLX or llama.cpp GGUF).
    var runtime: ModelRuntime = .mlx

    // MARK: - Derived conveniences

    /// True when the model accepts image input (multimodal). Assistant-tab
    /// presets are text-only today; VLMs live in the VLM catalog. Kept here
    /// so capability checks read off one field regardless of model origin.
    var supportsVision: Bool { capabilities.contains(.vision) }

    /// True when the model emits a reasoning trace (Qwen3 /think,
    /// DeepSeek-R1, Qwen3-Thinking, SmolLM3 think mode, Phi-4).
    var supportsThinking: Bool { capabilities.contains(.thinking) }

    var supportsNativeAudio: Bool {
        runtime == .llamaCpp && (repoID.lowercased().contains("lfm3-audio") || repoID.lowercased().contains("lfm3-omni"))
    }

    var isDFlash2: Bool {
        companionDrafter != nil || id.localizedCaseInsensitiveContains("dflash2")
    }

    /// Capabilities in canonical display order for the picker pill row.
    var displayCapabilities: [ModelCapability] {
        let order: [ModelCapability] = [.recommended, .best, .newRelease,
                                        .vision, .thinking, .tools, .coder,
                                        .fast, .multilingual, .gated]
        // Union the curated capabilities with the ones inferable from this
        // model's identity (tools/coder/fast/multilingual) so the picker
        // surfaces them without each preset re-listing what `supportsTools`
        // and `tags` already imply.
        let effective = capabilities.union(
            ModelCapability.inferred(repoID: repoID, tags: tags, supportsTools: supportsTools)
        ).union(ModelReleaseCatalog.isNew(id) ? [.newRelease] : [])
        return order.filter { effective.contains($0) }
    }

    // MARK: - Chat Template (Feature #6)
    /// Resolves the chat template for this model based on repo ID.
    /// Centralizes the "which template does this model use" decision
    /// so callers don't need to substring-match on repo IDs.
    var chatTemplate: ChatTemplate {
        ChatTemplate.detect(for: repoID)
    }

    /// True when this model uses a ChatML-compatible template (Qwen family).
    var usesChatML: Bool {
        chatTemplate.format == "chatml" || chatTemplate.format == "qwen35"
            || chatTemplate.format == "qwen4" || chatTemplate.format == "minicpm5"
            || chatTemplate.format == "generic"
            || chatTemplate.format.hasPrefix("lfm3")
    }
}

// MARK: - Catalog

enum AssistantModelCatalog {

    /// Directory name under `Documents/LLMModels/` for a curated preset.
    /// Keeps the historical repo-tail layout (`<name>`) for unique tails, and
    /// switches to `<owner>_<name>` whenever multiple distinct repos share the
    /// same tail (for example `unsloth/Qwen4-35B-A3B-GGUF` and
    /// `ggml-org/Qwen4-35B-A3B-GGUF`) so their `.repoID` sidecars and files
    /// never collide on disk. Multiple sibling presets from the SAME repo
    /// (such as NVFP4 and NVFP4 Fast) share one directory and do not trigger
    /// a rename.
    static func storageDirectoryName(for preset: AssistantModel) -> String {
        let tail = preset.repoID.split(separator: "/").last.map(String.init) ?? preset.repoID
        let distinctReposWithTail = Set(
            presets.compactMap { candidate -> String? in
                let candidateTail = candidate.repoID.split(separator: "/").last.map(String.init)
                    ?? candidate.repoID
                guard candidateTail.caseInsensitiveCompare(tail) == .orderedSame else { return nil }
                return candidate.repoID.lowercased()
            }
        )
        if distinctReposWithTail.count > 1 {
            return preset.repoID.replacingOccurrences(of: "/", with: "_")
        }
        return tail
    }

    /// Built-in models routed through their explicit MLX or GGUF runtime.
    /// Order = priority (first entry is the default).
    ///
    /// Every preset must support text generation in its declared runtime.
    /// Vision-only entries live in `ModelDownloadCenter.buildCatalog`.
    /// New architectures require runtime support as well as a valid download;
    /// LFM3 uses the pinned llama.cpp implementation, not MLX Swift.
    static let presets: [AssistantModel] = [
        // ── Qwen3 4B 2507 refresh ─────────────────────────────────────────
        // The "2507" Instruct/Thinking refresh is a large quality jump over
        // the original Qwen3-4B and is now published by mlx-community (the
        // old comment about 2507 404-ing is stale — verified HTTP 200). Same
        // Qwen3 architecture as the model the app already loads, so no new
        // runtime risk. Instruct is the default chat brain.
        AssistantModel(
            id: "qwen3-4b-2507",
            repoID: "mlx-community/Qwen3-4B-Instruct-2507-4bit",
            displayName: "Qwen3-4B 2507",
            subtitle: "4-bit · 2.3 GB · refreshed flagship",
            approxRAMBytes: 3_800_000_000,
            tags: ["code", "chat", "default"],
            contextWindowTokens: 32768,
            capabilities: [.recommended, .best],
            supportsTools: true
        ),
        // Qwen4-35B-A3B IQ1 — Unsloth Dynamic 1-bit/mixed split GGUF of
        // Alibaba's hybrid Gated DeltaNet + Qwen Sparse Attention MoE (~3.8B
        // active / 35B MoE + 20.5B Per-Layer N-gram Embedding table). Runs
        // natively on llama.cpp b13032 (`qwen4exp`). Shard 2 (11.52 GB) is
        // the lazy PLE lookup table (`LLAMA_LAZY_MODE_ON`), while shard 1
        // (9.75 GB) streams routed MoE experts from clean mmap'd storage and
        // keeps dense attention/DeltaNet layers (~2.2 GB) on Metal — enabling
        // 12 GB iPhones (iPhone 17 Pro / 18 Pro Max) and Apple silicon Macs.
        AssistantModel(
            id: "qwen4-35b-a3b-iq1-gguf",
            repoID: "unsloth/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B IQ1",
            subtitle: "UD-IQ1_S · 21.3 GB · SSD MoE · 12 GB RAM",
            // Dense non-expert trunk + KV/runtime stay on Metal; routed MoE
            // experts and the 11.52 GB PLE table stream cleanly from storage.
            approxRAMBytes: 2_600_000_000,
            tags: ["reason", "thinking", "code", "agent"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 21_272_346_168,
            downloadRevision: "85a51187d937d87d799be9a10fa30732ee31432c",
            downloadFiles: [
                "UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00001-of-00002.gguf",
                "UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00002-of-00002.gguf",
                "LICENSE",
            ],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "qwen4-35b-a3b-iq1-dflash2-gguf",
            repoID: "unsloth/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B IQ1 · DFlash2",
            subtitle: "UD-IQ1_S + DFlash2 · 21.5 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 3_100_000_000,
            tags: ["reason", "thinking", "code", "agent", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 21_272_346_168 + Qwen4DFlash2Catalog.drafterBytes,
            downloadRevision: "85a51187d937d87d799be9a10fa30732ee31432c",
            downloadFiles: [
                "UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00001-of-00002.gguf",
                "UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00002-of-00002.gguf",
            ],
            companionDrafter: Qwen4DFlash2Catalog.spec,
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.fast, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // Qwen4-35B-A3B IQ2 / IQ3 — Unsloth Dynamic mixed quants one and two
        // steps above the shipped IQ1_S preset. Same hybrid GDN + QSA MoE with
        // the lazy PLE table and routed experts SSD-streamed, so the RAM
        // footprint barely moves while expert fidelity rises (~1.6 → ~2.1 / ~3.1 bpw
        // routed weights). Requires a 12 GB+ device like the IQ1 preset.
        // They share IQ1's download folder, so they must not list IQ1's
        // `LICENSE`: deleting a sibling removes every allowlisted file and
        // would flip an installed IQ1 back to "not downloaded".
        AssistantModel(
            id: "qwen4-35b-a3b-iq2-gguf",
            repoID: "unsloth/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B IQ2",
            subtitle: "UD-IQ2_XXS · 23.4 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 2_700_000_000,
            tags: ["reason", "thinking", "code", "agent"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 23_396_782_368,
            downloadRevision: "3260a77d6f04ad2a5b227b1915b6a1d148140fad",
            downloadFiles: [
                "UD-IQ2_XXS/Qwen4-35B-A3B-UD-IQ2_XXS-00001-of-00002.gguf",
                "UD-IQ2_XXS/Qwen4-35B-A3B-UD-IQ2_XXS-00002-of-00002.gguf",
            ],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "qwen4-35b-a3b-iq2-dflash2-gguf",
            repoID: "unsloth/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B IQ2 · DFlash2",
            subtitle: "UD-IQ2_XXS + DFlash2 · 23.6 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 3_200_000_000,
            tags: ["reason", "thinking", "code", "agent", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 23_396_782_368 + Qwen4DFlash2Catalog.drafterBytes,
            downloadRevision: "3260a77d6f04ad2a5b227b1915b6a1d148140fad",
            downloadFiles: [
                "UD-IQ2_XXS/Qwen4-35B-A3B-UD-IQ2_XXS-00001-of-00002.gguf",
                "UD-IQ2_XXS/Qwen4-35B-A3B-UD-IQ2_XXS-00002-of-00002.gguf",
            ],
            companionDrafter: Qwen4DFlash2Catalog.spec,
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.fast, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "qwen4-35b-a3b-iq3-gguf",
            repoID: "unsloth/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B IQ3",
            subtitle: "UD-IQ3_XXS · 28.7 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 2_800_000_000,
            tags: ["reason", "thinking", "code", "agent", "quality"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 28_735_222_048,
            downloadRevision: "3260a77d6f04ad2a5b227b1915b6a1d148140fad",
            downloadFiles: [
                "UD-IQ3_XXS/Qwen4-35B-A3B-UD-IQ3_XXS-00001-of-00002.gguf",
                "UD-IQ3_XXS/Qwen4-35B-A3B-UD-IQ3_XXS-00002-of-00002.gguf",
            ],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // Qwen4-35B-A3B Q4_K_M — higher-precision official ggml-org three-shard
        // package (~28 GB MoE backbone + 4.9 GB lazy PLE table). Runs natively
        // on llama.cpp b13032 (`qwen4exp`) on Apple silicon Macs.
        AssistantModel(
            id: "qwen4-35b-a3b-gguf",
            repoID: "ggml-org/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B",
            subtitle: "Q4_K_M · 32.9 GB · hybrid MoE · Mac only",
            // ~28 GB MoE weights + KV/runtime; the 4.9 GB PLE n-gram table
            // streams lazily under llama.cpp's LLAMA_LAZY_MODE_ON.
            approxRAMBytes: 30_000_000_000,
            tags: ["reason", "thinking", "code", "agent", "quality"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 32_897_838_496,
            downloadRevision: "d41263c4956a3c8eaec6b6f3b7139b0f82fb7f2e",
            downloadFiles: [
                "Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf",
                "Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf",
                "Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf",
            ],
            platformCompatibility: .macOnly,
            capabilities: [.best, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "qwen4-35b-a3b-dflash2-gguf",
            repoID: "ggml-org/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B · DFlash2",
            subtitle: "Q4_K_M + DFlash2 · 33.1 GB · hybrid MoE · Mac only",
            approxRAMBytes: 30_500_000_000,
            tags: ["reason", "thinking", "code", "agent", "quality", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 32_897_838_496 + Qwen4DFlash2Catalog.drafterBytes,
            downloadRevision: "d41263c4956a3c8eaec6b6f3b7139b0f82fb7f2e",
            downloadFiles: [
                "Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf",
                "Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf",
                "Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf",
            ],
            companionDrafter: Qwen4DFlash2Catalog.spec,
            platformCompatibility: .macOnly,
            capabilities: [.best, .fast, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // Qwen4-35B-A3B Q8_0 — official ggml-org near-lossless three-shard
        // package (~44 GB MoE backbone + 4.9 GB lazy PLE table), the highest
        // fidelity GGUF tier available for Apple silicon Macs. Same residency
        // model as Q4_K_M: dense layers on Metal, the PLE table streams lazily.
        AssistantModel(
            id: "qwen4-35b-a3b-q8-gguf",
            repoID: "ggml-org/Qwen4-35B-A3B-GGUF",
            displayName: "Qwen4-35B-A3B Q8_0",
            subtitle: "Q8_0 · 49 GB · hybrid MoE · Mac only",
            approxRAMBytes: 46_000_000_000,
            tags: ["reason", "thinking", "code", "agent", "quality"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 49_003_965_856,
            downloadRevision: "a13293c9b6e09d4a3d767b3f5cad8e0b8491eb11",
            downloadFiles: [
                "Qwen4-35B-A3B-Q8_0-00001-of-00003.gguf",
                "Qwen4-35B-A3B-Q8_0-00002-of-00003.gguf",
                "Qwen4-35B-A3B-Q8_0-00003-of-00003.gguf",
            ],
            platformCompatibility: .macOnly,
            capabilities: [.best, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // Qwen4-35B-A3B NVFP4 — self-hosted GGUF of RadixArk's Model Optimizer
        // checkpoint: routed experts NVFP4 W4A4 (group 16, FP8-E4M3 scales),
        // the PLE n-gram table FP8, everything else BF16. Highest-fidelity
        // iPhone tier: same SSD-streamed MoE residency as the IQ presets
        // (~4.6 GB peak) with BF16-fidelity trunk weights.
        AssistantModel(
            id: "qwen4-35b-a3b-nvfp4-gguf",
            repoID: "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF",
            displayName: "Qwen4-35B-A3B NVFP4",
            subtitle: "NVFP4 experts · Q8_0 trunk · 44 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 4_600_000_000,
            tags: ["reason", "thinking", "code", "agent", "quality"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 43_873_845_440,
            downloadRevision: "5199bf8c4228cda730d5dc10a5708c53498ecb23",
            downloadFiles: [
                "Qwen4-35B-A3B-NVFP4-Q8T-00001-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00002-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00003-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00004-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00005-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00006-of-00006.gguf",
            ],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.best, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "qwen4-35b-a3b-nvfp4-dflash2-gguf",
            repoID: "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF",
            displayName: "Qwen4-35B-A3B NVFP4 · DFlash2",
            subtitle: "NVFP4 experts + DFlash2 · 44.1 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 5_100_000_000,
            tags: ["reason", "thinking", "code", "agent", "quality", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 43_873_845_440 + Qwen4DFlash2Catalog.drafterBytes,
            downloadRevision: "5199bf8c4228cda730d5dc10a5708c53498ecb23",
            downloadFiles: [
                "Qwen4-35B-A3B-NVFP4-Q8T-00001-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00002-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00003-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00004-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00005-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Q8T-00006-of-00006.gguf",
            ],
            companionDrafter: Qwen4DFlash2Catalog.spec,
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.best, .fast, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // Qwen4-35B-A3B NVFP4 Fast — same Q8_0 trunk + FP8 PLE as the NVFP4
        // preset, with routed experts re-quantized NVFP4 -> Q2_K (2.56 bpw
        // inline scales). Shrinks the streamed expert pool from ~19 GB to
        // ~10.8 GB, so the bounded MoE cache covers ~2x more of the pool at
        // the same 3 GiB budget. Same SSD-streamed MoE residency (~4.6 GB
        // peak); the quality trade mirrors the reference app's fast mode.
        // Q2_K experts also carry inline scales, which keeps them compatible
        // with the LES expert-major runtime that NVFP4's external scale
        // tensors cannot feed yet.
        AssistantModel(
            id: "qwen4-35b-a3b-nvfp4-fast-gguf",
            repoID: "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF",
            displayName: "Qwen4-35B-A3B NVFP4 Fast",
            subtitle: "Q2_K experts · Q8_0 trunk · 36 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 4_600_000_000,
            tags: ["reason", "thinking", "code", "agent", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 36_324_098_240,
            downloadRevision: "eb38b555e86eac8b0f30cee5c716397e21029f15",
            downloadFiles: [
                "Qwen4-35B-A3B-NVFP4-Fast-00001-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00002-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00003-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00004-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00005-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00006-of-00006.gguf",
            ],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.best, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf",
            repoID: "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF",
            displayName: "Qwen4-35B-A3B NVFP4 Fast · DFlash2",
            subtitle: "Q2_K experts + DFlash2 · 36.6 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 5_100_000_000,
            tags: ["reason", "thinking", "code", "agent", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 36_324_098_240 + Qwen4DFlash2Catalog.drafterBytes,
            downloadRevision: "eb38b555e86eac8b0f30cee5c716397e21029f15",
            downloadFiles: [
                "Qwen4-35B-A3B-NVFP4-Fast-00001-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00002-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00003-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00004-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00005-of-00006.gguf",
                "Qwen4-35B-A3B-NVFP4-Fast-00006-of-00006.gguf",
            ],
            companionDrafter: Qwen4DFlash2Catalog.spec,
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.best, .fast, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // Pack of Pups — LoyalAI's ternary fine-tune of Qwen4-35B-A3B
        // (Apache-2.0). Loyal ships a custom pack for vLLM; this self-hosted
        // GGUF starts from DogukanUrker's bit-exact PTQ1_S repack (checked
        // against Loyal's files): experts decoded, un-rotated with Loyal's
        // signs + block-512 Hadamard and stored as Q2_K; the Q8_0 trunk and
        // the ternary PTQ1_0 n-gram table are copied byte for byte. Same
        // SSD-streamed MoE residency as the Qwen4 presets, lazy n-gram table.
        AssistantModel(
            id: "pack-of-pups-q2k-gguf",
            repoID: "Hugme06/Pack-of-Pups-GGUF",
            displayName: "Pack of Pups",
            subtitle: "Q2_K experts · ternary n-gram · 18.6 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 4_600_000_000,
            tags: ["reason", "thinking", "code", "agent", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 18_641_671_064,
            downloadRevision: "364d0f8aa8e71092dfddc8c2fe13369fb9beda31",
            downloadFiles: [
                "Pack-of-Pups-Q2_K-00001-of-00004.gguf",
                "Pack-of-Pups-Q2_K-00002-of-00004.gguf",
                "Pack-of-Pups-Q2_K-00003-of-00004.gguf",
                "Pack-of-Pups-Q2_K-00004-of-00004.gguf",
                "LICENSE",
            ],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.thinking, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "pack-of-pups-q2k-dflash2-gguf",
            repoID: "Hugme06/Pack-of-Pups-GGUF",
            displayName: "Pack of Pups · DFlash2",
            subtitle: "Q2_K experts + DFlash2 · 18.9 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 5_100_000_000,
            tags: ["reason", "thinking", "code", "agent", "fast"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 18_641_671_064 + Qwen4DFlash2Catalog.drafterBytes,
            downloadRevision: "364d0f8aa8e71092dfddc8c2fe13369fb9beda31",
            downloadFiles: [
                "Pack-of-Pups-Q2_K-00001-of-00004.gguf",
                "Pack-of-Pups-Q2_K-00002-of-00004.gguf",
                "Pack-of-Pups-Q2_K-00003-of-00004.gguf",
                "Pack-of-Pups-Q2_K-00004-of-00004.gguf",
                "LICENSE",
            ],
            companionDrafter: Qwen4DFlash2Catalog.spec,
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.fast, .thinking, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // MiniCPM5-15B-A2.5B Q4_K_M — OpenBMB's 15B total / 2.5B active sparse
        // MoE (28 layers: 1 dense + 27 MoE with 160 routed experts, 16 active +
        // 1 shared). Runs natively on llama.cpp b13032 (`minicpm5_moe`). On
        // 12 GB+ iPhones, dense attention and shared experts (~1.3 GB) stay on
        // Metal while routed MoE experts stream cleanly from mmap'd storage
        // with a bounded hot-expert cache; on Apple silicon Macs, the full
        // 8.49 GB Q4_K_M file runs resident on Metal.
        AssistantModel(
            id: "minicpm5-15b-a2.5b-gguf",
            repoID: "openbmb/MiniCPM5-15B-A2.5B-GGUF",
            displayName: "MiniCPM5-15B-A2.5B",
            subtitle: "Q4_K_M · 8.5 GB · SSD MoE · 12 GB RAM",
            approxRAMBytes: 2_200_000_000,
            tags: ["reason", "thinking", "code", "agent"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 9_115_883_936,
            downloadRevision: "9f0e57b2c67d789c4d746ea10090653fa37886c9",
            downloadFiles: [
                "MiniCPM5-15B-A2.5B-Q4_K_M.gguf",
            ],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // LFM3 needs the new llama.cpp architecture; MLX Swift does not yet
        // register it. Keep the existing default first and bound context to 4K.
        AssistantModel(
            id: "lfm3-1.7b-gguf",
            repoID: "LiquidAI/LFM3-1.7B-GGUF",
            displayName: "LFM3 1.7B",
            subtitle: "QAD 4-bit · 1.05 GB · LFM Open License v1.0",
            approxRAMBytes: 2_000_000_000,
            tags: ["chat", "thinking", "multilingual"],
            contextWindowTokens: 4_096,
            downloadSizeBytes: 1_049_615_680,
            downloadRevision: "b3f2ae5d73cd3c91bf40e8ba752c648aa05dffdf",
            downloadFiles: ["LFM3-1.7B-QAD-Q4_0.gguf", "LICENSE"],
            capabilities: [.thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        // LFM3 1.7B paired with its official DFlash2 speculative drafter
        // (Q4_0 weights + Q8_0 selector codebooks, ~232 MB). Shares the base
        // LFM3-1.7B-GGUF folder so the 1.05 GB target weights are never duplicated.
        AssistantModel(
            id: LFM3DFlash2Catalog.metal4ModelID,
            repoID: "LiquidAI/LFM3-1.7B-GGUF",
            displayName: "LFM3 1.7B · DFlash2",
            subtitle: "QAD 4-bit + DFlash2 · 1.28 GB · speculative · LFM Open License v1.0",
            approxRAMBytes: 2_550_000_000,
            tags: ["chat", "fast", "thinking", "multilingual"],
            contextWindowTokens: 4_096,
            downloadSizeBytes: 1_281_574_254,
            downloadRevision: "b3f2ae5d73cd3c91bf40e8ba752c648aa05dffdf",
            downloadFiles: ["LFM3-1.7B-QAD-Q4_0.gguf", "LICENSE"],
            companionDrafter: LFM3DFlash2Catalog.textSpec,
            capabilities: [.fast, .thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "lfm3-audio-2b-gguf", repoID: "LiquidAI/LFM3-Audio-2B-GGUF",
            displayName: "LFM3 Audio 2B", subtitle: "Q4_K_M · 1.3 GB · LFM Open License v1.0",
            approxRAMBytes: 3_330_000_000, tags: ["chat", "audio", "speech", "multilingual"],
            contextWindowTokens: 4_096, downloadSizeBytes: 1_272_054_638,
            // Q4_K_M projector (QAT codec decoder, 2026-10-29): 166 MB smaller
            // than Q8_0; verified on the bundled llama.cpp (19ff817).
            downloadRevision: "02355c1a141e464a064f2ab2c276638dbcb7f38a",
            downloadFiles: ["LFM3-Audio-2B-Q4_K_M.gguf", "mmproj-LFM3-Audio-2B-Q4_K_M.gguf", "LICENSE"],
            capabilities: [.multilingual, .tools], supportsTools: true, runtime: .llamaCpp
        ),
        AssistantModel(
            id: "lfm3-omni-2b-gguf", repoID: "LiquidAI/LFM3-Omni-2B-GGUF",
            displayName: "LFM3 Omni 2B", subtitle: "Q4_K_M · 1.4 GB · LFM Open License v1.0",
            approxRAMBytes: 3_750_000_000, tags: ["chat", "audio", "speech", "multilingual"],
            contextWindowTokens: 4_096, downloadSizeBytes: 1_391_227_374,
            downloadRevision: "3d29af2ad166f8299c2d820937e47dc0add20ffc",
            downloadFiles: ["LFM3-Omni-2B-Q4_K_M.gguf", "mmproj-LFM3-Omni-2B-Q4_K_M.gguf", "LICENSE"],
            capabilities: [.vision, .multilingual, .tools], supportsTools: true, runtime: .llamaCpp
        ),
        // Thinking-2507 — emits a reasoning trace; best for hard reasoning
        // / math / multi-step code on capable devices.
        AssistantModel(
            id: "qwen3-4b-thinking-2507",
            repoID: "mlx-community/Qwen3-4B-Thinking-2507-4bit",
            displayName: "Qwen3-4B Thinking 2507",
            subtitle: "4-bit · 2.3 GB · reasoning trace",
            approxRAMBytes: 3_800_000_000,
            tags: ["reason", "thinking"],
            contextWindowTokens: 32768,
            capabilities: [.thinking],
            supportsTools: true
        ),
        // 8-bit sibling of the 2507 flagship. Same weights, higher fidelity,
        // ~2× the RAM — surfaces only on .max devices (RAM-budget filtered
        // in the picker). Its real job: give the A/B compare screen a
        // same-model quantization contrast (4-bit vs 8-bit) so users can
        // measure the quality↔speed↔memory trade-off on their own hardware.
        AssistantModel(
            id: "qwen3-4b-2507-8bit",
            repoID: "mlx-community/Qwen3-4B-Instruct-2507-8bit",
            displayName: "Qwen3-4B 2507 (8-bit)",
            subtitle: "8-bit · 4.3 GB · higher fidelity",
            approxRAMBytes: 6_200_000_000,
            tags: ["quality"],
            contextWindowTokens: 32768,
            capabilities: [.best],
            supportsTools: true
        ),
        // Original Qwen3-4B — kept for back-compat with users who already
        // downloaded it and for benchmark-history continuity.
        AssistantModel(
            id: "qwen3-4b",
            repoID: "mlx-community/Qwen3-4B-4bit",
            displayName: "Qwen3-4B",
            subtitle: "4-bit · 2.3 GB · thinking mode",
            approxRAMBytes: 3_800_000_000,
            tags: ["code", "chat", "thinking"],
            contextWindowTokens: 32768,
            capabilities: [.thinking],
            supportsTools: true
        ),
        // Qwen3-1.7B — thinking mode, fits 4 GB devices, fastest Qwen3.
        AssistantModel(
            id: "qwen3-1.7b",
            repoID: "mlx-community/Qwen3-1.7B-4bit",
            displayName: "Qwen3-1.7B",
            subtitle: "4-bit · 1.0 GB · thinking · fast",
            approxRAMBytes: 1_500_000_000,
            tags: ["fast", "thinking"],
            contextWindowTokens: 32768,
            capabilities: [.thinking],
            supportsTools: true
        ),
        // Qwen3-8B — highest quality Qwen3, requires ≥ 8 GB device.
        AssistantModel(
            id: "qwen3-8b",
            repoID: "mlx-community/Qwen3-8B-4bit",
            displayName: "Qwen3-8B",
            subtitle: "4-bit · 4.8 GB · thinking · best quality",
            approxRAMBytes: 6_500_000_000,
            tags: ["quality", "thinking"],
            contextWindowTokens: 32768,
            capabilities: [.best, .thinking],
            supportsTools: true
        ),
        // Ornith 1.0 9B — Qwen3.5 text architecture, tuned for agentic coding.
        // This used to be reachable only as an installed community model. That
        // made it disappear whenever registry discovery had not finished yet
        // (and removed it entirely from the downloadable catalog). Keep it as
        // a first-class preset on the high-memory tier; its bounded 4K/4-bit
        // KV profile is defined in MLXAssistantExecutionProfile.
        AssistantModel(
            id: "ornith-1.0-9b-4bit",
            repoID: "mlx-community/Ornith-1.0-9B-4bit",
            displayName: "Ornith 1.0 9B",
            subtitle: "4-bit · ~5.6 GB · agentic coding · high-memory",
            approxRAMBytes: 7_250_000_000,
            tags: ["code", "agent", "quality"],
            contextWindowTokens: 4_096,
            downloadSizeBytes: 5_600_000_000,
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.best],
            supportsTools: true
        ),
        // ── PrismML Bonsai low-bit family ─────────────────────────────────
        // Bonsai keeps Qwen's architecture and chat vocabulary while replacing
        // the dense weights with binary (1-bit) or ternary (2-bit packed)
        // weights. The 1-bit variants require PrismML's MLX kernels; the app's
        // mlx-swift dependency points at that compatible fork. Bonsai 27B is
        // based on Qwen3.5's hybrid-attention architecture, which is available
        // in mlx-swift-lm 3.32.3. Smaller variants remain Qwen3 text models.
        AssistantModel(
            id: "bonsai-27b-1bit",
            repoID: "prism-ml/Bonsai-27B-mlx-1bit",
            displayName: "Bonsai 27B",
            subtitle: "1-bit · 5.2 GB download · high-memory iOS + Mac",
            // Text-only peak with the bounded 2K/4-bit KV profile. Lens uses
            // its separate vision admission estimate (~8.7 GB including load
            // and camera headroom), so this value must not include image
            // activations or Assistant becomes unusable on 12 GB iPhones.
            approxRAMBytes: 5_500_000_000,
            tags: ["reason", "thinking", "code"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 5_160_000_000,
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.best, .vision, .thinking, .multilingual],
            supportsTools: true
        ),
        AssistantModel(
            id: "bonsai-27b-ternary",
            repoID: "prism-ml/Ternary-Bonsai-27B-mlx-2bit",
            displayName: "Ternary Bonsai 27B",
            subtitle: "2-bit · 8.5 GB download · Mac only",
            approxRAMBytes: 9_200_000_000,
            tags: ["reason", "thinking", "code", "quality"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 8_525_000_000,
            platformCompatibility: .macOnly,
            capabilities: [.best, .vision, .thinking, .multilingual],
            supportsTools: true
        ),
        // Ternary Bonsai 2.5 (2026-11-24) stores Hadamard-rotated ternary
        // weights. Its MLX export needs Hadamard kernels our mlx-swift fork
        // lacks, so this is the PTQ1_0 GGUF: the same ternary weights packed
        // into 6.0 GB (Q2_0 is 7.7 GB). PTQ1_0 needs Patches/llama.cpp-ptq1_0.patch
        // (PrismML's Metal kernels, as in OnDeviceMax). The file fits the
        // Metal budget of 12 GB iPhones, so GGUFLoadPolicy keeps it mmap'd
        // and fully on the GPU. Without a reasoning_effort line the prompt
        // matches the template's `medium` effort.
        // ponytail: text only. Its projector is named `…-mmproj-Q8_0.gguf`
        // and every projector lookup keys on an `mmproj` prefix; add vision
        // once that lookup matches on `contains` (and only on Mac: the
        // projector pushes an iPhone over its Metal budget).
        AssistantModel(
            id: "bonsai-2.5-27b-ternary-gguf",
            repoID: "prism-ml/Ternary-Bonsai-2.5-27B-GGUF",
            displayName: "Ternary Bonsai 2.5 27B",
            subtitle: "1.75-bit · 6.0 GB download · 12 GB RAM",
            // Weights stay mmap'd (clean pages); this is KV, compute and runtime.
            approxRAMBytes: 2_200_000_000,
            tags: ["reason", "thinking", "code", "agent"],
            contextWindowTokens: 32_768,
            downloadSizeBytes: 5_993_834_848,
            downloadRevision: "f71afa90d5f8f07f0518b6105eaf9b50e2c6d210",
            downloadFiles: ["Ternary-Bonsai-2.5-27B-PTQ1_0.gguf", "LICENSE", "NOTICE.txt"],
            platformCompatibility: .highMemoryMobileAndMac,
            capabilities: [.thinking, .multilingual, .tools],
            supportsTools: true,
            runtime: .llamaCpp
        ),
        AssistantModel(
            id: "bonsai-8b-ternary",
            repoID: "prism-ml/Ternary-Bonsai-8B-mlx-2bit",
            displayName: "Ternary Bonsai 8B",
            subtitle: "2-bit · 2.3 GB · quality low-bit",
            approxRAMBytes: 3_300_000_000,
            tags: ["reason", "thinking", "code"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 2_320_000_000,
            platformCompatibility: .mobileAndMac,
            capabilities: [.thinking, .multilingual],
            supportsTools: true
        ),
        AssistantModel(
            id: "bonsai-8b-1bit",
            repoID: "prism-ml/Bonsai-8B-mlx-1bit",
            displayName: "Bonsai 8B",
            subtitle: "1-bit · 1.3 GB · compact reasoning",
            approxRAMBytes: 2_200_000_000,
            tags: ["reason", "thinking", "code", "fast"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 1_300_000_000,
            platformCompatibility: .mobileAndMac,
            capabilities: [.thinking, .multilingual],
            supportsTools: true
        ),
        AssistantModel(
            id: "bonsai-4b-ternary",
            repoID: "prism-ml/Ternary-Bonsai-4B-mlx-2bit",
            displayName: "Ternary Bonsai 4B",
            subtitle: "2-bit · 1.1 GB · balanced",
            approxRAMBytes: 1_850_000_000,
            tags: ["reason", "thinking", "fast"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 1_150_000_000,
            platformCompatibility: .mobileAndMac,
            capabilities: [.thinking, .multilingual]
        ),
        AssistantModel(
            id: "bonsai-4b-1bit",
            repoID: "prism-ml/Bonsai-4B-mlx-1bit",
            displayName: "Bonsai 4B",
            subtitle: "1-bit · 650 MB · fast reasoning",
            approxRAMBytes: 1_350_000_000,
            tags: ["reason", "thinking", "fast", "light"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 650_000_000,
            platformCompatibility: .mobileAndMac,
            capabilities: [.thinking, .multilingual]
        ),
        AssistantModel(
            id: "bonsai-1.7b-ternary",
            repoID: "prism-ml/Ternary-Bonsai-1.7B-mlx-2bit",
            displayName: "Ternary Bonsai 1.7B",
            subtitle: "2-bit · 510 MB · ultralight",
            approxRAMBytes: 1_000_000_000,
            tags: ["thinking", "fast", "light"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 510_000_000,
            platformCompatibility: .mobileAndMac,
            capabilities: [.thinking, .multilingual]
        ),
        AssistantModel(
            id: "bonsai-1.7b-1bit",
            repoID: "prism-ml/Bonsai-1.7B-mlx-1bit",
            displayName: "Bonsai 1.7B",
            subtitle: "1-bit · 290 MB · smallest Bonsai",
            approxRAMBytes: 800_000_000,
            tags: ["thinking", "fast", "light"],
            contextWindowTokens: 32768,
            downloadSizeBytes: 290_000_000,
            platformCompatibility: .mobileAndMac,
            capabilities: [.thinking, .multilingual]
        ),
        // Qwen2.5-Coder 1.5B — code-tuned, stable, works on all devices.
        AssistantModel(
            id: "qwen2.5-coder-1.5b",
            repoID: "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit",
            displayName: "Qwen2.5-Coder 1.5B",
            subtitle: "4-bit · 900 MB · code-tuned · stable",
            approxRAMBytes: 1_400_000_000,
            tags: ["code", "fast"],
            contextWindowTokens: 8192,
            capabilities: [],
            supportsTools: true
        ),
        // ── Lightweight / fast tier ──────────────────────────────────────
        // Sub-2B models for the snappiest decode and the lowest-RAM devices.
        // All share an architecture already proven by a larger preset
        // (Qwen2.5 / Qwen3), so no new load risk. Repo IDs verified HTTP 200.
        //
        // Qwen3-0.6B — the smallest model that still emits a thinking trace;
        // fastest first token in the roster.
        AssistantModel(
            id: "qwen3-0.6b",
            repoID: "mlx-community/Qwen3-0.6B-4bit",
            displayName: "Qwen3-0.6B",
            subtitle: "4-bit · ~400 MB · thinking · fastest",
            approxRAMBytes: 1_000_000_000,
            tags: ["fast", "light", "thinking"],
            contextWindowTokens: 32768,
            capabilities: [.thinking],
            supportsTools: true
        ),
        // Qwen2.5-0.5B — the lightest text model in the catalog; the floor
        // option for the oldest / most memory-constrained iPhones.
        AssistantModel(
            id: "qwen2.5-0.5b",
            repoID: "mlx-community/Qwen2.5-0.5B-Instruct-4bit",
            displayName: "Qwen2.5 0.5B",
            subtitle: "4-bit · ~300 MB · ultralight · fastest",
            approxRAMBytes: 800_000_000,
            tags: ["fast", "light"],
            contextWindowTokens: 8192,
            capabilities: [],
            supportsTools: true
        ),
        // Qwen2.5-1.5B (general) — a fast, general-chat counterpart to the
        // code-tuned 1.5B above for non-coding prompts.
        AssistantModel(
            id: "qwen2.5-1.5b",
            repoID: "mlx-community/Qwen2.5-1.5B-Instruct-4bit",
            displayName: "Qwen2.5 1.5B",
            subtitle: "4-bit · 900 MB · general · fast",
            approxRAMBytes: 1_400_000_000,
            tags: ["fast", "general"],
            contextWindowTokens: 8192,
            capabilities: [],
            supportsTools: true
        ),
        AssistantModel(
            id: "qwen2.5-7b",
            repoID: "mlx-community/Qwen2.5-7B-Instruct-4bit",
            displayName: "Qwen2.5 7B",
            subtitle: "4-bit · 4.2 GB · general chat",
            approxRAMBytes: 5_500_000_000,
            tags: ["chat", "general"],
            contextWindowTokens: 8192,
            capabilities: [],
            supportsTools: true
        ),
        AssistantModel(
            id: "llama-3.2-3b",
            repoID: "mlx-community/Llama-3.2-3B-Instruct-4bit",
            displayName: "Llama 3.2 3B",
            subtitle: "4-bit · 1.8 GB",
            approxRAMBytes: 3_000_000_000,
            tags: ["chat"],
            contextWindowTokens: 8192,
            capabilities: [],
            supportsTools: true
        ),
        // Llama 3.2 1B — smallest well-supported text model; the floor
        // option for 3-4 GB devices and the fastest decode in the roster.
        // Same Llama architecture as the 3B above, so no new load risk.
        AssistantModel(
            id: "llama-3.2-1b",
            repoID: "mlx-community/Llama-3.2-1B-Instruct-4bit",
            displayName: "Llama 3.2 1B",
            subtitle: "4-bit · 700 MB · fastest · low-tier",
            approxRAMBytes: 1_200_000_000,
            tags: ["fast", "light"],
            contextWindowTokens: 8192,
            capabilities: []
        ),
        AssistantModel(
            id: "phi-3.5-mini",
            repoID: "mlx-community/Phi-3.5-mini-instruct-4bit",
            displayName: "Phi-3.5 Mini",
            subtitle: "4-bit · 2.2 GB · reasoning",
            approxRAMBytes: 3_500_000_000,
            tags: ["reason"],
            contextWindowTokens: 8192,
            capabilities: []
        ),
        AssistantModel(
            id: "gemma-2-2b",
            repoID: "mlx-community/gemma-2-2b-it-4bit",
            displayName: "Gemma 2 2B",
            subtitle: "4-bit · 1.5 GB · light",
            approxRAMBytes: 2_300_000_000,
            tags: ["chat", "fast"],
            contextWindowTokens: 4096,
            capabilities: []
        ),
    ]

    /// Returns the AssistantModel matching the stored settings, or the first
    /// preset if the stored ID is unknown.
    ///
    /// Stored IDs come in four flavors:
    ///   • preset key                  → matches a `presets` entry
    ///   • "downloaded:<repoID>"       → HF Search download registered in ModelDownloadCenter
    ///   • "imported:<repoID>"         → local Files import (repoID starts with `local/`)
    ///   • "custom:<repoID>"           → "load this repo" typed by the user
    ///
    /// Without this resolution, picking a non-preset model used to silently
    /// fall back to `presets[0]` inside `load()`, which is exactly the bug
    /// where selecting DeepSeek activated Qwen2.5.
    @MainActor
    static func currentSelection() -> AssistantModel {
        let stored = AppSettings.shared.assistantModelID
        return selection(forStoredID: stored) ?? presets[0]
    }

    /// Resolves a persisted preset/download/import/custom selection without
    /// falling back. Conversation restoration uses this to reopen a thread
    /// with its own model while leaving the user's default untouched.
    @MainActor
    static func selection(forStoredID stored: String) -> AssistantModel? {
        if let preset = presets.first(where: { $0.id == stored }) { return preset }
        return resolveNonPreset(id: stored)
    }

    static func model(forID id: String) -> AssistantModel? {
        presets.first { $0.id == id }
    }

    /// All curated presets backed by `repoID` (case-insensitive). Multiple
    /// sibling presets can share one repository and download folder (e.g.
    /// Qwen4 NVFP4 Q8T + Fast, Unsloth IQ1/IQ2/IQ3, ggml Q4_K_M/Q8_0).
    static func presets(forRepoID repoID: String) -> [AssistantModel] {
        presets.filter { $0.repoID.caseInsensitiveCompare(repoID) == .orderedSame }
    }

    /// Curated presets backed by `repoID` whose files are actually present in
    /// `directory`, honoring each preset's `downloadFiles` allowlist.
    static func installedPresets(forRepoID repoID: String, in directory: URL) -> [AssistantModel] {
        let matching = presets(forRepoID: repoID)
        guard !matching.isEmpty else { return [] }
        return matching.filter { preset in
            switch preset.runtime {
            case .llamaCpp:
                guard LocalModelFileValidator.ggufLLM(
                    in: directory,
                    allowedFiles: preset.downloadFiles
                ) != nil else { return false }
                if let drafter = preset.companionDrafter {
                    return LocalModelFileValidator.ggufDFlashDrafter(
                        in: directory,
                        allowedFiles: drafter.allowedGGUFRelativePaths
                    ) != nil
                }
                return true
            case .mlx:
                return LocalModelFileValidator.validateModelRoot(directory).isSupported
            case .coreAI:
                return false
            }
        }
    }

    /// True when `candidate` is the lossless DFlash2 speculative-drafter
    /// upgrade over `base` — same repo, same `.llamaCpp` runtime, identical
    /// base GGUF weight set, adding only a companion drafter.
    static func isDFlash2Upgrade(of base: AssistantModel, to candidate: AssistantModel) -> Bool {
        guard base.id != candidate.id,
              base.runtime == .llamaCpp,
              candidate.runtime == .llamaCpp,
              base.companionDrafter == nil,
              candidate.companionDrafter != nil,
              base.repoID.caseInsensitiveCompare(candidate.repoID) == .orderedSame,
              let baseFiles = base.downloadFiles,
              let candidateFiles = candidate.downloadFiles else {
            return false
        }
        let baseGGUFs = Set(baseFiles.filter { $0.lowercased().hasSuffix(".gguf") })
        let candidateGGUFs = Set(candidateFiles.filter { $0.lowercased().hasSuffix(".gguf") })
        return !baseGGUFs.isEmpty && baseGGUFs == candidateGGUFs
    }

    /// Chooses the assistant model when reopening a saved conversation.
    /// If the conversation saved a plain base preset whose identical weights
    /// now have a DFlash2 sibling set as default, keep the DFlash2 default
    /// instead of silently downgrading to `draft=none`.
    static func resolvedConversationModel(
        storedModel: AssistantModel?,
        defaultModel: AssistantModel
    ) -> (model: AssistantModel, isConversationScoped: Bool) {
        guard let stored = storedModel else {
            return (defaultModel, false)
        }
        if isDFlash2Upgrade(of: stored, to: defaultModel) {
            return (defaultModel, false)
        }
        return (stored, stored.id != defaultModel.id)
    }

    // MARK: - Non-preset resolution

    /// Rebuilds an AssistantModel for a `downloaded:` / `imported:` / `custom:`
    /// id by either looking up the matching entry in ModelDownloadCenter (for
    /// downloaded/imported) or synthesizing one from the bare repoID (custom).
    @MainActor
    private static func resolveNonPreset(id stored: String) -> AssistantModel? {
        if stored.hasPrefix("coreai:") {
            return CoreAIModelStore.shared.installedModel(id: stored)?.assistantModel
                ?? CoreAIZooCatalog.assistantModel(forSelectionID: stored)
        }
        return LocalModelRegistry
            .descriptor(forStoredAssistantID: stored, catalog: ModelDownloadCenter.shared.models)?
            .assistantModel
    }
}
