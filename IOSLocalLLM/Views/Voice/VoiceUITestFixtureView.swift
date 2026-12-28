import MCPCore
import SwiftUI

#if DEBUG

/// Deterministic Voice Mode surface for UI tests. Activated only when
/// `-voiceUITestMode` is present in launch arguments. Never used in Release.
struct VoiceUITestFixtureView: View {
    @State private var transcript = ProcessInfo.processInfo.environment["MOCK_TRANSCRIPT"]
        ?? "This is a deterministic assistant response used for Voice Mode UI tests. It is long enough to require scrolling when collapsed, and it includes several sentences so karaoke highlighting can advance."
    @State private var expanded = false
    @State private var followSpeech = true
    @State private var playbackTime: Double = 0
    @State private var phase: VoiceSessionPhase = .speaking
    @State private var level: Float = 0.35
    /// Real phrase + word timings for the mock transcript, in milliseconds.
    @State private var track = KaraokeCueTrack.empty
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mockDuration: Double {
        let raw = UserDefaults.standard.string(forKey: "mockDuration")
            ?? ProcessInfo.processInfo.arguments.drop(while: { $0 != "-mockDuration" }).dropFirst().first
        return Double(raw ?? "20") ?? 20
    }

    var body: some View {
        VStack(spacing: Space.s) {
            Text("Conversation model")
                .font(.caption)
                .accessibilityIdentifier("conversationModelLabel")
            Text("Ternary Bonsai 8B")
                .font(.headline)
                .accessibilityIdentifier("conversationModelValue")

            Text("Voice")
                .font(.caption)
            Text(mockVoiceLabel)
                .font(.subheadline)
                .accessibilityIdentifier("ttsVoiceValue")

            VoiceActivityOrb(
                phase: phase,
                micLevel: 0,
                reduceMotion: reduceMotion
            )
            .frame(width: 200, height: 200)
            .onAppear {
                VoiceVisualLevelStore.shared.playbackLevel = level
            }
            .onChange(of: level) { _, newLevel in
                VoiceVisualLevelStore.shared.playbackLevel = newLevel
            }

            KaraokeTranscriptView(
                text: transcript,
                activePhraseID: nil,
                activeRange: activeRange,
                spokenUTF16End: spokenEnd,
                isExpanded: expanded,
                onToggleExpand: { expanded.toggle() }
            )
            .accessibilityIdentifier("karaokeTranscript")

            if !followSpeech {
                Button("Follow speech") { followSpeech = true }
                    .accessibilityIdentifier("followSpeechButton")
            }

            HStack {
                Button("End") {}
                    .accessibilityIdentifier("endButton")
                Button("Mute voice") {}
                    .accessibilityIdentifier("muteButton")
                Button("Interrupt") {
                    phase = .interrupted
                    level = 0
                }
                .accessibilityIdentifier("interruptButton")
            }
        }
        .padding()
        .onAppear { startMockPlayback() }
        .task {
            // Same estimator, phrase builder and cue track as live voice mode,
            // so the fixture shows the real word-by-word fill.
            let segments = (try? await EstimatedSpeechTimingProvider.shared.timings(
                for: transcript,
                audioDuration: mockDuration,
                engineCapabilities: [.completePCMBuffers]
            )) ?? []
            track = KaraokeCueTrack.from(
                phrases: KaraokePhraseBuilder.build(from: segments).phrases,
                sampleRate: 1000,
                timingSource: .estimated,
                words: segments.flatMap(\.words)
            )
        }
    }

    private var mockVoiceLabel: String {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-mockTTS"), args.indices.contains(idx + 1) {
            switch args[idx + 1].lowercased() {
            case "kitten": return "KittenTTS — Bella"
            case "kokoro": return "Kokoro — American English"
            default: return "Apple TTS — Samantha"
            }
        }
        return "Kokoro — American English"
    }

    private var sample: Int64 { Int64(playbackTime * 1000) }

    private var spokenEnd: Int {
        track.spokenUTF16End(at: sample, transcriptLength: (transcript as NSString).length)
    }

    private var activeRange: NSRange? {
        phase == .speaking ? track.cue(at: sample)?.textRange : nil
    }

    private func startMockPlayback() {
        phase = .speaking
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            playbackTime += 0.25
            level = reduceMotion ? 0.1 : Float(0.2 + 0.3 * abs(sin(playbackTime)))
            if playbackTime >= mockDuration {
                timer.invalidate()
                phase = .idle
                level = 0
            }
        }
    }
}

enum VoiceUITestLaunch {
    static var isActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-voiceUITestMode")
    }
}


/// Uses real release views with deterministic search data and no download.
struct ReleaseUITestFixtureView: View {
    @ObservedObject private var localization = LocalizationService.shared
    private let environment = ProcessInfo.processInfo.environment

    var body: some View {
        content
            .koduTheme(KoduTheme.make(appearance: environment["RELEASE_DARK"] == "1" ? "dark" : "light",
                                      accent: KoduTheme.appAccent))
            .preferredColorScheme(environment["RELEASE_DARK"] == "1" ? .dark : .light)
            .dynamicTypeSize(environment["RELEASE_LARGE"] == "1" ? .accessibility5 : .large)
            .environment(\.locale, localization.resolvedLocale)
            .environment(\.layoutDirection, localization.resolvedLayoutDirection)
    }

