import Foundation

// MARK: - GuidanceCatalog
// Central, pure-data catalog powering the searchable User Guide, per-screen
// Quick-Help sheets, inline tips, and the Home getting-started checklist.

enum GuidanceTopic: String, CaseIterable, Identifiable, Hashable {
    case gettingStarted
    case assistant
    case lens
    case voice
    case models
    case imageGeneration
    case localAPI
    case macBridge
    case safety

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gettingStarted:  return "Start"
        case .assistant:       return "Assistant"
        case .lens:            return "Lens"
        case .voice:           return "Voice"
        case .models:          return "Models"
        case .imageGeneration: return "Images"
        case .localAPI:        return "Local API"
        case .macBridge:       return "Mac Bridge"
        case .safety:          return "Privacy & Safety"
        }
    }

    var systemImage: String {
        switch self {
        case .gettingStarted:  return "sparkles"
        case .assistant:       return "brain"
        case .lens:            return "camera.viewfinder"
        case .voice:           return "waveform"
        case .models:          return "cube.box"
        case .imageGeneration: return "wand.and.stars"
        case .localAPI:        return "server.rack"
        case .macBridge:       return "desktopcomputer"
        case .safety:          return "lock.shield"
        }
    }
}

struct GuidancePoint: Identifiable, Hashable {
    let id: String
    let title: String
    let detail: String
    let systemImage: String
}

struct GuidanceArticle: Identifiable, Hashable {
    let id: String
    let topic: GuidanceTopic
    let eyebrow: String
    let title: String
    let summary: String
    let imageNames: [String]
    let points: [GuidancePoint]
    let note: String?
    let searchKeywords: String
}

enum QuickHelpScreen: String, CaseIterable, Identifiable, Hashable {
    case assistant
    case lens
    case voice
    case models
    case imageGeneration
    case localAPI
    case macBridge

    var id: String { rawValue }

    var topic: GuidanceTopic {
        switch self {
        case .assistant:       return .assistant
        case .lens:            return .lens
        case .voice:           return .voice
        case .models:          return .models
        case .imageGeneration: return .imageGeneration
        case .localAPI:        return .localAPI
        case .macBridge:       return .macBridge
        }
    }
}

struct QuickHelpContent: Hashable {
    let screen: QuickHelpScreen
    let title: String
    let overview: String
    let steps: [GuidancePoint]
    let goodToKnow: String
}

struct InlineTipContent: Hashable {
    let tipID: TipsManager.TipID
    let screen: QuickHelpScreen
    let systemImage: String
    let title: String
    let message: String
}

// MARK: - Home Checklist Snapshot

struct GettingStartedStep: Identifiable, Hashable {
    enum Action: String, Hashable {
        case openModels
        case newChat
        case openLens
        case openGuide
    }

    let id: String
    let title: String
    let detail: String
    let systemImage: String
    let isComplete: Bool
    let action: Action
}

struct GettingStartedProgress: Hashable {
    let steps: [GettingStartedStep]

    var completedCount: Int { steps.filter(\.isComplete).count }
    var totalCount: Int { steps.count }
    var isAllComplete: Bool { !steps.isEmpty && completedCount == totalCount }
    var fraction: Double {
        guard totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(totalCount)
    }

    static func evaluate(
        hasAssistantModel: Bool,
        hasConversation: Bool,
        hasVisitedLensOrVoice: Bool,
        hasOpenedGuide: Bool
    ) -> GettingStartedProgress {
        GettingStartedProgress(steps: [
            GettingStartedStep(
                id: "model",
                title: "Download a starter model",
                detail: "Pick an Assistant model that fits your device memory.",
                systemImage: "arrow.down.circle",
                isComplete: hasAssistantModel,
                action: .openModels
            ),
            GettingStartedStep(
                id: "chat",
                title: "Start your first chat",
                detail: "Ask a question, attach a file, or try a code prompt.",
                systemImage: "message",
                isComplete: hasConversation,
                action: .newChat
            ),
            GettingStartedStep(
                id: "multimodal",
                title: "Try Lens or Voice",
                detail: "Scan code with the camera or talk hands-free.",
                systemImage: "camera.viewfinder",
                isComplete: hasVisitedLensOrVoice,
                action: .openLens
            ),
            GettingStartedStep(
                id: "guide",
                title: "Browse the User Guide",
                detail: "See workflows for Knowledge Base, Local API, and Mac Bridge.",
                systemImage: "book.closed",
                isComplete: hasOpenedGuide,
                action: .openGuide
            ),
        ])
    }
}

