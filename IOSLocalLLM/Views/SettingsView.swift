import Speech
import SwiftUI

// MARK: - SettingsView

struct SettingsView: View {
    @ObservedObject private var settings   = AppSettings.shared
    @ObservedObject private var assistant: CodingAssistantService
    @ObservedObject private var fastVLM    = FastVLMService.shared
    @ObservedObject private var voiceServiceObs = VoiceService.shared
    @ObservedObject private var loc        = LocalizationService.shared
    @ObservedObject private var hfToken    = HFTokenStore.shared
    @ObservedObject private var personaStore = PersonaStore.shared
    @ObservedObject private var downloadCenter = ModelDownloadCenter.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.koduTheme) private var T

    /// Optional callback invoked when the user taps "Show onboarding again".
    /// Lets the presenting host defer flipping `hasSeenOnboarding = false`
    /// until the Settings sheet finishes dismissing so the sheet and the
    /// `.fullScreenCover` never collide in the same frame.
    var onShowOnboardingAgain: (() -> Void)? = nil

    @State private var settingsSearch = ""
    @State private var showingHFTokenSheet: Bool = false
    #if !targetEnvironment(macCatalyst)
    /// nil = default "Silver" icon; "AppIconClassic" = previous pink mark.
    @State private var activeIconName: String? = UIApplication.shared.alternateIconName
    #endif
    /// Presents the onboarding model picker as a sheet so existing
    /// users (already past the original 3-page onboarding) can run
    /// the new picker without uninstalling.
    @State private var showingModelPickerSheet: Bool = false
    @State private var showingKnowledgeBase: Bool = false
    @State private var showingMCPSettings: Bool = false
    @ObservedObject private var knowledgeBase = KnowledgeBaseService.shared
    @ObservedObject private var mcpManager = MCPManager.shared

    private var fastVLMStatus: FastVLMComponentStatus { fastVLM.componentStatus }
    private var fastVLMDebugInfo: FastVLMDebugInfo?   { fastVLM.debugInfo }
    /// Filled once OnDevice: AI Image Studio is live on the App Store.
    /// Keeping this nil makes the promo visible without exposing a dead link.
    private static let imageStudioAppStoreURL: URL? = nil
    private static let imageStudioWebsiteURL = URL(string: "https://mesut.uk/apps/ondeviceimage")!
    private static let vampAppStoreURL = URL(string: "https://apps.apple.com/us/app/vamp-control-remote-desktop/id6762654508")!
    private static let vampAppName = "Vamp Control: Remote Desktop" // brand name, not translated
    private static let sourceRepository = "https://github.com/Mesutcydev/ios-local-llm"
    private static let sourceRepositoryURL = URL(string: sourceRepository)!
    private static let sourceCloneCommand = "$ git clone " + sourceRepository // shell text, not translated
    private static let sourceLicenseName = "MIT" // license name, not translated

    init(
        assistant: CodingAssistantService,
        onShowOnboardingAgain: (() -> Void)? = nil
    ) {
        self.assistant = assistant
        self.onShowOnboardingAgain = onShowOnboardingAgain
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    // Top-level category index. Replaces the previous flat
                    // 13-section scroll, which dumped every preference,
                    // status panel, and diagnostic on the same screen and
                    // overwhelmed first-time users. Each row navigates to a
                    // focused sub-screen that still hosts the original
                    // KSection bodies — same content, less noise.
                    VStack(spacing: 0) {
                        ForEach(filteredCategories) { cat in
                            if cat != filteredCategories.first {
                                Divider().padding(.leading, Size.control + Space.s + Space.m)
                            }
                            NavigationLink {
                                categoryDestination(cat)
                            } label: {
                                SettingsNavigationRow(title: loc.t(cat.title), subtitle: loc.t(cat.subtitle), icon: cat.icon)
                                    .accessibilityIdentifier("settings.category.\(cat.rawValue)")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .background(T.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                    // Same edge as the system search field above.
                    .padding(.horizontal, Space.screenMargin)

                    if filteredCategories.isEmpty {
                        ContentUnavailableView.search(text: settingsSearch)
                    }

                    if settingsSearch.isEmpty {
                        openSourceBanner
                            .padding(.horizontal, Space.screenMargin)
                            .padding(.top, Space.l)
                        vampPromoCard
                            .padding(.horizontal, Space.screenMargin)
                            .padding(.top, Space.m)
                    }
                }
                .padding(.top, Space.s)
                .padding(.bottom, Space.l)
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
            }
            .background(LiquidPinkBackdrop())
            .searchable(text: $settingsSearch, placement: .navigationBarDrawer(displayMode: .always), prompt: loc.t("Search settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }
                        .accessibilityIdentifier("settings.close")
                }
                ToolbarItem(placement: .principal) {
                    Text(loc.t("Settings")).font(T.sans(16, .semibold)).foregroundColor(T.ink)
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        // SwiftUI sheets don't inherit `.preferredColorScheme` from the
        // root WindowGroup in iOS 18, so the appearance Picker's underlying
        // UISegmentedControl stayed in the OLD scheme after the user toggled
        // it — the unselected option washed out against the new theme bg
        // and looked greyed/un-tappable. Re-apply here so the sheet tracks
        // the same setting as the rest of the app.
        .preferredColorScheme(settings.resolvedColorScheme)
        .sheet(isPresented: $showingHFTokenSheet) {
            HFTokenSheet()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showingKnowledgeBase) {
            KnowledgeBaseView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showingMCPSettings) {
            MCPSettingsView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showingModelPickerSheet) {
            NavigationStack {
                OnboardingModelPickerView {
                    showingModelPickerSheet = false
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close", systemImage: "xmark") { showingModelPickerSheet = false }
                            .font(T.sans(15))
                            .foregroundColor(T.ink2)
                    }
                }
                .toolbarBackground(.hidden, for: .navigationBar)
            }
            .preferredColorScheme(settings.resolvedColorScheme)
        }
    }

    // MARK: - Category index
    //
    // Top-level navigation pattern: six categories that route to focused
    // sub-screens. iOS Settings.app pattern (group → sub-page) preserves
    // discoverability while collapsing the at-a-glance complexity from
    // 13 sections to 6 rows. The sub-pages render the original KSection
    // bodies inline, so no content was lost — only the firehose.

    enum SettingsCategory: String, CaseIterable, Identifiable {
        case appearance
        case modelsAI
        case capture
        case voice
        case system
        case privacyLegal
        case userGuide
        case about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .userGuide:    return LocalizationService.shared.t("Help")
            case .capture:      return LocalizationService.shared.t("Capture & Lens")
            case .modelsAI:     return LocalizationService.shared.t("Models & Assistant")
            case .voice:        return LocalizationService.shared.t("Voice")
            case .appearance:   return LocalizationService.shared.t("Appearance & Language")
            case .system:       return LocalizationService.shared.t("Advanced & Diagnostics")
            case .privacyLegal: return LocalizationService.shared.t("Privacy & Data")
            case .about: return LocalizationService.shared.t("About")
            }
        }

        var subtitle: String {
            switch self {
            case .userGuide:    return LocalizationService.shared.t("User guide and getting started")
            case .capture:      return LocalizationService.shared.t("analysis mode, camera, detection")
            case .modelsAI:     return LocalizationService.shared.t("Assistant, API keys, models")
            case .voice:        return LocalizationService.shared.t("engine, voice, audio, behavior")
            case .appearance:   return LocalizationService.shared.t("theme, language, interface")
            case .system:       return LocalizationService.shared.t("status, thermal, developer tools")
            case .privacyLegal: return LocalizationService.shared.t("Cloud sync, parental controls, reset and legal notices")
            case .about: return LocalizationService.shared.t("App information, website and source code")
            }
        }

        var icon: String {
            switch self {
            case .userGuide:    return "book.closed"
            case .capture:      return "camera.viewfinder"
            case .modelsAI:     return "brain"
            case .voice:        return "waveform"
            case .appearance:   return "paintpalette"
            case .system:       return "gauge.with.dots.needle.bottom.50percent"
            case .privacyLegal: return "lock.shield"
            case .about: return "info.circle"
            }
        }
    }

    private var filteredCategories: [SettingsCategory] {
        let words = settingsSearch.split(whereSeparator: \.isWhitespace)
        return SettingsCategory.allCases.filter { category in
            let keywords: String
            switch category {
            case .appearance: keywords = "theme dark light OLED haptics icon language"
            case .modelsAI: keywords = "download Hugging Face token Wi-Fi sampling temperature knowledge documents API MCP servers tools"
            case .voice: keywords = "speech microphone audio TTS STT transcription"
            case .capture: keywords = "camera vision OCR detection"
            case .system: keywords = "memory RAM thermal safety timeout FPS diagnostics"
            case .privacyLegal: keywords = "privacy sync iCloud parental children delete wipe data licenses"
            case .userGuide: keywords = "help guide setup"
            case .about: keywords = "website GitHub version source repository"
            }
            let text = [loc.t(category.title), loc.t(category.subtitle), keywords].joined(separator: " ")
            return words.allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
        }
    }

    // Privacy hero — quiet card with the on-device promise.
    private var privacyHero: some View {
        HStack(spacing: Space.s) {
            ZStack {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(T.surface2)
                    .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .stroke(T.rule, lineWidth: 1))
                Image(systemName: "lock.fill")
                    .font(.system(.title3, weight: .semibold)).foregroundColor(T.ink)
            }
            .frame(width: Size.feature, height: Size.feature)
            VStack(alignment: .leading, spacing: Space.hair) {
                Text(loc.t("On-device & private"))
                    .font(T.sans(17, .bold)).foregroundColor(T.ink)
                Text(loc.t("No account required for local models. Network features are optional."))
                    .font(T.sans(13)).foregroundColor(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Space.m)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
    }

    @ViewBuilder
    private func categoryDestination(_ cat: SettingsCategory) -> some View {
        if cat == .userGuide {
            UserGuideView()
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
        } else {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    KCaption(text: "SETTINGS")
                    KPageTitle(title: cat.title.capitalized, size: 28)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.m)
                .padding(.top, Space.s)
                .padding(.bottom, Space.xxs)

                switch cat {
                case .userGuide:
                    EmptyView()
                case .capture:
                    analysisModeSection
                    fastvlmPipelineSection
                case .modelsAI:
                    modelsSection
                    assistantSection
                    apiSettingsSection
                case .voice:
                    voiceSection
                case .appearance:
                    uiSection
                case .system:
                    systemStatusSection
                    thermalProtectionSection
                    developerSection
                case .about:
                    aboutSection
                    imageStudioBanner.padding(Space.m)
                case .privacyLegal:
                    privacyHero.padding(Space.m)
                    CloudSyncSettingsSection()
                    AgeAssuranceSettingsView()
                    ImageParentalControlsView()
                    privacyResetSection
                    legalSection
                }
            }
            .padding(.bottom, Space.l)
        }
        .background(LiquidPinkBackdrop())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }
                        .accessibilityIdentifier("settings.close")
                }
            }
        }
    }

    // MARK: - Sections

    // MARK: - Analysis Mode Section

    private var analysisModeSection: some View {
        KSection(title: "analysis_mode") {
            VStack(alignment: .leading, spacing: Space.s) {
                Picker("Mode", selection: $settings.analysisMode) {
                    ForEach(AnalysisMode.allCases) { mode in
                        Label(mode.displayName, systemImage: mode.systemImage).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                let mode = AnalysisMode(rawValue: settings.analysisMode) ?? .code
                Text(mode == .code
                     ? "Extracts source code from the detected region and generates a code review."
                     : "Describes what the camera sees — useful for diagrams, whiteboards, UI screenshots, or any non-code scene.")
                    .font(T.sans(11))
                    .foregroundColor(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.m)
        }
    }

    private var modelsSection: some View {
        KSection(title: "models") {
            // Downloads are managed in the Models tab.
            Button {
                dismiss()
                AppBridge.shared.requestTab(.models)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(.callout))
                        .foregroundColor(T.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.accentSoft))
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text("Download models")
                            .font(T.sans(13, .semibold))
                            .foregroundColor(T.ink)
                        KMono(text: "Local language, vision and voice models", size: 10, color: T.ink3, mono: false)
                    }
                    Spacer()
                    downloadStatusBadge
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Rectangle().fill(T.rule).frame(height: 1)

            // Onboarding picker re-entry — existing users who already
            // passed the original 3-page onboarding never saw the new
            // model-picker step. This row presents it as a sheet so
            // they can pick fresh defaults without uninstalling.
            Button {
                showingModelPickerSheet = true
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "checkmark.circle.badge.questionmark")
                        .font(.system(.subheadline))
                        .foregroundColor(T.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.accentSoft))
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text("Pick models again")
                            .font(T.sans(13, .semibold))
                            .foregroundColor(T.ink)
                        KMono(text: "Open the guided model picker", size: 10, color: T.ink3, mono: false)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)

            Rectangle().fill(T.rule).frame(height: 1)

            // Multi-GB model downloads on cellular can burn through a data
            // plan in minutes — let users restrict them to Wi-Fi. Kept on the
            // everyday card (it's a meaningful choice, not pipeline internals).
            KRow(label: "Wi-Fi only downloads", trailing: {
                KToggle(isOn: $settings.wifiOnlyDownloads)
            })

            // Power-user / pipeline internals collapsed behind "Advanced" so the
            // everyday card stays short. Nothing is removed — one tap away.
            KDisclosureRows(title: "Advanced") {
                Rectangle().fill(T.rule).frame(height: 1)
                KRow(label: "Text detector", trailing: {
                    KMono(text: "Apple Vision · System", size: 10, color: T.ink2, mono: false)
                })
                KRow(label: "Vision encoder", trailing: {
                    KMono(text: "468 MB · Neural Engine", size: 10, color: T.ink2, mono: false)
                })
                KRow(label: "Enable vision encoder", trailing: {
                    KToggle(isOn: $settings.fastVLMEnabled)
                })
                KRow(label: "Memory safety", trailing: {
                    KToggle(isOn: $settings.strictMemoryGate)
                })
                KRow(label: "MLX low-cache / GGUF paging", trailing: {
                    KToggle(isOn: $settings.largeModelLowMemoryEnabled)
                })
                KRow(label: "Expert cache", trailing: {
                    Picker("", selection: $settings.moeCacheOverrideGiB) {
                        Text("Auto").tag(0)
                        ForEach(GGUFLoadPolicy.expertCacheOverrideOptionsGiB(selectedGiB: settings.moeCacheOverrideGiB), id: \.self) { gib in
                            Text("\(gib) GiB").tag(gib)
                        }
                    }
                    .labelsHidden()
                })
                KRow(label: "Cache-biased routing", trailing: {
                    Picker("", selection: $settings.moeRoutingBiasLevel) {
                        Text("Off").tag(0)
                        Text("Gentle").tag(1)
                        Text("Balanced").tag(2)
                        Text("Fast").tag(3)
                    }
                    .labelsHidden()
                })
                KRow(label: "Load timeout", trailing: {
                    HStack(spacing: Space.s) {
                        KMono(text: settings.modelLoadTimeoutSeconds == 0
                                ? "Off"
                                : "\(settings.modelLoadTimeoutSeconds / 60) min",
                              size: 10, color: T.ink2, mono: false)
                        Stepper("", value: $settings.modelLoadTimeoutSeconds,
                                in: 0...1800, step: 60)
                            .labelsHidden()
                    }
                }, last: true)
            }
            Rectangle().fill(T.rule).frame(height: 1)
            // Active assistant model + picker — tap to open the Models tab
            // (the unified hub now owns this flow; the legacy picker sheet
            // is still mounted below for share-extension entry points).
            Button {
                dismiss()
                AppBridge.shared.requestTab(.models)
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "brain")
                        .font(.system(.footnote))
                        .foregroundColor(T.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.accentSoft))
                    VStack(alignment: .leading, spacing: Space.hair) {
                        HStack(spacing: Space.xs) {
                            KMono(
                                text: "Default assistant model",
                                size: 11,
                                color: T.ink3,
                                mono: false
                            )
                            // Surface the selected model's top marker
                            // (Recommended / Best / New) — guidance that
                            // otherwise only appears inside the picker sheet.
                            if let marker = [ModelCapability.recommended, .best, .newRelease]
                                .first(where: { AssistantModelCatalog.currentSelection().displayCapabilities.contains($0) }) {
                                KCapabilityPill(capability: marker, size: .compact)
                            }
                        }
                        // MarqueeText keeps the row height fixed regardless
                        // of which model is selected. The settings sheet
                        // gets cramped when this row grows to two lines
                        // (it shifts the status badge + chevron and forces
                        // the row above to recalculate), so for long HF
                        // ids we slide rather than wrap.
                        MarqueeText(
                            text: AssistantModelCatalog.currentSelection().displayName,
                            font: T.mono(13, .semibold),
                            color: T.ink
                        )
                    }
                    Spacer()
                    assistantStatusBadge
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Voice model picker — parallel to assistant + visual model
            // pickers. Lets the user pick the TTS engine (System / Kitten)
            // from the same Settings → Models hub, with download and
            // health-state surfaced inline.
            Rectangle().fill(T.rule).frame(height: 1)
            Button {
                showVoiceModelPicker = true
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "waveform")
                        .font(.system(.footnote))
                        .foregroundColor(T.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.accentSoft))
                    VStack(alignment: .leading, spacing: Space.hair) {
                        KMono(text: "Voice model", size: 11, color: T.ink3, mono: false)
                        MarqueeText(
                            text: voiceModelDisplayName,
                            font: T.sans(13, .semibold),
                            color: T.ink
                        )
                    }
                    Spacer()
                    voiceModelStatusBadge
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)

            // Persona quick-switcher
            Rectangle().fill(T.rule).frame(height: 1)
            Button {
                showPersonaPicker = true
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: personaStore.active.icon)
                        .font(.system(.footnote))
                        .foregroundColor(personaStore.active.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(RoundedRectangle(cornerRadius: Radius.inner)
                            .fill(personaStore.active.accent.opacity(0.12)))
                    VStack(alignment: .leading, spacing: Space.hair) {
                        KMono(text: "Persona", size: 11, color: T.ink3, mono: false)
                        KMono(text: personaStore.active.name,
                               size: 13, weight: .semibold, color: T.ink, mono: false)
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)

            // Conditional action below the rows
            if case .ready = assistant.state {
                VStack(spacing: 0) {
                    Rectangle().fill(T.rule).frame(height: 1)
                    KSecondaryButton(label: "Unload model (free RAM)",
                                     systemImage: "memorychip",
                                     trailing: nil,
                                     destructive: true) { assistant.unload() }
                        .padding(Space.s)
                }
            } else if case .failed(let msg) = assistant.state {
                VStack(spacing: 0) {
                    Rectangle().fill(T.rule).frame(height: 1)
                    VStack(alignment: .leading, spacing: Space.s) {
                        Text(msg)
                            .font(T.sans(10))
                            .foregroundColor(T.bad)
                            .fixedSize(horizontal: false, vertical: true)
                        KSecondaryButton(label: "Retry loading model",
                                         systemImage: "arrow.clockwise",
                                         trailing: nil) {
                            Task { await assistant.load() }
                        }
                    }
                    .padding(Space.s)
                }
            }
        }
        .sheet(isPresented: $showVoiceModelPicker) {
            VoiceModelPickerView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showPersonaPicker) {
            PersonaPickerView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
    }

    /// Display name for the currently selected voice engine — used by the
    /// "voice model" row in the models section. Parallels the assistant
    /// model name pattern.
    private var voiceModelDisplayName: String {
        let kind = VoiceEngineKind(rawValue: settings.voiceEngine) ?? .appleSystem
        switch kind {
        case .appleSystem: return LocalizationService.shared.t("Apple System Voice")
        case .kittenTTS:   return LocalizationService.shared.t("KittenTTS (neural)")
        case .kokoro:      return LocalizationService.shared.t("Kokoro (neural)")
        case .paradee:     return LocalizationService.shared.t("Paradee (neural)")
        case .supertonic:  return LocalizationService.shared.t("Supertonic (neural)")
        }
    }

    /// Status badge for the voice model row. Mirrors the visual model
    /// picker's status semantics: green = ready, amber = loading, red =
    /// failed. System voice is always ready, so we read the kitten state
    /// only when the preferred engine is Kitten.
    @ViewBuilder
    private var voiceModelStatusBadge: some View {
        let kind = VoiceEngineKind(rawValue: settings.voiceEngine) ?? .appleSystem
        switch kind {
        case .appleSystem:
            KStatusBadge(glyph: .ready, label: "ready", color: T.good)
        case .kittenTTS:
            switch voiceServiceObs.kittenState {
            case .ready:    KStatusBadge(glyph: .ready, label: "ready", color: T.good)
            case .loading:  KStatusBadge(glyph: .streaming, label: "loading", color: T.warn)
            case .failed:   KStatusBadge(glyph: .remote, label: "error", color: T.bad)
            case .unloaded: KStatusBadge(glyph: .remote, label: "off", color: T.ink3)
            }
        case .kokoro, .paradee, .supertonic:
            switch kind == .kokoro ? voiceServiceObs.kokoroState
                : kind == .paradee ? voiceServiceObs.paradeeState : voiceServiceObs.supertonicState {
            case .ready:    KStatusBadge(glyph: .ready, label: "ready", color: T.good)
            case .loading:  KStatusBadge(glyph: .streaming, label: "loading", color: T.warn)
            case .failed:   KStatusBadge(glyph: .remote, label: "error", color: T.bad)
            case .unloaded: KStatusBadge(glyph: .remote, label: "off", color: T.ink3)
            }
        }
    }

    @ViewBuilder
    private var downloadStatusBadge: some View {
        let readyCount = downloadCenter.models.filter { $0.isReady }.count
        let total = downloadCenter.models.count
        let anyActive = downloadCenter.models.contains { $0.state.isActive }

        if anyActive {
            KStatusBadge(glyph: .download, label: "downloading", color: T.warn)
        } else if readyCount == total {
            KStatusBadge(glyph: .ready, label: "all ready", color: T.good)
        } else {
            KMono(text: "\(readyCount)/\(total) ready", size: 10, color: T.ink3, mono: false)
        }
    }

    // MARK: - System Status Section

    @State private var showSystemStatus = false
    @State private var showVoiceModelPicker = false
    @State private var showPersonaPicker = false

    private var systemStatusSection: some View {
        KCollapsibleSection(title: "system_status", defaultExpanded: false) {
            VStack(spacing: 0) {
                HStack(spacing: Space.s) {
                    ZStack {
                        RoundedRectangle(cornerRadius: Radius.inner)
                            .fill(T.good.opacity(0.12))
                            .frame(width: Size.tile, height: Size.tile)
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(.caption, weight: .medium))
                            .foregroundColor(T.good)
                    }
                    statusSummary
                    Spacer()
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)

                Rectangle().fill(T.rule).frame(height: 1)

                Button {
                    showSystemStatus = true
                    HapticManager.impact(.light)
                } label: {
                    HStack(spacing: Space.s) {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.system(.caption))
                            .foregroundColor(T.accent)
                        KMono(text: "Open full diagnostics", size: 11.5, color: T.accent, mono: false)
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.system(.caption2))
                            .foregroundColor(T.ink3)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(isPresented: $showSystemStatus) {
            SystemStatusView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
    }

    @State private var settingsStatusSnap: SystemStatusService.Snapshot = .empty

    @ViewBuilder
    private var statusSummary: some View {
        // Static snapshot — refreshed on view appear, not via observation.
        // This prevents the 2s timer from re-rendering all of Settings.
        let snap = settingsStatusSnap
        HStack(spacing: Space.xs) {
            KMono(text: snap.totalRAM.formattedBytes + " RAM", size: 10, color: T.ink3, mono: false)
            KMono(text: "·", size: 10, color: T.ink4, mono: false)
            KMono(text: snap.supportsNeuralEngine ? "ANE available" : "No ANE",
                   size: 10, color: snap.supportsNeuralEngine ? T.good : T.ink3, mono: false)
            KMono(text: "·", size: 10, color: T.ink4, mono: false)
            KMono(text: snap.modelStorageUsed.formattedBytes + " models",
                   size: 10, color: T.ink3, mono: false)
        }
        .onAppear {
            SystemStatusService.shared.refresh()
            settingsStatusSnap = SystemStatusService.shared.snapshot
        }
    }

    // MARK: - API Settings Section
    //
    // Hugging Face token surface. Mirrors the FastVLM section's
    // typographic rhythm — KSection caption + KRow body + a stack
    // row for the trailing button so the description has room to
    // breathe under the title.

    private var apiSettingsSection: some View {
        KSection(title: "api_settings") {
            // Token row — description + Set/Update button. The trailing
            // button label flips based on whether a token is already
            // saved, so the row carries that state without a separate
            // status pill cluttering the right edge.
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(alignment: .top, spacing: Space.s) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KMono(text: "Hugging Face token", size: 11.5, color: T.ink, mono: false)
                        Text("Required for gated repos (google/gemma-*, meta-llama/*, mistralai/Ministral-*). Stored in Keychain.")
                            .font(T.sans(11))
                            .foregroundColor(T.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                        if let masked = hfToken.maskedPreview {
                            HStack(spacing: Space.xxs) {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(.caption2))
                                    .foregroundColor(T.good)
                                Text(masked)
                                    .font(T.mono(10, .semibold))
                                    .foregroundColor(T.good)
                            }
                            .padding(.top, Space.hair)
                        }
                    }
                    Spacer(minLength: 6)
                    Button {
                        showingHFTokenSheet = true
                        HapticManager.impact(.light)
                    } label: {
                        Text(hfToken.hasToken ? "Update" : "Set token")
                            .font(T.sans(11, .semibold))
                    }
                    .glassButton()
                    .fixedSize()
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)

            Rectangle().fill(T.rule).frame(height: 1)

            // Use token toggle — gates the Authorization header
            // application across all HF requests. Disabled when no
            // token is stored (nothing to toggle).
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KMono(text: "Use token for downloads", size: 11.5, color: T.ink, mono: false)
                        Text("Sends your token with HF requests. Turn off temporarily to debug 401s without removing the token.")
                            .font(T.sans(10.5))
                            .foregroundColor(T.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    KToggle(isOn: $settings.useHFToken)
                        .opacity(hfToken.hasToken ? 1 : 0.4)
                        .disabled(!hfToken.hasToken)
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
        }
    }

    // MARK: - FastVLM Pipeline Section

    private var fastvlmPipelineSection: some View {
        KCollapsibleSection(title: "fastvlm_pipeline", defaultExpanded: false) {
            componentStatusRow("Encoder (FastViT-HD)", state: fastVLMStatus.encoder)
            componentStatusRow("Projector (linear+GELU)", state: fastVLMStatus.projector)
            componentStatusRow("Decoder (Qwen2-0.5B)", state: fastVLMStatus.decoder)
            componentStatusRow("Tokenizer", state: fastVLMStatus.tokenizer, last: true)

            Rectangle().fill(T.rule).frame(height: 1)

            KRow(label: "Use OCR fallback", trailing: {
                KToggle(isOn: $settings.useOCRFallback)
            })

            KRow(label: "Temperature", trailing: {
                KMono(text: String(format: "%.2f", settings.fastvlmTemperature),
                       color: T.ink2, mono: false)
            }, stack: true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Slider(value: $settings.fastvlmTemperature, in: 0.0...1.0, step: 0.05)
                    .tint(T.accent)
                    .accessibilityLabel("Temperature")
                KMono(text: "0 = greedy. Recommended 0.2 for extraction.",
                       size: 10, color: T.ink3, mono: false)
            }
            .padding(.horizontal, Space.m)
            .padding(.bottom, Space.s)
            Rectangle().fill(T.rule).frame(height: 1)

            KRow(label: "Max tokens", trailing: {
                Stepper("\(settings.fastvlmMaxTokens)",
                        value: $settings.fastvlmMaxTokens, in: 64...1024, step: 64)
                    .labelsHidden()
            }, last: fastVLMStatus.canGenerate || !LocalModelRegistry.isDefaultVisionSelection(
                AppSettings.shared.cameraVisualModelID
            ))

            // FastVLM "missing components" panel — only relevant when the
            // user is actually relying on FastVLM. If they've picked an MLX
            // VLM (SmolVLM etc.) the lens won't touch FastVLM, so nagging
            // them about its components here is just noise. The panel also
            // stayed visible after a successful download because
            // canGenerate requires the model to be LOADED into memory, not
            // just present on disk — copy now makes that distinction clear.
            let usingFastVLM = LocalModelRegistry.isDefaultVisionSelection(
                AppSettings.shared.cameraVisualModelID
            )
            if usingFastVLM, !fastVLMStatus.canGenerate {
                let filesOnDisk = ModelDownloadCenter.shared.fastvlmModel?.isReady == true
                Rectangle().fill(T.rule).frame(height: 1)
                VStack(alignment: .leading, spacing: Space.s) {
                    KCaption(
                        text: filesOnDisk ? "DOWNLOADED — NOT YET LOADED" : "MISSING COMPONENTS",
                        color: T.warn
                    )
                    KMono(text: filesOnDisk
                          ? "Weights are on disk. Tap below to load them into memory (first capture also triggers a load)."
                          : "Open Download Models → FastVLM MLX Weights to fetch the missing files from HuggingFace.",
                           size: 11, color: T.ink2, mono: false)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        HapticManager.impact(.light)
                        if filesOnDisk {
                            // Files exist — trigger the load directly so
                            // canGenerate flips to true without bouncing
                            // through the Models tab.
                            Task { await FastVLMService.shared.load() }
                        } else {
                            dismiss()
                            AppBridge.shared.requestTab(.models)
                        }
                    } label: {
                        HStack(spacing: Space.xs) {
                            Image(systemName: filesOnDisk
                                  ? "arrow.triangle.2.circlepath"
                                  : "arrow.down.circle")
                                .font(.system(.caption2, weight: .medium))
                            Text(filesOnDisk ? "Load now" : "Download models")
                                .font(T.sans(11, .semibold))
                        }
                    }
                    .glassButton(prominent: true)
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Developer Section
    //
    // Path/URL escape hatches + diagnostic overlays. Collapsed by default so
    // they don't compete with everyday preferences. README §Settings: "Power-
    // user escape hatches don't live in the main flow."

    private var developerSection: some View {
        KCollapsibleSection(title: "developer", tinted: true, defaultExpanded: false) {
            // Live diagnostics: crash trail, logs, memory/thermal, MetricKit.
            NavigationLink {
                DiagnosticsView()
            } label: {
                HStack {
                    Image(systemName: "stethoscope")
                        .font(.system(.footnote))
                        .foregroundColor(T.ink)
                    KMono(text: "Diagnostics & crash log", size: 11.5, color: T.ink, mono: false)
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)

            Rectangle().fill(T.rule).frame(height: 1)

            KRow(label: "Show debug model shapes", trailing: {
                KToggle(isOn: $settings.showDebugModelShapes)
            })

            if settings.showDebugModelShapes, let debug = fastVLMDebugInfo {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    if let shape = debug.encoderOutputShape {
                        KMono(text: "encoder out: \(shape.map(String.init).joined(separator: "×"))",
                               size: 10, color: T.ink2)
                    }
                    if let shape = debug.projectorOutputShape {
                        KMono(text: "projector out: \(shape.map(String.init).joined(separator: "×"))",
                               size: 10, color: T.ink2)
                    }
                    if let tps = debug.lastTokensPerSecond {
                        KMono(text: String(format: "speed: %.1f tok/s", tps),
                               size: 10, color: T.ink2)
                    }
                    if let err = debug.lastGenerationError {
                        KMono(text: "error: \(err)", size: 10, color: T.bad)
                    }
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                Rectangle().fill(T.rule).frame(height: 1)
            }

            // Diagnostic toggle. When on, the lens shows a small
            // thumbnail of the exact image MLX received last (post-
            // orientation, post-resize, post-everything). Lets you
            // diagnose accuracy issues at a glance.
            KRow(label: "Show model input debug", trailing: {
                KToggle(isOn: $settings.showModelInputDebug)
            }, last: !settings.showModelInputDebug)

            if settings.showModelInputDebug {
                Button {
                    if let url = MLXVisionService.shared.saveLastModelInputToDocuments() {
                        ToastCenter.shared.success("Saved model input",
                                                    detail: url.lastPathComponent)
                    } else {
                        ToastCenter.shared.error("No model input to save",
                                                  detail: "Run a lens capture first.")
                    }
                    HapticManager.impact(.light)
                } label: {
                    HStack {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(.caption))
                            .foregroundColor(T.ink)
                        KMono(text: "Save last model input PNG", size: 11.5, color: T.ink, mono: false)
                        Spacer()
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func componentStatusRow(_ label: String, state: FastVLMModelState, last: Bool = false) -> some View {
        KRow(label: label, trailing: {
            HStack(spacing: Space.xs) {
                Text(stateGlyph(for: state))
                    .font(T.mono(10))
                    .foregroundColor(statusColor(for: state))
                KMono(text: state.statusLabel.lowercased(), size: 10, color: T.ink3, mono: false)
            }
        }, last: last)
    }

    private func stateGlyph(for state: FastVLMModelState) -> String {
        switch state {
        case .ready:    return "●"
        case .loading:  return "◐"
        case .failed:   return "✕"
        case .unloaded: return "○"
        }
    }

    private func statusColor(for state: FastVLMModelState) -> Color {
        switch state {
        case .ready:   return T.good
        case .loading: return T.warn
        case .failed:  return T.bad
        case .unloaded: return T.ink3
        }
    }

    private var assistantSection: some View {
        KSection(title: "assistant") {
            KRow(label: "Thinking mode", trailing: {
                KToggle(isOn: $settings.assistantThinking)
            })

            // Lets the assistant emit `tool` JSON blocks (calculator,
            // datetime, web_search, file_read, describe_image) and have
            // them executed on-device. Off → the system prompt drops
            // the tool addendum, so the model never mentions tools at
            // all. Defaults on.
            KRow(label: "Let model call tools", trailing: {
                KToggle(isOn: $settings.toolsEnabled)
            })

            // Ask for a "table", "chart", "diagram", "checklist"… and the
            // answer draws a native card. On-device turns include the card
            // grammar only for those turns, so the context window is spared.
            KRow(label: "Cards in answers", trailing: {
                KToggle(isOn: $settings.answerCardsEnabled)
            })

            // Apple Private Cloud turns carry the fuller card grammar (with
            // tappable choices and forms) on every such turn — opt-in.
            KRow(label: "Cards via Private Cloud", trailing: {
                KToggle(isOn: $settings.answerCardsHostedEnabled)
            })

            VStack(alignment: .leading, spacing: Space.xs) {
                KMono(text: "Response style", size: 11, color: T.ink3, mono: false)
                Picker("", selection: Binding(
                    get: { ResponseStyle.nearest(settings.assistantTemperature) },
                    set: { settings.assistantTemperature = $0.temperature }
                )) {
                    ForEach(ResponseStyle.allCases, id: \.self) {
                        Text($0.rawValue.lowercased()).tag($0)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Response style")
                KMono(text: ResponseStyle.nearest(settings.assistantTemperature).hint, size: 10, color: T.ink3, mono: false)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)

            Rectangle().fill(T.rule).frame(height: 1)
            VStack(alignment: .leading, spacing: Space.xs) {
                KMono(text: "Response length", size: 11, color: T.ink3, mono: false)
                Picker("", selection: Binding(
                    get: { ResponseLength.nearest(settings.assistantMaxTokens) },
                    set: {
                        settings.assistantMaxTokens = $0.maxTokens
                        settings.hasPickedResponseLength = true
                    }
                )) {
                    ForEach(ResponseLength.allCases, id: \.self) {
                        Text($0.rawValue.lowercased()).tag($0)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Response length")
                KMono(text: ResponseLength.nearest(settings.assistantMaxTokens).hint, size: 10, color: T.ink3, mono: false)
            }
            .padding(.horizontal, Space.m)
            .padding(.bottom, Space.s)

            Rectangle().fill(T.rule).frame(height: 1)
            // On-device RAG over the user's own files — chat with your
            // documents/codebase, fully offline.
            Button { showingKnowledgeBase = true } label: {
                HStack {
                    Image(systemName: "books.vertical")
                        .font(.system(.footnote))
                        .foregroundColor(T.ink)
                    KMono(text: "Knowledge base (RAG)", size: 11.5, color: T.ink, mono: false)
                    Spacer()
                    KMono(text: knowledgeBase.documents.isEmpty
                            ? "off"
                            : "\(knowledgeBase.documents.count) docs · \(knowledgeBase.isEnabled ? "on" : "off")",
                           size: 10, color: T.ink3)
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)

            Rectangle().fill(T.rule).frame(height: 1)
            Button { showingMCPSettings = true } label: {
                HStack {
                    Image(systemName: "server.rack")
                        .font(.system(.footnote))
                        .foregroundColor(T.ink)
                    KMono(text: "MCP servers", size: 11.5, color: T.ink, mono: false)
                    Spacer()
                    KMono(text: mcpManager.servers.isEmpty
                            ? loc.t("none")
                            : loc.t("{{0}}/{{1}} connected · {{2}} tools")
                                .replacingOccurrences(of: "{{0}}", with: "\(mcpManager.connectedServerCount)")
                                .replacingOccurrences(of: "{{1}}", with: "\(mcpManager.servers.count)")
                                .replacingOccurrences(of: "{{2}}", with: "\(mcpManager.activeMCPToolCount)"),
                           size: 10, color: T.ink3)
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .frame(minHeight: Size.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings.mcp.servers")
        }
    }

    // MARK: - Voice Section

    private var voiceSection: some View {
        KSection(title: "voice") {
            NavigationLink {
                VoiceSettingsView()
            } label: {
                // Same type and height as the KRow toggles below, and the
                // whole row is the target (it used to be just the text).
                HStack(spacing: Space.s) {
                    Image(systemName: "speaker.wave.2")
                        .font(.system(.subheadline))
                        .foregroundColor(T.ink)
                    Text(loc.t("Voice settings")).font(T.sans(15)).foregroundColor(T.ink)
                    Spacer(minLength: 8)
                    Text(loc.t(currentEngineLabel).lowercased(with: loc.resolvedLocale)).font(T.sans(13)).foregroundColor(T.ink3)
                    Image(systemName: "chevron.forward")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Rectangle().fill(T.rule).frame(height: 1)

            KRow(label: "Auto-read results", trailing: {
                KToggle(isOn: $settings.voiceAutoRead)
            })

            // Speech-to-text provider picker. Whisper option is disabled
            // when no whisper model is installed on disk so users can't
            // toggle into a broken state — tapping the segment when
            // disabled would silently fall back to system anyway, which
            // is confusing. The row owns its own download affordance so
            // users can fetch Whisper inline without leaving Settings.
            WhisperSTTBlock()

            if VoiceService.shared.isPlaying {
                Rectangle().fill(T.rule).frame(height: 1)
                KSecondaryButton(label: "Stop speaking",
                                 systemImage: "stop.circle",
                                 trailing: nil,
                                 destructive: true) {
                    VoiceService.shared.stop()
                }
                .padding(Space.s)
            }
        }
    }

    private var currentEngineLabel: String {
        (VoiceEngineKind(rawValue: settings.voiceEngine) ?? .appleSystem).shortName
    }

    // MARK: - App Icon Picker

    #if !targetEnvironment(macCatalyst)
    /// Default "Neon" icon + the previous "Classic" mark as an alternate.
    /// Declared via CFBundleAlternateIcons in Info.plist; the classic asset
    /// compiles because of INCLUDE_ALL_APPICON_ASSETS.
    private var appIconPickerRow: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(loc.t("app icon").sentenceCased).font(T.sans(15)).foregroundColor(T.ink)
            HStack(spacing: Space.m) {
                appIconOption(name: nil, title: "Silver", preview: "AppIconPreview")
                appIconOption(name: "AppIconClassic", title: "Classic", preview: "AppIconClassicPreview")
                Spacer()
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .overlay(alignment: .bottom) { Rectangle().fill(T.rule).frame(height: 1) }
    }

    private func appIconOption(name: String?, title: String, preview: String) -> some View {
        let selected = activeIconName == name
        return Button {
            guard !selected else { return }
            HapticManager.impact(.light)
            let previousIcon = activeIconName
            activeIconName = name
            UIApplication.shared.setAlternateIconName(name) { error in
                guard let error else { return }
                Task { @MainActor in
                    activeIconName = previousIcon
                    ToastCenter.shared.info(
                        "Couldn't change app icon",
                        detail: error.localizedDescription
                    )
                }
            }
        } label: {
            VStack(spacing: Space.xs) {
                Image(preview)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: Size.feature, height: Size.feature)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .strokeBorder(selected ? T.accent : T.rule,
                                          lineWidth: selected ? 2 : 1)
                    )
                KMono(text: title, size: 9.5,
                      color: selected ? T.accent : T.ink3, mono: false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) app icon")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    #endif

    private var uiSection: some View {
        KSection(title: "INTERFACE", tinted: true) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(loc.t("appearance").sentenceCased)
                    .font(T.sans(15))
                    .foregroundColor(T.ink)
                Picker("", selection: $settings.appearance) {
                    Text(loc.t("system").sentenceCased).tag("system")
                    Text(loc.t("light").sentenceCased).tag("light")
                    Text(loc.t("dark").sentenceCased).tag("dark")
                    Text(loc.t("OLED")).tag("oled")
                }
                .pickerStyle(.segmented)
                .accessibilityLabel(loc.t("appearance").sentenceCased)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .overlay(alignment: .bottom) { Rectangle().fill(T.rule).frame(height: 1) }
            #if !targetEnvironment(macCatalyst)
            if UIApplication.shared.supportsAlternateIcons {
                appIconPickerRow
            }
            #endif
            KRow(label: loc.t("language"), trailing: {
                Picker("", selection: Binding(
                    get: { AppLanguage(rawValue: settings.uiLanguage) ?? .system },
                    set: { newValue in
                        settings.uiLanguage = newValue.rawValue
                        loc.setLanguage(newValue)
                    }
                )) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.nativeName).tag(lang)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.language")
                .tint(T.ink)
            })
            KRow(label: loc.t("haptic feedback"), trailing: {
                KToggle(isOn: $settings.hapticsEnabled)
            })
            KRow(label: "Show FPS counter", trailing: {
                KToggle(isOn: $settings.showFPSCounter)
            })
            Button {
                if let onShowOnboardingAgain {
                    onShowOnboardingAgain()
                    dismiss()
                } else {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        settings.hasSeenOnboarding = false
                    }
                }
            } label: {
                HStack {
                    Image(systemName: "arrow.counterclockwise")
                        .font(T.sans(15))
                        .foregroundColor(T.ink)
                    Text(loc.t("Show onboarding again")).font(T.sans(15)).foregroundColor(T.ink)
                    Spacer()
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)

            Rectangle().fill(T.rule).frame(height: 1)
            Button {
                TipsManager.shared.resetAll()
                HapticManager.impact(.light)
                ToastCenter.shared.info("Tips reset",
                                          detail: "First-use hints will show again.")
            } label: {
                HStack {
                    Image(systemName: "lightbulb")
                        .font(T.sans(15))
                        .foregroundColor(T.ink)
                    Text(loc.t("Reset onboarding tips")).font(T.sans(15)).foregroundColor(T.ink)
                    Spacer()
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Thermal protection

    @ObservedObject private var safetyMonitor = DeviceSafetyMonitor.shared

    private var thermalProtectionSection: some View {
        KCollapsibleSection(title: "thermal_protection", defaultExpanded: false) {
            VStack(spacing: 0) {
                // Live state — both the raw iOS reading AND our debounced
                // "effective" value. Useful when the user thinks the warning
                // is a false positive.
                KSpecTable(rows: [
                    ("raw state",       label(for: safetyMonitor.thermalState)),
                    ("effective state", label(for: safetyMonitor.effectiveThermalState)),
                    ("low-power mode",  safetyMonitor.lowPowerMode ? "on" : "off"),
                    ("warnings",        settings.thermalWarningsEnabled ? "enabled" : "disabled"),
                ], keyWidth: 110)
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)

                Rectangle().fill(T.rule).frame(height: 1)

                // Toggle — for users who know their device is fine and want
                // to silence the pill / lift the max-token cap.
                Toggle(isOn: $settings.thermalWarningsEnabled) {
                    VStack(alignment: .leading, spacing: Space.hair) {
                        KMono(text: "Thermal warnings", size: 11.5, color: T.ink, mono: false)
                        KMono(
                            text: "off → hide pill, no auto-cap on max tokens",
                            size: 10, color: T.ink3
                        )
                    }
                }
                .tint(T.accent)
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)

                Rectangle().fill(T.rule).frame(height: 1)

                // Manual override: force-clear a stuck warning. iOS sometimes
                // reports .serious after a heavy first-load and takes 30s+ to
                // drop back to .nominal even when the device feels cool.
                Button {
                    safetyMonitor.clearThermalWarning()
                    HapticManager.impact(.light)
                    ToastCenter.shared.info("Cleared until iOS updates the reading")
                } label: {
                    HStack {
                        Image(systemName: "thermometer.snowflake")
                            .font(.system(.caption))
                            .foregroundColor(T.accent)
                        KMono(text: "Clear current warning", size: 11.5, color: T.accent, mono: false)
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.system(.caption2))
                            .foregroundColor(T.ink3)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func label(for s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal:  return LocalizationService.shared.t("nominal")
        case .fair:     return LocalizationService.shared.t("fair")
        case .serious:  return LocalizationService.shared.t("serious")
        case .critical: return LocalizationService.shared.t("critical")
        @unknown default: return "?"
        }
    }

    // MARK: - Privacy / reset

    @State private var showWipeConfirm = false
    @State private var lastWipeReceipt: WipeAllDataService.Receipt?

    private var privacyResetSection: some View {
        KSection(title: "privacy_and_reset") {
            VStack(spacing: 0) {
                Button(role: .destructive) {
                    showWipeConfirm = true
                    HapticManager.impact(.medium)
                } label: {
                    HStack {
                        Image(systemName: "trash.slash")
                            .font(.system(.caption))
                            .foregroundColor(T.bad)
                        KMono(text: "Wipe all on-device data", size: 11.5, color: T.bad, mono: false)
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.system(.caption2))
                            .foregroundColor(T.ink3)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                }
                .buttonStyle(.plain)
                if let r = lastWipeReceipt {
                    Rectangle().fill(T.rule).frame(height: 1)
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KMono(text: "wiped", size: 9, color: T.ink3, mono: false)
                        Text("\(r.modelsDeleted) models · \(r.conversationsDeleted) conversations · \(r.snippetsDeleted) snippets · \(r.memoriesDeleted) memories · \(r.keychainItemsCleared) credentials · freed \(r.bytesFreed.formattedBytes)")
                            .font(T.mono(11))
                            .foregroundColor(T.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                }
            }
        }
        .confirmationDialog(
            "Wipe all on-device data?",
            isPresented: $showWipeConfirm,
            titleVisibility: .visible
        ) {
            Button("Wipe everything", role: .destructive) {
                Task {
                    lastWipeReceipt = await WipeAllDataService.wipeAll()
                    if let failure = lastWipeReceipt?.failures.first {
                        ToastCenter.shared.error("Reset incomplete", detail: failure)
                        return
                    }
                    ToastCenter.shared.success(
                        "Wiped",
                        detail: "iCloud sync is off. Restart the app before using models again."
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes downloaded models, conversations and their iCloud copies, snippets, memories, saved API keys, Mac Bridge pairings, cache, and resets settings. iCloud sync is turned off; the parental PIN is kept. Restart afterward. Cannot be undone.")
        }
    }

    // MARK: - Legal Section

    @State private var showPrivacy = false
    @State private var showEULA = false
    @State private var showDisclaimer = false
    @State private var showAttributions = false

    @State private var showDeviceSafety = false

    private var legalSection: some View {
        let acceptedWhen = LegalAcceptanceManager.shared.acceptedAtDescription
        let supportURL = URL(string: LegalDocuments.supportURL)
        return KSection(title: "legal") {
            legalRow(icon: "lock.shield", label: "privacy policy") { showPrivacy = true }
            legalRow(icon: "doc.text", label: "open-source license & safety") { showEULA = true }
            legalRow(icon: "exclamationmark.triangle", label: "AI output disclaimer") { showDisclaimer = true }
            legalRow(icon: "thermometer.medium", label: "device safety notice") { showDeviceSafety = true }
            legalRow(icon: "heart.text.square", label: "open-source & attributions",
                     last: acceptedWhen == nil && supportURL == nil) {
                showAttributions = true
            }
            // Acceptance audit row — small, ink3 — so users (and us) can see
            // when they accepted.
            if let when = acceptedWhen {
                HStack {
                    Image(systemName: "checkmark.seal")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                        .accessibilityHidden(true)
                    KMono(text: "accepted v\(LegalDocuments.currentVersion) on \(when)",
                          size: 10, color: T.ink3)
                    Spacer()
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .overlay(alignment: .bottom) {
                    if supportURL != nil {
                        Rectangle().fill(T.rule).frame(height: 1)
                    }
                }
            }
            if let supportURL {
                Link(destination: supportURL) {
                    HStack {
                        Image(systemName: "questionmark.circle")
                            .font(.system(.caption))
                            .foregroundColor(T.accent)
                            .accessibilityHidden(true)
                        KMono(text: "Support", size: 11.5, color: T.accent, mono: false)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.system(.caption2))
                            .foregroundColor(T.accent)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                }
            }
        }
        .sheet(isPresented: $showPrivacy) {
            LegalDocumentView(title: "Privacy Policy",
                              markdown: LegalDocuments.privacyPolicy,
                              externalURL: LegalDocuments.privacyPolicyURL)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showEULA) {
            LegalDocumentView(title: "License & Safety",
                              markdown: LegalDocuments.eula,
                              externalURL: LegalDocuments.eulaURL)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showDisclaimer) {
            LegalDocumentView(title: "AI Disclaimer",
                              markdown: LegalDocuments.aiDisclaimer)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showDeviceSafety) {
            LegalDocumentView(title: "Device Safety",
                              markdown: LegalDocuments.deviceSafetyNotice)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showAttributions) {
            AttributionsView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
    }

    @ViewBuilder
    private func legalRow(icon: String, label: String, last: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                    .font(.system(.caption))
                    .foregroundColor(T.ink)
                KMono(text: label, size: 11.5, color: T.ink, mono: false)
                Spacer()
                Image(systemName: "chevron.forward")
                    .font(.system(.caption2))
                    .foregroundColor(T.ink3)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .overlay(alignment: .bottom) {
                if !last {
                    Rectangle().fill(T.rule).frame(height: 1)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Response style / length helpers (used by assistantSection pickers)

    private var imageStudioBanner: some View {
        Button {
            openURL(Self.imageStudioWebsiteURL)
            HapticManager.impact(.light)
        } label: {
            VStack(alignment: .leading, spacing: Space.m) {
                HStack(alignment: .center, spacing: Space.s) {
                    Image("image_studio_app_icon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 58, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .stroke(T.rule, lineWidth: 1)
                        )

                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KCaption(text: "also by mesut")
                        Text("OnDevice: AI Image Studio")
                            .font(T.sans(18, .bold))
                            .foregroundColor(T.ink)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .minimumScaleFactor(0.82)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Create private AI images on-device, even when you're offline.")
                            .font(T.sans(12.5))
                            .foregroundColor(T.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 0)
                }

                HStack(spacing: Space.s) {
                    promoFeaturePill(icon: "lock.shield", text: "private")
                    promoFeaturePill(icon: "iphone", text: "on-device")
                    Spacer(minLength: 8)
                    Text("coming soon")
                        .font(T.mono(10, .semibold))
                        .foregroundColor(T.warn)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.xs)
                        .background(Capsule().fill(T.warn.opacity(0.10)))
                        .overlay(Capsule().stroke(T.warn.opacity(0.32), lineWidth: 0.5))
                }

                let footerLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
                    : AnyLayout(HStackLayout(spacing: Space.s))
                footerLayout {
                    Text("See the preview and follow launch updates.")
                        .font(T.sans(11.5))
                        .foregroundColor(T.ink3)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                    if !dynamicTypeSize.isAccessibilitySize {
                        Spacer(minLength: 8)
                    }
                    HStack(spacing: Space.xs) {
                        Text("Website")
                            .font(T.mono(11, .semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.forward")
                            .font(.system(.caption2, weight: .bold))
                    }
                    .foregroundColor(T.ink)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, Space.xs)
                    .background(Capsule().fill(T.surface2))
                    .overlay(Capsule().stroke(T.rule, lineWidth: 1))
                }
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
        }
        .buttonStyle(KTactileButtonStyle())
        .accessibilityLabel("Open the OnDevice AI Image Studio preview website. App Store release coming soon.")
    }

    // Whole card opens the live App Store listing.
    // Points at the source. Never ask for stars, ratings or reviews here.
    private var openSourceBanner: some View {
        Button {
            openURL(Self.sourceRepositoryURL)
            HapticManager.impact(.light)
        } label: {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(.title3, weight: .semibold))
                        .foregroundStyle(T.ink)
                        .frame(width: Size.feature, height: Size.feature)
                        .background(T.surface2, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .stroke(T.rule, lineWidth: AppStroke.hairline))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        KCaption(text: "open source")
                        Text(loc.t("Built in the open"))
                            .font(.headline)
                            .foregroundStyle(T.ink)
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: Self.sourceLicenseName)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(T.ink2)
                        .padding(.horizontal, Space.xs)
                        .padding(.vertical, Space.hair)
                        .overlay(Capsule().stroke(T.rule, lineWidth: AppStroke.hairline))
                }
                Text(loc.t("The full source code is on GitHub under the MIT license. Read it, check it, or build it yourself."))
                    .font(.subheadline)
                    .foregroundStyle(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: Self.sourceCloneCommand)
                    .font(.footnote.monospaced())
                    .foregroundStyle(T.ink2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, Space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(T.surface2, in: RoundedRectangle(cornerRadius: Radius.inner, style: .continuous))
                    .accessibilityHidden(true)
                HStack(spacing: Space.xxs) {
                    Text(loc.t("View on GitHub"))
                    Image(systemName: "arrow.up.right")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(T.accent)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
        }
        .buttonStyle(KTactileButtonStyle())
        .accessibilityIdentifier("settings.openSource")
    }

    private var vampPromoCard: some View {
        Button {
            openURL(Self.vampAppStoreURL)
            HapticManager.impact(.light)
        } label: {
        HStack(spacing: Space.s) {
            Image("vamp_app_icon")
                .resizable()
                .scaledToFit()
                .frame(width: Size.feature + Space.s, height: Size.feature + Space.s)
                .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .stroke(T.rule, lineWidth: 1)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Space.hair) {
                KCaption(text: "also by mesut")
                Text(verbatim: Self.vampAppName)
                    .font(.headline)
                    .foregroundStyle(T.ink)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.82)
                    .fixedSize(horizontal: false, vertical: true)
                Text(loc.t("Your Mac, within reach"))
                    .font(.subheadline)
                    .foregroundStyle(T.ink2)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)

            Spacer(minLength: 0)

            Image(systemName: "chevron.forward").foregroundStyle(T.ink2)
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
        }
        .buttonStyle(KTactileButtonStyle())
        .accessibilityLabel(Text(verbatim: "\(loc.t("Get")) \(Self.vampAppName)"))
        .accessibilityIdentifier("settings.about.vampPromo")
    }

    private func promoFeaturePill(icon: String, text: String) -> some View {
        HStack(spacing: Space.xs) {
            Image(systemName: icon)
                .font(.system(.caption2, weight: .semibold))
            Text(text)
                .font(T.mono(10, .semibold))
                .lineLimit(1)
        }
        .foregroundColor(T.ink2)
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xs)
        .background(Capsule().fill(T.surface2))
        .overlay(Capsule().stroke(T.rule, lineWidth: 0.5))
    }

    private var appVersionLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private var aboutSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                KCaption(text: "about")
                Rectangle().fill(T.rule).frame(height: 1)
            }
            .padding(.bottom, Space.s)
            KSpecTable(rows: [
                ("version",   appVersionLabel),
                ("models",    assistant.activeDisplayName),
                ("framework", "Core ML · MLX Swift · llama.cpp · Vision"),
                ("runtime",   assistant.activeModel.runtime.label),
                ("ios",       "18.0+"),
                ("privacy",   "Local by default"),
            ], keyWidth: 80)
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.m)
    }

    @ViewBuilder
    private var assistantStatusBadge: some View {
        switch assistant.state {
        case .ready:      KStatusBadge(glyph: .ready, label: "ready", color: T.good)
        case .loading:    KStatusBadge(glyph: .streaming, label: "loading", color: T.warn)
        case .generating: KStatusBadge(glyph: .streaming, label: "busy", color: T.accent)
        case .unloaded:   KStatusBadge(glyph: .remote, label: "off", color: T.ink3)
        case .failed:     KStatusBadge(glyph: .remote, label: "error", color: T.bad)
        }
    }
}

// MARK: - Response style presets

private enum ResponseStyle: String, CaseIterable, Hashable {
    case precise  = "Precise"
    case balanced = "Balanced"
    case creative = "Creative"

    var temperature: Double {
        switch self { case .precise: 0.2; case .balanced: 0.6; case .creative: 0.9 }
    }

    var hint: String {
        switch self {
        case .precise:  return "consistent · best for code"
        case .balanced: return "good for most questions"
        case .creative: return "more varied · best for writing"
        }
    }

    static func nearest(_ t: Double) -> Self {
        if t <= 0.4 { return .precise }
        if t <= 0.75 { return .balanced }
        return .creative
    }
}

// MARK: - Response length presets

private enum ResponseLength: String, CaseIterable, Hashable {
    case short    = "Short"
    case normal   = "Normal"
    case detailed = "Detailed"
    case full     = "Full"

    var maxTokens: Int {
        switch self { case .short: 512; case .normal: 1024; case .detailed: 2048; case .full: 8192 }
    }

    var hint: String {
        switch self {
        case .short:    return "quick answers · faster"
        case .normal:   return "good for most questions"
        case .detailed: return "thorough explanations"
        case .full:     return "longest possible reply"
        }
    }

    static func nearest(_ tokens: Int) -> Self {
        // Midpoints between presets, so each stored value shows its own segment.
        if tokens <= 768  { return .short }
        if tokens <= 1_536 { return .normal }
        if tokens <= 5_120 { return .detailed }
        return .full
    }
}

// MARK: - Whisper STT row
//
// Speech-to-text segmented picker (system / whisper) with an inline
// Download Whisper button that takes the user from "greyed-out" to
// "fully installed" without leaving Settings. Previously the row
// pointed at the Models tab with a static hint — a two-screen
// detour for a single 142 MB file.
//
// Drives off the existing `whisper-base-en` catalog entry in
// ModelDownloadCenter, so the download itself is identical to the
// one a user would kick off from the Download Center. The Voice
// section just gets a more proximate trigger.

private struct WhisperSTTBlock: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var voiceServiceObs = VoiceService.shared
    @StateObject private var observer: DownloadObserver
    @Environment(\.koduTheme) private var T

    private let whisperModel: DownloadableModel?

    init() {
        let m = ModelDownloadCenter.shared.models.first { $0.id == "whisper-base-en" }
        self.whisperModel = m
        // ModelDownloadCenter.buildCatalog runs in init and normally appends
        // the whisper entry. If catalog wiring ever changes, fall back to an
        // inert placeholder instead of force-unwrapping and crashing the
        // whole Settings screen.
        let observerModel = m
            ?? ModelDownloadCenter.shared.models.first
            ?? DownloadableModel(
                id: "whisper-base-en",
                displayName: "Whisper base (English)",
                subtitle: "ggerganov/whisper.cpp",
                sizeLabel: "~142 MB",
                category: .voice
            )
        _observer = StateObject(wrappedValue: DownloadObserver(model: observerModel))
    }

    /// Reactive install check — disk presence OR observer reporting
    /// .ready. We can't rely on `WhisperModelCatalog.isInstalled` alone
    /// because that's a static fileExists probe; the Picker stays
    /// disabled across a successful in-place download without the
    /// observer half of the check.
    private var isInstalled: Bool {
        observer.state == .ready || WhisperModelCatalog.isInstalled
    }

    var body: some View {
        let speaking = voiceServiceObs.isPlaying
        VStack(spacing: 0) {
            if #available(iOS 26, *), SpeechTranscriber.isAvailable {
                KRow(label: "Apple SpeechAnalyzer", trailing: {
                    Toggle("", isOn: Binding(
                        get: { settings.sttProvider == "appleSpeech" },
                        set: { settings.sttProvider = $0 ? "appleSpeech" : "system" }
                    ))
                    .labelsHidden()
                    .accessibilityIdentifier("settings.appleSpeechAnalyzer")
                })
                Rectangle().fill(T.rule).frame(height: 1)
            }
            KRow(label: "Speech-to-text", trailing: {
                Picker("", selection: Binding(
                    get: { settings.sttProvider == "whisper" ? "whisper" : "system" },
                    set: { settings.sttProvider = $0 }
                )) {
                    Text("system").tag("system")
                    Text("whisper").tag("whisper")
                }
                .pickerStyle(.segmented)
                .frame(minWidth: 140)
                .disabled(!isInstalled || settings.sttProvider == "appleSpeech")
            }, last: !speaking && isInstalled && !observer.isActive)

            if !isInstalled {
                Rectangle().fill(T.rule).frame(height: 1)
                downloadCard
            }
        }
    }

    @ViewBuilder
    private var downloadCard: some View {
        switch observer.state {
        case .downloading, .enumerating:
            progressCard
        case .failed(let msg):
            failedCard(message: msg)
        case .idle, .ready:
            idleCard
        }
    }

    private var idleCard: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.xs) {
                Image(systemName: "info.circle")
                    .font(.system(.caption2))
                    .foregroundColor(T.ink3)
                KMono(text: "Install Whisper for on-device, multilingual STT.", size: 10, color: T.ink3, mono: false)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            KSecondaryButton(
                label: "Download Whisper base.en (~142 MB)",
                systemImage: "arrow.down.circle",
                trailing: nil
            ) {
                whisperModel?.start()
                HapticManager.impact(.medium)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                ProgressView()
                    .tint(T.accent)
                    .scaleEffect(0.7)
                KMono(
                    text: observer.state == .enumerating
                        ? "checking files…"
                        : "downloading whisper… \(Int(observer.progress * 100))%",
                    size: 11, color: T.ink2
                )
                Spacer()
                Button {
                    whisperModel?.cancel()
                    HapticManager.impact(.light)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(.subheadline))
                        .foregroundColor(T.ink3)
                        .frame(minWidth: Size.control, minHeight: Size.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel download")
            }
            // Thin progress bar mirroring the Download Center.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(T.surface2).frame(height: 2)
                    Rectangle().fill(T.accent)
                        .frame(width: geo.size.width * max(0, min(1, observer.progress)),
                               height: 2)
                        .animation(.linear(duration: 0.3), value: observer.progress)
                }
            }
            .frame(height: 2)
            if observer.totalBytes > 0 {
                KMono(
                    text: "\(observer.downloadedBytes.formattedBytes) / \(observer.totalBytes.formattedBytes)",
                    size: 9, color: T.ink3
                )
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    private func failedCard(message: String) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.xs) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(.caption2))
                    .foregroundColor(T.bad)
                KMono(text: "Download failed: \(message)", size: 10, color: T.bad, mono: false)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            KSecondaryButton(
                label: "Retry download",
                systemImage: "arrow.clockwise",
                trailing: nil
            ) {
                whisperModel?.start()
                HapticManager.impact(.medium)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }
}


private struct CloudSyncSettingsSection: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var sync = CloudSyncService.shared
    @ObservedObject private var loc = LocalizationService.shared
    @State private var showDeleteCloudConfirm = false
    @State private var isDeletingCloud = false

    var body: some View {
        KSection(title: "optional_icloud_sync") {
            VStack(alignment: .leading, spacing: Space.s) {
                Toggle("Enable iCloud conversation sync", isOn: $settings.iCloudSyncEnabled)
                Text("When enabled, Sync Now uploads conversation history to your private iCloud database and merges it with your other devices. Turning this off stops new sync work; it does not delete copies already in iCloud.")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                if let date = sync.lastSyncAt {
                    Text("Last successful sync: \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote)
                } else {
                    Text("No successful sync in this session").font(.footnote)
                }
                if let error = sync.lastError { Text(error).foregroundStyle(.red).font(.footnote) }
                HStack(spacing: Space.m) {
                    Button(sync.isSyncing ? loc.t("Syncing…") : loc.t("Sync Now")) {
                        Task { await sync.syncNow() }
                    }
                    .disabled(!settings.iCloudSyncEnabled || sync.isSyncing || isDeletingCloud)

                    Button(
                        isDeletingCloud ? loc.t("Deleting…") : loc.t("Delete iCloud Copies"),
                        role: .destructive
                    ) {
                        showDeleteCloudConfirm = true
                        HapticManager.impact(.medium)
                    }
                    .disabled(sync.isSyncing || isDeletingCloud)
                }
            }
            .padding(Space.m)
        }
        .confirmationDialog(
            loc.t("Delete iCloud copies?"),
            isPresented: $showDeleteCloudConfirm,
            titleVisibility: .visible
        ) {
            Button(loc.t("Delete iCloud Copies"), role: .destructive) {
                Task { @MainActor in
                    isDeletingCloud = true
                    defer { isDeletingCloud = false }
                    do {
                        try await sync.deleteAllRemoteConversations()
                        ToastCenter.shared.success(loc.t("iCloud copies deleted"))
                    } catch {
                        ToastCenter.shared.error(
                            loc.t("Couldn't delete iCloud copies"),
                            detail: error.localizedDescription
                        )
                    }
                }
            }
            Button(loc.t("Cancel"), role: .cancel) {}
        } message: {
            Text(loc.t("Removes all conversation copies stored in your private iCloud database. Conversations on this device stay intact."))
        }
    }
}

struct SettingsNavigationRow: View {
    let title: String
    let subtitle: String
    let icon: String
    @Environment(\.koduTheme) private var theme

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: icon)
                .font(.system(.title3))
                .tileIcon()
                .foregroundStyle(theme.accent)
                .frame(width: Size.control, height: Size.control)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(.headline).foregroundStyle(theme.ink)
                Text(subtitle.sentenceCased).font(.subheadline).foregroundStyle(theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").foregroundStyle(theme.ink2)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
