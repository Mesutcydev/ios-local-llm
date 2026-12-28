import SwiftUI
import AVFoundation
import Speech

// MARK: - VoiceConversationView
// Hands-free conversation surface: audio-reactive orb, karaoke transcript,
// and a compact control dock. Playback metering and word timing come from
// SpeechPlaybackCoordinator — never simulated amplitude.

struct VoiceConversationView: View {
    @ObservedObject private var conv = VoiceConversationService.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var voice = VoiceService.shared
    @ObservedObject private var loc = LocalizationService.shared
    @ObservedObject private var center = ModelDownloadCenter.shared
    /// Do not observe the full coordinator — its snapshot/karaokeText churn
    /// rebuilds this ScrollView and hitch the orb. Narrow models only.
    /// Karaoke text is mirrored via onReceive — never observe spokenUTF16End
    /// from this view (that was the orb flutter source).
    private let playbackCoord = SpeechPlaybackCoordinator.shared
    @ObservedObject private var voiceControls = SpeechPlaybackCoordinator.shared.controls
    @ObservedObject private var voiceSettings = VoiceSettingsStore.shared
    @ObservedObject private var routeManager = VoiceAudioSessionManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    /// Follow the app's Appearance setting — voice mode used to force light
    /// and flash white at dark-mode users (often at night / in the car).
    @AppStorage("appearance") private var appearance = "system"
    /// Set when we paused for the background; foregrounding resumes.
    @State private var resumeOnActive = false

    @State private var showModelPicker = false
    @State private var showVoiceSettings = false
    @State private var testTTSInFlight = false
    @State private var isTranscriptExpanded = false
    @State private var interruptFlash = false
    @State private var confirmEnd = false
    @State private var karaokeText: String = ""
    @State private var audioTestTask: Task<Void, Never>?
    @State private var replayTask: Task<Void, Never>?
    @State private var isDismissed = false
    #if DEBUG
    @State private var showVoiceValidation = false
    #endif