// MARK: - Catalog Content

enum GuidanceCatalog {

    static let articles: [GuidanceArticle] = [
        GuidanceArticle(
            id: "start",
            topic: .gettingStarted,
            eyebrow: "GETTING STARTED",
            title: "How the workspace fits together",
            summary: "Five tabs cover daily workflows, while Home links to Settings, Image Generation, and the Local API Server.",
            imageNames: [],
            points: [
                GuidancePoint(
                    id: "start.models",
                    title: "Pick a model first",
                    detail: "Open Models -> Catalog to download a language, vision, voice, or image model sized for your device.",
                    systemImage: "cube.box"
                ),
                GuidancePoint(
                    id: "start.tabs",
                    title: "Switch modes anytime",
                    detail: "Use Assistant for text and code, Lens for camera vision and OCR, and Voice for hands-free chat.",
                    systemImage: "square.grid.2x2"
                ),
                GuidancePoint(
                    id: "start.memory",
                    title: "Automatic memory handoff",
                    detail: "Only one heavy model stays loaded in RAM at a time so switching tabs stays fast and avoids crashes.",
                    systemImage: "memorychip"
                ),
            ],
            note: "You can re-open onboarding or restore dismissed tips anytime in Settings -> Appearance & Language.",
            searchKeywords: "start overview tabs navigation first run onboarding setup beginner how to"
        ),
        GuidanceArticle(
            id: "assistant",
            topic: .assistant,
            eyebrow: "ASSISTANT",
            title: "Local chat & power tools",
            summary: "Chat with on-device language models, attach files or photos, ground answers in your documents, and fine-tune replies.",
            imageNames: ["img_assistant"],
            points: [
                GuidancePoint(
                    id: "assistant.picker",
                    title: "Switch models from the top bar",
                    detail: "Tap the model pill at the top to switch installed models or inspect runtime memory and thermal status.",
                    systemImage: "cpu"
                ),
                GuidancePoint(
                    id: "assistant.attachments",
                    title: "Files, photos & Knowledge Base",
                    detail: "Attach photos or documents directly in the composer, or index local folders in Knowledge Base for grounded answers.",
                    systemImage: "paperclip"
                ),
                GuidancePoint(
                    id: "assistant.tools",
                    title: "Personas, snippets & web search",
                    detail: "Open the More menu for Personas, Snippets, Macros, Compare, Benchmark, and optional approval-gated Web Search.",
                    systemImage: "ellipsis.circle"
                ),
                GuidancePoint(
                    id: "assistant.cards",
                    title: "Cards in answers",
                    detail: "Ask with a card keyword — table, chart, graph, diagram, flowchart, checklist, timeline, compare, pros/cons — and the reply draws a native card (charts, node-and-edge diagrams, tickable checklists, tappable choices). Plain Markdown tables become cards automatically. Slash commands — /diagram /graph /table /chart /flowchart /mindmap /timeline /checklist /compare /steps — force one deterministically.",
                    systemImage: "tablecells"
                ),
                GuidancePoint(
                    id: "assistant.mac",
                    title: "Send commands to a paired Mac",
                    detail: "Prefix a message with /mac when paired with a Mac to run approved desktop agent tools.",
                    systemImage: "desktopcomputer"
                ),
            ],
            note: "Local inference never silently falls back to the cloud. Web Search and Apple Private Cloud only run when you explicitly choose them.",
            searchKeywords: "chat llm qwen llama attachments pdf photos rag knowledge base personas snippets macros compare benchmark sampling temperature web search /mac history cards table chart diagram flowchart checklist timeline graphs tablo grafik"
        ),
        GuidanceArticle(
            id: "lens",
            topic: .lens,
            eyebrow: "CAMERA & LENS",
            title: "Code scanning & live vision",
            summary: "Point the camera at code, screens, whiteboards, or everyday objects using built-in OCR or a local vision model.",
            imageNames: ["img_lens"],
            points: [
                GuidancePoint(
                    id: "lens.code",
                    title: "Code Mode (built-in OCR)",
                    detail: "Frame code on a screen and tap the shutter to capture high-fidelity text and send it to your assistant model.",
                    systemImage: "chevron.left.forwardslash.chevron.right"
                ),
                GuidancePoint(
                    id: "lens.visual",
                    title: "Visual Mode (VLM)",
                    detail: "Switch to Visual Mode in the top menu or More menu to describe scenes, diagrams, or imported photos with a vision model.",
                    systemImage: "eye"
                ),
                GuidancePoint(
                    id: "lens.live",
                    title: "Live mode & read-aloud",
                    detail: "Toggle Live mode in Visual Mode for continuous captions, or enable Read-Aloud and Document Scanner in the More menu.",
                    systemImage: "livephoto"
                ),
            ],
            note: "Code Mode works immediately with built-in text recognition. Visual Mode requires a downloaded vision model.",
            searchKeywords: "camera viewfinder ocr code mode visual vlm live mode captions document scanner photo gallery presets read aloud"
        ),
        GuidanceArticle(
            id: "voice",
            topic: .voice,
            eyebrow: "VOICE ASSISTANT",
            title: "Voices & hands-free conversation",
            summary: "Browse on-device speech voices, choose a neural speech engine, and launch a live voice conversation loop.",
            imageNames: ["img_voice"],
            points: [
                GuidancePoint(
                    id: "voice.engines",
                    title: "Choose a speech engine",
                    detail: "Switch between Apple System voices and local neural engines like KittenTTS or Kokoro from the engine selector.",
                    systemImage: "slider.horizontal.3"
                ),
                GuidancePoint(
                    id: "voice.preview",
                    title: "Preview and filter voices",
                    detail: "Filter by English or Multilingual and tap Play on any voice row to audition it before starting a conversation.",
                    systemImage: "play.circle"
                ),
                GuidancePoint(
                    id: "voice.live",
                    title: "Hands-free conversation loop",
                    detail: "Tap Start a voice conversation to speak naturally with voice activity detection and synchronized listening and playback.",
                    systemImage: "waveform"
                ),
            ],
            note: "Voice mode automatically releases the camera vision model so speech and chat models have enough memory.",
            searchKeywords: "speech tts stt whisper kittentts kokoro vad microphone hands free conversation audio orb"
        ),
        GuidanceArticle(
            id: "models",
            topic: .models,
            eyebrow: "MODEL MANAGEMENT",
            title: "Finding, importing & managing models",
            summary: "Installed shows what is on this device. Catalog lists the newest models first and searches Hugging Face.",
            imageNames: [],
            points: [
                GuidancePoint(
                    id: "models.split",
                    title: "Installed vs. Catalog",
                    detail: "Use Installed to load, configure, export, or delete installed models. Switch to Catalog to search online catalogs.",
                    systemImage: "square.stack.3d.up"
                ),
                GuidancePoint(
                    id: "models.fit",
                    title: "Check memory fit badges",
                    detail: "Each model shows its download size and memory fit for your device tier before you download it.",
                    systemImage: "gauge.with.dots.needle.bottom.50percent"
                ),
                GuidancePoint(
                    id: "models.tools",
                    title: "Import, cleanup & guided setup",
                    detail: "Use Import for local GGUF/MLX folders, or open the More menu for Downloads, Storage Cleanup, and Guided Model Setup.",
                    systemImage: "internaldrive"
                ),
            ],
            note: "Enable Edge / developer mode in the Models More menu only if you want to test tight-fit models near your device's RAM ceiling.",
            searchKeywords: "download hugging face gguf mlx coreml import export storage cleanup disk space memory ram fit edge mode guided setup"
        ),
        GuidanceArticle(
            id: "images",
            topic: .imageGeneration,
            eyebrow: "IMAGE GENERATION",
            title: "Private on-device artwork",
            summary: "Generate images locally with Stable Diffusion models tuned to stay within iOS memory limits.",
            imageNames: ["img_prompting", "img_generation"],
            points: [
                GuidancePoint(
                    id: "images.profiles",
                    title: "Select a diffusion model",
                    detail: "Tap the selected model card to download or switch image models like SDXL-Turbo or DreamShaper.",
                    systemImage: "photo.stack"
                ),
                GuidancePoint(
                    id: "images.tuning",
                    title: "Prompts & step counts",
                    detail: "Fast turbo models only need 1–4 steps. Expand advanced controls to adjust steps or add a negative prompt.",
                    systemImage: "slider.horizontal.3"
                ),
                GuidancePoint(
                    id: "images.safety",
                    title: "Local checks & parental PIN",
                    detail: "Prompts and images are checked locally, and you can lock Image Generation behind a parental PIN.",
                    systemImage: "checkmark.shield"
                ),
            ],
            note: "Image generation temporarily unloads other models to maximize GPU memory.",
            searchKeywords: "diffusion stable diffusion sdxl turbo dreamshaper negative prompt steps artwork parental controls pin"
        ),
        GuidanceArticle(
            id: "local_api",
            topic: .localAPI,
            eyebrow: "DEVELOPER TOOLS",
            title: "Local API Server for LAN tools",
            summary: "Expose your on-device model over encrypted HTTPS to coding editors, CLI tools, or scripts on your trusted Wi-Fi network.",
            imageNames: [],
            points: [
                GuidancePoint(
                    id: "api.routes",
                    title: "Compatible API formats",
                    detail: "Supports OpenAI (/v1/chat/completions, /v1/responses, /v1/embeddings), Anthropic (/v1/messages), and Ollama (/api/*) routes.",
                    systemImage: "network"
                ),
                GuidancePoint(
                    id: "api.auth",
                    title: "Bearer token & TLS pinning",
                    detail: "Every request requires the generated bearer API key. Copy ready-to-run client snippets from Quick Start.",
                    systemImage: "key.fill"
                ),
                GuidancePoint(
                    id: "api.foreground",
                    title: "Foreground-only lifecycle",
                    detail: "Start the server manually when needed. iOS stops the listener automatically when the app moves to the background.",
                    systemImage: "bolt.shield"
                ),
            ],
            note: "Load an assistant model before sending requests, and use the server only on networks you trust.",
            searchKeywords: "api server openai anthropic ollama curl lan wifi https tls bearer token key port developer endpoints embeddings"
        ),
        GuidanceArticle(
            id: "mac_bridge",
            topic: .macBridge,
            eyebrow: "DESKTOP COUPLING",
            title: "Mac Bridge pairing & agent tools",
            summary: "Pair with your Mac over local Wi-Fi by scanning a QR code to share inference and run approval-gated desktop tools.",
            imageNames: ["img_mac_bridge"],
            points: [
                GuidancePoint(
                    id: "mac.qr",
                    title: "Encrypted QR pairing",
                    detail: "Tap Scan Mac QR, verify the certificate fingerprint shown in the confirmation alert, and pair securely.",
                    systemImage: "qrcode.viewfinder"
                ),
                GuidancePoint(
                    id: "mac.routing",
                    title: "Offload inference or inspect Mac",
                    detail: "Keep a model loaded on your device so your Mac can forward requests, or use /mac in Assistant to reach desktop tools.",
                    systemImage: "arrow.left.arrow.right"
                ),
                GuidancePoint(
                    id: "mac.approvals",
                    title: "Explicit risk approvals",
                    detail: "Paired agent actions check protocol versions and require approval according to their risk level. Revoke any Mac anytime.",
                    systemImage: "hand.raised"
                ),
            ],
            note: "Both devices must be on the same local network, and pairing tokens can be forgotten individually or all at once.",
            searchKeywords: "mac bridge qr scan pairing desktop remote argent agent tool risk approval fingerprint revoke"
        ),
        GuidanceArticle(
            id: "safety",
            topic: .safety,
            eyebrow: "PRIVACY & SAFETY",
            title: "On-device privacy, RAM & thermals",
            summary: "Built to keep your data local and protect your hardware from overheating or sudden out-of-memory kills.",
            imageNames: [],
            points: [
                GuidancePoint(
                    id: "safety.privacy",
                    title: "Private by default",
                    detail: "Downloaded models run locally with no account or telemetry. Network features like downloads or Web Search are always opt-in.",
                    systemImage: "lock.fill"
                ),
                GuidancePoint(
                    id: "safety.thermal",
                    title: "Thermal & battery guards",
                    detail: "If your device warms up, Live Lens slows down or pauses heavy work to let hardware cool safely.",
                    systemImage: "thermometer.medium"
                ),
                GuidancePoint(
                    id: "safety.diagnostics",
                    title: "Status & recovery tools",
                    detail: "Check live memory and thermal readings in Settings -> Advanced & Diagnostics, or free space in Models -> Storage.",
                    systemImage: "stethoscope"
                ),
            ],
            note: "Thermal and memory refusals are intentional safeguards, not broken models—switching to a smaller model usually resolves tight memory.",
            searchKeywords: "privacy offline thermal heat memory jetsam crash safety diagnostics cloud sync reset data"
        ),
    ]

