import SwiftUI

// MARK: - ModelCatalogTypes
//
// Shared metadata enums for catalog entries. Lives at the Model layer
// (not Views/) so non-UI code — download manager, gated-repo probe,
// onboarding picker filters — can reason about capabilities and
// vendor without importing SwiftUI.
//
// `KCapabilityPill` and `KVendorThumb` in Views/Components/ consume
// these and own the visual rendering.

// MARK: - Platform compatibility

/// Curated platform support for models whose runtime requirements cannot be
/// inferred from RAM alone. `MemoryAdvisor` still decides whether a supported
/// model fits the exact device; this handles hard publisher constraints such
/// as a build explicitly marked as laptop-only.
enum ModelPlatformCompatibility: String, Codable, Hashable, Sendable {
    case mobileAndMac
    case highMemoryMobileAndMac
    case macOnly
    /// Needs a runtime that ships no Mac Catalyst slice. ONNX Runtime is the
    /// only one today, so the ONNX voices (KittenTTS, Paradee, Supertonic)
    /// stay iPhone/iPad-only even though the rest of the app runs on Mac.
    case iosOnly

    var label: String {
        switch self {
        case .mobileAndMac:           return "iPhone · iPad · Mac"
        case .highMemoryMobileAndMac: return "high-memory iOS · Mac"
        case .macOnly:                return "Mac only"
        case .iosOnly:                return "iPhone · iPad"
        }
    }

    var symbol: String {
        switch self {
        case .mobileAndMac:           return "iphone.and.arrow.forward"
        case .highMemoryMobileAndMac: return "memorychip"
        case .macOnly:                return "laptopcomputer"
        case .iosOnly:                return "iphone"
        }
    }

    var detail: String {
        switch self {
        case .mobileAndMac:
            return "Runs on supported iPhone, iPad, and Apple silicon Mac devices."
        case .highMemoryMobileAndMac:
            return "Requires a high-memory iPhone or iPad; Apple silicon Macs are also supported. Exact fit depends on live memory."
        case .macOnly:
            return "This build exceeds the iOS per-app memory budget and is available only on Apple silicon Mac."
        case .iosOnly:
            return "ONNX Runtime has no Mac Catalyst build, so this voice runs on iPhone and iPad only."
        }
    }

    var supportsCurrentPlatform: Bool {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return self != .iosOnly
        #else
        switch self {
        case .macOnly:
            return false
        case .highMemoryMobileAndMac:
            return ProcessInfo.processInfo.physicalMemory >= 11_000_000_000
        case .mobileAndMac, .iosOnly:
            return true
        }
        #endif
    }
}

// MARK: - ModelCapability
//
// User-facing capability tags shown as colored pills on catalog rows.
// Multiple can apply per model (e.g. Qwen3-VL gets [.vision, .thinking,
// .best]).
//
// Ordering matches the display order on a row: status tags first
// (recommended/best/new), then capability tags (vision/thinking),
// then a gated lock last.

public enum ModelCapability: String, CaseIterable, Codable, Hashable, Sendable {
    case recommended    // we suggest this for the user's device
    case best           // peak quality at this size class
    case newRelease     // shipped recently — surface to discovery
    case vision         // multimodal (image + text in)
    case thinking       // emits reasoning trace (Qwen3 /think, DeepSeek-R1)
    case tools          // reliably emits/consumes tool-call JSON (function calling)
    case coder          // code-specialized weights (Qwen2.5-Coder, etc.)
    case fast           // sub-2B / latency-tuned — snappiest decode
    case multilingual   // strong non-English coverage (Qwen, Gemma, Kokoro voices)
    case gated          // requires HF token

    /// Title-cased label for the pill ("Vision", "Thinking", …).
    var label: String {
        switch self {
        case .recommended:  return "Recommended"
        case .best:         return "Best"
        case .newRelease:   return "New"
        case .vision:       return "Vision"
        case .thinking:     return "Thinking"
        case .tools:        return "Tools"
        case .coder:        return "Coder"
        case .fast:         return "Fast"
        case .multilingual: return "Multilingual"
        case .gated:        return "Gated"
        }
    }

    /// SF Symbol for the pill leading glyph.
    var symbol: String {
        switch self {
        case .recommended:  return "checkmark.seal.fill"
        case .best:         return "crown.fill"
        case .newRelease:   return "sparkles"
        case .vision:       return "eye.fill"
        case .thinking:     return "lightbulb.fill"
        case .tools:        return "wrench.and.screwdriver.fill"
        case .coder:        return "chevron.left.forwardslash.chevron.right"
        case .fast:         return "bolt.fill"
        case .multilingual: return "globe"
        case .gated:        return "lock.fill"
        }
    }

    /// Foreground hue for the pill — semantic-fixed so users can
    /// learn the color → meaning mapping across the app. The Kodu
    /// theme's rose palette doesn't apply here; semantic markers
    /// need to be distinct from brand color.
    var tint: Color {
        switch self {
        case .recommended: return Color(red: 0.255, green: 0.722, blue: 0.392)   // emerald
        case .best:        return Color(red: 0.196, green: 0.659, blue: 0.396)   // forest green
        case .newRelease:  return Color(red: 0.961, green: 0.486, blue: 0.149)   // pumpkin
        case .vision:      return Color(red: 0.557, green: 0.745, blue: 0.431)   // sage — matches T.accent2
        case .thinking:    return Color(red: 0.612, green: 0.420, blue: 0.871)   // amethyst
        case .tools:       return Color(red: 0.204, green: 0.553, blue: 0.898)   // azure
        case .coder:       return Color(red: 0.133, green: 0.600, blue: 0.553)   // teal
        case .fast:        return Color(red: 0.945, green: 0.769, blue: 0.204)   // amber
        case .multilingual:return Color(red: 0.400, green: 0.420, blue: 0.847)   // indigo
        case .gated:       return Color(red: 0.878, green: 0.443, blue: 0.498)   // rose (matches T.accent)
        }
    }

    // MARK: - Inference
    //
    // Capability markers inferable from a model's identity, surfaced as
    // pills in addition to any curated/explicit capabilities. Centralizes
    // the "does this row deserve a Tools / Coder / Fast / Multilingual
    // pill" decision so every render path (assistant picker rows, catalog
    // family cards) agrees instead of each re-deriving from substrings.
    //
    // `supportsTools` stays the single source of truth for the .tools pill
    // — we surface it here rather than duplicating it into every preset's
    // `capabilities` literal.

    static func inferred(repoID: String,
                         tags: [String] = [],
                         supportsTools: Bool = false) -> Set<ModelCapability> {
        var out: Set<ModelCapability> = []
        let lower = repoID.lowercased()
        let tagSet = Set(tags.map { $0.lowercased() })

        if supportsTools { out.insert(.tools) }
        if lower.contains("coder") || lower.contains("-code") || tagSet.contains("code") {
            out.insert(.coder)
        }
        if tagSet.contains("fast") || tagSet.contains("light") {
            out.insert(.fast)
        }
        // Multilingual: families with strong documented non-English coverage.
        // Deliberately narrow — a bare repo id with none of these markers
        // gets no multilingual pill rather than a guessed one.
        if lower.contains("qwen") || lower.contains("bonsai") || lower.contains("gemma")
            || lower.contains("aya") || lower.contains("bloom") {
            out.insert(.multilingual)
        }
        return out
    }
}

// MARK: - ModelRuntime
//
// Which on-device inference engine actually executes a model. This is a
// real, testable axis on iPhone: the same family can run through Apple's
// MLX (4/6/8-bit safetensors) or through llama.cpp (GGUF), with different
// speed / memory / quality trade-offs. Surfacing it lets the compare and
// benchmark surfaces label a result honestly ("Qwen3-4B · MLX 4-bit" vs
// "… · GGUF Q4_K_M") instead of pretending every number is comparable.

public enum ModelRuntime: String, Codable, Hashable, CaseIterable, Sendable {
    case mlx        // Apple MLX (MLXLLM / MLXVLM) — safetensors
    case coreAI     // Optional, physical iOS 27 devices only
    case llamaCpp   // llama.cpp + GGUF (LlamaCppBridge / mtmd)

    /// Short badge label shown on picker rows and result cards.
    var label: String {
        switch self {
        case .mlx:      return "MLX"
        case .llamaCpp: return "GGUF"
        case .coreAI: return "Core AI"
        }
    }
}

// MARK: - ModelVendor
//
// Issuer/publisher of the model — drives the thumbnail. Inferred from
// the repo ID prefix in most cases (apple/, google/, mlx-community/,
// ggml-org/, mistralai/, Qwen/, ibm-granite/) so existing catalog
// entries get a vendor for free without manual annotation.

