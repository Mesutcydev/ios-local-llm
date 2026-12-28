import SwiftUI
import Speech

// MARK: - VoiceLibraryView
// The Voice tab, in the Workspace design language (see WorkspaceKit.swift).
//
// Talk-first surface: a model status bar, the session title with a live
// timer, the concentric-ring talk control that starts/stops the hands-free
// conversation inline, and a settings inset list (voice, speech engine,
// listening). All data loading, pickers and services are the same ones the
// previous library screen drove — only the presentation changed.

struct VoiceLibraryView: View {
    /// True only while the Voice tab is the selected tab. Threaded in from
    /// ContentView (`selectedTab == .voice`) because iOS `TabView` does NOT
    /// reliably fire `.onDisappear` on a tab swap — the session timer's
    /// timeline must freeze off this reliable signal, not just
    /// `.onDisappear`, or it keeps ticking behind the active tab.
    var isActive: Bool = true

    @ObservedObject private var voice = VoiceService.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var conversation = VoiceConversationService.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    @State private var showModelPicker = false
    @State private var showVoiceSettings = false
    @State private var showVoicePicker = false
    @State private var showEnginePicker = false
    @State private var showSTTPicker = false
    @State private var showConversation = false
    @State private var showQuickHelp = false
    /// When the current hands-free session started. nil while idle — drives
    /// the "00:00" timer next to the title.
    @State private var sessionStart: Date?
    // Cached so we don't re-enumerate AVSpeechSynthesisVoice.speechVoices()
    // (100+ system voices) on every body evaluation.
    @State private var allVoices: [VoiceOption] = []
    @State private var voicesLoaded = false

    private var voices: [VoiceOption] { allVoices }

    private func reloadVoices() {
        allVoices = voice.availableVoicesForCurrentEngine
        voicesLoaded = true
    }

    private var current: VoiceOption? {
        voices.first { $0.id == settings.voiceID } ?? voices.first
    }