    static func quickHelp(for screen: QuickHelpScreen) -> QuickHelpContent {
        switch screen {
        case .assistant:
            return QuickHelpContent(
                screen: .assistant,
                title: "Assistant Quick Guide",
                overview: "Chat privately with your active language model and expand capabilities with attachments, personas, and local tools.",
                steps: [
                    GuidancePoint(
                        id: "qh.assistant.model",
                        title: "Tap the top model pill",
                        detail: "Switch models quickly or open runtime details to inspect RAM and thermal state.",
                        systemImage: "cpu"
                    ),
                    GuidancePoint(
                        id: "qh.assistant.attach",
                        title: "Attach photos, files, or docs",
                        detail: "Use the composer controls to add context, or index folders in Settings -> Knowledge Base.",
                        systemImage: "paperclip"
                    ),
                    GuidancePoint(
                        id: "qh.assistant.cards",
                        title: "Ask for tables, charts & diagrams",
                        detail: "Name a card and the answer draws it natively: table, chart, graph, diagram, flowchart, checklist, timeline, compare, pros, cons. Turkish keywords work too: tablo, grafik, diyagram, akis, karsilastirma. Or start with a slash command — /diagram, /graph, /table, /chart, /flowchart, /mindmap, /timeline, /checklist, /compare, /steps — for a guaranteed card.",
                        systemImage: "tablecells"
                    ),
                    GuidancePoint(
                        id: "qh.assistant.more",
                        title: "Open More (⋯) for power tools",
                        detail: "Find Personas, Web Tool settings, Search messages, Compare, Benchmark, and Mac bridge status.",
                        systemImage: "ellipsis.circle"
                    ),
                ],
                goodToKnow: "Long-press any message to copy, edit & resend, or regenerate the last reply."
            )
        case .lens:
            return QuickHelpContent(
                screen: .lens,
                title: "Lens Quick Guide",
                overview: "Switch between fast built-in code OCR and full visual understanding right from the viewfinder.",
                steps: [
                    GuidancePoint(
                        id: "qh.lens.top",
                        title: "Pick a vision model at the top",
                        detail: "Tap the top strip to switch between built-in Text Recognition and installed vision models.",
                        systemImage: "eye"
                    ),
                    GuidancePoint(
                        id: "qh.lens.mode",
                        title: "Code Mode vs. Visual Mode",
                        detail: "Open the More (⋯) menu to toggle Code Mode (screen OCR + review) or Visual Mode (describe anything).",
                        systemImage: "camera.viewfinder"
                    ),
                    GuidancePoint(
                        id: "qh.lens.live",
                        title: "Live mode, Scanner & Gallery",
                        detail: "Use the Live button for continuous descriptions, or open More (⋯) for Document Scan, History, and Read-Aloud.",
                        systemImage: "livephoto"
                    ),
                ],
                goodToKnow: "Tap anywhere on the preview to focus and pinch to zoom. Switching away from Lens stops the camera automatically."
            )
        case .voice:
            return QuickHelpContent(
                screen: .voice,
                title: "Voice Quick Guide",
                overview: "Pick a local speech engine and voice, then jump into a hands-free conversation with your assistant.",
                steps: [
                    GuidancePoint(
                        id: "qh.voice.engine",
                        title: "Select a voice engine",
                        detail: "Tap the engine row to switch between Apple System voices and local neural engines (KittenTTS, Kokoro).",
                        systemImage: "slider.horizontal.3"
                    ),
                    GuidancePoint(
                        id: "qh.voice.preview",
                        title: "Audition before chatting",
                        detail: "Filter by language and tap Play on any voice to hear a quick local preview.",
                        systemImage: "play.fill"
                    ),
                    GuidancePoint(
                        id: "qh.voice.chat",
                        title: "Start a live conversation",
                        detail: "Tap Start a voice conversation to speak hands-free with automatic voice detection.",
                        systemImage: "waveform"
                    ),
                ],
                goodToKnow: "Voice conversations use your active Assistant model for replies. Make sure an Assistant model is downloaded first."
            )
        case .models:
            return QuickHelpContent(
                screen: .models,
                title: "Models Quick Guide",
                overview: "Install, switch, and clean up language, vision, voice, and image models safely within your device's RAM.",
                steps: [
                    GuidancePoint(
                        id: "qh.models.tabs",
                        title: "Installed vs. Catalog",
                        detail: "Installed shows what is stored on your device. Switch to Catalog to browse curated models or search Hugging Face.",
                        systemImage: "square.stack.3d.up"
                    ),
                    GuidancePoint(
                        id: "qh.models.fit",
                        title: "Watch the memory fit badge",
                        detail: "Choose models marked as fitting comfortably for smooth performance without memory warnings.",
                        systemImage: "memorychip"
                    ),
                    GuidancePoint(
                        id: "qh.models.more",
                        title: "Guided Setup, Storage & Import",
                        detail: "Use Import for local model files, or open More (⋯) for Guided Model Setup, active Downloads, and Storage Cleanup.",
                        systemImage: "internaldrive"
                    ),
                ],
                goodToKnow: "Only one heavy runtime stays in RAM at a time—switching tabs automatically unloads inactive models to prevent crashes."
            )
        case .imageGeneration:
            return QuickHelpContent(
                screen: .imageGeneration,
                title: "Image Generation Quick Guide",
                overview: "Create artwork privately on your device with local diffusion models.",
                steps: [
                    GuidancePoint(
                        id: "qh.image.model",
                        title: "Choose a diffusion model",
                        detail: "Tap the model card at the top to download or switch between fast turbo and detailed models.",
                        systemImage: "wand.and.stars"
                    ),
                    GuidancePoint(
                        id: "qh.image.prompt",
                        title: "Describe your image clearly",
                        detail: "Include subject, style, and lighting. Open advanced options for step counts and negative prompts.",
                        systemImage: "text.bubble"
                    ),
                    GuidancePoint(
                        id: "qh.image.share",
                        title: "Save or share locally",
                        detail: "Once generated, use the top-right Share button to save or export your image.",
                        systemImage: "square.and.arrow.up"
                    ),
                ],
                goodToKnow: "Turbo models usually look best in 1–4 steps. Local safety checks run automatically, and a parental PIN is optional."
            )
        case .localAPI:
            return QuickHelpContent(
                screen: .localAPI,
                title: "Local API Quick Guide",
                overview: "Connect desktop editors, scripts, or agent frameworks to your device over your local Wi-Fi.",
                steps: [
                    GuidancePoint(
                        id: "qh.api.start",
                        title: "Load a model & start the server",
                        detail: "Confirm an Assistant model is ready, then tap Start to open the HTTPS listener on your LAN.",
                        systemImage: "play.circle"
                    ),
                    GuidancePoint(
                        id: "qh.api.format",
                        title: "Pick your client format",
                        detail: "Choose OpenAI, Anthropic, or Ollama under Connection to get matching URLs and ready-to-copy snippets.",
                        systemImage: "curlybraces"
                    ),
                    GuidancePoint(
                        id: "qh.api.auth",
                        title: "Copy the bearer API key",
                        detail: "Send the key as a Bearer token and verify this device's TLS public-key pin on first connection.",
                        systemImage: "key.fill"
                    ),
                ],
                goodToKnow: "The server is opt-in and stops automatically when you switch apps or lock the screen."
            )
        case .macBridge:
            return QuickHelpContent(
                screen: .macBridge,
                title: "Mac Bridge Quick Guide",
                overview: "Pair with your Mac over local Wi-Fi to share inference and approve desktop agent tools from your phone.",
                steps: [
                    GuidancePoint(
                        id: "qh.mac.qr",
                        title: "Scan your Mac's QR code",
                        detail: "Tap Scan Mac QR and point the camera at the pairing code displayed on your Mac.",
                        systemImage: "qrcode.viewfinder"
                    ),
                    GuidancePoint(
                        id: "qh.mac.verify",
                        title: "Verify the certificate fingerprint",
                        detail: "Check that the Mac name and fingerprint match before tapping Pair.",
                        systemImage: "checkmark.shield"
                    ),
                    GuidancePoint(
                        id: "qh.mac.use",
                        title: "Use /mac in Assistant",
                        detail: "Once paired, type /mac in chat to send requests or use paired remote tools with explicit approvals.",
                        systemImage: "desktopcomputer"
                    ),
                ],
                goodToKnow: "Both devices must be on the same Wi-Fi network. You can revoke any paired Mac's token at any time."
            )
        }
    }