enum ModelVendor: String, Codable, Hashable {
    case apple
    case google
    case mistral
    case qwen
    case deepseek
    case microsoft
    case ibm
    case meta
    case huggingFace
    case ggmlOrg
    case mlxCommunity
    case liquid
    case prism
    case nvidia
    case openai
    case anthropic
    case xai
    case stability
    case tencent
    case openbmb
    case cohere
    case zhipu
    case kimi
    case minimax
    case generic

    /// Best-effort inference from a HuggingFace repo ID (and optional display
    /// name for local imports or Core AI selection IDs). Recognizes the model
    /// family even when hosted by a converter org like `mlx-community/`,
    /// `ggml-org/`, or `unsloth/`.
    static func infer(from repoID: String, displayName: String = "") -> ModelVendor {
        let lower = repoID.lowercased()
        let org = lower.split(separator: "/").first.map(String.init) ?? lower

        // 1. First-party publisher orgs.
        switch org {
        case "apple":                         return .apple
        case "qwen":                          return .qwen
        case "deepseek-ai", "deepseek":       return .deepseek
        case "google":                        return .google
        case "mistralai":                     return .mistral
        case "microsoft":                     return .microsoft
        case "ibm-granite", "ibm":            return .ibm
        case "meta-llama", "meta":            return .meta
        case "liquidai":                      return .liquid
        case "prism-ml":                      return .prism
        case "nvidia":                        return .nvidia
        case "openai":                        return .openai
        case "anthropic":                     return .anthropic
        case "xai-org", "xai":                return .xai
        case "stabilityai":                   return .stability
        case "tencent":                       return .tencent
        case "openbmb":                       return .openbmb
        case "cohereforai", "cohere":         return .cohere
        case "thudm", "zai-org", "zhipu":     return .zhipu
        case "moonshotai":                    return .kimi
        case "minimaxai":                     return .minimax
        default: break
        }

        // 2. Model-family keywords (takes precedence over converter orgs like
        //    `mlx-community/`, `ggml-org/`, or `unsloth/`).
        let combined = displayName.isEmpty ? lower : "\(lower) \(displayName.lowercased())"
        // Check DeepSeek before Qwen/Llama so DeepSeek-R1-Distill-Qwen/Llama
        // gets the DeepSeek mark.
        if combined.contains("deepseek")                                        { return .deepseek }
        if combined.contains("bonsai")                                          { return .prism }
        if combined.contains("qwen")                                            { return .qwen }
        if combined.contains("gemma") || combined.contains("gemini")
            || combined.contains("paligemma")                                   { return .google }
        if combined.contains("mistral") || combined.contains("ministral")
            || combined.contains("mixtral") || combined.contains("devstral")
            || combined.contains("codestral")                                   { return .mistral }
        if combined.contains("smolvlm") || combined.contains("smollm")          { return .huggingFace }
        if combined.contains("llama")                                           { return .meta }
        if combined.contains("phi-") || combined.contains("phi3")
            || combined.contains("phi4") || combined.contains("phi 3")
            || combined.contains("phi 4")                                       { return .microsoft }
        if combined.contains("lfm2") || combined.contains("lfm3")
            || combined.contains("lfm-")                                        { return .liquid }
        if combined.contains("minicpm") || combined.contains("bitcpm")          { return .openbmb }
        if combined.contains("granite")                                         { return .ibm }
        if combined.contains("nemotron")                                        { return .nvidia }
        if combined.contains("whisper") || combined.contains("gpt-oss")
            || combined.contains("gpt-4") || combined.contains("gpt-5")         { return .openai }
        if combined.contains("claude")                                          { return .anthropic }
        if combined.contains("grok")                                            { return .xai }
        if combined.contains("sdxl") || combined.contains("sd-turbo")
            || combined.contains("stable-diffusion")                            { return .stability }
        if combined.contains("youtu")                                           { return .tencent }
        if combined.contains("command-r") || combined.contains("cohere")        { return .cohere }
        if combined.contains("glm-") || combined.contains("glm4")
            || combined.contains("chatglm")                                     { return .zhipu }
        if combined.contains("kimi")                                            { return .kimi }
        if combined.contains("minimax")                                         { return .minimax }
        if combined.contains("apple") || combined.contains("fastvlm")           { return .apple }

        // 3. Converter / community org fallback.
        switch org {
        case "huggingfacetb", "huggingface":  return .huggingFace
        case "ggml-org":                      return .ggmlOrg
        case "mlx-community":                 return .mlxCommunity
        default:                              return .generic
        }
    }

    // MARK: - Brand asset & thumbnail rendering data

    /// Vector SVG asset in `Assets.xcassets/ModelLogos/`, when available.
    var logoAssetName: String? {
        switch self {
        case .qwen:        return "model_logo_qwen"
        case .deepseek:    return "model_logo_deepseek"
        case .google:      return "model_logo_gemma"
        case .meta:        return "model_logo_meta"
        case .mistral:     return "model_logo_mistral"
        case .microsoft:   return "model_logo_microsoft"
        case .huggingFace: return "model_logo_huggingface"
        case .nvidia:      return "model_logo_nvidia"
        case .stability:   return "model_logo_stability"
        case .tencent:     return "model_logo_tencent"
        case .anthropic:   return "model_logo_anthropic"
        case .cohere:      return "model_logo_cohere"
        case .zhipu:       return "model_logo_zhipu"
        case .kimi:        return "model_logo_kimi"
        case .minimax:     return "model_logo_minimax"
        case .liquid:      return "model_logo_liquid"
        case .ibm:         return "model_logo_ibm"
        case .openai:      return "model_logo_openai"
        case .xai:         return "model_logo_xai"
        case .apple, .openbmb, .prism, .ggmlOrg, .mlxCommunity, .generic:
            return nil
        }
    }

    /// True when the bundled SVG is a monochrome template mark that inherits
    /// the current foreground tint (light/dark adaptive).
    var isTemplateLogo: Bool {
        switch self {
        case .liquid, .ibm, .openai, .xai: return true
        default:                           return false
        }
    }

    /// SF Symbol to draw when there is no logo asset (Apple).
    var systemSymbol: String? {
        switch self {
        case .apple: return "apple.logo"
        default:     return nil
        }
    }

    /// Gradient pair for the tile background. The two stops are the
    /// top-left → bottom-right corners.
    var gradient: (Color, Color) {
        switch self {
        case .apple:        return (Color(white: 0.18), Color(white: 0.04))
        case .google:       return (Color(red: 0.302, green: 0.561, blue: 0.992),    // #4d8fff
                                    Color(red: 0.169, green: 0.396, blue: 0.890))    // #2b65e3
        case .mistral:      return (Color(red: 0.992, green: 0.529, blue: 0.180),    // #FD872E
                                    Color(red: 0.875, green: 0.247, blue: 0.067))    // #DF3F11
        case .qwen:         return (Color(red: 0.435, green: 0.412, blue: 0.969),    // #6F69F7
                                    Color(red: 0.388, green: 0.212, blue: 0.906))    // #6336E7
        case .deepseek:     return (Color(red: 0.302, green: 0.420, blue: 0.996),    // #4D6BFE
                                    Color(red: 0.176, green: 0.278, blue: 0.855))    // #2D47DA
        case .microsoft:    return (Color(red: 0.000, green: 0.643, blue: 0.937),    // #00A4EF
                                    Color(red: 0.000, green: 0.439, blue: 0.788))
        case .ibm:          return (Color(red: 0.063, green: 0.388, blue: 0.984),    // #1063FB
                                    Color(red: 0.024, green: 0.180, blue: 0.580))    // #062E94
        case .meta:         return (Color(red: 0.314, green: 0.514, blue: 0.969),    // #5083F7
                                    Color(red: 0.106, green: 0.282, blue: 0.733))    // #1B48BB
        case .huggingFace:  return (Color(red: 1.000, green: 0.835, blue: 0.314),    // #FFD550
                                    Color(red: 0.969, green: 0.620, blue: 0.122))    // #F79E1F
        case .ggmlOrg:      return (Color(red: 0.231, green: 0.231, blue: 0.247),    // slate
                                    Color(red: 0.082, green: 0.082, blue: 0.106))
        case .mlxCommunity: return (Color(red: 0.196, green: 0.659, blue: 0.604),    // teal
                                    Color(red: 0.063, green: 0.392, blue: 0.392))
        case .liquid:       return (Color(red: 0.451, green: 0.694, blue: 0.969),    // sky
                                    Color(red: 0.235, green: 0.435, blue: 0.808))
        case .prism:        return (Color(red: 0.553, green: 0.353, blue: 0.969),    // violet
                                    Color(red: 0.255, green: 0.137, blue: 0.663))
        case .nvidia:       return (Color(red: 0.463, green: 0.725, blue: 0.000),    // #76B900
                                    Color(red: 0.298, green: 0.510, blue: 0.000))
        case .openai:       return (Color(white: 0.18), Color(white: 0.06))
        case .anthropic:    return (Color(red: 0.851, green: 0.467, blue: 0.341),    // #D97757
                                    Color(red: 0.706, green: 0.325, blue: 0.204))
        case .xai:          return (Color(white: 0.16), Color(white: 0.04))
        case .stability:    return (Color(red: 0.541, green: 0.318, blue: 0.969),
                                    Color(red: 0.329, green: 0.141, blue: 0.729))
        case .tencent:      return (Color(red: 0.000, green: 0.322, blue: 0.851),    // #0052D9
                                    Color(red: 0.000, green: 0.204, blue: 0.620))
        case .openbmb:      return (Color(red: 0.165, green: 0.518, blue: 0.957),
                                    Color(red: 0.082, green: 0.310, blue: 0.737))
        case .cohere:       return (Color(red: 0.224, green: 0.349, blue: 0.302),
                                    Color(red: 0.125, green: 0.220, blue: 0.188))
        case .zhipu:        return (Color(red: 0.220, green: 0.349, blue: 1.000),    // #3859FF
                                    Color(red: 0.125, green: 0.224, blue: 0.769))
        case .kimi:         return (Color(red: 0.145, green: 0.165, blue: 0.239),
                                    Color(red: 0.071, green: 0.086, blue: 0.145))
        case .minimax:      return (Color(red: 0.953, green: 0.337, blue: 0.435),
                                    Color(red: 0.737, green: 0.165, blue: 0.322))
        case .generic:      return (Color(red: 0.482, green: 0.475, blue: 0.529),
                                    Color(red: 0.282, green: 0.275, blue: 0.337))
        }
    }

