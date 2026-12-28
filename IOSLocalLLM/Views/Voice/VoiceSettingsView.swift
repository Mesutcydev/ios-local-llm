import SwiftUI

// MARK: - VoiceSettingsView
// Full voice settings screen. Studio-style sections + KRow.

struct VoiceSettingsView: View {

    @StateObject private var vm = VoiceSettingsViewModel()
    @ObservedObject private var voiceSettings = VoiceSettingsStore.shared
    @ObservedObject private var voiceService = VoiceService.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @State private var showEnginePicker = false
    @State private var showChatModelPicker = false
    @State private var showPerModelOverrides = false
    @State private var overridesRevision: Int = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Echo-cancellation / voice-processing toggle for the
    /// voice-conversation mic. ON: barge-in works (mic ignores the
    /// assistant's own TTS). OFF: a safety valve for users hearing
    /// distorted TTS on unusual audio routes.
    // Must match AppSettings.voiceProcessingEnabled default (false).
    // A `true` default here used to write the key on first Voice Settings
    // open and force VPIO on — a known zombie-voice path on some routes.
    @AppStorage("voiceProcessingEnabled") private var voiceProcessingEnabled: Bool = false

    /// Stream-vs-final narration toggle for the Lens tab. Off by
    /// default; turning on opts into clause-level streaming TTS with
    /// the frame-rate guard.
    @AppStorage("voiceSpeakInLens") private var voiceSpeakInLens: Bool = false

