import SwiftUI

// MARK: - HomeView
// Dashboard / on-device status, in the Workspace design language (see
// WorkspaceKit.swift): formal monochrome cards on white, hairline borders,
// no accents.
//
// This is the landing tab. It is the ONLY place that reaches Settings and the
// Models hub now that neither is a bottom tab:
//   • the gear button (top-right) opens Settings,
//   • the "Models" quick action and the "Manage" pill open the Models hub.
// Lens / Voice quick actions switch to those bottom tabs.
//
// All callbacks are injected by ContentView so this view stays navigation-free
// and testable.
struct HomeView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var center = ModelDownloadCenter.shared
    @ObservedObject private var convos = ConversationStore.shared
    @ObservedObject private var loc = LocalizationService.shared
    @ObservedObject private var tips = TipsManager.shared
    @ObservedObject private var api = LocalAPIManager.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var imageGen = ImageGenerationService.shared
    @ObservedObject private var coreAIStore = CoreAIModelStore.shared
    @State private var changingServer = false

    /// Start a fresh chat (→ Assistant tab).
    var onNewChat: () -> Void
    /// Switch to the Lens (camera) tab.
    var onOpenLens: () -> Void
    /// Switch to the Voice tab.
    var onOpenVoice: () -> Void
    /// Open the Models tab.
    var onOpenModels: () -> Void
    /// Present the local API server workspace.
    var onOpenLocalAPIServer: () -> Void
    /// Present the on-device image generation studio.
    var onGenerateImage: () -> Void
    /// Present Settings.
    var onOpenSettings: () -> Void
    /// Present the searchable User Guide.
    var onOpenHelp: () -> Void = {}
    /// Open the Assistant tab focused on a past conversation (best-effort).
    var onOpenConversation: (StoredConversation) -> Void

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: WS.sectionGap) {
                    header
                    // Accessibility sizes get one column that fits the screen:
                    // an adaptive 440 pt minimum ran off a 402 pt iPhone.
                    LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize
                              ? [GridItem(.flexible())]
                              : [GridItem(.adaptive(minimum: 300), spacing: WS.sectionGap)],
                              alignment: .leading, spacing: WS.sectionGap) {
                        heroCard
                        GettingStartedCard(progress: gettingStartedProgress) { action in
                            switch action {
                            case .openModels: onOpenModels()
                            case .newChat:    onNewChat()
                            case .openLens:   onOpenLens()
                            case .openGuide:  onOpenHelp()
                            }
                        }
                        VStack(spacing: WS.cardSpacing) {
                            shortcutBlock
                            imageGenerationCard
                        }
                        recentSection
                    }
                    // The "Private by design" pill pins to the bottom of the
                    // viewport; the dashboard keeps its original grid layout
                    // and gaps. When the content is taller than the screen
                    // the spacer collapses to its minimum and everything
                    // scrolls as before.
                    Spacer(minLength: WS.cardPaddingV)   // 12pt above the pill, its design gap
                    privacyBar
                }
                .padding(.horizontal, WS.screenPadding)
                .padding(.top, WS.rowGap)
                .padding(.bottom, WS.blockGap)
                .frame(maxWidth: AppLayout.dashboardWidth)
                .frame(maxWidth: .infinity)
                // Give the pinning spacer room to reach the bottom when the
                // content is shorter than the screen.
                .frame(minHeight: geo.size.height, alignment: .top)
            }
            .background(WS.bg(oled: settings.appearance == "oled"))
            .scrollIndicators(.hidden)
        }
    }

    private var gettingStartedProgress: GettingStartedProgress {
        let hasAssistantModel = assistant.selectedModelIsInstalled
            || center.models.contains { $0.category == .assistant && $0.isReady }
        return GettingStartedProgress.evaluate(
            hasAssistantModel: hasAssistantModel,
            hasConversation: !convos.conversations.isEmpty,
            hasVisitedLensOrVoice: tips.hasVisited(.lens) || tips.hasVisited(.voice),
            hasOpenedGuide: tips.hasVisited(.userGuide)
        )
    }

    // MARK: Header — greeting + help + settings

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: WS.hairGap) {
                WSSectionLabel(greeting)
                Text(loc.t("Studio"))
                    .wsFont(WS.largeTitleSize, .semibold, tracking: WS.titleKerning)
                    .foregroundStyle(WS.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: WS.rowGap)
            HStack(spacing: WS.rowGap) {
                WSIconButton(systemName: "questionmark",
                             accessibilityLabel: loc.t("User Guide"),
                             accessibilityIdentifier: "home.help") {
                    onOpenHelp()
                }
                WSIconButton(systemName: "gearshape",
                             accessibilityLabel: loc.t("settings"),
                             accessibilityIdentifier: "home.settings") {
                    onOpenSettings()
                }
            }
        }
    }

    // MARK: Hero — assistant ready

    private var heroState: String {
        switch assistant.state {
        case .ready:      return loc.t("Assistant is ready")
        case .generating: return loc.t("Assistant is thinking…")
        case .loading:    return loc.t("Preparing model…")
        case .failed(let e):
            // A cancelled load (tab switch, memory pressure) isn't a real
            // failure — present it as the calm idle state, not an alarm.
            if e.localizedCaseInsensitiveContains("cancel") {
                return needsModelSetup
                    ? loc.t("Choose a model to get started")
                    : loc.t("Tap New chat to start")
            }
            return loc.t("Model needs setup")
        case .unloaded:
            return downloadInProgress
                ? loc.t("Downloading model…")
                : needsModelSetup
                    ? loc.t("Choose a model to get started")
                    : loc.t("Tap New chat to start")
        }
    }

    /// Subtitle under the hero title — shows the live load progress / error
    /// while preparing or failed, otherwise the model name + privacy tagline.
    private var heroSubtitle: String? {
        if case .loading(let m) = assistant.state, !m.isEmpty { return m }
        if case .failed(let e) = assistant.state, !e.isEmpty,
           !e.localizedCaseInsensitiveContains("cancel") { return e }
        if needsModelSetup { return nil }
        return "\(assistant.activeModel.displayName) — \(loc.t(DeviceCopy.repliesStayOnDevice))"
    }

    private var needsModelSetup: Bool {
        guard assistant.activeExecutionLocation == .localDownloaded else { return false }
        switch assistant.state {
        case .unloaded, .failed:
            return !downloadInProgress && !assistant.selectedModelIsInstalled
        case .loading, .ready, .generating:
            return false
        }
    }

    /// True while any model is actively downloading — so the hero reads
    /// "Preparing…" instead of a misleading "ready"/idle state.
    private var downloadInProgress: Bool {
        let isPreset = AssistantModelCatalog.model(forID: assistant.activeModel.id) != nil
        return center.models.contains { m in
            let matches = m.id == assistant.activeModel.id
                || (!isPreset && m.sourceRepoID == assistant.activeModel.repoID)
            guard matches else { return false }
            switch m.state {
            case .downloading, .enumerating: return true
            default: return false
            }
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: WS.rowGap) {
                Circle()
                    .fill(WS.ink)
                    .frame(width: WS.dot, height: WS.dot)
                    .accessibilityHidden(true)
                Text(loc.t("Your local AI studio").uppercased())
                    .wsFont(WS.sectionLabelSize, .semibold, tracking: WS.capsKerning)
                    .foregroundStyle(WS.secondary)
                Spacer(minLength: WS.rowGap)
                Image(systemName: "lock.fill")
                    .wsFont(WS.chevronSize, .semibold)
                    .foregroundStyle(WS.secondary)
                    .accessibilityHidden(true)
            }
            Text(heroState)
                .wsFont(WS.heroTitleSize, .semibold)
                .foregroundStyle(WS.ink)
                .padding(.top, WS.rowGap)
            if let heroSubtitle {
                Text(heroSubtitle)
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .padding(.top, WS.hairGap)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: WS.rowGap) {
                WSPrimaryButton(
                    title: loc.t(needsModelSetup ? "Choose a model" : "New chat"),
                    systemImage: "square.and.pencil"
                ) {
                    if needsModelSetup { onOpenModels() } else { onNewChat() }
                }
                .accessibilityIdentifier("home.assistant.start")
                WSIconButton(systemName: "mic.fill",
                             accessibilityLabel: loc.t("Voice"),
                             accessibilityIdentifier: "home.hero.voice") {
                    onOpenVoice()
                }
            }
            .padding(.top, WS.rowGap)
            .avoidingDisplayDivision()
        }
        .padding(WS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wsCard()
        .accessibilityElement(children: .contain)
    }

    // MARK: Shortcut row — Lens / Voice tiles + Local API Server row

    @ViewBuilder
    private var shortcutBlock: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: WS.cardSpacing) {
                shortcutTile(icon: "camera.viewfinder", title: loc.t("Lens"),
                             subtitle: loc.t("Ask about a photo"),
                             identifier: "home.lens.open", action: onOpenLens)
                shortcutTile(icon: "waveform", title: loc.t("Voice"),
                             subtitle: loc.t("Talk hands-free"),
                             identifier: "home.voice.open", action: onOpenVoice)
                serverRow
            }
        } else {
            VStack(spacing: WS.cardSpacing) {
                HStack(spacing: WS.cardSpacing) {
                    shortcutTile(icon: "camera.viewfinder", title: loc.t("Lens"),
                                 subtitle: loc.t("Ask about a photo"),
                                 identifier: "home.lens.open", action: onOpenLens)
                    shortcutTile(icon: "waveform", title: loc.t("Voice"),
                                 subtitle: loc.t("Talk hands-free"),
                                 identifier: "home.voice.open", action: onOpenVoice)
                }
                .fixedSize(horizontal: false, vertical: true)   // both tiles as tall as the taller one
                serverRow
            }
        }
    }

    private func shortcutTile(icon: String, title: String, subtitle: String,
                              identifier: String,
                              action: @escaping () -> Void) -> some View {
        Button {
            HapticManager.impact(.light)
            action()
        } label: {
            HStack(spacing: WS.rowGap) {
                Image(systemName: icon)
                    .wsFont(WS.shortcutIconSize, .regular)
                    .foregroundStyle(WS.ink)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: WS.hairGap) {
                    Text(title)
                        .wsFont(WS.rowTextSize, .semibold)
                        .foregroundStyle(WS.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(subtitle)
                        .wsFont(WS.captionTextSize, .regular)
                        .foregroundStyle(WS.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(WS.tilePadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(WS.surface,
                        in: RoundedRectangle(cornerRadius: WS.tileRadius,
                                             style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: WS.tileRadius,
                                           style: .continuous))
        }
        .buttonStyle(WSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(subtitle))
        .accessibilityIdentifier(identifier)
    }

    /// Full-width server row: status + live address while running, with the
    /// start/stop toggle inline. Tapping outside the toggle opens the API
    /// workspace; a failed start flips the toggle back (state → .failed)
    /// and surfaces the error toast.
    private var serverRow: some View {
        HStack(spacing: WS.rowGap) {
            // A real button (not a tap gesture on the row), so VoiceOver and
            // UI tests can open the workspace; the toggle stays its own control.
            Button {
                HapticManager.impact(.light)
                onOpenLocalAPIServer()
            } label: {
                HStack(spacing: WS.rowGap) {
                    Image(systemName: "server.rack")
                        .wsFont(WS.rowIconSize, .regular)
                        .foregroundStyle(WS.ink)
                    VStack(alignment: .leading, spacing: WS.hairGap) {
                        Text(loc.t("Local API Server"))
                            .wsFont(WS.secondaryTextSize, .semibold)
                            .foregroundStyle(WS.ink)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        Text(serverSubtitle)
                            .wsFont(WS.captionTextSize, .regular)
                            .foregroundStyle(WS.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: WS.rowGap)
                }
                .padding(.vertical, WS.cardPaddingV)
                .padding(.leading, WS.tilePadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(WSPressStyle())
            .accessibilityIdentifier("home.api.open")
            .accessibilityLabel(Text(loc.t("Local API Server")))
            .accessibilityValue(Text(serverSubtitle))
            .accessibilityHint(Text(loc.t("Opens the Local API Server screen")))
            Toggle("", isOn: serverBinding)
                .labelsHidden()
                .tint(WS.ink)
                .disabled(changingServer || api.state == .starting)
                .accessibilityLabel(Text(loc.t("Local API Server")))
                .padding(.trailing, WS.tilePadding)
        }
        .background(WS.surface,
                    in: RoundedRectangle(cornerRadius: WS.tileRadius,
                                         style: .continuous))
    }

    private var serverSubtitle: String {
        switch api.state {
        case .running(let port):
            let address = api.addresses.first ?? "iPhone"
            return loc.t("Running on \(address):\(port)")
        case .starting:
            return loc.t("Starting server…")
        case .failed:
            return loc.t("Server couldn't start")
        case .stopped:
            return loc.t("Share models with your Mac on Wi-Fi")
        }
    }

    private var serverBinding: Binding<Bool> {
        Binding(
            get: {
                switch api.state {
                case .running, .starting: return true
                case .stopped, .failed: return false
                }
            },
            set: { on in
                guard !changingServer else { return }
                HapticManager.impact(.light)
                changingServer = true
                Task { @MainActor in
                    defer { changingServer = false }
                    if on {
                        await api.start()
                        if case .failed(let message) = api.state {
                            settings.localAPIEnabled = false
                            ToastCenter.shared.error(
                                loc.t("Server couldn't start"),
                                detail: message)
                        } else {
                            settings.localAPIEnabled = true
                        }
                    } else {
                        settings.localAPIEnabled = false
                        await api.stop()
                    }
                }
            })
    }

    private var imageGenerationCard: some View {
        Button {
            onGenerateImage()
        } label: {
            HStack(spacing: WS.rowGap) {
                Image(systemName: "wand.and.stars")
                    .wsFont(WS.iconGlyphSize, .medium)
                    .foregroundStyle(WS.onInk)
                    .frame(width: WS.iconSize, height: WS.iconSize)
                    .background(WS.ink,
                                in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                                     style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: WS.hairGap) {
                    Text(loc.t("Generate an Image"))
                        .wsFont(WS.rowTextSize, .semibold)
                        .foregroundStyle(WS.ink)
                    // Non-breaking hyphen: "on-device" never splits across lines.
                    Text(loc.t("Create images privately with on-device models")
                        .replacingOccurrences(of: "-", with: "\u{2011}"))
                        .wsFont(WS.captionTextSize, .regular)
                        .foregroundStyle(WS.secondary)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: WS.rowGap)

                Image(systemName: "chevron.forward")
                    .wsFont(WS.chevronSize, .semibold)
                    .foregroundStyle(WS.secondary)
                    .accessibilityHidden(true)
            }
            .padding(WS.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .wsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityHint(loc.t("Opens the on-device image generation studio"))
        .accessibilityIdentifier("home.imageGeneration")
    }

    // MARK: Recent

    private var recentSection: some View {
        let recent = Array(convos.conversations
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(3))
        return VStack(alignment: .leading, spacing: WS.rowGap) {
            WSSectionLabel(loc.t("Recent"))
            if recent.isEmpty {
                HStack(spacing: WS.rowGap) {
                    Image(systemName: "message")
                        .wsFont(WS.iconGlyphSize, .regular)
                        .foregroundStyle(WS.secondary)
                        .frame(width: WS.iconSize, height: WS.iconSize)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: WS.hairGap) {
                        Text(loc.t("No recent activity yet"))
                            .wsFont(WS.secondaryTextSize, .medium)
                            .foregroundStyle(WS.ink)
                        Text(loc.t("Your conversations will appear here."))
                            .wsFont(WS.captionTextSize, .regular)
                            .foregroundStyle(WS.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(WS.cardPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .wsCard()
            } else {
                WSInsetList(rows: recent.map { convo in
                    WSInsetRow(
                        title: convo.title.isEmpty
                            ? loc.t("Untitled chat") : convo.title,
                        value: Self.relative(convo.updatedAt),
                        identifier: "home.recent.\(convo.id)") {
                            HapticManager.impact(.light)
                            onOpenConversation(convo)
                        }
                })
            }
        }
    }

    // MARK: Privacy bar

    /// Slim capsule: lock + tagline + real counts, Manage chevron.
    /// One button; opens the Models screen where Manage goes today.
    private var privacyBar: some View {
        let readyCount = center.models.filter(\.isReady).count
            + ImageGenerationService.catalog.filter { imageGen.isInstalled($0) }.count
            + coreAIStore.installations.count
        let totalBytes = center.totalStorageUsed
            + coreAIStore.installations.reduce(Int64(0)) { $0 + $1.manifest.totalDownloadBytes }
        // At accessibility sizes one line can't hold this (~600 pt), and the
        // fixed-size labels widened the whole Home stack past the screen. So
        // the parts stack and wrap there, in a rounded box instead of a capsule.
        let ax = dynamicTypeSize.isAccessibilitySize
        let layout = ax
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: WS.hairGap))
            : AnyLayout(HStackLayout(spacing: WS.hairGap))
        let shape = ax ? AnyShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                       : AnyShape(Capsule())
        return Button {
            HapticManager.impact(.light)
            onOpenModels()
        } label: {
            layout {
                HStack(spacing: WS.hairGap) {
                    Image(systemName: "lock.fill")
                        .wsFont(WS.captionTextSize, .medium)
                        .foregroundStyle(WS.ink)
                        .accessibilityHidden(true)
                    Text(loc.t("Private by design"))
                        .wsFont(WS.captionTextSize, .semibold)
                        .foregroundStyle(WS.ink)
                        .lineLimit(ax ? nil : 1)
                        .fixedSize(horizontal: !ax, vertical: false)
                }
                Text("· \(readyCount) \(loc.t("models")) · \(Self.bytes(totalBytes))")
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .lineLimit(ax ? nil : 1)
                    .minimumScaleFactor(0.7)
                    .layoutPriority(-1)   // counts truncate before "Manage"
                if !ax { Spacer(minLength: WS.rowGap) }
                HStack(spacing: WS.hairGap) {
                    Text(loc.t("Manage"))
                        .wsFont(WS.captionTextSize, .semibold)
                        .foregroundStyle(WS.ink)
                        .lineLimit(ax ? nil : 1)
                        .fixedSize(horizontal: !ax, vertical: false)
                    Image(systemName: "chevron.forward")
                        .wsFont(WS.captionTextSize, .semibold)
                        .foregroundStyle(WS.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, WS.tilePadding)
            .padding(.trailing, WS.rowGap)
            .padding(.vertical, ax ? WS.cardPaddingV : 0)
            .frame(maxWidth: ax ? .infinity : nil, alignment: .leading)
            .frame(minHeight: WS.barHeight)
            .background(WS.fill, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(WSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(loc.t("Private by design")), \(readyCount) \(loc.t("models")), \(Self.bytes(totalBytes))"))
        .accessibilityHint(Text(loc.t("Opens the Models screen")))
        .accessibilityIdentifier("home.manage")
    }

    // MARK: Reusable bits

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 5..<12:  return loc.t("Good morning")
        case 12..<18: return loc.t("Good afternoon")
        default:      return loc.t("Good evening")
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static let gbFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useGB]
        return f
    }()

    private static let mbFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB]
        return f
    }()

    private static func relative(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private static func bytes(_ n: Int64) -> String {
        guard n > 0 else { return "0 MB" }
        return (n >= 1_000_000_000 ? gbFormatter : mbFormatter).string(fromByteCount: n)
    }
}

// MARK: - WS card shell
// The Workspace bordered-card background used by every Home card.

extension View {
    @ViewBuilder
    func wsCard() -> some View {
        self
            .background(WS.surface,
                        in: RoundedRectangle(cornerRadius: WS.cardRadius,
                                             style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous)
                    .strokeBorder(WS.cardBorder, lineWidth: WS.border))
            .clipShape(RoundedRectangle(cornerRadius: WS.cardRadius,
                                        style: .continuous))
    }
}

// MARK: - Previews

#Preview("Home · Light") {
    HomeView(
        onNewChat: {}, onOpenLens: {}, onOpenVoice: {}, onOpenModels: {},
        onOpenLocalAPIServer: {}, onGenerateImage: {}, onOpenSettings: {},
        onOpenHelp: {}, onOpenConversation: { _ in })
        .preferredColorScheme(.light)
}

#Preview("Home · Dark") {
    HomeView(
        onNewChat: {}, onOpenLens: {}, onOpenVoice: {}, onOpenModels: {},
        onOpenLocalAPIServer: {}, onGenerateImage: {}, onOpenSettings: {},
        onOpenHelp: {}, onOpenConversation: { _ in })
        .preferredColorScheme(.dark)
}