    /// Display name for the vendor — surfaces in the "by Google",
    /// "by Mistral AI" caption under a model row when we want extra
    /// context.
    var displayName: String {
        switch self {
        case .apple:        return "Apple"
        case .google:       return "Google"
        case .mistral:      return "Mistral AI"
        case .qwen:         return "Qwen"
        case .deepseek:     return "DeepSeek"
        case .microsoft:    return "Microsoft"
        case .ibm:          return "IBM"
        case .meta:         return "Meta"
        case .huggingFace:  return "Hugging Face"
        case .ggmlOrg:      return "ggml-org"
        case .mlxCommunity: return "MLX Community"
        case .liquid:       return "Liquid AI"
        case .prism:        return "Prism ML"
        case .nvidia:       return "NVIDIA"
        case .openai:       return "OpenAI"
        case .anthropic:    return "Anthropic"
        case .xai:          return "xAI"
        case .stability:    return "Stability AI"
        case .tencent:      return "Tencent"
        case .openbmb:      return "OpenBMB"
        case .cohere:       return "Cohere"
        case .zhipu:        return "Zhipu AI"
        case .kimi:         return "Moonshot AI"
        case .minimax:      return "MiniMax"
        case .generic:      return "Community"
        }
    }
}

enum LocalModelRole: String, CaseIterable, Codable, Hashable {
    case assistant
    case vision
    case voice
    case image      // text-to-image diffusion (SD / SDXL); not runnable through the LLM/VLM/voice runtimes
}

/// Routing contract for a single model package that can serve Assistant and
/// Lens. A fitting VLM runtime may be shared, while oversized vision models
/// remain usable through an independently bounded Assistant text runtime.
enum DualRoleModelPolicy {
    static func isTextAndVision(repoID: String) -> Bool {
        AssistantModelCatalog.presets.contains {
            $0.repoID.caseInsensitiveCompare(repoID) == .orderedSame
                && $0.runtime == .mlx
                && $0.capabilities.contains(.vision)
        }
    }

    @MainActor
    static func selectionsMatch(repoID: String) -> Bool {
        isTextAndVision(repoID: repoID) && bothRolesSelect(repoID)
    }

    /// GGUF text+vision packages (LFM3 Omni). One llama.cpp instance serves
    /// chat, voice and Lens: its LFM3 path clears the KV cache per request
    /// and rejects overlapping calls, so the two tabs can hand it back and
    /// forth instead of reloading ~1.4 GB on every switch.
    static func isSharedGGUF(repoID: String) -> Bool {
        AssistantModelCatalog.presets.contains {
            $0.repoID.caseInsensitiveCompare(repoID) == .orderedSame
                && $0.runtime == .llamaCpp
                && $0.capabilities.contains(.vision)
        }
    }

    @MainActor
    static func sharesGGUFRuntime(repoID: String) -> Bool {
        isSharedGGUF(repoID: repoID) && bothRolesSelect(repoID)
    }

    @MainActor
    private static func bothRolesSelect(_ repoID: String) -> Bool {
        let visionSelection = LocalModelRegistry.storedVisionSelectionID(
            AppSettings.shared.cameraVisualModelID
        )
        return AssistantModelCatalog.currentSelection().repoID
                .caseInsensitiveCompare(repoID) == .orderedSame
            && visionSelection.caseInsensitiveCompare(repoID) == .orderedSame
    }

    /// A unified package should own both roles only when the user selected the
    /// same package for each role *and* its vision runtime fits the live
    /// process budget. Text-only execution can be substantially smaller than
    /// image execution, so a dual-role catalog flag alone is not sufficient.
    /// Kept injectable for regression tests and for non-iOS hosts where live
    /// process-memory APIs may not be available.
    static nonisolated func shouldShareRuntime(
        isDualRole: Bool,
        selectionsMatch: Bool,
        requiredVisionBytes: UInt64,
        availableBytes: UInt64
    ) -> Bool {
        isDualRole
            && selectionsMatch
            && requiredVisionBytes > 0
            && availableBytes >= requiredVisionBytes
    }

    /// Assistant may load its own native MLX VLM container whenever the active
    /// model supports vision, is compatible with the MLX VLM pipeline, and its
    /// vision envelope fits the live process budget — even if the Lens tab has
    /// a different model (such as bundled SmolVLM2) selected.
    static nonisolated func shouldLoadNativeMLXVision(
        supportsVision: Bool,
        isCompatibleWithMLXVLM: Bool,
        requiredVisionBytes: UInt64,
        availableBytes: UInt64
    ) -> Bool {
        supportsVision
            && isCompatibleWithMLXVLM
            && requiredVisionBytes > 0
            && availableBytes >= requiredVisionBytes
    }
}

enum LocalModelOrigin: String, CaseIterable, Codable, Hashable {
    case system
    case preset
    case bundled
    case downloaded
    case imported
    case custom
}

struct LocalModelDescriptor: Identifiable, Hashable {
    let id: String
    let repoID: String
    let displayName: String
    let subtitle: String
    let role: LocalModelRole
    let origin: LocalModelOrigin
    let vendor: ModelVendor
    let capabilities: Set<ModelCapability>
    let runtime: ModelRuntime?
    let approxRAMBytes: Int64
    let contextWindowTokens: Int
    let supportsTools: Bool
    let voiceEngine: VoiceEngineKind?

    var assistantModel: AssistantModel? {
        guard role == .assistant else { return nil }
        let visionDrafter = LFM3DFlash2Catalog.visionSpec(for: repoID)
        return AssistantModel(
            id: id,
            repoID: repoID,
            displayName: displayName,
            subtitle: subtitle,
            approxRAMBytes: approxRAMBytes,
            tags: assistantTags,
            contextWindowTokens: contextWindowTokens,
            downloadFiles: visionDrafter != nil ? LFM3DFlash2Catalog.visionBaseFiles : nil,
            companionDrafter: visionDrafter,
            capabilities: capabilities,
            supportsTools: supportsTools,
            runtime: runtime ?? .mlx
        )
    }

    private var assistantTags: [String] {
        var tags: [String] = []
        switch origin {
        case .preset:
            break
        case .imported:
            tags.append("local")
        case .downloaded:
            tags.append("downloaded")
        case .custom:
            tags.append("custom")
        case .system:
            tags.append("system")
        case .bundled:
            tags.append("bundled")
        }
        if capabilities.contains(.thinking) { tags.append("thinking") }
        if supportsTools { tags.append("tools") }
        return tags
    }
}