    var body: some View {
        ZStack {
            WS.bg(oled: settings.appearance == "oled")
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: WS.sectionGap) {
                    statusBarRow
                    titleRow
                    talkBlock
                    settingsList
                    actionRow
                }
                .padding(.horizontal, WS.screenPadding)
                .padding(.top, WS.rowGap)
                .padding(.bottom, WS.blockGap)
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("voice.workspace.scroll")
        }
        .onAppear {
            if sessionStart != nil && conversation.phase == .idle {
                sessionStart = nil
            }
        }
        .onChange(of: conversation.phase) { _, phase in
            if phase == .idle {
                sessionStart = nil
            }
        }
        .onChange(of: isActive) { _, active in
            // iOS TabView does not reliably fire .onDisappear on tab switches.
            // Suspend an inline voice session when leaving the Voice tab so
            // mic/VAD never stay live behind another tab.
            if !active && !showConversation && conversationActive {
                conversation.suspend()
                sessionStart = nil
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Suspend an inline voice session when backgrounded so mic/VAD
            // and the 30fps ring timeline never stay alive off-screen.
            if newPhase == .background && !showConversation && conversationActive {
                conversation.suspend()
                sessionStart = nil
            }
        }
        .task {
            await voice.load()
            await voice.systemEngine.refreshVoices()
            reloadVoices()
        }
        .onChange(of: settings.voiceEngine) { _, _ in reloadVoices() }
        .sheet(isPresented: $showModelPicker) {
            AssistantModelPickerView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showVoiceSettings) {
            NavigationStack {
                VoiceSettingsView()
            }
            .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showVoicePicker, onDismiss: { reloadVoices() }) {
            VoicePickerSheet(
                voices: voices,
                voicesLoaded: voicesLoaded,
                selectedID: current?.id,
                localization: loc,
                onSelect: { id in settings.voiceID = id },
                onPreview: { previewVoice($0) })
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showEnginePicker, onDismiss: { reloadVoices() }) {
            VoiceModelPickerView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showSTTPicker) {
            ListeningPickerSheet()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showConversation,
               onDismiss: {
                   VoiceConversationService.shared.stop()
                   sessionStart = nil
               }) {
            VoiceConversationView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showQuickHelp) {
            QuickHelpSheet(screen: .voice)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
    }

    // MARK: Model status bar

    private var statusBarRow: some View {
        HStack(spacing: WS.rowGap) {
            WSModelStatusBar(
                name: assistant.activeModel.displayName,
                spec: modelSpec,
                state: modelState,
                action: {
                    showModelPicker = true
                })
            WSIconButton(systemName: "slider.horizontal.3",
                         accessibilityLabel: loc.t("Voice settings"),
                         accessibilityIdentifier: "voice.settings") {
                showVoiceSettings = true
            }
            WSIconButton(systemName: "questionmark.circle",
                         accessibilityLabel: loc.t("Voice guide"),
                         accessibilityIdentifier: "voice.help") {
                showQuickHelp = true
            }
        }
    }

    /// "3B · Q4" — parameters and compact quant of the conversation model.
    private var modelSpec: String {
        let repoID = assistant.activeModel.repoID
        let parts = [WorkspaceModelSpec.paramsLabel(forID: repoID),
                     WorkspaceModelSpec.shortQuant(
                        WorkspaceModelSpec.quantLabel(forID: repoID))]
        let shown = parts.compactMap { $0 }
        return shown.isEmpty ? "—" : shown.joined(separator: " · ")
    }

    /// "Ready" or "Loading 62%" for the conversation model.
    private var modelState: String {
        switch assistant.state {
        case .ready, .generating:
            return loc.t("Ready")
        case .loading(let message):
            if let percent = Self.percentage(in: message) {
                return "\(loc.t("Loading")) \(Int(percent * 100))%"
            }
            return loc.t("Loading")
        case .failed:
            return loc.t("Error")
        case .unloaded:
            return loc.t("Idle")
        }
    }

    /// Pulls a 0…1 fraction out of messages like "Downloading 47%".
    private static func percentage(in message: String) -> Double? {
        guard let percentIdx = message.firstIndex(of: "%") else { return nil }
        let prefix = message[..<percentIdx]
        var digits = ""
        for ch in prefix.reversed() {
            if ch.isWholeNumber { digits.append(ch) } else if !digits.isEmpty { break }
        }
        digits = String(digits.reversed())
        guard let n = Int(digits), (0...100).contains(n) else { return nil }
        return Double(n) / 100.0
    }

    // MARK: Title + session timer

    private var titleRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(loc.t("Voice"))
                .wsFont(WS.largeTitleSize, .semibold, tracking: WS.titleKerning)
                .foregroundStyle(WS.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: WS.rowGap)
            sessionTimer
        }
    }

    /// mm:ss since the hands-free session started; frozen while idle.
    private var sessionTimer: some View {
        TimelineView(.animation(minimumInterval: 0.5,
                                paused: sessionStart == nil || !isActive)) { ctx in
            let elapsed = sessionStart.map { ctx.date.timeIntervalSince($0) } ?? 0
            Text(Self.mmss(elapsed))
                .wsFont(WS.captionTextSize, .regular, mono: true)
                .foregroundStyle(WS.secondary)
                .monospacedDigit()
                .accessibilityLabel(Text(loc.t("Session time")))
        }
    }

    private static func mmss(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: Talk control

    /// True for every live phase — rings breathe during listening, thinking
    /// and speaking alike, with the matching level source.
    private var conversationActive: Bool {
        switch conversation.phase {
        case .idle, .failed, .paused: return false
        case .listening, .thinking, .speaking: return true
        }
    }

    private var talkBlock: some View {
        VStack(spacing: WS.sectionGap) {
            WSTalkControl(
                listening: conversationActive,
                level: {
                    conversation.phase == .speaking
                        ? VoiceVisualLevelStore.shared.playbackLevel
                        : VoiceVisualLevelStore.shared.micLevel
                },
                action: { toggleTalk() })
            helperLine
        }
        .frame(maxWidth: .infinity)
    }

    private func toggleTalk() {
        switch conversation.phase {
        case .idle, .paused:
            HapticManager.impact(.medium)
            Task {
                if await conversation.start() {
                    sessionStart = Date()
                }
            }
        case .listening, .thinking, .speaking:
            HapticManager.impact(.light)
            conversation.stop()
            sessionStart = nil
        case .failed:
            HapticManager.impact(.medium)
            Task {
                if await conversation.start() {
                    sessionStart = Date()
                }
            }
        }
    }

    /// Status feedback where the mockup's static helper line sits.
    @ViewBuilder
    private var helperLine: some View {
        switch conversation.phase {
        case .idle:
            Text(String(format: loc.t("Tap to talk. %@ answers in about half a second."),
                        voiceDisplayName))
                .wsFont(WS.secondaryTextSize, .regular)
                .foregroundStyle(WS.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        case .listening:
            Text(loc.t("Listening…"))
                .wsFont(WS.secondaryTextSize, .semibold)
                .foregroundStyle(WS.ink)
        case .thinking:
            Text(loc.t("Thinking…"))
                .wsFont(WS.secondaryTextSize, .semibold)
                .foregroundStyle(WS.ink)
        case .speaking:
            Text(loc.t("Speaking…"))
                .wsFont(WS.secondaryTextSize, .semibold)
                .foregroundStyle(WS.ink)
        case .paused:
            Text(loc.t("Paused. Tap to resume."))
                .wsFont(WS.secondaryTextSize, .regular)
                .foregroundStyle(WS.secondary)
        case .failed(let message):
            VStack(spacing: Space.s) {
                Text(message)
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if message.localizedCaseInsensitiveContains("permission") {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    } label: {
                        Text(loc.t("Open Settings"))
                            .wsFont(WS.secondaryTextSize, .semibold)
                            .foregroundStyle(WS.ink)
                            .padding(.horizontal, Space.m)
                            .frame(minHeight: Size.control)
                            .background(WS.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(WS.cardBorder, lineWidth: WS.border))
                    }
                    .buttonStyle(WSPressStyle())
                    .accessibilityIdentifier("voice.openSettings")
                }
            }
        }
    }

    private var voiceDisplayName: String {
        current?.name ?? loc.t("The assistant")
    }

    // MARK: Settings inset list

    private var settingsList: some View {
        WSInsetList(rows: [
            WSInsetRow(title: loc.t("Voice"),
                       value: voiceValue,
                       identifier: "voice.row.voice") {
                HapticManager.impact(.light)
                showVoicePicker = true
            },
            WSInsetRow(title: loc.t("Speech engine"),
                       value: voice.currentEngineKind.displayName,
                       identifier: "voice.row.engine") {
                HapticManager.impact(.light)
                showEnginePicker = true
            },
            WSInsetRow(title: loc.t("Listening"),
                       value: listeningValue,
                       identifier: "voice.row.listening") {
                HapticManager.impact(.light)
                showSTTPicker = true
            },
        ])
    }

    /// "Martha · American" — voice name plus a locale demonym.
    private var voiceValue: String {
        guard let v = current else { return loc.t("Default") }
        return [v.name, Self.localeDemonym(v.locale)]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var listeningValue: String {
        switch settings.sttProvider {
        case "whisper":     return whisperLabel
        case "appleSpeech": return loc.t("Apple SpeechAnalyzer")
        default:            return loc.t("Apple Speech")
        }
    }

    private var whisperLabel: String {
        guard let path = WhisperModelCatalog.installedModelPath() else {
            return loc.t("Whisper")
        }
        let name = (path as NSString).lastPathComponent
        if name == WhisperModelCatalog.turboFilename { return "Whisper Large Turbo" }
        if name == WhisperModelCatalog.smallMultiFilename { return "Whisper Small" }
        return "Whisper Base"
    }

    // MARK: Action row (Preview 1/3 · Start Session 2/3)

    private var actionRow: some View {
        Group {
            if textSize.isAccessibilitySize {
                VStack(spacing: WS.rowGap) {
                    previewButton
                    startSessionButton
                }
            } else {
                SplitOneTwoLayout(spacing: WS.rowGap) {
                    previewButton
                    startSessionButton
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var previewButton: some View {
        WSSecondaryButton(title: loc.t("Preview"),
                          systemImage: voice.isPlaying ? "stop.fill" : "play.fill") {
            previewCurrent()
        }
    }

    private var startSessionButton: some View {
        WSPrimaryButton(title: loc.t("Start Session")) {
            showConversation = true
        }
    }

    private func previewCurrent() {
        guard let v = current else { return }
        previewVoice(v)
    }

    /// Tapping the voice that's CURRENTLY playing = stop. Tapping a
    /// DIFFERENT voice switches to it (speak() stops any current playback
    /// internally) — the same rule the old library rows used, so selection
    /// never silently failed mid-preview.
    private func previewVoice(_ v: VoiceOption) {
        HapticManager.impact(.light)
        // Suspend inline hands-free listening so preview playback isn't
        // transcribed back into the mic or forced onto the HFP record route.
        if conversationActive {
            conversation.suspend()
            sessionStart = nil
        }
        if voice.isPlaying && v.id == settings.voiceID {
            voice.stop()
            return
        }
        // Localize the TEMPLATE then interpolate — interpolating first made
        // the lookup key include the voice name, so it never matched a
        // translation and the phrase was always English.
        settings.voiceID = v.id
        voice.speak(String(format: loc.t("Hi, I'm %@. This is how I sound."), v.name))
    }

    /// "en-US" → "American", "en-GB" → "British", else the language name.
    private static func localeDemonym(_ code: String) -> String {
        let region = code.split(separator: "-").last.map(String.init) ?? ""
        let demonyms = [
            "US": "American", "GB": "British", "AU": "Australian",
            "IN": "Indian", "CA": "Canadian", "IE": "Irish",
            "ZA": "South African", "NZ": "New Zealand",
            "TR": "Turkish", "ES": "Spanish", "MX": "Mexican",
            "FR": "French", "DE": "German", "IT": "Italian",
            "BR": "Brazilian", "PT": "Portuguese", "JP": "Japanese",
            "CN": "Chinese", "KR": "Korean", "RU": "Russian",
            "SA": "Saudi", "NL": "Dutch", "SE": "Swedish", "PL": "Polish",
        ]
        if let demonym = demonyms[region.uppercased()] { return demonym }
        return Locale.current.localizedString(forLanguageCode: String(code.prefix(2))) ?? ""
    }
}

// MARK: - VoicePickerSheet
// The "Voice" row's picker: every voice for the active speech engine.
// Selecting a voice also previews it — the same behavior the old library
// rows had, now reachable from the Workspace settings list.

private struct VoicePickerSheet: View {
    let voices: [VoiceOption]
    let voicesLoaded: Bool
    let selectedID: String?
    @ObservedObject var localization: LocalizationService
    let onSelect: (String) -> Void
    let onPreview: (VoiceOption) -> Void

    @Environment(\.dismiss) private var dismiss
    // Apple's system engine enumerates 100+ voices — keep the library's
    // local search reachable from the Workspace picker too.
    @State private var query = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: WS.sectionGap) {
                    HStack(spacing: WS.rowGap) {
                        Image(systemName: "magnifyingglass")
                            .wsFont(WS.iconGlyphSize, .regular)
                            .foregroundStyle(WS.secondary)
                            .accessibilityHidden(true)
                        TextField(localization.t("Search voices"), text: $query)
                            .wsFont(WS.rowTextSize, .regular)
                            .foregroundStyle(WS.ink)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                        if !query.isEmpty {
                            Button {
                                query = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .wsFont(WS.iconGlyphSize, .regular)
                                    .foregroundStyle(WS.secondary)
                                    .frame(minWidth: WS.iconSize, minHeight: WS.iconSize)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(WSPressStyle())
                            .accessibilityLabel(localization.t("Clear search"))
                        }
                    }
                    .padding(.horizontal, WS.cardPadding)
                    .frame(minHeight: WS.barHeight)
                    .background(WS.surface,
                                in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                                     style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: WS.buttonRadius, style: .continuous)
                            .strokeBorder(WS.cardBorder, lineWidth: WS.border))

                    LazyVStack(spacing: 0) {
                    if !voicesLoaded {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, WS.blockGap)
                    } else if voices.isEmpty {
                        Text(localization.t("No voices available for this engine."))
                            .wsFont(WS.secondaryTextSize, .regular)
                            .foregroundStyle(WS.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, WS.blockGap)
                    } else if filtered.isEmpty {
                        Text(localization.t("No voices match."))
                            .wsFont(WS.secondaryTextSize, .regular)
                            .foregroundStyle(WS.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, WS.blockGap)
                    } else {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { index, voice in
                            if index > 0 {
                                Rectangle()
                                    .fill(WS.hairline)
                                    .frame(height: WS.border)
                            }
                            voiceRow(voice)
                        }
                    }
                    }
                    .background(WS.surface,
                                in: RoundedRectangle(cornerRadius: WS.cardRadius,
                                                     style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous)
                            .strokeBorder(WS.cardBorder, lineWidth: WS.border))
                    .clipShape(RoundedRectangle(cornerRadius: WS.cardRadius,
                                                style: .continuous))
                }
                .padding(.horizontal, WS.screenPadding)
                .padding(.top, WS.rowGap)
            }
            .background(WS.bg(oled: AppSettings.shared.appearance == "oled").ignoresSafeArea())
            .navigationTitle(localization.t("Voice"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localization.t("Done")) { dismiss() }
                        .foregroundStyle(WS.ink)
                }
            }
        }
    }

    private var filtered: [VoiceOption] {
        guard !query.isEmpty else { return voices }
        return voices.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || ($0.description ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private func voiceRow(_ voice: VoiceOption) -> some View {
        let isCurrent = voice.id == selectedID
        return Button {
            onSelect(voice.id)
            onPreview(voice)
        } label: {
            HStack(spacing: WS.cardPadding) {
                VStack(alignment: .leading, spacing: WS.hairGap) {
                    Text(voice.name)
                        .wsFont(WS.rowTextSize, .semibold)
                        .foregroundStyle(WS.ink)
                        .lineLimit(1)
                    Text(subtitle(voice))
                        .wsFont(WS.captionTextSize, .regular)
                        .foregroundStyle(WS.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: WS.hairGap)
                Image(systemName: isCurrent
                      ? "checkmark.circle.fill" : "play.fill")
                    .wsFont(WS.iconGlyphSize, .medium)
                    .foregroundStyle(isCurrent ? WS.ink : WS.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, WS.cardPadding)
            .frame(minHeight: WS.rowHeight + WS.rowGap)
            .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityLabel(Text("\(voice.name), \(subtitle(voice))"))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func subtitle(_ voice: VoiceOption) -> String {
        let desc = voice.description?.isEmpty == false ? voice.description! : ""
        let locale = Locale.current.localizedString(
            forLanguageCode: String(voice.locale.prefix(2))) ?? voice.locale
        return [desc, locale].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - ListeningPickerSheet
// The "Listening" row's picker: speech-to-text provider, mirroring the
// Settings › Voice controls (system recognizer / on-device Whisper, plus
// Apple SpeechAnalyzer on iOS 26).

private struct ListeningPickerSheet: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: WS.sectionGap) {
                    if #available(iOS 26, *), SpeechTranscriber.isAvailable {
                        providerRow(label: loc.t("Apple SpeechAnalyzer"),
                                    value: "appleSpeech")
                    }
                    providerRow(label: loc.t("System recognizer"),
                                value: "system")
                    providerRow(label: loc.t("Whisper (on-device)"),
                                value: "whisper")
                    if settings.sttProvider == "whisper" && !WhisperModelCatalog.isInstalled {
                        Text(loc.t("No Whisper model installed yet. Download one from the Models tab."))
                            .wsFont(WS.captionTextSize, .regular)
                            .foregroundStyle(WS.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, WS.screenPadding)
                .padding(.top, WS.rowGap)
            }
            .background(WS.bg(oled: settings.appearance == "oled").ignoresSafeArea())
            .navigationTitle(loc.t("Listening"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t("Done")) { dismiss() }
                        .foregroundStyle(WS.ink)
                }
            }
        }
    }

    @ViewBuilder
    private func providerRow(label: String, value: String) -> some View {
        Button {
            HapticManager.selection()
            settings.sttProvider = value
        } label: {
            HStack(spacing: WS.cardPadding) {
                Text(label)
                    .wsFont(WS.rowTextSize, .regular)
                    .foregroundStyle(WS.ink)
                    .lineLimit(1)
                Spacer(minLength: WS.hairGap)
                Image(systemName: settings.sttProvider == value
                      ? "checkmark.circle.fill" : "circle")
                    .wsFont(WS.iconGlyphSize, .medium)
                    .foregroundStyle(settings.sttProvider == value
                                     ? WS.ink : WS.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, WS.cardPadding)
            .frame(minHeight: WS.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityAddTraits(settings.sttProvider == value ? .isSelected : [])
        .background(WS.surface,
                    in: RoundedRectangle(cornerRadius: WS.cardRadius,
                                         style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous)
                .strokeBorder(WS.cardBorder, lineWidth: WS.border))
    }
}

/// 1:2 horizontal split layout that preserves natural Dynamic Type height
/// without GeometryReader height clamping or negative widths.
private struct SplitOneTwoLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }
        let width = max(0, proposal.width ?? 0)
        let inner = max(0, width - spacing)
        let firstW = inner / 3
        let secondW = max(0, inner - firstW)
        let s0 = subviews[0].sizeThatFits(ProposedViewSize(width: firstW, height: proposal.height))
        let s1 = subviews[1].sizeThatFits(ProposedViewSize(width: secondW, height: proposal.height))
        return CGSize(width: width > 0 ? width : s0.width + spacing + s1.width,
                      height: max(s0.height, s1.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            subviews.first?.place(at: bounds.origin, proposal: proposal)
            return
        }
        let inner = max(0, bounds.width - spacing)
        let firstW = inner / 3
        let secondW = max(0, inner - firstW)
        subviews[0].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: firstW, height: bounds.height)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.minX + firstW + spacing, y: bounds.minY),
            proposal: ProposedViewSize(width: secondW, height: bounds.height)
        )
    }
}

// MARK: - Previews

#Preview("Voice · Light") {
    VoiceLibraryView()
        .preferredColorScheme(.light)
}

#Preview("Voice · Dark") {
    VoiceLibraryView()
        .preferredColorScheme(.dark)
}