    static func inlineTip(for screen: QuickHelpScreen) -> InlineTipContent {
        switch screen {
        case .assistant:
            return InlineTipContent(
                tipID: .assistantTools,
                screen: .assistant,
                systemImage: "sparkles",
                title: "Tip: Power tools live in the top bar",
                message: "Tap the model pill to switch models, attach files in the composer, or open More (⋯) for Personas, Web Search, and /mac."
            )
        case .lens:
            return InlineTipContent(
                tipID: .lensModes,
                screen: .lens,
                systemImage: "camera.viewfinder",
                title: "Tip: Code Mode vs. Visual Mode",
                message: "Tap the top pill to pick OCR or a vision model, and open More (⋯) to switch modes, scan documents, or enable Read-Aloud."
            )
        case .voice:
            return InlineTipContent(
                tipID: .voiceEngines,
                screen: .voice,
                systemImage: "waveform",
                title: "Tip: Audition voices & switch engines",
                message: "Try Apple System or local neural engines below, preview any voice, then tap Start a voice conversation."
            )
        case .models:
            return InlineTipContent(
                tipID: .modelsResidency,
                screen: .models,
                systemImage: "memorychip",
                title: "Tip: Installed vs. Catalog",
                message: "Switch to Catalog to download new models. Only one heavy model stays in RAM at a time to keep your device smooth."
            )
        case .imageGeneration:
            return InlineTipContent(
                tipID: .imageGeneration,
                screen: .imageGeneration,
                systemImage: "wand.and.stars",
                title: "Tip: Fast models need fewer steps",
                message: "Tap the model card to switch diffusion profiles. Turbo models generate best in 1–4 steps."
            )
        case .localAPI:
            return InlineTipContent(
                tipID: .localAPIServer,
                screen: .localAPI,
                systemImage: "server.rack",
                title: "Tip: Foreground LAN server",
                message: "Pick OpenAI, Anthropic, or Ollama format below for copy-ready snippets. The server pauses when you leave the app."
            )
        case .macBridge:
            return InlineTipContent(
                tipID: .macBridge,
                screen: .macBridge,
                systemImage: "desktopcomputer",
                title: "Tip: Pair over local Wi-Fi",
                message: "Scan your Mac's QR code, confirm the fingerprint, and keep a model loaded here for desktop inference."
            )
        }
    }

    static func filteredArticles(topic: GuidanceTopic?, query: String) -> [GuidanceArticle] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let loc = LocalizationService.shared

        return articles.filter { article in
            if let topic, article.topic != topic {
                return false
            }
            guard !words.isEmpty else { return true }
            let rawParts = [
                article.eyebrow,
                article.title,
                article.summary,
                article.note ?? "",
                article.searchKeywords,
                article.topic.label,
            ] + article.points.flatMap { [$0.title, $0.detail] }
            let localizedParts = [
                loc.t(article.eyebrow),
                loc.t(article.title),
                loc.t(article.summary),
                article.note.map { loc.t($0) } ?? "",
                loc.t(article.topic.label),
            ] + article.points.flatMap { [loc.t($0.title), loc.t($0.detail)] }
            let haystack = (rawParts + localizedParts).joined(separator: " ")
            return words.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }
    }
}