enum LocalModelRegistry {
    /// Runtime for a repo with no explicit one. The name alone misses imported
    /// GGUFs such as `local/local_LFM3-1.7B-Uncensored-AD-Q6_K`: on a cold
    /// launch the saved selection resolved before the download center listed
    /// the import, so it loaded through MLX and failed on config.json. The
    /// folder's contents settle it.
    static func inferredRuntime(forRepoID repoID: String) -> ModelRuntime {
        if repoID.lowercased().contains("gguf") { return .llamaCpp }
        let models = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HFModels", isDirectory: true)
        let tail = repoID.split(separator: "/").last.map(String.init) ?? repoID
        let folders = [tail, repoID.replacingOccurrences(of: "/", with: "_")]
        return folders.contains {
            LocalModelFileValidator.ggufLLM(in: models.appendingPathComponent($0, isDirectory: true)) != nil
        } ? .llamaCpp : .mlx
    }

    static let assistantSelectionPrefixes = ["downloaded:", "imported:", "custom:"]
    static let defaultVisionSelectionID = "vision-ocr"

    /// Repository IDs that shipped as selectable visual models in older
    /// builds but now have a safer, API-compatible runtime representation.
    /// Keep this at the selection boundary so every caller (Lens, narrator,
    /// residency advisor, picker, and LocalAIController) sees one canonical
    /// model/backend without each feature maintaining its own migration.
    private static let legacyVisionSelectionAliases: [String: String] = [
        "mlx-community/gemma-3-4b-it-4bit": "ggml-org/gemma-3-4b-it-GGUF",
    ]

    private static let voiceKeywords = [
        "kitten", "kokoro", "kittentts", "kitten-tts", "kitten_tts", "paradee", "supertonic",
        "whisper", "tts", "voicedesign", "voice-design", "voice_design",
        "speecht5", "speech-t5", "bark", "vits", "styletts", "style-tts",
        "parakeet", "moonshine", "piper",
    ]

    private static let visionKeywords = [
        "-vl", "_vl", "vision", "llava", "paligemma", "moondream",
        "smolvlm", "internvl", "minicpmv", "kosmos", "phi-3-v", "phi3v",
        "idefics",
    ]

    static func unwrapAssistantSelectionID(_ stored: String) -> String {
        for prefix in assistantSelectionPrefixes where stored.hasPrefix(prefix) {
            return String(stored.dropFirst(prefix.count))
        }
        return stored
    }

    static func assistantSelectionOrigin(for stored: String) -> LocalModelOrigin {
        if stored.hasPrefix("downloaded:") { return .downloaded }
        if stored.hasPrefix("imported:") { return .imported }
        if stored.hasPrefix("custom:") { return .custom }
        return .preset
    }

    static func assistantSelectionID(for repoID: String, origin: LocalModelOrigin) -> String {
        switch origin {
        case .preset:
            if let preset = AssistantModelCatalog.presets.first(where: { $0.repoID == repoID }) {
                return preset.id
            }
            return repoID
        case .imported:
            return "imported:\(repoID)"
        case .custom:
            return "custom:\(repoID)"
        case .downloaded:
            return "downloaded:\(repoID)"
        case .system, .bundled:
            return repoID
        }
    }

    static func assistantSelectionID(for model: DownloadableModel) -> String {
        if let preset = AssistantModelCatalog.model(forID: model.id) {
            return preset.id
        }
        let repoMatches = AssistantModelCatalog.presets(forRepoID: model.sourceRepoID)
        if repoMatches.count == 1, let onlyPreset = repoMatches.first {
            return onlyPreset.id
        }
        return assistantSelectionID(for: model.sourceRepoID, origin: origin(for: model))
    }

    static func storedVisionSelectionID(_ storedRepoID: String) -> String {
        guard !storedRepoID.isEmpty, ConsumerModelPolicy.allows(repoID: storedRepoID) else { return defaultVisionSelectionID }
        return legacyVisionSelectionAliases[storedRepoID.lowercased()] ?? storedRepoID
    }

    static func isDefaultVisionSelection(_ selectionID: String) -> Bool {
        selectionID.isEmpty || selectionID == defaultVisionSelectionID
    }

    static func persistedVisionRepoID(for selectionID: String) -> String {
        isDefaultVisionSelection(selectionID) ? "" : selectionID
    }

    static func setVisionSelection(_ selectionID: String, settings: AppSettings = .shared) {
        settings.cameraVisualModelID = persistedVisionRepoID(for: selectionID)
    }

    static func visionRuntime(forStoredSelectionID storedRepoID: String,
                              catalog: [DownloadableModel]) -> ModelRuntime {
        visualDescriptor(forStoredSelectionID: storedRepoID, catalog: catalog).runtime ?? .mlx
    }

    static func visionMemoryAdvisorKey(for selectionID: String) -> String {
        let normalized = storedVisionSelectionID(selectionID)
        if isDefaultVisionSelection(normalized) { return defaultVisionSelectionID }
        return "downloaded:\(persistedVisionRepoID(for: normalized))"
    }

    static func visualSelectionID(for model: DownloadableModel) -> String {
        model.id == defaultVisionSelectionID ? defaultVisionSelectionID : model.sourceRepoID
    }

    static func visualDescriptor(forStoredSelectionID storedRepoID: String,
                                 catalog: [DownloadableModel]) -> LocalModelDescriptor {
        let selectionID = storedVisionSelectionID(storedRepoID)
        if selectionID == defaultVisionSelectionID {
            if let fastVLM = catalog.first(where: { $0.id == defaultVisionSelectionID }) {
                return descriptor(for: fastVLM, forcedRole: .vision, forcedOrigin: .bundled)
            }
            return LocalModelDescriptor(
                id: defaultVisionSelectionID,
                repoID: "",
                displayName: "Text recognition (OCR)",
                subtitle: "Apple Vision · no model download",
                role: .vision,
                origin: .bundled,
                vendor: .apple,
                capabilities: [.vision],
                runtime: .mlx,
                approxRAMBytes: 0,
                contextWindowTokens: 0,
                supportsTools: false,
                voiceEngine: nil
            )
        }
        if let entry = catalog.first(where: {
            $0.id == selectionID || $0.sourceRepoID == selectionID
        }) {
            return descriptor(for: entry, forcedRole: .vision)
        }
        return LocalModelDescriptor(
            id: selectionID,
            repoID: selectionID,
            displayName: selectionID.split(separator: "/").last.map(String.init) ?? selectionID,
            subtitle: selectionID,
            role: .vision,
            origin: .downloaded,
            vendor: ModelVendor.infer(from: selectionID),
            capabilities: [.vision],
            runtime: inferredRuntime(forRepoID: selectionID),
            approxRAMBytes: 0,
            contextWindowTokens: 0,
            supportsTools: false,
            voiceEngine: nil
        )
    }

    static func origin(for model: DownloadableModel) -> LocalModelOrigin {
        if model.id == FastVLMService.modelID { return .bundled }
        if model.id.hasPrefix("local/") { return .imported }
        if model.id.contains("/") { return .downloaded }
        return .preset
    }

    static func role(for category: DownloadableModel.Category) -> LocalModelRole {
        switch category {
        case .assistant: return .assistant
        case .vlm:       return .vision
        case .voice:     return .voice
        case .imageGen:  return .image
        }
    }

    static func category(for summary: HFModelSummary) -> DownloadableModel.Category {
        category(repoID: summary.id, pipelineTag: summary.pipelineTag, tags: summary.tags)
    }

    static func category(repoID: String, pipelineTag: String?, tags: [String] = []) -> DownloadableModel.Category {
        switch pipelineTag {
        case "text-to-speech",
             "automatic-speech-recognition":
            return .voice
        case "image-text-to-text",
             "image-to-text",
             "visual-question-answering":
            return .vlm
        case "text-to-image",
             "image-to-image",
             "unconditional-image-generation":
            return .imageGen
        default:
            break
        }

        let haystack = ([repoID] + tags).joined(separator: " ").lowercased()
        if voiceKeywords.contains(where: { haystack.contains($0) }) { return .voice }
        // Image-generation BEFORE vision: diffusion repos don't collide with
        // the VLM keyword list, and we want a text-to-image model recognized
        // as such rather than falling through to .assistant. `diffusers` is a
        // common tag on every SD/SDXL/FLUX repo.
        if tags.contains(where: { $0.lowercased() == "diffusers" })
            || OnDeviceCompatibility.looksLikeImageGenRepo(haystack) {
            return .imageGen
        }
        if visionKeywords.contains(where: { haystack.contains($0) }) { return .vlm }
        return .assistant
    }