    @AppStorage("voiceAnswerEnabled") private var voiceAnswerEnabled: Bool = true
    /// View-level mirror of AppSettings.voiceReasoningEnabled — @AppStorage
    /// in the view is what makes the chip re-render on toggle (AppSettings
    /// doesn't republish plain @AppStorage writes).
    @AppStorage("voiceReasoningEnabled") private var voiceReasoningEnabled: Bool = false

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                backdrop.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: Space.m) {
                        topBar
                        identityRows
                        statusRow
                        VoiceOrbContainer(
                            orb: SpeechPlaybackCoordinator.shared.orb,
                            reduceMotion: reduceMotion,
                            onTap: {
                                Task { _ = await conv.start() }
                                HapticManager.impact(.medium)
                            },
                            onInterrupt: { interruptNow() },
                            flash: interruptFlash
                        )
                        VoiceStatusLabel(
                            phase: uiPhase,
                            detail: fallbackDetail
                        )
                        #if DEBUG
                        if ProcessInfo.processInfo.environment["VOICE_TIMING_DEBUG"] == "1"
                            || showVoiceValidation {
                            timingDebugOverlay
                        }
                        #endif
                        transcriptArea
                        if case .failed(let msg) = conv.phase {
                            failureBanner(msg)
                        }
                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.top, Space.xxs)
                    .frame(minHeight: max(0, proxy.size.height - 100))
                    .frame(maxWidth: AppLayout.readingWidth)
                    .frame(maxWidth: .infinity)
                }
                .safeAreaInset(edge: .bottom) {
                    controlDock
                        .padding(.horizontal, Space.m)
                        .avoidingDisplayDivision()
                        .padding(.bottom, Space.s)
                        .padding(.top, Space.s)
                        .background(.ultraThinMaterial.opacity(0.92))
                }
            }
        }
        .task {
            _ = await conv.start()
            syncMute()
            karaokeText = SpeechPlaybackCoordinator.shared.karaoke.text
        }
        .onReceive(SpeechPlaybackCoordinator.shared.karaoke.$text) { karaokeText = $0 }
        .onDisappear {
            isDismissed = true
            audioTestTask?.cancel()
            audioTestTask = nil
            replayTask?.cancel()
            replayTask = nil
            conv.stop()
            playbackCoord.reset()
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                // Only a live conversation auto-resumes; a failure stays on
                // screen until the user retries.
                switch conv.phase {
                case .listening, .thinking, .speaking, .paused:
                    conv.suspend()
                    resumeOnActive = true
                case .idle, .failed:
                    break
                }
            case .active:
                if resumeOnActive {
                    resumeOnActive = false
                    Task { _ = await conv.start() }
                } else if case .failed(let msg) = conv.phase,
                          msg.localizedCaseInsensitiveContains("permission") {
                    // User may have just granted mic/speech access in Settings.
                    let micGranted = AVAudioApplication.shared.recordPermission == .granted
                    let speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
                    if micGranted && speechGranted {
                        Task { _ = await conv.start() }
                    }
                }
            default:
                break
            }
        }
        .onChange(of: voiceAnswerEnabled) { _, enabled in
            playbackCoord.setMuted(!enabled)
            if !enabled && conv.phase == .speaking {
                // Mute volume only — do not destroy the in-flight transcript.
                playbackCoord.setMuted(true)
            }
        }
        .onChange(of: conv.phase) { oldPhase, newPhase in
            // Service already binds thinking/speaking/listening. Only sync
            // idle/failed/edge cases here — never downgrade `.speaking` to
            // `.preparingSpeech` because `voice.isPlaying` is still false on
            // the first frame (that gated glass/output reactivity off for the
            // whole reply).
            let mapped = mapPhase(newPhase)
            if shouldViewBindPhase(mapped, servicePhase: newPhase) {
                playbackCoord.bindSessionPhase(mapped)
            }
            announcePhase(mapped)
            if newPhase == .speaking, oldPhase != .speaking {
                HapticManager.impact(.light)
            }
        }
        .onChange(of: voice.isPlaying) { _, playing in
            // Upgrade preparing → speaking once audio actually starts.
            if playing, conv.phase == .speaking,
               playbackCoord.orb.phase == .preparingSpeech {
                playbackCoord.bindSessionPhase(.speaking)
            }
        }
        .sheet(isPresented: $showModelPicker) {
            VoiceModelPickerSheet()
        }
        .sheet(isPresented: $showVoiceSettings) {
            NavigationStack {
                VoiceSettingsView()
            }
        }
        .sheet(isPresented: $isTranscriptExpanded) {
            expandedTranscriptSheet
        }
        #if DEBUG
        .sheet(isPresented: $showVoiceValidation) {
            VoiceValidationView()
        }
        #endif
        .confirmationDialog(loc.t("end"), isPresented: $confirmEnd, titleVisibility: .visible) {
            Button(loc.t("end"), role: .destructive) {
                conv.stop()
                dismiss()
                HapticManager.impact(.medium)
            }
            Button(loc.t("Cancel"), role: .cancel) {}
        } message: {
            Text(loc.t("End conversation"))
        }
        .preferredColorScheme(AppSettings.shared.resolvedColorScheme)
    }

    // MARK: - Backdrop

    @ViewBuilder
    private var backdrop: some View {
        T.bg
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: Space.s) {
            conversationModelStrip
            Spacer(minLength: 8)
            #if DEBUG
            iconButton(systemImage: "waveform.badge.magnifyingglass",
                       label: "Voice validation") {
                showVoiceValidation = true
            }
            #endif
            iconButton(systemImage: "slider.horizontal.3",
                       label: loc.t("voice settings")) {
                showVoiceSettings = true
                HapticManager.impact(.light)
            }
        }
    }

    /// Conversation LLM only — never shows Kitten/Kokoro/Apple TTS names.
    private var conversationModelStrip: some View {
        Menu {
            modelStripMenuContent
        } label: {
            HStack(spacing: Space.s) {
                Circle()
                    .fill(assistantStatusColor)
                    .frame(width: 7, height: 7)
                Text("Conversation")
                    .font(T.mono(9, .semibold))
                    .foregroundColor(T.ink3)
                Text("·")
                    .font(T.mono(10))
                    .foregroundColor(T.ink3.opacity(0.5))
                Text(assistant.activeModel.displayName)
                    .font(T.mono(11.5, .semibold))
                    .foregroundColor(T.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 160, alignment: .leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(.caption2, weight: .semibold))
                    .foregroundColor(T.ink3)
            }
            .padding(.horizontal, Space.s)
            .padding(.vertical, Space.xs)
            .kGlassCapsule(fallbackFill: T.surface)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuOrder(.fixed)
        .accessibilityLabel("Conversation model: \(assistant.activeModel.displayName)")
    }

    /// TTS identity under the model strip, so the conversation LLM (shown in
    /// the strip) is never mistaken for a voice. The strip already names the
    /// model; repeating it here was redundant chrome.
    private var identityRows: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Text("Voice")
                    .font(T.mono(9, .semibold))
                    .foregroundStyle(T.ink3)
                Text(activeVoiceLabel)
                    .font(T.mono(10.5, .semibold))
                    .foregroundStyle(T.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Voice \(activeVoiceLabel)")
    }

    @ViewBuilder
    private var modelStripMenuContent: some View {
        let activeOverride = conv.voiceModelID
        let presets = voicePresets()
        let downloaded = voiceTabDownloadedLLMs()
        let currentLiveID = assistant.activeModel.id

        Section(loc.t("default")) {
            Button {
                HapticManager.impact(.light)
                Task { await conv.setVoiceModel(nil) }
            } label: {
                if activeOverride == nil {
                    Label(loc.t("match chat tab"), systemImage: "checkmark")
                } else {
                    Text(loc.t("match chat tab"))
                }
            }
        }

        // Downloaded engines first: the picker's job is picking something
        // that works now, so what's already on disk leads and the
        // not-yet-downloaded presets follow.
        if !downloaded.isEmpty {
            Section(loc.t("downloaded")) {
                ForEach(downloaded, id: \.id) { model in
                    let voiceID = LocalModelRegistry.assistantSelectionID(
                        for: model.id,
                        origin: LocalModelRegistry.origin(for: model)
                    )
                    Button {
                        HapticManager.impact(.light)
                        Task { await conv.setVoiceModel(voiceID) }
                    } label: {
                        if currentLiveID == voiceID || currentLiveID == model.id {
                            Label(model.displayName, systemImage: "checkmark")
                        } else {
                            Text(model.displayName)
                        }
                    }
                }
            }
        }

        Section(loc.t("presets")) {
            ForEach(presets, id: \.id) { preset in
                if CodingAssistantService.isInstalled(preset) {
                    Button {
                        HapticManager.impact(.light)
                        Task { await conv.setVoiceModel(preset.id) }
                    } label: {
                        if currentLiveID == preset.id {
                            Label(preset.displayName, systemImage: "checkmark")
                        } else {
                            Text(preset.displayName)
                        }
                    }
                } else {
                    // A tap used to start a multi-GB download with no size
                    // shown. Not on disk → a submenu whose only action names
                    // the size. (A dialog presented from a Menu action is
                    // dropped while the menu dismisses.)
                    let size = downloadSizeText(preset)
                    Menu {
                        Button {
                            HapticManager.impact(.light)
                            Task { await conv.setVoiceModel(preset.id) }
                        } label: {
                            Label(size.map { loc.t("Download \($0)") } ?? loc.t("Download"),
                                  systemImage: "arrow.down.circle")
                        }
                    } label: {
                        Label([preset.displayName, size].compactMap { $0 }.joined(separator: " · "),
                              systemImage: "arrow.down.circle")
                    }
                }
            }
        }

        Divider()

        Button {
            showModelPicker = true
        } label: {
            Label(loc.t("Browse models…"), systemImage: "ellipsis.circle")
        }
    }

    private func voiceTabDownloadedLLMs() -> [DownloadableModel] {
        let presetIDs = Set(AssistantModelCatalog.presets.map(\.id))
        let presetRepos = Set(AssistantModelCatalog.presets.map(\.repoID))
        var seen = Set<String>()
        return center.models.filter { m in
            guard m.isReady, !m.isRequired, m.category == .assistant else { return false }
            guard !presetIDs.contains(m.id), !presetRepos.contains(m.id), !presetRepos.contains(m.sourceRepoID) else {
                return false
            }
            return seen.insert(m.id).inserted
        }
    }

    private var assistantStatusColor: Color {
        switch assistant.state {
        case .ready, .generating: return T.good
        case .loading:            return T.warn
        case .failed:             return T.bad
        case .unloaded:           return T.ink3
        }
    }

    private func iconButton(systemImage: String,
                             label: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(.footnote, weight: .semibold))
                .foregroundColor(T.ink2)
                .frame(width: Size.control, height: Size.control)
                .kClearGlass(in: Circle(), fallbackFill: T.surface)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Status row (TTS readiness)

    private var statusRow: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                readinessChip
                engineChip
                reasoningChip
                if !assistant.activeModel.supportsNativeAudio && voiceControls.isFallbackEngine {
                    fallbackChip
                }
                Spacer(minLength: 0)
                if !assistant.activeModel.supportsNativeAudio { testAudioButton }
            }

            if isLargeVoiceModel { largeModelHint }

            HStack(spacing: Space.s) {
                VoiceRouteControl(sessionManager: routeManager)
                Spacer(minLength: 0)
                if voice.isPlaying {
                    HStack(spacing: Space.xxs) {
                        Circle()
                            .fill(T.good)
                            .frame(width: 6, height: 6)
                        Text("Playing")
                            .font(T.mono(9, .semibold))
                            .foregroundStyle(T.good)
                    }
                    .accessibilityLabel("Audio playing")
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: voice.isPlaying)
        .animation(.easeInOut(duration: 0.2), value: routeManager.route.uid)
    }

    /// ~3B+ models answer slowly in a spoken back-and-forth and heat the
    /// phone over a long session (user reports of voice stopping after a
    /// few turns came from 3–4B models). Say so up front, with the fix.
    private var isLargeVoiceModel: Bool {
        !assistant.activeModel.supportsNativeAudio
            && assistant.activeModel.approxRAMBytes >= 2_000_000_000
    }

    /// Workspace-card treatment: bordered surface, a small icon tile, a
    /// semibold lead line above the detail text, and a real bordered
    /// button. No tinted wash — the caution reads from the icon, not a
    /// pink fill.
    private var largeModelHint: some View {
        HStack(alignment: .center, spacing: Space.s) {
            Image(systemName: "tortoise.fill")
                .font(.system(.footnote, weight: .semibold))
                .foregroundStyle(T.warn)
                .frame(width: Size.tile, height: Size.tile)
                .background(
                    RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                        .fill(T.warn.opacity(0.10))
                )
            VStack(alignment: .leading, spacing: Space.hair) {
                KCaption(text: "Large model")
                Text(loc.t("Large model: replies will be slower and the phone may warm up. A model of 1.5B or smaller works best for voice."))
                    .font(T.sans(11.5))
                    .foregroundStyle(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.s)
            Button { showModelPicker = true } label: {
                Text(loc.t("Change"))
                    .font(T.mono(10.5, .semibold))
                    .foregroundStyle(T.ink)
                    .padding(.horizontal, Space.s)
                    .frame(minHeight: Size.tile)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                            .fill(T.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                            .strokeBorder(T.rule, lineWidth: 0.5)
                    )
                    .frame(minHeight: Size.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(loc.t("Change"))
        }
        .padding(Space.s)
        .background(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(T.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(T.rule, lineWidth: 0.5)
        )
    }

    #if DEBUG
    private var timingDebugOverlay: some View {
        let snap = playbackCoord.snapshot
        let perf = VoicePerformanceMonitor.shared.snapshot
        let audio = AudioPlaybackSnapshotStore.shared.load()
        let session = AVAudioSession.sharedInstance()
        return VStack(alignment: .leading, spacing: Space.hair) {
            Text("Timing: \(snap.timingSource?.diagnosticLabel ?? "—")")
            Text(String(format: "Playback UI: %.2f / %.2f s", snap.currentTime, snap.duration))
            Text(String(
                format: "Audio clock: sample %lld / %lld · sr %.0f · gen %llu",
                audio.currentPlayerSample,
                audio.scheduledSampleCount,
                audio.sampleRate,
                audio.generation
            ))
            Text(String(
                format: "Latency: out %.1f ms · io %.1f ms · total %.1f ms",
                session.outputLatency * 1000,
                session.ioBufferDuration * 1000,
                audio.outputPresentationLatency * 1000
            ))
            Text(String(format: "RMS %.2f · peak %.2f · underruns %llu",
                         audio.outputRMS, audio.outputPeak, audio.underrunCount))
            Text("Active phrase: \(SpeechPlaybackCoordinator.shared.karaoke.activePhraseID?.uuidString.prefix(8) ?? "—")")
            if let detail = snap.alignmentDetail {
                Text(detail)
            }
            Text(String(format: "1st audio: %.0f ms · 1st highlight: %.0f ms",
                         perf.firstAudioLatencyMs, perf.firstHighlightLatencyMs))
            Text(String(format: "Frame avg/max: %.1f / %.1f ms · drops: %d",
                         perf.averageFrameWorkMs, perf.maximumFrameWorkMs, perf.droppedFrames))
            Text("Rebuilds/s: \(perf.transcriptRebuildsPerSecond) · scrolls/s: \(perf.autoScrollsPerSecond)")
            Text("Mode: \(perf.renderingMode.rawValue) · interrupt: \(String(format: "%.0f", perf.interruptLatencyMs)) ms")
            Text("Route: \(routeManager.route.displayName)")
            Text("LLM: \(assistant.activeModel.displayName)")
            Text("TTS: \(voiceSettings.selectedEngine.shortName)")
        }
        .font(T.mono(9))
        .foregroundStyle(T.ink3)
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface.opacity(0.9)))
        .accessibilityHidden(true)
    }
    #endif

    private var readinessChip: some View {
        let label: String = {
            if assistant.activeModel.supportsNativeAudio { return engineReady ? "Ready" : "Loading" }
            switch voiceSettings.availabilityState {
            case .loading: return "Loading"
            case .failed: return "Unavailable"
            case .ready:
                if voiceControls.isFallbackEngine { return "Fallback active" }
                return engineReady ? "Ready" : "Loading"
            }
        }()
        return chip(label, color: engineReady ? T.good : T.warn)
    }

    private var engineReady: Bool {
        if assistant.activeModel.supportsNativeAudio { return assistant.state == .ready || assistant.state == .generating }
        switch voiceSettings.selectedEngine {
        case .appleSystem: return true
        case .kittenTTS: return voice.kittenState == .ready
        case .kokoro: return voice.kokoroState == .ready
        case .paradee: return voice.paradeeState == .ready
        case .supertonic: return voice.supertonicState == .ready
        }
    }

    private var engineChip: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: engineSymbol)
                .font(.system(.caption2, weight: .semibold))
            Text(engineLabel)
                .font(T.mono(9.5, .semibold))
        }
        .foregroundColor(T.ink3)
        .padding(.horizontal, Space.xs).padding(.vertical, Space.xxs)
        .background(
            Capsule().fill(T.surface)
                .overlay(Capsule().stroke(T.rule, lineWidth: 0.5))
        )
        .accessibilityLabel("TTS engine: \(engineLabel)")
    }

    private var fallbackChip: some View {
        chip("Apple TTS fallback", color: T.warn)
            .accessibilityLabel("Apple TTS fallback is active")
    }

    /// Voice-mode reasoning toggle. Off (default) forces no-thinking on both
    /// generation paths — the silent decode before the first spoken word is
    /// the wrong trade for a spoken back-and-forth. On lets thinking-capable
    /// models reason first; their scratch work then also shows in the
    /// transcript (it is never read aloud — the TTS stripper always runs).
    private var reasoningChip: some View {
        Button {
            voiceReasoningEnabled.toggle()
            HapticManager.impact(.light)
        } label: {
            HStack(spacing: Space.xxs) {
                Image(systemName: "brain")
                Text(loc.t("Reasoning"))
                Text(loc.t(voiceReasoningEnabled ? "on" : "off"))
                    .foregroundStyle(voiceReasoningEnabled ? T.accent : T.ink3)
            }
            .font(T.mono(9, .semibold))
            .foregroundStyle(T.ink2)
            .padding(.horizontal, Space.xs).padding(.vertical, Space.xxs)
            .background(
                Capsule().fill(T.surface)
                    .overlay(Capsule().stroke(T.rule, lineWidth: 0.5))
            )
            .frame(minHeight: Size.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(KTactileButtonStyle())
        .accessibilityLabel(loc.t("Reasoning"))
        .accessibilityValue(loc.t(voiceReasoningEnabled ? "on" : "off"))
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(T.mono(9, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, Space.xs).padding(.vertical, Space.xxs)
            .background(
                Capsule().fill(color.opacity(0.12))
                    .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 0.5))
            )
    }

    private var testAudioButton: some View {
        Button {
            runAudioTest()
        } label: {
            HStack(spacing: Space.xxs) {
                if testTTSInFlight {
                    ProgressView()
                        .scaleEffect(0.55)
                        .tint(T.accent)
                } else {
                    Image(systemName: "speaker.wave.2")
                        .font(.system(.caption2, weight: .semibold))
                }
                Text(loc.t("test audio"))
                    .font(T.mono(9.5, .semibold))
            }
        }
        .glassButton()
        .disabled(testTTSInFlight)
        .accessibilityLabel(loc.t("test audio"))
    }

    private var engineSymbol: String {
        if assistant.activeModel.supportsNativeAudio { return "waveform" }
        // Show preferred store selection; live engine may differ on fallback.
        switch voiceSettings.selectedEngine {
        case .appleSystem: return "applelogo"
        case .kittenTTS:   return "pawprint.fill"
        case .kokoro:      return "leaf.fill"
        case .paradee:     return "bird.fill"
        case .supertonic:  return "globe"
        }
    }

    private var engineLabel: String {
        if assistant.activeModel.supportsNativeAudio { return assistant.activeModel.displayName }
        if voiceControls.isFallbackEngine {
            return LocalizationService.shared.t("Apple TTS")
        }
        switch voice.currentEngineKind {
        case .appleSystem:
            // Prefer store selection name when Apple is intentional.
            if voiceSettings.selectedEngine == .appleSystem { return LocalizationService.shared.t("Apple TTS") }
            return LocalizationService.shared.t("Apple TTS")
        case .kittenTTS: return LocalizationService.shared.t("KittenTTS")
        case .kokoro: return LocalizationService.shared.t("Kokoro")
        case .paradee: return LocalizationService.shared.t("Paradee")
        case .supertonic: return LocalizationService.shared.t("Supertonic")
        }
    }

    private var activeVoiceLabel: String {
        if assistant.activeModel.supportsNativeAudio { return assistant.activeModel.displayName }
        let id = voiceSettings.selectedVoiceID
        if let match = voice.availableVoices.first(where: { $0.id == id }) {
            return "\(match.name) · \(voiceSettings.selectedEngine.shortName)"
        }
        if voiceSettings.selectedEngine == .appleSystem {
            return LocalizationService.shared.t("System voice · Apple TTS")
        }
        return LocalizationService.shared.t("\(voiceSettings.selectedEngine.shortName) voice")
    }

    private var fallbackDetail: String? {
        if case .loading(let message) = assistant.state, !message.isEmpty { return message }
        if conv.phase == .paused { return loc.t("Tap the orb to resume") }
        return !assistant.activeModel.supportsNativeAudio && voiceControls.isFallbackEngine ? "Fallback active" : nil
    }

    // MARK: - Transcript

    private var transcriptArea: some View {
        VStack(spacing: Space.s) {
            if !conv.liveTranscript.isEmpty {
                VoiceUserTranscriptBubble(text: conv.liveTranscript)
            }

            KaraokeTranscriptContainer(
                karaoke: SpeechPlaybackCoordinator.shared.karaoke,
                fallbackText: transcriptFallback,
                isExpanded: false,
                onToggleExpand: { isTranscriptExpanded = true },
                onCopy: { UIPasteboard.general.string = displayKaraokeText },
                onReplay: canReplay ? { replayLastReply() } : nil
            )

            if displayKaraokeText.isEmpty && conv.phase == .listening {
                Text(loc.t("Say something — I'm listening."))
                    .font(T.sans(13))
                    .foregroundColor(T.ink3)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, Space.xxs)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: conv.liveTranscript)
    }

    /// Prefer coordinator speakable text for karaoke ranges; fall back to stripped live reply.
    private var displayKaraokeText: String {
        if !karaokeText.isEmpty { return karaokeText }
        return fallbackKaraokeText
    }

    private var fallbackKaraokeText: String {
        let stripped = ReasoningStripper.strip(conv.liveReply)
        return stripped.isEmpty ? conv.liveReply : stripped
    }

    /// What the transcript shows while the coordinator has no spoken text.
    /// A reply the app's voice is about to speak shows nothing until its first
    /// sentence starts: the transcript is built from what is spoken, so the raw
    /// reply would flash up and then shrink to that sentence. Silent replies,
    /// native-audio models and anything left unspoken still show the reply.
    private var transcriptFallback: String {
        // Skip the strip pass while speakable text exists — computing it per
        // body eval was O(n²) over the reply.
        guard karaokeText.isEmpty else { return "" }
        let awaitingVoice = voiceAnswerEnabled
            && !assistant.activeModel.supportsNativeAudio
            && (conv.phase == .thinking || conv.phase == .speaking)
        return awaitingVoice ? "" : fallbackKaraokeText
    }

    private var canReplay: Bool {
        !displayKaraokeText.isEmpty && conv.phase != .speaking && conv.phase != .thinking
    }

    private var expandedTranscriptSheet: some View {
        NavigationStack {
            KaraokeTranscriptContainer(
                karaoke: SpeechPlaybackCoordinator.shared.karaoke,
                fallbackText: transcriptFallback,
                isExpanded: true,
                onToggleExpand: { isTranscriptExpanded = false },
                onCopy: { UIPasteboard.general.string = displayKaraokeText },
                onReplay: canReplay ? { replayLastReply() } : nil
            )
            .padding()
            .navigationTitle(loc.t("assistant"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { isTranscriptExpanded = false }
                }
            }
            // Keep interrupt reachable while expanded via toolbar.
            .toolbar {
                if conv.phase == .speaking || conv.phase == .thinking {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(loc.t("interrupt")) { interruptNow() }
                            .foregroundStyle(T.warn)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func failureBanner(_ msg: String) -> some View {
        VStack(spacing: Space.s) {
            Text(msg)
                .font(T.sans(13))
                .foregroundColor(T.bad)
                .multilineTextAlignment(.center)
            if msg.localizedCaseInsensitiveContains("permission") {
                HStack(spacing: Space.s) {
                    Button(loc.t("Open Settings")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .font(T.mono(11, .semibold))
                    .foregroundStyle(T.accent)
                    .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                    .frame(minHeight: Size.control)
                    .contentShape(Rectangle())

                    Button(loc.t("Retry")) {
                        Task { _ = await conv.start() }
                    }
                    .font(T.mono(11, .semibold))
                    .foregroundStyle(T.ink2)
                    .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                    .frame(minHeight: Size.control)
                    .contentShape(Rectangle())
                }
            } else {
                Button(loc.t("Retry")) {
                    Task { _ = await conv.start() }
                }
                .font(T.mono(11, .semibold))
                .foregroundStyle(T.accent)
                .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                .frame(minHeight: Size.control)
                .contentShape(Rectangle())
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .kGlass(cornerRadius: Radius.control, fallbackFill: T.surface)
    }

    // MARK: - Control dock

    private var controlDock: some View {
        HStack(spacing: Space.m) {
            dockButton(
                systemImage: "xmark",
                label: loc.t("end"),
                tint: T.bad,
                accessibility: loc.t("End conversation")
            ) {
                if !conv.liveReply.isEmpty || voice.isPlaying {
                    confirmEnd = true
                } else {
                    conv.stop()
                    dismiss()
                    HapticManager.impact(.medium)
                }
            }

            dockButton(
                systemImage: voiceAnswerEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                label: voiceAnswerEnabled ? "Mute voice" : "Unmute voice",
                tint: voiceAnswerEnabled ? T.accent : T.ink3,
                accessibility: voiceAnswerEnabled
                    ? "Mute voice output"
                    : "Unmute voice output"
            ) {
                voiceAnswerEnabled.toggle()
                HapticManager.impact(.light)
            }

            if conv.phase == .speaking || conv.phase == .thinking {
                dockButton(
                    systemImage: "hand.raised.fill",
                    label: loc.t("interrupt"),
                    tint: T.warn,
                    accessibility: loc.t("Interrupt and speak")
                ) {
                    interruptNow()
                }
                .transition(.scale.combined(with: .opacity))
            } else if conv.phase == .listening {
                // Status, not a button: listening is automatic. The old
                // greyed-out disabled mic read as "mic is off".
                VStack(spacing: Space.xs) {
                    Image(systemName: "mic.fill")
                        .font(.system(.body, weight: .semibold))
                        .foregroundStyle(T.accent)
                        .frame(width: Size.feature, height: Size.feature)
                        .background(Circle().fill(T.surface))
                        .overlay(Circle().strokeBorder(T.rule, lineWidth: 0.5))
                    Text(loc.t("listening"))
                        .font(T.mono(10, .semibold))
                        .foregroundStyle(T.ink2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(loc.t("listening"))
            } else {
                dockButton(
                    systemImage: "mic.fill",
                    label: dockStartLabel,
                    tint: T.accent,
                    accessibility: dockStartLabel
                ) {
                    HapticManager.impact(.medium)
                    Task { _ = await conv.start() }
                }
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .background(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .stroke(T.rule.opacity(0.6), lineWidth: 0.5)
                )
        )
        .animation(.spring(duration: 0.3), value: conv.phase)
    }

    private var dockStartLabel: String {
        switch conv.phase {
        case .idle:   return loc.t("Start")
        case .paused: return loc.t("Resume")
        default:      return loc.t("Retry")
        }
    }

    /// Dock control: a clean surface circle with a hairline border — the
    /// same bordered-glass language as the rest of the chrome — with the
    /// action's color carried by the glyph alone. The old tinted blobs
    /// (pink/orange fills) read as unrelated candy next to the monochrome
    /// cards above.
    private func dockButton(
        systemImage: String,
        label: String,
        tint: Color,
        accessibility: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: Space.xs) {
                Image(systemName: systemImage)
                    .font(.system(.body, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: Size.feature, height: Size.feature)
                    .background(Circle().fill(T.surface))
                    .overlay(Circle().strokeBorder(T.rule, lineWidth: 0.5))
                Text(label)
                    .font(T.mono(10, .semibold))
                    .foregroundStyle(T.ink2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(KTactileButtonStyle())
        .accessibilityLabel(accessibility)
    }

    // MARK: - Actions

    private func interruptNow() {
        // Audible stop first — do not wait on actor cleanup.
        VoicePerformanceMonitor.shared.noteInterruptRequested()
        voice.stop()
        playbackCoord.interruptImmediately()
        HapticManager.impact(.heavy)
        interruptFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            interruptFlash = false
        }
        Task { await conv.interrupt() }
    }

    private func syncMute() {
        playbackCoord.setMuted(!voiceAnswerEnabled)
    }

    private func waitForOneShotPlayback(maxDuration: TimeInterval) async {
        // Wait briefly for playback or engine loading to become observable
        // instead of relying on a fixed 250ms sleep.
        let startupDeadline = Date().addingTimeInterval(3.0)
        while !Task.isCancelled && !isDismissed
                && !voice.isPlaying && !voice.isLoadingEngine
                && Date() < startupDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let hardDeadline = Date().addingTimeInterval(maxDuration)
        while !Task.isCancelled && !isDismissed
                && (voice.isPlaying || voice.isLoadingEngine)
                && Date() < hardDeadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func runAudioTest() {
        let convPhase = conv.phase
        guard convPhase != .thinking, convPhase != .speaking else {
            ToastCenter.shared.info("Finish the current reply first")
            return
        }
        HapticManager.impact(.light)
        replayTask?.cancel()
        replayTask = nil
        audioTestTask?.cancel()
        testTTSInFlight = true
        conv.prepareForTTSPlayback()
        let phrase = loc.t("Audio test. If you hear this, voice replies will play.")
        voice.speak(phrase)
        audioTestTask = Task { @MainActor in
            defer { testTTSInFlight = false }
            await waitForOneShotPlayback(maxDuration: 30)
            guard !Task.isCancelled, !isDismissed else { return }
            conv.restoreListeningAfterTTS()
        }
    }

    private func replayLastReply() {
        let text = displayKaraokeText
        guard !text.isEmpty else { return }
        let convPhase = conv.phase
        guard convPhase != .thinking, convPhase != .speaking else { return }
        audioTestTask?.cancel()
        audioTestTask = nil
        testTTSInFlight = false
        replayTask?.cancel()
        conv.prepareForTTSPlayback()
        voice.speak(text)
        replayTask = Task { @MainActor in
            await waitForOneShotPlayback(maxDuration: 120)
            guard !Task.isCancelled, !isDismissed else { return }
            conv.restoreListeningAfterTTS()
        }
    }

    private func announcePhase(_ phase: VoiceSessionPhase) {
        // Phase changes only — never every karaoke word.
        UIAccessibility.post(notification: .announcement, argument: phase.statusLabel)
    }

    private var uiPhase: VoiceSessionPhase {
        if voiceControls.phase == .interrupted {
            return .interrupted
        }
        let mapped = mapPhase(conv.phase)
        // Orb may be in speechDetected while the conversation service is
        // still .listening — prefer the richer UI phase for accent/status.
        if mapped == .listening,
           SpeechPlaybackCoordinator.shared.orb.phase == .speechDetected {
            return .speechDetected
        }
        return mapped
    }

    private func mapPhase(_ phase: VoiceConversationService.Phase) -> VoiceSessionPhase {
        switch phase {
        case .idle: return .idle
        case .listening: return .listening
        case .thinking:
            return voice.isPlaying ? .speaking : .thinking
        case .speaking:
            // Keep `.speaking` even before the first buffer is audible so the
            // orb opens its output gate and reacts as soon as levels arrive.
            return .speaking
        case .paused: return .paused
        case .failed(let msg): return .failed(msg)
        }
    }

    /// Avoid clobbering service-driven orb states (speechDetected, speaking).
    private func shouldViewBindPhase(
        _ mapped: VoiceSessionPhase,
        servicePhase: VoiceConversationService.Phase
    ) -> Bool {
        switch servicePhase {
        case .listening:
            // Preserve speechDetected until thinking/speaking takes over.
            if playbackCoord.orb.phase == .speechDetected { return false }
            return mapped == .listening
        case .speaking, .thinking:
            // Service binds these at the exact transition; view re-bind is
            // only needed if we somehow drifted to idle/failed.
            switch playbackCoord.orb.phase {
            case .idle, .failed, .paused: return true
            default: return false
            }
        case .idle, .paused, .failed:
            return true
        }
    }
}

// MARK: - VoiceModelPickerSheet

private struct VoiceModelPickerSheet: View {

    @ObservedObject private var conv = VoiceConversationService.shared
    @ObservedObject private var center = ModelDownloadCenter.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @State private var confirmDownload: AssistantModel?

    private var downloadedModels: [DownloadableModel] {
        let presetIDs = Set(AssistantModelCatalog.presets.map(\.id))
        let presetRepos = Set(AssistantModelCatalog.presets.map(\.repoID))
        let candidates = center.models.filter { m in
            guard m.isReady, !m.isRequired, m.category == .assistant else { return false }
            return !presetIDs.contains(m.id) && !presetRepos.contains(m.id) && !presetRepos.contains(m.sourceRepoID)
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    matchChatTabRow
                    // On-device engines first — pick something that works
                    // now; downloadable presets follow.
                    if !downloadedModels.isEmpty {
                        downloadedSection
                    }
                    presetsSection
                    footnote
                }
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }.foregroundColor(T.ink)
                }
            }
            .confirmationDialog(
                loc.t("Download \(confirmDownload?.displayName ?? "")"),
                isPresented: Binding(
                    get: { confirmDownload != nil },
                    set: { if !$0 { confirmDownload = nil } }
                ),
                titleVisibility: .visible,
                presenting: confirmDownload
            ) { model in
                Button(downloadSizeText(model).map { loc.t("Download \($0)") } ?? loc.t("Download")) {
                    pick(model.id)
                }
                Button(loc.t("Cancel"), role: .cancel) {}
            } message: { _ in
                Text(loc.t("This model isn't on your device yet. Voice mode switches to it when the download finishes."))
            }
        }
    }

    /// Close first: awaiting setVoiceModel kept the sheet up for the whole
    /// download + load with no feedback. Progress shows under the orb.
    private func pick(_ modelID: String?) {
        dismiss()
        Task { await conv.setVoiceModel(modelID) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            KCaption(text: loc.t("VOICE"))
            KPageTitle(title: loc.t("voice model"), size: 28)
            KMono(text: loc.t("the llm used while you're in voice conversation mode"),
                  size: 11, color: T.ink3)
                .padding(.top, Space.hair)
            KMono(text: loc.t("tip: a smaller model replies faster — latency matters more than raw smarts in a spoken back-and-forth"),
                  size: 10, color: T.ink3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xxs)
    }

    private var matchChatTabRow: some View {
        let isMatching = conv.voiceModelID == nil
        return KSection(title: loc.t("default")) {
            Button {
                pick(nil)
            } label: {
                HStack(spacing: Space.s) {
                    radio(isSelected: isMatching)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(loc.t("match chat tab"))
                            .font(T.mono(13, .semibold))
                            .foregroundColor(T.ink)
                        KMono(text: loc.t("voice mode uses whatever the chat tab is using"),
                              size: 10, color: T.ink3)
                    }
                    Spacer()
                }
                .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var presetsSection: some View {
        KSection(title: loc.t("presets")) {
            ForEach(Array(voicePresets().enumerated()), id: \.offset) { i, m in
                if i > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                row(id: m.id, name: m.displayName, subtitle: m.subtitle,
                    needsDownload: CodingAssistantService.isInstalled(m) ? nil : m)
            }
        }
    }

    private var downloadedSection: some View {
        KSection(title: loc.t("downloaded")) {
            ForEach(Array(downloadedModels.enumerated()), id: \.offset) { i, m in
                if i > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                row(id: LocalModelRegistry.assistantSelectionID(for: m.id,
                                                                origin: LocalModelRegistry.origin(for: m)),
                    name: m.displayName,
                    subtitle: m.subtitle.isEmpty ? loc.t("ready · on device") : m.subtitle)
            }
        }
    }

    @ViewBuilder
    private func row(id modelID: String, name: String, subtitle: String,
                     needsDownload: AssistantModel? = nil) -> some View {
        let isSelected = conv.voiceModelID == modelID
        Button {
            if let needsDownload {
                confirmDownload = needsDownload
            } else {
                pick(modelID)
            }
        } label: {
            HStack(spacing: Space.s) {
                radio(isSelected: isSelected)
                VStack(alignment: .leading, spacing: Space.hair) {
                    Text(name)
                        .font(T.mono(13, .semibold))
                        .foregroundColor(T.ink)
                    KMono(text: subtitle, size: 10, color: T.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
                if needsDownload != nil {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(.subheadline, weight: .semibold))
                        .foregroundStyle(T.ink3)
                        .accessibilityLabel(loc.t("Download"))
                }
            }
            .padding(.horizontal, Space.m).padding(.vertical, Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func radio(isSelected: Bool) -> some View {
        ZStack {
            Circle().stroke(isSelected ? T.accent : T.rule2, lineWidth: 1.5)
                .frame(width: Size.glyph, height: Size.glyph)
            if isSelected {
                Circle().fill(T.accent).frame(width: 9, height: 9)
            }
        }
    }

    private var footnote: some View {
        KMono(
            text: loc.t("tip: a smaller model (≤1.5B) keeps the back-and-forth snappy and avoids overheating during long voice sessions."),
            size: 10, color: T.ink3
        )
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.m)
    }
}

// MARK: - Voice model menu helpers

/// Presets offered in voice mode. Same fit rule as the chat picker: a model
/// this device can't hold is not offered (users were picking 4B+ models that
/// then failed or ran hot).
@MainActor
private func voicePresets() -> [AssistantModel] {
    let eligible = AssistantModelCatalog.presets.filter { model in
        guard model.platformCompatibility?.supportsCurrentPlatform ?? true else { return false }
        switch MemoryAdvisor.fit(forFootprint: MemoryAdvisor.estimatedFootprint(for: model.id), runtime: model.runtime) {
        case .fits:  return true
        case .tight: return AppSettings.shared.showEdgeModels
        case .over:  return false
        }
    }
    // Downloaded, immediately usable presets lead; uninstalled presets follow
    // in catalog order.
    let installed = eligible.filter { CodingAssistantService.isInstalled($0) }
    let notInstalled = eligible.filter { !CodingAssistantService.isInstalled($0) }
    return installed + notInstalled
}

/// Download size from the catalog, else parsed from the subtitle
/// ("4-bit · 2.3 GB · …"), formatted the same locale-aware way either way.
private func downloadSizeText(_ model: AssistantModel) -> String? {
    if let bytes = model.downloadSizeBytes { return bytes.formattedBytes }
    guard let match = model.subtitle.firstMatch(of: /([\d.]+)\s?([GM])B/),
          let value = Double(match.1) else { return nil }
    return Int64(value * (match.2 == "G" ? 1e9 : 1e6)).formattedBytes
}