    /// Speak the assistant's reply aloud during voice-conversation
    /// mode. Surfaced here too so users find both toggles in one
    /// place (the existing voice-conversation controls bar still
    /// has its own quick-toggle for the same flag).
    @AppStorage("voiceAnswerEnabled") private var voiceAnswerEnabled: Bool = true

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    KCaption(text: "SYSTEM")
                    KPageTitle(title: "voice", size: 28)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.m)
                .padding(.top, Space.xxs)

                engineSection
                voiceSection
                appearanceSection
                audioSection
                behaviorSection
                perModelSection
                modelsSection
            }
            .padding(.bottom, Space.l)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done", systemImage: "checkmark") { dismiss() }.foregroundColor(T.ink)
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .background(LiquidPinkBackdrop())
        .sheet(isPresented: $showEnginePicker) {
            VoiceModelPickerView()
        }
        .sheet(isPresented: $showChatModelPicker) {
            AssistantModelPickerView()
        }
    }

    // MARK: - Engine

    // Single entry point into the one-tap voice picker. Downloading,
    // loading, and selecting an engine all happen there now — this row
    // just shows the current pick + its live status and opens it.
    private var engineSection: some View {
        KSection(title: "engine") {
            Button {
                showEnginePicker = true
            } label: {
                HStack(spacing: Space.s) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KMono(text: "tts engine", size: 11.5, color: T.ink)
                        KMono(text: vm.selectedEngineKind.shortName.lowercased(),
                               size: 10, color: T.ink3)
                    }
                    Spacer()
                    if voiceSettings.availabilityState == .loading {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Checking installed voice models")
                    } else {
                        engineStateBadge(vm.selectedEngineState)
                    }
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Rectangle().fill(T.rule).frame(height: 1)

            // LFM3 Audio / Omni are chat models that hear and speak natively,
            // so they live in the chat model picker, not the TTS engine list.
            Button {
                showChatModelPicker = true
            } label: {
                HStack(spacing: Space.s) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KMono(text: "speech-native chat model", size: 11.5, color: T.ink)
                        KMono(text: assistant.activeModel.supportsNativeAudio
                                ? assistant.activeModel.displayName.lowercased()
                                : "lfm3 audio / omni · pick in chat models",
                              size: 10, color: T.ink3)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("voiceSettings.speechNativeChatModel")
        }
    }

    // MARK: - Voice

    private var voiceSection: some View {
        KSection(title: "voice") {
            if vm.voices.isEmpty {
                Text("No voices available for this engine.")
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .padding(Space.m)
            } else {
                KRow(label: "voice", trailing: {
                    Picker("", selection: Binding(
                        get: { vm.selectedVoiceID },
                        set: { vm.selectedVoiceID = $0 }
                    )) {
                        ForEach(vm.voices) { voice in
                            Text(voice.name).tag(voice.id)
                        }
                    }
                    .labelsHidden()
                })
            }
            Rectangle().fill(T.rule).frame(height: 1)

            Button {
                if voiceService.isPlaying { vm.stopPreview() }
                else { vm.previewVoice() }
            } label: {
                HStack {
                    Image(systemName: voiceService.isPlaying ? "stop.circle" : "speaker.wave.2")
                        .font(.system(.caption))
                        .foregroundColor(voiceService.isPlaying ? T.warn : T.accent)
                    KMono(text: voiceService.isPlaying ? "stop preview" : "preview voice",
                           size: 11.5, color: voiceService.isPlaying ? T.warn : T.accent)
                    Spacer()
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Appearance

    private var appearanceSection: some View {
        KSection(title: "appearance") {
            HStack(spacing: Space.m) {
                VoiceActivityOrb(
                    phase: .listening,
                    micLevel: 0.35,
                    reduceMotion: reduceMotion
                )
                .frame(width: 72, height: 72)
                .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: Space.xxs) {
                    KMono(text: "thinking orbs",
                          size: 11.5, color: T.ink)
                    KMono(text: "state-driven dotted activity",
                          size: 10, color: T.ink3)
                    Link(destination: URL(string: "https://orbs.jakubantalik.com")!) {
                        KMono(text: "thanks to creator Jakub Antalik",
                              size: 9.5, color: T.accent)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
        }
    }

    // MARK: - Audio

    private var audioSection: some View {
        KSection(title: "audio") {
            sliderBlock(
                label: "speed",
                value: Binding(get: { vm.speed }, set: { vm.speed = $0 }),
                range: 0.5...2.0,
                format: "%.1f×"
            )
            Rectangle().fill(T.rule).frame(height: 1)
            sliderBlock(
                label: "pitch",
                value: Binding(get: { vm.pitch }, set: { vm.pitch = $0 }),
                range: 0.5...2.0,
                format: "%.1f×"
            )
            Rectangle().fill(T.rule).frame(height: 1)
            sliderBlock(
                label: "volume",
                value: Binding(get: { vm.volume }, set: { vm.volume = $0 }),
                range: 0.0...1.0,
                format: "%.0f%%",
                scale: 100,
                last: true
            )
        }
    }

    // MARK: - Behaviour

    private var behaviorSection: some View {
        KSection(title: "behaviour") {
            KRow(label: "speak in assistant", trailing: {
                KToggle(isOn: $voiceAnswerEnabled)
            })
            Rectangle().fill(T.rule).frame(height: 1)
            KRow(label: "speak in lens", trailing: {
                KToggle(isOn: $voiceSpeakInLens)
            })
            Rectangle().fill(T.rule).frame(height: 1)
            KMono(
                text: voiceSpeakInLens
                    ? "narrates the camera caption clause-by-clause. the frame-rate guard skips re-narration when the scene hasn't changed."
                    : "speaks the full caption once per frame instead of streaming. enable this for low-vision or hands-free use.",
                size: 10, color: T.ink3
            )
            .padding(Space.m)
            Rectangle().fill(T.rule).frame(height: 1)
            KRow(label: "auto-read analysis results", trailing: {
                KToggle(isOn: Binding(
                    get: { vm.autoRead },
                    set: { vm.autoRead = $0 }
                ))
            })
            KRow(label: "read code blocks aloud", trailing: {
                KToggle(isOn: Binding(
                    get: { vm.readCodeBlocks },
                    set: { vm.readCodeBlocks = $0 }
                ))
            })
            if !vm.readCodeBlocks {
                Rectangle().fill(T.rule).frame(height: 1)
                KMono(text: "code blocks are skipped; only prose and review text are read.",
                       size: 10, color: T.ink3)
                    .padding(Space.m)
            }
            Rectangle().fill(T.rule).frame(height: 1)
            KRow(label: "echo cancellation", trailing: {
                KToggle(isOn: $voiceProcessingEnabled)
            }, last: true)
            Rectangle().fill(T.rule).frame(height: 1)
            KMono(
                text: voiceProcessingEnabled
                    // Speaking turns the mic off (see VoiceConversationService
                    // .applyConversationSession), so voice barge-in isn't a
                    // thing — don't promise it. Interrupt is the dock button.
                    ? "cleans up echo and background noise while you talk. tap interrupt to cut a reply short."
                    : "turn this off if replies sound distorted on your headset or car audio.",
                size: 10, color: T.ink3
            )
            .padding(Space.m)
        }
    }

    // MARK: - Per-model overrides
    //
    // Tucked behind a disclosure so the average user doesn't see it.
    // For users who DO want per-model tuning, this is where they set
    // a slower rate for a deliberate coder model or a pinned engine
    // for a model whose locale they know better than the router
    // does. Overrides persist under `com.codelens.voice.profile.
    // <modelId>.<field>` and are applied on top of the built-in
    // profile by `VoiceProfileRegistry`.
    //
    // The rate/pitch sliders here ALSO update `AppSettings.voiceSpeed`
    // / `voicePitch` for back-compat with the global Audio section —
    // the rate/pitch wiring through VoiceService still reads
    // AppSettings, so these overrides are persisted ready for a
    // follow-up session that routes the per-model values through
    // synthesis. Engine and chunking-strategy overrides DO take
    // effect immediately via VoiceProfileRegistry.profile(for:).

    private var perModelSection: some View {
        let modelId = assistant.activeModel.id
        let displayName = assistant.activeModel.displayName
        let profile = VoiceProfileRegistry.profile(for: modelId)

        return KSection(title: "per-model overrides") {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showPerModelOverrides.toggle()
                }
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: showPerModelOverrides ? "chevron.down" : "chevron.forward")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(T.ink3)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        KMono(text: "customize for this model", size: 11.5, color: T.ink)
                        KMono(text: displayName.lowercased(), size: 9.5, color: T.ink3)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showPerModelOverrides {
                Rectangle().fill(T.rule).frame(height: 1)
                perModelControls(modelId: modelId, profile: profile)
            }
        }
    }

    @ViewBuilder
    private func perModelControls(modelId: String, profile: VoiceProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Engine override
            KRow(label: "engine", trailing: {
                Picker("", selection: engineBinding(for: modelId, profile: profile)) {
                    Text("auto").tag(Optional<VoiceEngineKind>.none)
                    ForEach(VoiceEngineKind.userSelectableCases) { k in
                        Text(k.shortName.lowercased()).tag(Optional(k))
                    }
                }
                .labelsHidden()
            })

            Rectangle().fill(T.rule).frame(height: 1)

            // Chunking strategy override (sentence/clause only —
            // minWords is internal-only)
            KRow(label: "chunking", trailing: {
                Picker("", selection: strategyBinding(for: modelId, profile: profile)) {
                    Text("sentence").tag(SemanticChunker.Strategy.sentence)
                    Text("clause").tag(SemanticChunker.Strategy.clause)
                }
                .labelsHidden()
            })

            Rectangle().fill(T.rule).frame(height: 1)

            // Rate / pitch — saved to the registry. The current
            // synthesis pipeline still reads AppSettings.voiceSpeed,
            // so these values are persisted for the follow-up
            // session that wires them through.
            sliderRow(
                label: "rate (per model)",
                value: rateBinding(for: modelId, profile: profile),
                range: 0.5...2.0,
                format: "%.2fx"
            )

            Rectangle().fill(T.rule).frame(height: 1)

            sliderRow(
                label: "pitch (per model)",
                value: pitchBinding(for: modelId, profile: profile),
                range: 0.5...2.0,
                format: "%.2fx"
            )

            Rectangle().fill(T.rule).frame(height: 1)

            Button(role: .destructive) {
                VoiceProfileRegistry.clearOverrides(for: modelId)
                overridesRevision &+= 1
            } label: {
                HStack(spacing: Space.xs) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(.caption2))
                    KMono(text: "reset to profile defaults", size: 11, color: T.bad)
                    Spacer()
                }
                .foregroundColor(T.bad)
                .padding(.horizontal, Space.m).padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)

            Rectangle().fill(T.rule).frame(height: 1)

            KMono(
                text: "engine + chunking apply on next utterance. rate + pitch saved here; voice tab's global sliders still control playback for this build.",
                size: 9.5, color: T.ink3
            )
            .fixedSize(horizontal: false, vertical: true)
            .padding(Space.m)
        }
    }

    // MARK: - Per-model binding helpers
    //
    // The registry stores overrides as bare UserDefaults values;
    // these bindings translate between the picker/slider state and
    // the registry's set/clear API.

    private func engineBinding(for modelId: String,
                                profile: VoiceProfile) -> Binding<VoiceEngineKind?> {
        let _ = overridesRevision
        return Binding(
            get: { VoiceProfileRegistry.profile(for: modelId).preferredEngine },
            set: { newValue in
                VoiceProfileRegistry.setEngineOverride(newValue, for: modelId)
                overridesRevision &+= 1
            }
        )
    }

    private func strategyBinding(for modelId: String,
                                  profile: VoiceProfile) -> Binding<SemanticChunker.Strategy> {
        let _ = overridesRevision
        return Binding(
            get: {
                switch VoiceProfileRegistry.profile(for: modelId).chunkingStrategy {
                case .minWords: return .sentence
                default:        return VoiceProfileRegistry.profile(for: modelId).chunkingStrategy
                }
            },
            set: { newValue in
                VoiceProfileRegistry.setChunkingStrategyOverride(newValue, for: modelId)
                overridesRevision &+= 1
            }
        )
    }

    private func rateBinding(for modelId: String,
                              profile: VoiceProfile) -> Binding<Double> {
        let _ = overridesRevision
        return Binding(
            get: { VoiceProfileRegistry.profile(for: modelId).defaultTTSRate },
            set: {
                VoiceProfileRegistry.setRateOverride($0, for: modelId)
                overridesRevision &+= 1
            }
        )
    }

    private func pitchBinding(for modelId: String,
                               profile: VoiceProfile) -> Binding<Double> {
        let _ = overridesRevision
        return Binding(
            get: { VoiceProfileRegistry.profile(for: modelId).defaultTTSPitch },
            set: {
                VoiceProfileRegistry.setPitchOverride($0, for: modelId)
                overridesRevision &+= 1
            }
        )
    }

    @ViewBuilder
    private func sliderRow(label: String,
                            value: Binding<Double>,
                            range: ClosedRange<Double>,
                            format: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                KMono(text: label, size: 11.5, color: T.ink)
                Spacer()
                KMono(text: String(format: format, value.wrappedValue),
                       size: 11, color: T.ink2)
            }
            Slider(value: value, in: range, step: 0.05)
                .tint(T.accent)
                .accessibilityLabel(LocalizationService.shared.t(label))
                .accessibilityValue(String(format: format, value.wrappedValue))
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.s)
    }

    // MARK: - Model status

    private var modelsSection: some View {
        KSection(title: "engine status") {
            VoiceStatusView().padding(.horizontal, Space.m)
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func sliderBlock(
        label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String,
        scale: Double = 1.0,
        last: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                KMono(text: label, size: 11.5, color: T.ink)
                Spacer()
                KMono(text: String(format: format, value.wrappedValue * scale),
                       size: 11, color: T.ink2)
            }
            Slider(value: value, in: range, step: 0.05)
                .tint(T.accent)
                .accessibilityLabel(LocalizationService.shared.t(label))
                .accessibilityValue(String(format: format, value.wrappedValue * scale))
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    @ViewBuilder
    private func engineStateBadge(_ state: VoiceModelState) -> some View {
        switch state {
        case .ready:    KStatusBadge(glyph: .ready, label: "ready", color: T.good)
        case .loading:  KStatusBadge(glyph: .streaming, label: "loading", color: T.warn)
        case .failed:   KStatusBadge(glyph: .remote, label: "error", color: T.bad)
        case .unloaded: KStatusBadge(glyph: .remote, label: "not loaded", color: T.ink3)
        }
    }
}