    static func isAudioOnlyGGUF(repoID: String) -> Bool {
        let lower = repoID.lowercased()
        if lower.contains("lfm3-audio") || lower.contains("lfm3_audio") {
            return true
        }
        let matching = AssistantModelCatalog.presets(forRepoID: repoID)
        if !matching.isEmpty,
           matching.allSatisfy({ $0.runtime == .llamaCpp && $0.supportsNativeAudio && !$0.supportsVision }) {
            return true
        }
        return false
    }

    /// Best-effort on-disk directory probe for a repo ID across standard
    /// download and import roots. Used when synthesizing descriptors before
    /// the catalog finishes scanning.
    private static func inferredStagedDirectory(forRepoID repoID: String) -> URL? {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let tail = repoID.split(separator: "/").last.map(String.init) ?? repoID
        let flattened = repoID.replacingOccurrences(of: "/", with: "_")
        let candidates = [
            docs.appendingPathComponent("HFModels", isDirectory: true).appendingPathComponent(repoID, isDirectory: true),
            docs.appendingPathComponent("HFModels", isDirectory: true).appendingPathComponent(flattened, isDirectory: true),
            docs.appendingPathComponent("HFModels", isDirectory: true).appendingPathComponent(tail, isDirectory: true),
            docs.appendingPathComponent("GGUFModels", isDirectory: true).appendingPathComponent(flattened, isDirectory: true),
            docs.appendingPathComponent("GGUFModels", isDirectory: true).appendingPathComponent(tail, isDirectory: true),
            docs.appendingPathComponent("LLMModels", isDirectory: true).appendingPathComponent(flattened, isDirectory: true),
            docs.appendingPathComponent("LLMModels", isDirectory: true).appendingPathComponent(tail, isDirectory: true),
        ]
        let fm = FileManager.default
        return candidates.first { url in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    /// Single source of truth for whether a model has vision capability based
    /// on curated preset metadata, on-disk artifacts (`config.json` vision
    /// keys or a non-audio GGUF `mmproj` pair), and repository identity.
    static func supportsVision(
        repoID: String,
        directory: URL? = nil,
        allowedFiles: [String]? = nil
    ) -> Bool {
        if isAudioOnlyGGUF(repoID: repoID) { return false }

        let matchingPresets = AssistantModelCatalog.presets(forRepoID: repoID)
        if matchingPresets.contains(where: { $0.capabilities.contains(.vision) }) {
            return true
        }

        if let dir = directory ?? inferredStagedDirectory(forRepoID: repoID) {
            if let allowedFiles {
                if LocalModelFileValidator.ggufProjector(in: dir, allowedFiles: allowedFiles) != nil {
                    return true
                }
                if LocalModelFileValidator.ggufLLM(in: dir, allowedFiles: allowedFiles) != nil {
                    // Explicit GGUF allowlist without a projector stays text-only.
                    return false
                }
            } else if LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir) {
                return true
            }
            if hasVisionConfig(in: dir) {
                return true
            }
        }

        return category(repoID: repoID, pipelineTag: nil) == .vlm
    }

    private static func hasVisionConfig(in directory: URL) -> Bool {
        let configPath = directory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        if json["vision_config"] != nil || json["image_token_id"] != nil || json["image_token_index"] != nil {
            return true
        }
        if let modelType = json["model_type"] as? String,
           category(repoID: modelType, pipelineTag: nil) == .vlm {
            return true
        }
        if let architectures = json["architectures"] as? [String] {
            if category(repoID: architectures.joined(separator: " "), pipelineTag: nil) == .vlm {
                return true
            }
            if architectures.contains(where: { $0.lowercased().contains("forconditionalgeneration") }) {
                return true
            }
        }
        return false
    }

    static func category(in directory: URL) -> DownloadableModel.Category {
        let sidecarRepoID = (try? String(
            contentsOf: directory.appendingPathComponent(".repoID"),
            encoding: .utf8
        ))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = (sidecarRepoID?.isEmpty == false ? sidecarRepoID! : directory.lastPathComponent)
        let repoShape = category(repoID: identity, pipelineTag: nil)
        if repoShape == .voice { return .voice }
        if repoShape == .imageGen { return .imageGen }

        // Diffusers layout on disk: a `model_index.json` at the root, or the
        // `unet/` + `vae/` subfolders that every SD/SDXL checkpoint ships.
        // Recognized so a previously-downloaded image model lists under its
        // own header instead of masquerading as an assistant.
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appendingPathComponent("model_index.json").path) {
            return .imageGen
        }
        var isDir: ObjCBool = false
        let hasUNet = fm.fileExists(atPath: directory.appendingPathComponent("unet").path, isDirectory: &isDir) && isDir.boolValue
        let hasVAE = fm.fileExists(atPath: directory.appendingPathComponent("vae").path, isDirectory: &isDir) && isDir.boolValue
        if hasUNet && hasVAE { return .imageGen }

        let configPath = directory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            if !isAudioOnlyGGUF(repoID: identity),
               LocalModelFileValidator.hasCompleteGGUFVLMPair(in: directory) {
                return .vlm
            }
            if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
                if !isAudioOnlyGGUF(repoID: identity),
                   names.contains(where: {
                       let lower = $0.lowercased()
                       return (LocalModelFileValidator.isGGUFProjectorName(lower) || lower.contains("projector")) &&
                           lower.hasSuffix(".gguf")
                   }) {
                    return .vlm
                }
                let hasVoiceArtifact = names.contains { name in
                    let lower = name.lowercased()
                    return lower == "voices.npz" || lower == "voices"
                        || lower.contains("g2p") || lower.hasSuffix(".mlmodelc")
                        || lower.hasSuffix(".mlpackage")
                }
                if hasVoiceArtifact { return .voice }
            }
            return .assistant
        }

        if json["vision_config"] != nil || json["image_token_id"] != nil || json["image_token_index"] != nil {
            return .vlm
        }
        if let modelType = json["model_type"] as? String {
            let inferred = category(repoID: modelType, pipelineTag: nil)
            if inferred != .assistant { return inferred }
        }
        if let architectures = json["architectures"] as? [String] {
            let inferred = category(repoID: architectures.joined(separator: " "), pipelineTag: nil)
            if inferred != .assistant { return inferred }
            if architectures.contains(where: { $0.lowercased().contains("forconditionalgeneration") }) {
                return .vlm
            }
        }
        return .assistant
    }

    static func voiceEngine(for model: DownloadableModel) -> VoiceEngineKind? {
        if let supported = model.supportedVoiceEngine { return supported }
        return voiceEngine(repoID: model.id, displayName: model.displayName)
    }

    static func voiceEngine(repoID: String, displayName: String = "") -> VoiceEngineKind? {
        let haystack = "\(repoID) \(displayName)".lowercased()
        if haystack.contains("kitten") { return .kittenTTS }
        if haystack.contains("kokoro") { return .kokoro }
        if haystack.contains("paradee") { return .paradee }
        if haystack.contains("supertonic") { return .supertonic }
        return nil
    }

    static func descriptor(for preset: AssistantModel) -> LocalModelDescriptor {
        LocalModelDescriptor(
            id: preset.id,
            repoID: preset.repoID,
            displayName: preset.displayName,
            subtitle: preset.subtitle,
            role: .assistant,
            origin: .preset,
            vendor: ModelVendor.infer(from: preset.repoID, displayName: preset.displayName),
            capabilities: preset.capabilities,
            runtime: preset.runtime,
            approxRAMBytes: preset.approxRAMBytes,
            contextWindowTokens: preset.contextWindowTokens,
            supportsTools: preset.supportsTools,
            voiceEngine: nil
        )
    }

    static func descriptor(forStoredAssistantID stored: String,
                           catalog: [DownloadableModel]) -> LocalModelDescriptor? {
        if let preset = AssistantModelCatalog.presets.first(where: { $0.id == stored }) {
            return descriptor(for: preset)
        }

        let origin = assistantSelectionOrigin(for: stored)
        let repoID = unwrapAssistantSelectionID(stored)
        guard !repoID.isEmpty else { return nil }
        if let entry = catalog.first(where: { $0.id == repoID })
            ?? catalog.first(where: {
                $0.sourceRepoID == repoID && AssistantModelCatalog.model(forID: $0.id) == nil
            })
            ?? catalog.first(where: { $0.sourceRepoID == repoID }) {
            let base = descriptor(for: entry, forcedRole: .assistant, forcedOrigin: origin)
            return LocalModelDescriptor(
                id: stored,
                repoID: base.repoID,
                displayName: base.displayName,
                subtitle: base.subtitle,
                role: base.role,
                origin: origin,
                vendor: base.vendor,
                capabilities: base.capabilities,
                runtime: base.runtime,
                approxRAMBytes: base.approxRAMBytes,
                contextWindowTokens: base.contextWindowTokens,
                supportsTools: base.supportsTools,
                voiceEngine: nil
            )
        }
        return customAssistantDescriptor(repoID: repoID, origin: origin, storedID: stored)
    }

    static func descriptor(for model: DownloadableModel,
                           forcedRole: LocalModelRole? = nil,
                           forcedOrigin: LocalModelOrigin? = nil) -> LocalModelDescriptor {
        let role = forcedRole ?? self.role(for: model.category)
        let origin = forcedOrigin ?? origin(for: model)
        let repoID = model.sourceRepoID
        let runtime: ModelRuntime? = {
            if let explicit = model.runtime { return explicit }
            switch role {
            case .assistant, .vision:
                return inferredRuntime(forRepoID: repoID)
            case .voice, .image:
                return nil
            }
        }()
        var caps = model.capabilities
        if role == .vision || model.category == .vlm { caps.insert(.vision) }
        if role == .assistant && supportsThinking(repoID: repoID) { caps.insert(.thinking) }
        if KnownGatedRepos.isGated(repoID: repoID) { caps.insert(.gated) }
        // Identity-inferred markers (tools/coder/fast/multilingual) so the
        // catalog family cards surface the same pills as the assistant picker.
        if role == .assistant {
            caps.formUnion(ModelCapability.inferred(
                repoID: repoID,
                supportsTools: inferredAssistantSupportsTools(for: repoID)
            ))
        }

        let approxRAMBytes: Int64 = {
            if let explicit = model.approxRAMBytes { return explicit }
            if role == .assistant { return inferredAssistantRAMBytes(for: repoID) }
            if let engine = voiceEngine(for: model) {
                switch engine {
                case .appleSystem: return 0
                case .kittenTTS:
                    return repoID.lowercased().contains("mini") ? 700_000_000 : 250_000_000
                case .kokoro:
                    return 400_000_000
                case .paradee:
                    return 60_000_000
                case .supertonic:
                    return 900_000_000
                }
            }
            return 0
        }()

        let contextWindowTokens: Int = {
            if let explicit = model.contextWindowTokens { return explicit }
            if role == .assistant { return inferredAssistantContextWindow(for: repoID) }
            return 0
        }()

        let assistantID: String = {
            if origin == .preset, let preset = AssistantModelCatalog.model(forID: model.id) {
                return preset.id
            }
            return assistantSelectionID(for: repoID, origin: origin)
        }()

        return LocalModelDescriptor(
            id: role == .assistant ? assistantID : repoID,
            repoID: repoID,
            displayName: model.displayName,
            subtitle: model.subtitle.isEmpty ? fallbackSubtitle(for: role, repoID: repoID, origin: origin) : model.subtitle,
            role: role,
            origin: origin,
            vendor: ModelVendor.infer(from: repoID, displayName: model.displayName),
            capabilities: caps,
            runtime: runtime,
            approxRAMBytes: approxRAMBytes,
            contextWindowTokens: contextWindowTokens,
            supportsTools: role == .assistant ? inferredAssistantSupportsTools(for: repoID) : false,
            voiceEngine: voiceEngine(for: model)
        )
    }

    static func customAssistantDescriptor(repoID: String,
                                          origin: LocalModelOrigin = .custom,
                                          storedID: String? = nil) -> LocalModelDescriptor {
        let basename = repoID.split(separator: "/").last.map(String.init) ?? repoID
        let selectionID = storedID ?? assistantSelectionID(for: repoID, origin: origin)
        var capabilities: Set<ModelCapability> = supportsThinking(repoID: repoID) ? [.thinking] : []
        if supportsVision(repoID: repoID) {
            capabilities.insert(.vision)
        }
        return LocalModelDescriptor(
            id: selectionID,
            repoID: repoID,
            displayName: basename,
            subtitle: fallbackSubtitle(for: .assistant, repoID: repoID, origin: origin),
            role: .assistant,
            origin: origin,
            vendor: ModelVendor.infer(from: repoID, displayName: basename),
            capabilities: capabilities,
            runtime: inferredRuntime(forRepoID: repoID),
            approxRAMBytes: inferredAssistantRAMBytes(for: repoID),
            contextWindowTokens: inferredAssistantContextWindow(for: repoID),
            supportsTools: inferredAssistantSupportsTools(for: repoID),
            voiceEngine: nil
        )
    }

    private static func fallbackSubtitle(for role: LocalModelRole,
                                         repoID: String,
                                         origin: LocalModelOrigin) -> String {
        switch role {
        case .assistant:
            switch origin {
            case .imported:  return "local · imported"
            case .downloaded:return "ready · on device"
            case .custom:    return "custom · \(repoID)"
            case .preset:    return repoID
            case .system:    return "built in"
            case .bundled:   return "bundled"
            }
        case .vision, .voice, .image:
            return repoID
        }
    }

    private static func inferredAssistantRAMBytes(for repoID: String) -> Int64 {
        if let params = OnDeviceCompatibility.paramCount(repoID: repoID) {
            return OnDeviceCompatibility.estimatedFootprint(
                params: params,
                tags: [],
                repoID: repoID
            )
        }
        return 0
    }

    private static func inferredAssistantContextWindow(for repoID: String) -> Int {
        let lower = repoID.lowercased()
        if lower.contains("qwen4") || lower.contains("qwen-4") || lower.contains("qwen3")
            || lower.contains("minicpm5") || lower.contains("minicpm-5") {
            return 32768
        }
        if lower.contains("qwen2.5") || lower.contains("llama-3") || lower.contains("phi-3.5") {
            return 8192
        }
        if lower.contains("gemma-2") { return 4096 }
        return 4096
    }

    private static func inferredAssistantSupportsTools(for repoID: String) -> Bool {
        let lower = repoID.lowercased()
        return [
            "qwen", "minicpm", "llama", "gemma", "mistral", "ministral",
            "smollm", "deepseek", "phi", "lfm3"
        ].contains(where: { lower.contains($0) })
    }

    private static func supportsThinking(repoID: String) -> Bool {
        let lower = repoID.lowercased()
        if lower.contains("lfm3-audio")
            || lower.contains("lfm3-omni")
            || lower.contains("instruct-2507") {
            return false
        }
        return lower.contains("qwen4")
            || lower.contains("qwen-4")
            || lower.contains("qwen3")
            || lower.contains("minicpm5")
            || lower.contains("minicpm-5")
            || lower.contains("bonsai")
            || lower.contains("ornith")
            || lower.contains("lfm3")
            || lower.contains("smollm3")
            || lower.contains("thinking")
            || lower.contains("deepseek-r1")
            || lower.contains("phi-4")
    }
}