    @ViewBuilder private var content: some View {
        switch environment["RELEASE_SCREEN"] {
        case "api": NavigationStack { LocalAPIServerView() }
        case "bridge": BridgePairingView()
        case "legal": LegalAcceptanceView(onAccepted: {})
        case "onboarding": OnboardingView()
        case "settings": SettingsView(assistant: CodingAssistantService.shared)
        case "image": ImageGenerationView()
        case "vision": VisualModelPickerView()
        case "models": NavigationStack { ModelsManagerView() }
        case "composer": ComposerUITestFixtureView()
        case "chat": ChatBubblesUITestFixtureView()
        case "sampling": SamplingUITestFixtureView()
        case "vm": LinuxVMUITestFixtureView(serverURL: environment["VM_MOCK_URL"] ?? "")
        case "studio": ContentView()
        case "home": HomeView(onNewChat: {}, onOpenLens: {}, onOpenVoice: {}, onOpenModels: {},
                              onOpenLocalAPIServer: {}, onGenerateImage: {}, onOpenSettings: {}, onOpenConversation: { _ in })
        default:
            HFSearchView(service: HFSearchService { request in
                let data = Data(#"[{"id":"mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit","tags":["mlx","license:apache-2.0"],"pipeline_tag":"text-generation","downloads":1200}]"#.utf8)
                return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, estimateSizes: false)
        }
    }
}

/// One conversation with each kind of bubble, the last one still being written.
private struct ChatBubblesUITestFixtureView: View {
    private let messages = [
        ChatMessage(role: .user, content: "Hi"),
        ChatMessage(role: .assistant, content: "Hello! What are you working on?"),
        ChatMessage(role: .user, content: "Explain in two sentences why the sky is blue, then give me a list."),
        ChatMessage(role: .assistant, content: "Air scatters **short wavelengths** more strongly.\n\n- Blue light spreads\n- Red light passes"),
        ChatMessage(role: .assistant, content: "Let me look that up.\n```tool\n{\"name\":", isStreaming: true),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 0) { ForEach(messages) { MessageBubble(message: $0) } }
        }
        .background(LiquidPinkBackdrop())
    }
}

/// The sampling card, first asking and then running once it is allowed.
private struct SamplingUITestFixtureView: View {
    @State private var isRunning = false
    private let request = PendingMCPSampling(
        id: UUID(), serverID: UUID(), serverName: "Notes", serverHost: "notes.example.com",
        params: MCPSamplingCreateMessageParams(
            messages: [MCPSamplingMessage(role: "user", content: .text("Summarize my last three notes."))],
            systemPrompt: "Answer in one paragraph.", maxTokens: 256)
    )

    var body: some View {
        MCPSamplingApprovalCard(
            request: request, isRunning: isRunning || ProcessInfo.processInfo.environment["RELEASE_RUNNING"] == "1",
            onAllow: { isRunning = true }, onDecline: { isRunning = false })
    }
}

/// The live VM preview against a stand-in server, stepping through tool calls
/// the way a model does.
private struct LinuxVMUITestFixtureView: View {
    let server: MCPServerConfig
    @State private var preview: LinuxVMPreviewController
    @State private var text = ""
    @FocusState private var focused: Bool

    private static let calls: [(tool: String, args: [String: Any])] = [
        ("vm_start", [:]),
        ("vm_exec", ["command": "apt list --installed | grep python3"]),
        ("browser_open", ["url": "https://example.com/docs"]),
        ("browser_type", ["selector": "#q", "value": "secret"]),
        ("vm_exec", ["command": "python3 build_report.py --out report.html"]),
        ("browser_click", ["text": "Download report"]),
    ]

    init(serverURL: String) {
        let server = MCPServerConfig(name: "Mock VM", urlString: serverURL, allowInsecureLANHTTP: true)
        self.server = server
        _preview = State(initialValue: LinuxVMPreviewController(
            allowedServer: { _ in server }, isConnected: { _ in true }
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(verbatim: "Build the report in the VM and show me the page.")
                    .padding(Space.m)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            LinuxVMPreviewHost(preview: preview, needsRoom: focused)
            TextField(text: $text) { Text(verbatim: "Message") }
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .padding(Space.m)
        }
        .task {
            for (index, call) in Self.calls.enumerated() {
                let id = UUID()
                preview.begin(id: id, serverID: server.id, tool: call.tool, args: call.args, startsTurn: index == 0)
                try? await Task.sleep(for: .seconds(4))
                preview.finish(id: id)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

private struct ComposerUITestFixtureView: View {
    @State private var text = "Keep this message ready."
    @State private var generating = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack {
            Spacer()
            AssistantComposer(
                text: $text, isFocused: $focused, canSend: !text.isEmpty,
                isGenerating: generating, hasCustomSampling: true,
                modelName: "Qwen3-Long-Model-Name-For-Accessible-Layouts",
                modelVendor: .qwen,
                hasAttachments: false,
                onModel: {}, onVoice: {}, onAdd: {}, onPhoto: {}, onFile: {}, onSampling: {},
                onSend: { text = "" }, onStop: { generating = false }
            )
            .background(.background, in: RoundedRectangle(cornerRadius: Radius.panel))
            .padding(Space.s)
        }
    }
}

#endif