// MARK: - KnownGatedRepos
//
// Hardcoded list of HF org/repo patterns known to require auth.
// Surface these with the .gated capability up-front so the user
// knows they need a token BEFORE tapping download. Falls back to
// a 401/403 probe at download time for anything not on this list
// (see HFModelDownloadManager).

// MARK: - ModelFamily
//
// Family grouping — multiple catalog entries that share a base
// model (different quantizations / sizes / variants) collapse to
// one row in the catalog UI ("Qwen 3 VL · 2 models"). The family
// id is derived from the repo basename, stripping size/quant
// suffixes so siblings hash to the same key.

enum ModelFamily {

    /// Returns a stable family identifier for `repoID`, used for
    /// grouping in catalog UI. Multiple repos collapse to the same
    /// family when they're variants (Qwen3-VL-2B-Instruct-4bit and
    /// Qwen3-VL-4B-Instruct-4bit both → "qwen3-vl").
    ///
    /// Conservative: when the basename doesn't match any known
    /// pattern, falls back to the basename itself, so unknown repos
    /// get a one-model family by default. The Catalog UI degrades
    /// gracefully to showing them as standalone rows.
    static func inferID(from repoID: String) -> String {
        let basename = repoID.split(separator: "/").last.map(String.init) ?? repoID
        let lower = basename.lowercased()

        // Order matters — longer prefixes first so "qwen3-vl" doesn't
        // get absorbed into "qwen3".
        let patterns: [(needle: String, family: String)] = [
            ("bonsai",         "bonsai"),
            ("lfm3-vl",         "lfm3-vl"),
            ("lfm3",            "lfm3"),
            ("minicpm5",        "minicpm5"),
            ("minicpm-5",       "minicpm5"),
            ("qwen4",           "qwen4"),
            ("qwen-4",          "qwen4"),
            ("qwen3-vl",        "qwen3-vl"),
            ("qwen2.5-vl",      "qwen2.5-vl"),
            ("qwen2-vl",        "qwen2-vl"),
            ("qwen3",           "qwen3"),
            ("qwen2.5-coder",   "qwen2.5-coder"),
            ("qwen2.5",         "qwen2.5"),
            ("qwen2",           "qwen2"),
            ("smolvlm2",        "smolvlm2"),
            ("smolvlm",         "smolvlm"),
            ("smollm3",         "smollm3"),
            ("smollm2",         "smollm2"),
            ("smollm",          "smollm"),
            ("gemma-3n",        "gemma-3n"),
            ("gemma-3",         "gemma-3"),
            ("gemma-2",         "gemma-2"),
            ("gemma",           "gemma"),
            ("ministral",       "ministral"),
            ("mistral",         "mistral"),
            ("llama-3.2",       "llama-3.2"),
            ("llama-3.1",       "llama-3.1"),
            ("llama-3",         "llama-3"),
            ("llama",           "llama"),
            ("phi-4",           "phi-4"),
            ("phi-3.5",         "phi-3.5"),
            ("phi-3",           "phi-3"),
            ("granite-vision",  "granite-vision"),
            ("granite",         "granite"),
            ("fastvlm",         "fastvlm"),
            ("paligemma",       "paligemma"),
        ]
        for (needle, family) in patterns where lower.contains(needle) {
            return family
        }
        return lower
    }

    /// Human-readable display name for a family id. Title-cased and
    /// space-separated for the catalog row header ("Qwen 3 VL").
    static func displayName(forID id: String) -> String {
        let map: [String: String] = [
            "bonsai":          "Bonsai",
            "lfm3-vl":         "LFM3 VL",
            "lfm3":            "LFM3",
            "minicpm5":        "MiniCPM 5",
            "qwen4":           "Qwen 4",
            "qwen3-vl":        "Qwen 3 VL",
            "qwen2.5-vl":      "Qwen 2.5 VL",
            "qwen2-vl":        "Qwen 2 VL",
            "qwen3":           "Qwen 3",
            "qwen2.5-coder":   "Qwen 2.5 Coder",
            "qwen2.5":         "Qwen 2.5",
            "qwen2":           "Qwen 2",
            "smolvlm2":        "SmolVLM 2",
            "smolvlm":         "SmolVLM",
            "smollm3":         "SmolLM 3",
            "smollm2":         "SmolLM 2",
            "smollm":          "SmolLM",
            "gemma-3n":        "Gemma 3n",
            "gemma-3":         "Gemma 3",
            "gemma-2":         "Gemma 2",
            "gemma":           "Gemma",
            "ministral":       "Ministral",
            "mistral":         "Mistral",
            "llama-3.2":       "Llama 3.2",
            "llama-3.1":       "Llama 3.1",
            "llama-3":         "Llama 3",
            "llama":           "Llama",
            "phi-4":           "Phi 4",
            "phi-3.5":         "Phi 3.5",
            "phi-3":           "Phi 3",
            "granite-vision":  "Granite Vision",
            "granite":         "Granite",
            "fastvlm":         "FastVLM",
            "paligemma":       "PaliGemma",
        ]
        if let known = map[id] { return known }
        // Fallback: title-case the id by splitting on '-' and '_'
        return id.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

enum KnownGatedRepos {
    /// Prefixes (case-insensitive) that mark a repo as gated. Use
    /// org-level prefixes where every model in the org is gated
    /// (e.g. "meta-llama/", "mistralai/"), or full repo IDs for
    /// per-model gating (Google's pattern).
    static let prefixes: [String] = [
        // Meta — all Llama 3.x weights require accepting a license
        "meta-llama/",
        // Mistral — Ministral series and 7B/Nemo lines all gated
        "mistralai/",
        // Google — Gemma releases on the official org are gated;
        // mlx-community/gemma-* mirrors are not.
        "google/gemma-",
        "google/paligemma-",
        // IBM Granite Vision — Apache 2 but still gated by org policy
        "ibm-granite/granite-vision-",
    ]

    static func isGated(repoID: String) -> Bool {
        let lower = repoID.lowercased()
        for p in prefixes where lower.hasPrefix(p.lowercased()) {
            return true
        }
        return false
    }
}

// MARK: - Installed model record

/// A locally-installed model discovered on disk — community downloads,
/// HF Search results, local imports, and catalog-preset downloads all
/// converge to this type. Unlike `DownloadableModel` (which represents
/// "what CAN be downloaded"), `InstalledModelRecord` represents "what
/// EXISTS locally and can be selected."
///
/// The registry (`InstalledModelRegistry`) is the single observable
/// source of truth consumed by every model picker.
struct InstalledModelRecord: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let repoID: String                // canonical "author/name"
    let displayName: String
    let localURL: URL
    let engine: ModelRuntime           // .mlx or .llamaCpp
    let capabilities: Set<ModelCapability>
    let architecture: String?          // from config.json "architectures"
    let quantization: String?          // e.g. "ternary", "4bit", "1bit"
    let parameterCount: Double?        // billions
    let installedAt: Date
    let validationState: ValidationState
    let downloadBytes: Int64

    enum ValidationState: Codable, Hashable, Sendable {
        case valid
        case missingConfig
        case missingTokenizer
        case missingWeights
        case incomplete
        case unsupportedArchitecture(String)
        case unknown(String)

        var isActivatable: Bool {
            if case .valid = self { return true }
            return false
        }

        var description: String {
            switch self {
            case .valid:                  return "Ready"
            case .missingConfig:          return "Missing config.json"
            case .missingTokenizer:       return "Missing tokenizer files"
            case .missingWeights:         return "Missing model weights"
            case .incomplete:             return "Download incomplete"
            case .unsupportedArchitecture(let a): return "Unsupported architecture: \(a)"
            case .unknown(let reason):    return reason
            }
        }
    }
}

// MARK: - Installed model registry

/// Single shared observable registry of every model installed on disk.
/// Every model picker observes this registry. Freshly-downloaded models
/// appear immediately — no relaunch, no screen-leave, no manual rescan.
@MainActor
final class InstalledModelRegistry: ObservableObject {
    static let shared = InstalledModelRegistry()

    @Published private(set) var records: [InstalledModelRecord] = []

    private let storageURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Registry", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.excludeFromBackup(dir)
        return dir.appendingPathComponent("installed-models.json")
    }()

    private init() {
        loadFromDisk()
    }

    // MARK: - CRUD

    func register(_ record: InstalledModelRecord) {
        let targetPath = record.localURL.standardizedFileURL.path
        if let existing = records.first(where: {
            $0.repoID.caseInsensitiveCompare(record.repoID) == .orderedSame
        }),
           existing.localURL.standardizedFileURL.path == targetPath,
           existing.engine == record.engine,
           existing.validationState == record.validationState,
           existing.capabilities == record.capabilities,
           existing.displayName == record.displayName,
           existing.architecture == record.architecture,
           existing.quantization == record.quantization,
           existing.parameterCount == record.parameterCount,
           existing.downloadBytes == record.downloadBytes {
            return
        }
        // Upsert: replace any existing record with the same repoID.
        records.removeAll { $0.repoID.caseInsensitiveCompare(record.repoID) == .orderedSame }
        records.append(record)
        saveToDisk()
        Diagnostics.shared.breadcrumb(
            "installed record created · repoID=\(record.repoID) · engine=\(record.engine) · validation=\(record.validationState)",
            category: "registry"
        )
    }

    func remove(repoID: String) {
        records.removeAll { $0.repoID.caseInsensitiveCompare(repoID) == .orderedSame }
        saveToDisk()
    }

    /// Drops every record and persists the empty registry. Used by the
    /// full-data wipe so deleted models cannot be re-listed from memory.
    func removeAll() {
        records.removeAll()
        saveToDisk()
    }

    func record(forRepoID repoID: String) -> InstalledModelRecord? {
        records.first { $0.repoID.caseInsensitiveCompare(repoID) == .orderedSame }
    }

    /// Re-scans known disk locations and rebuilds the registry.
    /// Does NOT delete existing records that still validate — it's a
    /// reconciliation, not a wipe-and-rebuild.
    func reconcileWithDisk() {
        let recovered = records.compactMap { Self.reanchoredRecord($0) }
        let existingByRepo = Dictionary(grouping: recovered, by: { $0.repoID.lowercased() })
        var updated = recovered

        // 1. Rescan LLMModels directory (catalog presets)
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let llmRoot = docs.appendingPathComponent("LLMModels")
        reconcileDirectory(llmRoot, existing: existingByRepo, into: &updated, fm: fm)

        // 2. Rescan HFModels directory (custom downloads)
        let hfRoot = docs.appendingPathComponent("HFModels")
        reconcileDirectory(hfRoot, existing: existingByRepo, into: &updated, fm: fm)

        // 2b. Rescan GGUFModels directory (manual GGUF folders)
        let ggufRoot = docs.appendingPathComponent("GGUFModels")
        reconcileDirectory(ggufRoot, existing: existingByRepo, into: &updated, fm: fm)

        // 3. Drop records whose files or weights are gone — a model deleted
        //    from disk (app delete, Files app, or an iCloud/Quick Start phone
        //    restore that recreates empty directories without backup-excluded
        //    weight files) must not survive as a ghost entry.
        updated.removeAll { record in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: record.localURL.path, isDirectory: &isDir),
                  isDir.boolValue else { return true }
            return !Self.hasModelWeights(in: record.localURL, engine: record.engine)
        }

        records = updated
        saveToDisk()
        Diagnostics.shared.breadcrumb(
            "registry reconciled · count=\(records.count)",
            category: "registry"
        )
    }

    private func reconcileDirectory(
        _ root: URL, existing: [String: [InstalledModelRecord]],
        into updated: inout [InstalledModelRecord], fm: FileManager
    ) {
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        for entry in entries {
            let dir = root.appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }

            // Try to recover the repoID from the directory
            let sidecar = dir.appendingPathComponent(".repoID")
            guard let repoID = (try? String(contentsOf: sidecar, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !repoID.isEmpty else { continue }

            // Skip if already registered and directory still exists
            if let existingRecords = existing[repoID.lowercased()],
               existingRecords.contains(where: { $0.validationState == .valid }) {
                continue
            }

            // Validate and create a new record
            if let record = Self.validateDirectory(dir, repoID: repoID) {
                updated.removeAll { $0.repoID.caseInsensitiveCompare(repoID) == .orderedSame }
                updated.append(record)
            }
        }
    }

    /// Validates a model directory and returns an InstalledModelRecord.
    static func validateDirectory(_ dir: URL, repoID: String) -> InstalledModelRecord? {
        let fm = FileManager.default
        let configPath = dir.appendingPathComponent("config.json")

        // GGUF models embed their tokenizer and metadata, so a standalone
        // text `.gguf` or a complete GGUF VLM pair has NO config.json and NO
        // separate tokenizer.json. The old "must have config.json" guard below
        // rejected every GGUF the user copied/imported into HFModels — the
        // model showed as ready in the catalog (center.models) but never
        // registered in the installed registry, so the conversation picker
        // (which reads the registry as its source of truth) treated it as not
        // installed and told the user to "download model first". Detect the
        // GGUF shape up front so these self-describing bundles are admitted.
        let isGGUF = LocalModelFileValidator.hasValidGGUFTextModel(in: dir)
            || LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir)
        let engine: ModelRuntime = isGGUF ? .llamaCpp : .mlx

        guard isGGUF || fm.fileExists(atPath: configPath.path) else {
            return nil  // Not a valid MLX (config.json) or GGUF model directory
        }

        // Read config for architecture info
        var arch: String? = nil
        var quant: String? = nil
        if let data = try? Data(contentsOf: configPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            arch = (json["architectures"] as? [String])?.first
            quant = json["quantization"] as? String
                ?? json["quant_method"] as? String
                ?? inferQuantization(fromRepoID: repoID)
        } else if isGGUF {
            quant = inferQuantization(fromRepoID: repoID)
        }

        // Detect capabilities
        var capabilities = Set<ModelCapability>()
        capabilities.insert(.recommended) // Mark as user-selected since they downloaded it
        if repoID.lowercased().contains("coder") || (arch?.lowercased().contains("coder") ?? false) {
            capabilities.insert(.coder)
        }
        if LocalModelRegistry.supportsVision(repoID: repoID, directory: dir) {
            capabilities.insert(.vision)
        }

        // Validate required files
        let validation: InstalledModelRecord.ValidationState
        let hasTokenizer = fm.fileExists(atPath: dir.appendingPathComponent("tokenizer.json").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("tokenizer_config.json").path)
        let hasWeights = Self.hasModelWeights(in: dir, engine: engine)

        if isGGUF {
            // GGUF embeds its tokenizer, so only the weights need to be
            // present. `isGGUF` already validated the magic bytes / pair
            // completeness, so a bundle that reaches here is complete.
            validation = hasWeights ? .valid : .missingWeights
        } else {
            // Reject custom-runtime repos (e.g. `requires_runtime`) and verify
            // sharded safetensors via `LocalModelFileValidator` so a partially
            // downloaded repo with only `model.safetensors.index.json` never
            // flips to `.valid`.
            let hasCustomRuntime = HFModelDownloadManager.customRuntimeModelType(in: dir) != nil
            let rootValid = !hasCustomRuntime && LocalModelFileValidator.validateModelRoot(dir).isSupported
            switch (hasTokenizer, hasWeights && rootValid) {
            case (false, _):     validation = .missingTokenizer
            case (_, false):     validation = .missingWeights
            case (true, true):   validation = .valid
            }
        }

        let displayName = repoID.split(separator: "/").last
            .map(String.init) ?? repoID

        return InstalledModelRecord(
            id: UUID(),
            repoID: repoID,
            displayName: displayName,
            localURL: dir,
            engine: engine,
            capabilities: capabilities,
            architecture: arch,
            quantization: quant,
            parameterCount: nil,
            installedAt: Date(),
            validationState: validation,
            downloadBytes: (try? fm.allocatedSizeOfDirectory(at: dir)) ?? 0
        )
    }

    private static func hasModelWeights(in dir: URL, engine: ModelRuntime) -> Bool {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        switch engine {
        case .mlx:
            // When `model.safetensors.index.json` is present, require EVERY
            // referenced shard to exist and be non-empty; otherwise accept any
            // non-empty `.safetensors` file.
            let indexURL = dir.appendingPathComponent("model.safetensors.index.json")
            if fm.fileExists(atPath: indexURL.path),
               let data = try? Data(contentsOf: indexURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let weightMap = json["weight_map"] as? [String: String] {
                let shards = Set(weightMap.values)
                return !shards.isEmpty && shards.allSatisfy { shard in
                    let url = dir.appendingPathComponent(shard)
                    let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                    return size > 0
                }
            }
            return names.contains { name in
                guard name.hasSuffix(".safetensors") else { return false }
                let size = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path)[.size] as? NSNumber)?.int64Value ?? 0
                return size > 0
            }
        case .coreAI: return false
        case .llamaCpp:
            return LocalModelFileValidator.hasValidGGUFTextModel(in: dir)
                || LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir)
        }
    }

    private static func inferQuantization(fromRepoID repoID: String) -> String? {
        let lower = repoID.lowercased()
        if lower.contains("4bit") || (lower.contains("-4b") == false && lower.hasSuffix("4b")) { return "4bit" }
        if lower.contains("8bit") { return "8bit" }
        if lower.contains("ternary") { return "ternary" }
        if lower.contains("1bit") { return "1bit" }
        if lower.contains("int8") { return "int8" }
        return nil
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([InstalledModelRecord].self, from: data) else {
            return
        }
        records = decoded.compactMap { Self.reanchoredRecord($0) }
    }

    /// Never pass a previous container URL to a downloader. Revalidate the
    /// current copy and retain the installation identity during recovery.
    static func reanchoredRecord(
        _ record: InstalledModelRecord, roots: [URL] = ModelStoragePaths.modelRoots
    ) -> InstalledModelRecord? {
        guard let directory = ModelStoragePaths.recoveredModelDirectory(for: record.localURL, roots: roots) else {
            return nil
        }
        let sidecar = directory.appendingPathComponent(".repoID")
        if FileManager.default.fileExists(atPath: sidecar.path) {
            guard let repoID = try? String(contentsOf: sidecar, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  repoID.caseInsensitiveCompare(record.repoID) == .orderedSame else { return nil }
        }
        guard let validated = validateDirectory(directory, repoID: record.repoID) else { return nil }
        return InstalledModelRecord(
            id: record.id, repoID: record.repoID, displayName: record.displayName,
            localURL: directory, engine: validated.engine, capabilities: validated.capabilities,
            architecture: validated.architecture, quantization: validated.quantization,
            parameterCount: record.parameterCount, installedAt: record.installedAt,
            validationState: validated.validationState, downloadBytes: validated.downloadBytes
        )
    }

    private func saveToDisk() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.excludeFromBackup(dir)
        try? data.write(to: storageURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        FileManager.excludeFromBackup(storageURL)
    }
}
