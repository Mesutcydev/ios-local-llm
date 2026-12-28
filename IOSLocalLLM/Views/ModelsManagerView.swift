import SwiftUI

// MARK: - ModelsManagerView
//
// My Models contains the local inventory; Discover contains catalogs and online
// search. Compact rows open the existing model actions in a detail sheet.
// Import, downloads, and storage remain available above either destination.

struct ModelsManagerView: View {

    /// TabView keeps inactive tabs mounted, so use this to avoid presenting
    /// Models-only navigation in response to downloads started elsewhere.
    var isActive: Bool = true

    // Shared role filters for local inventory and discovery.
    enum Section: String, CaseIterable, Identifiable {
        case assistant = "Assistant"
        case lens      = "Lens"
        case voice     = "Voice"
        case image     = "Image"
        var id: String { rawValue }

        /// The download-category these models belong to.
        var category: DownloadableModel.Category {
            switch self {
            case .assistant: return .assistant
            case .lens:      return .vlm
            case .voice:     return .voice
            case .image:     return .imageGen
            }
        }

        var glyph: String {
            switch self {
            case .assistant: return "brain"
            case .lens:      return "eye"
            case .voice:     return "waveform"
            case .image:     return "wand.and.stars"
            }
        }
    }

    @ObservedObject private var center    = ModelDownloadCenter.shared
    @ObservedObject private var coreAIStore = CoreAIModelStore.shared
    @ObservedObject private var coreAIDownloads = CoreAIDownloadCenter.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var vision    = MLXVisionService.shared
    @ObservedObject private var llamaVision = LlamaCppVLMService.shared
    @ObservedObject private var fastVLM   = FastVLMService.shared
    @ObservedObject private var voiceSvc  = VoiceService.shared
    @ObservedObject private var voiceSettings = VoiceSettingsStore.shared
    @ObservedObject private var voiceCatalog = VoiceCatalogStore.shared
    @ObservedObject private var settings  = AppSettings.shared
    @ObservedObject private var loc       = LocalizationService.shared
    @ObservedObject private var bridge    = AppBridge.shared
    @StateObject   private var search     = HFSearchService()

    @State private var selectedSection: Section = .assistant
    /// Unfolded version lists and "Earlier models" rows in the catalog.
    @State private var expandedGroups: Set<String> = []
    @State private var scroll = ScrollPosition(edge: .top)
    @AppStorage("modelsCatalogSort") private var catalogSort: ModelReleaseCatalog.Sort = .newest
    @State private var showFutureVoiceIntegrations = false
    @State private var searchText: String = ""
    /// Library search stays local; Discover is the explicit online entry point.
    @State private var isLibrary = true
    @State private var filterAllCategories = true
    @State private var showingGuidedSetup = false
    @State private var showQuickHelp = false
    @State private var details: ModelDetails?
    @State private var afterDetailsDismiss: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum ModelDetails: Identifiable {
        case model(DownloadableModel, DownloadableModel.Category)
        case image(ImageGenerationService.Model)
        case voice(VoiceCatalogEntry)

        var id: String {
            switch self {
            case let .model(model, role): return "model-\(model.id)-\(role)"
            case let .image(model): return "image-\(model.id)"
            case let .voice(entry): return "voice-\(entry.id)"
            }
        }
    }
    @State private var searchTask: Task<Void, Never>?
    @State private var pendingDelete: DownloadableModel?
    @State private var pendingImageDelete: ImageGenerationService.Model?
    @State private var importMode: LocalModelImportMode?
    @State private var importError: String?
    @State private var isScanningFiles = false
    /// Installed model currently being copied to a user-selected Files
    /// location. The export picker works from the downloader's real directory,
    /// preserving config, tokenizer, and every weight shard together.
    @State private var exportingModel: DownloadableModel?
    /// Confirmation gate for reclaiming space from partial/cancelled
    /// downloads. Captures the byte count at the moment the user taps so the
    /// alert body can quote how much will be freed.
    @State private var pendingCleanupBytes: Int64?
    /// Flips to true the instant the user taps Load on the assistant row,
    /// before CodingAssistantService.load() has had a chance to set its
    /// own `.loading` state. Gives the user immediate visual confirmation
    /// that their tap registered (indeterminate progress bar + "Starting…"
    /// message) so they don't tap again thinking nothing happened. Cleared
    /// once the service moves out of `.unloaded`.
    @State private var assistantLoadStarting = false
    /// Same idea for the vision row — covers both MLXVision and FastVLM
    /// since loadVision() routes to whichever pipeline is active.
    @State private var visionLoadStarting = false

    /// Live handles to in-flight load tasks so the user can stop a load
    /// that's stuck on a slow download or a large model that's taking too
    /// long. Cleared in the load function's await-completion block. Cancel
    /// chains: Task.cancel() interrupts the await, then unload() flushes
    /// any partial state (MLX container, FastVLM components, GPU cache).
    @State private var assistantLoadTask: Task<Void, Never>?
    @State private var visionLoadTask: Task<Void, Never>?

    /// Per-role load generation tokens so an unwinding cancelled load task
    /// can never clear a newer load's starting flag, task handle, or watchdog.
    @State private var assistantLoadGeneration = UUID()
    @State private var visionLoadGeneration = UUID()

    /// Watchdogs that auto-cancel a load stuck past
    /// `AppSettings.modelLoadTimeoutSeconds`, via the same safe cancel path as
    /// the Stop button. Cleared when the load finishes or is cancelled.
    @State private var assistantWatchdog: Task<Void, Never>?
    @State private var visionWatchdog: Task<Void, Never>?

    /// Presents HFTokenSheet from a catalog row's auth-failure CTA.
    @State private var showingHFTokenSheet = false

    /// Presents the Downloads sheet (every in-flight / failed download across
    /// all categories) from the header pill.
    @State private var showDownloads = false
    /// Presents the guided "choose what to keep" storage flow.
    @State private var showStorageCleanup = false
    /// Completed during this Models session, retained in the unified center so
    /// a finished row does not vanish the instant it reaches 100%.
    @State private var recentlyCompletedRepoIDs: [String] = []

    /// Role-specific picker sheets. Each Active row's Swap button drives
    /// into the matching picker rather than nudging the user toward the
    /// Installed tab — the previous tab-jump was the single most-cited
    /// "feels problematic" interaction. The picker sheets already exist
    /// and own the full activation flow (download, set-as-active,
    /// preview); reusing them here means the manager doesn't reinvent
    /// the wheel and the UX is identical regardless of entry point.
    @State private var showingAssistantPicker = false
    @State private var showingVisualPicker    = false
    @State private var showingVoicePicker     = false
    @State private var assistantSettingsTarget: AssistantModelSettingsTarget?
    /// Presents the text-to-image generation sheet from the Images section.
    @State private var showImageGen = false
    @ObservedObject private var imageGen = ImageGenerationService.shared

    @Environment(\.koduTheme) private var T

    /// Toggled by the header's search icon; reveals the search field.
    @State private var searchToggled = false

    var body: some View {
        ZStack {
            WS.bg(oled: settings.appearance == "oled")
                .ignoresSafeArea()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: WS.sectionGap) {
                    wsHeader
                    WSSegmented(
                        options: [loc.t("Installed"), loc.t("Catalog")],
                        selection: Binding(
                            get: { isLibrary ? 0 : 1 },
                            set: { isLibrary = ($0 == 0) }))
                        .accessibilityIdentifier("modelsDestinationPicker")
                    storageSummary
                    if isLibrary {
                        scanFilesButton
                    }
                    if activeDownloadCount > 0 || pausedDownloadCount > 0 || hasDownloadFailures {
                        downloadsStatusRow
                    }
                    if searchToggled || isSearching {
                        searchBar
                    }
                    activeContent
                }
                .padding(.horizontal, WS.screenPadding)
                .padding(.top, WS.rowGap)
                .padding(.bottom, WS.blockGap)
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition($scroll)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("models.catalog.scroll")
        }
        .transaction { if reduceMotion { $0.animation = nil } }
        .onChange(of: coreAIStore.installations) { _, _ in
            center.refreshStorageStats()
        }
        .onChange(of: isLibrary) { _, _ in
            searchTask?.cancel()
            searchText = ""
            filterAllCategories = true
            HapticManager.selection()
        }
        .onDisappear {
            searchTask?.cancel()
            assistantWatchdog?.cancel()
            assistantWatchdog = nil
            visionWatchdog?.cancel()
            visionWatchdog = nil
        }
        .sheet(isPresented: $showQuickHelp) {
            QuickHelpSheet(screen: .models)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showingGuidedSetup) {
            NavigationStack {
                OnboardingModelPickerView { showingGuidedSetup = false }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(loc.t("Close"), systemImage: "xmark") { showingGuidedSetup = false }
                        }
                    }
            }
            .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(item: $details, onDismiss: {
            let action = afterDetailsDismiss
            afterDetailsDismiss = nil
            action?()
        }) { destination in
            modelDetails(destination)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .onAppear {
            applyRequestedSection(bridge.requestedModelsSection)
        }
        .onChange(of: bridge.requestedModelsSection) { _, section in
            applyRequestedSection(section)
        }
        .alert(loc.t("Are you sure?"),
               isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
               )) {
            Button(loc.t("Cancel"), role: .cancel) { pendingDelete = nil }
            Button(loc.t("Delete"), role: .destructive) {
                // Routed through the center so active selections are reset
                // (and services unloaded) before files vanish, and failures
                // surface as a toast instead of being swallowed.
                if let m = pendingDelete { ModelDownloadCenter.shared.handleDeletion(of: m) }
                pendingDelete = nil
            }
        } message: {
            Text(loc.t("This frees up disk space. The model can be downloaded again later."))
        }
        .confirmationDialog(
            pendingImageDelete.map { loc.t("Delete model") + " · " + $0.displayName } ?? "",
            isPresented: Binding(get: { pendingImageDelete != nil }, set: { if !$0 { pendingImageDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingImageDelete
        ) { model in
            Button(loc.t("Delete"), role: .destructive) { imageGen.deleteModel(model) }
        } message: { _ in
            Text(loc.t("This frees up disk space. The model can be downloaded again later."))
        }
        .sheet(isPresented: $showingHFTokenSheet) {
            HFTokenSheet()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showDownloads) {
            downloadsSheet
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showStorageCleanup) {
            ModelStorageCleanupView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        // Role-specific picker sheets, presented from each Active row's
        // Swap button. Same sheets the user opens from Settings →
        // Models / camera top-bar / Voice settings, so the activation
        // flow is identical across entry points.
        .sheet(isPresented: $showingAssistantPicker) {
            AssistantModelPickerView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showingVisualPicker) {
            VisualModelPickerView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showingVoicePicker) {
            VoiceModelPickerView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(item: $assistantSettingsTarget) { target in
            AssistantModelSettingsView(target: target)
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .sheet(isPresented: $showImageGen) {
            ImageGenerationView()
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        // Import-local picker + its alerts, formerly attached to the Installed
        // section. They now live on the page body so they work from the
        // utilities footer on every category page.
        .sheet(item: $importMode) { mode in
            LocalModelDocumentPicker(
                mode: mode,
                onPick: { url in
                    importMode = nil
                    Task { await importLocalModel(at: url) }
                },
                onCancel: { importMode = nil }
            )
        }
        .sheet(item: $exportingModel) { model in
            if let directory = model.downloader?.destination {
                LocalModelExportPicker(
                    modelDirectory: directory,
                    onComplete: {
                        exportingModel = nil
                        ToastCenter.shared.success(
                            "Model exported",
                            detail: "\(model.displayName) is available in Files."
                        )
                    },
                    onCancel: { exportingModel = nil }
                )
            } else {
                NavigationStack {
                    VStack(spacing: Space.m) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(T.warn)
                            .accessibilityHidden(true)
                        Text(loc.t("Export failed"))
                            .font(.headline)
                            .foregroundStyle(T.ink)
                        Text(loc.t("Model unavailable"))
                            .font(.subheadline)
                            .foregroundStyle(T.ink2)
                            .multilineTextAlignment(.center)
                    }
                    .padding(Space.l)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(LiquidPinkBackdrop())
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(loc.t("Done"), systemImage: "checkmark") {
                                exportingModel = nil
                            }
                        }
                    }
                }
                .preferredColorScheme(settings.resolvedColorScheme)
            }
        }
        .alert(loc.t("Import failed"),
               isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
               )) {
            Button(loc.t("OK"), role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .alert(loc.t("Clean up partial downloads?"),
               isPresented: Binding(
                get: { pendingCleanupBytes != nil },
                set: { if !$0 { pendingCleanupBytes = nil } }
               )) {
            Button(loc.t("Cancel"), role: .cancel) { pendingCleanupBytes = nil }
            Button(loc.t("Clean up"), role: .destructive) {
                let freed = center.cleanupOrphanedDownloads()
                center.refreshAllStates()
                HapticManager.impact(.medium)
                if freed > 0 {
                    ToastCenter.shared.success(
                        loc.t("Freed up space"),
                        detail: freed.formattedBytes
                    )
                }
                pendingCleanupBytes = nil
            }
        } message: {
            Text(loc.t("This removes leftover files from downloads that were cancelled or failed partway. Installed and in-progress models are not affected."))
        }
        // Any download entry point in this tab feeds the same center. Opening
        // it immediately is the feedback the old inline rows lacked: the user
        // sees preparation/progress instead of wondering whether the tap took.
        .onReceive(NotificationCenter.default.publisher(for: .hfModelDownloadCompleted)) { note in
            guard let repoID = note.userInfo?["repoID"] as? String else { return }
            recentlyCompletedRepoIDs.removeAll { $0 == repoID }
            recentlyCompletedRepoIDs.insert(repoID, at: 0)
            if recentlyCompletedRepoIDs.count > 5 {
                recentlyCompletedRepoIDs.removeLast(recentlyCompletedRepoIDs.count - 5)
            }
        }
        .onChange(of: imageGen.directDownloadProgress) { old, new in
            for repoID in old.keys.sorted() where new[repoID] == nil {
                guard let model = ImageGenerationService.model(forID: repoID), imageGen.isInstalled(model) else { continue }
                recentlyCompletedRepoIDs.removeAll { $0 == repoID }
                recentlyCompletedRepoIDs.insert(repoID, at: 0)
            }
            recentlyCompletedRepoIDs = Array(recentlyCompletedRepoIDs.prefix(5))
        }
    }

    // MARK: - Workspace header

    /// Large title with the search and import icon buttons.
    private var wsHeader: some View {
        HStack(alignment: .center) {
            Text(loc.t("Models"))
                .wsFont(WS.largeTitleSize, .semibold, tracking: WS.titleKerning)
                .foregroundStyle(WS.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: WS.rowGap)
            HStack(spacing: WS.rowGap) {
                WSIconButton(systemName: "magnifyingglass",
                             accessibilityLabel: loc.t("Search"),
                             accessibilityIdentifier: "models.search.button") {
                    searchToggled.toggle()
                    if !searchToggled {
                        searchTask?.cancel()
                        searchText = ""
                    }
                }
                importMenu
                overflowMenu
            }
        }
    }

    /// Import keeps its folder/file choice: the plus button opens the same
    /// menu the old toolbar's Import pill had.
    private var importMenu: some View {
        Menu {
            Button {
                importMode = .folder
            } label: {
                Label(loc.t("Import folder"), systemImage: "folder.badge.plus")
            }
            .accessibilityIdentifier("modelsImportFolderButton")
            Button {
                importMode = .file
            } label: {
                Label(loc.t("Import file"), systemImage: "doc.badge.plus")
            }
            .accessibilityIdentifier("modelsImportFileButton")
            Divider()
            Button {
                Task { await scanFilesFolder() }
            } label: {
                Label(loc.t("Scan Files folder"), systemImage: "arrow.clockwise")
            }
            .disabled(isScanningFiles)
            .accessibilityIdentifier("modelsScanFilesMenuButton")
        } label: {
            Image(systemName: "plus")
                .wsFont(WS.iconGlyphSize, .medium)
                .tileIcon()
                .foregroundStyle(WS.ink)
                .frame(width: WS.iconSize, height: WS.iconSize)
                .background(WS.surface,
                            in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                                 style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WS.buttonRadius, style: .continuous)
                        .strokeBorder(WS.cardBorder, lineWidth: WS.border))
        }
        .accessibilityLabel(loc.t("Import"))
        .accessibilityIdentifier("modelsImportButton")
    }

    /// The old toolbar's overflow menu, kept verbatim so downloads, storage,
    /// guided setup, the models guide and Edge mode stay reachable from the
    /// header regardless of list state.
    private var overflowMenu: some View {
        Menu {
            Button(action: { showDownloads = true }) {
                Label(loc.t("Downloads")
                      + (activeDownloadCount > 0 ? " (\(activeDownloadCount))" : ""),
                      systemImage: "arrow.down.circle")
            }
            .accessibilityIdentifier("models.downloads")
            Button(action: { showStorageCleanup = true }) {
                Label(loc.t("Storage"), systemImage: "internaldrive")
            }
            .accessibilityIdentifier("models.storage")
            Button(action: { showingGuidedSetup = true }) {
                Label(loc.t("Guided model setup"), systemImage: "sparkles")
            }
            .accessibilityIdentifier("models.guided")
            Button(action: { showQuickHelp = true }) {
                Label(loc.t("Models guide"), systemImage: "questionmark.circle")
            }
            .accessibilityIdentifier("models.help")
            Divider()
            // Shows models that only just fit, everywhere in the tab.
            Toggle(isOn: $settings.showEdgeModels) {
                Label(loc.t("Edge / developer mode"), systemImage: "hammer")
            }
            .accessibilityIdentifier("models.edgeMode")
        } label: {
            Image(systemName: "ellipsis")
                .wsFont(WS.iconGlyphSize, .medium)
                .tileIcon()
                .foregroundStyle(WS.ink)
                .frame(width: WS.iconSize, height: WS.iconSize)
                .background(WS.surface,
                            in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                                 style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WS.buttonRadius, style: .continuous)
                        .strokeBorder(WS.cardBorder, lineWidth: WS.border))
        }
        .accessibilityLabel(loc.t("Downloads and storage"))
        .accessibilityValue(hasDownloadFailures
            ? loc.t("Download needs attention")
            : activeDownloadCount > 0
                ? "\(activeDownloadCount) " + loc.t("Downloads")
                : pausedDownloadCount > 0
                    ? loc.t("\(pausedDownloadCount) paused") : "")
        .accessibilityIdentifier("models.more")
    }

    /// One bordered bar for scanning models copied into the app's Files folder.
    private var scanFilesButton: some View {
        Button {
            Task { await scanFilesFolder() }
        } label: {
            HStack(spacing: WS.rowGap) {
                Image(systemName: "folder.badge.gearshape")
                    .wsFont(WS.iconGlyphSize, .medium)
                    .foregroundStyle(WS.ink)
                    .accessibilityHidden(true)
                Text(loc.t(isScanningFiles ? "Scanning Files folder…" : "Scan Files folder"))
                    .wsFont(WS.secondaryTextSize, .semibold)
                    .foregroundStyle(WS.ink)
                    .lineLimit(1)
                Spacer(minLength: WS.hairGap)
                if isScanningFiles {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .wsFont(WS.chevronSize, .semibold)
                        .foregroundStyle(WS.secondary)
                        .accessibilityHidden(true)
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
            .contentShape(RoundedRectangle(cornerRadius: WS.buttonRadius,
                                           style: .continuous))
        }
        .buttonStyle(WSPressStyle())
        .disabled(isScanningFiles)
        .accessibilityIdentifier("models.scanFiles.button")
        .accessibilityLabel(Text(loc.t("Scan Files folder")))
        .accessibilityHint(Text(loc.t("Recognize models copied into this app's Files folder.")))
    }

    private var downloadsStatusText: String {
        if hasDownloadFailures {
            return loc.t("Download needs attention")
        }
        if activeDownloadCount > 0 && pausedDownloadCount > 0 {
            return "\(activeDownloadCount) " + loc.t("downloading") + " · " + loc.t("\(pausedDownloadCount) paused")
        }
        if activeDownloadCount > 0 {
            return "\(activeDownloadCount) " + loc.t("downloading")
        }
        return loc.t("\(pausedDownloadCount) paused")
    }

    /// One bordered bar for transfer state while anything is in flight, paused, or failed.
    private var downloadsStatusRow: some View {
        Button {
            HapticManager.impact(.light)
            showDownloads = true
        } label: {
            HStack(spacing: WS.rowGap) {
                Circle()
                    .fill(WS.ink)
                    .frame(width: WS.dot, height: WS.dot)
                    .accessibilityHidden(true)
                Text(downloadsStatusText)
                    .wsFont(WS.secondaryTextSize, .semibold)
                    .foregroundStyle(WS.ink)
                    .lineLimit(1)
                Spacer(minLength: WS.hairGap)
                Image(systemName: "chevron.forward")
                    .wsFont(WS.chevronSize, .semibold)
                    .foregroundStyle(WS.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, WS.cardPadding)
            .frame(minHeight: WS.barHeight)
            .background(WS.surface,
                        in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                             style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WS.buttonRadius, style: .continuous)
                    .strokeBorder(WS.cardBorder, lineWidth: WS.border))
            .contentShape(RoundedRectangle(cornerRadius: WS.buttonRadius,
                                           style: .continuous))
        }
        .buttonStyle(WSPressStyle())
        .accessibilityIdentifier("models.downloads.row")
        .accessibilityLabel(Text(loc.t("Downloads")))
    }

    private func presentAfterDetails(_ action: @escaping () -> Void) {
        guard details != nil else { action(); return }
        afterDetailsDismiss = action
        details = nil
    }

    @ViewBuilder
    private func modelDetails(_ destination: ModelDetails) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    switch destination {
                    case let .model(model, role):
                        modelDetailContent(model, role: role)
                    case let .image(model):
                        imageDetailContent(model)
                    case let .voice(entry):
                        voiceDetailContent(entry)
                    }
                }
                .padding(Space.m)
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t("Done"), systemImage: "checkmark") { details = nil }
                        .accessibilityIdentifier("models.details.close")
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    // MARK: - Model details (App Store-style page)

    @ViewBuilder
    private func modelDetailContent(_ model: DownloadableModel, role: DownloadableModel.Category) -> some View {
        let section = sectionFor(role)
        let runtime = LocalModelRegistry.descriptor(for: model).runtime
        let active = isActiveModel(model, as: role)
        let size = ModelsCompactRow.localizedNumbers(model.sizeLabel)
        let compatible = model.platformCompatibility?.supportsCurrentPlatform ?? true
        let detailSubtitleParts: [String?] = [
            loc.t(section.rawValue),
            model.isDFlash2 ? "DFlash2" : nil,
            runtime?.label,
            size,
        ]
        detailHeader(
            glyph: section.glyph,
            vendor: model.vendor,
            name: cardDisplayName(for: model),
            subtitle: detailSubtitleParts.compactMap { $0 }.joined(separator: " · "),
            description: model.longDescription ?? model.subtitle,
            features: model.capabilities.sorted { $0.rawValue < $1.rawValue }
                .map { loc.t($0.label) }.joined(separator: " · "),
            isDFlash2: model.isDFlash2
        )
        modelPrimaryAction(model, role: role, active: active)
        ModelsListCard {
            detailInfoRow(loc.t("Size"), size)
            releasedRow(model.id)
            if compatible {
                let fit = fitValue(modelFootprint(model), runtime: model.runtime)
                detailInfoRow(loc.t("Memory"), fit.text, valueColor: fit.color)
            }
            if let compatibility = model.platformCompatibility {
                detailInfoRow(loc.t("Runs on"), loc.t(compatibility.label),
                              valueColor: compatible ? nil : T.bad)
            }
            if let runtime { detailInfoRow(loc.t("Runtime"), runtime.label) }
            if !model.sourceRepoID.isEmpty {
                detailInfoRow(loc.t("Repository"), model.sourceRepoID, monospaced: true)
            }
        }
        ModelsListCard(dividerInset: Space.m + Size.glyph + Space.s) {
            if role == .assistant {
                detailActionRow(loc.t("Model settings"), systemImage: "slider.horizontal.3") {
                    presentAfterDetails { assistantSettingsTarget = settingsTarget(for: model) }
                }
            }
            if model.isReady, model.downloader != nil {
                detailActionRow(loc.t("Export to Files"), systemImage: "square.and.arrow.up") {
                    HapticManager.impact(.light)
                    presentAfterDetails { exportingModel = model }
                }
            }
            if let docURL = model.docURL, let url = URL(string: docURL) {
                detailActionRow(loc.t("Open on HuggingFace"), systemImage: "arrow.up.right") {
                    UIApplication.shared.open(url)
                }
            }
            if model.isReady, !model.isRequired {
                detailActionRow(loc.t("Delete model"), systemImage: "trash", role: .destructive) {
                    presentAfterDetails { pendingDelete = model }
                }
            } else if model.hasUnfinishedDownload {
                // Cancelling deletes what was downloaded: same confirmation as Delete.
                detailActionRow(loc.t("Cancel download"), systemImage: "xmark.circle", role: .destructive) {
                    presentAfterDetails { pendingDelete = model }
                }
            }
        }
    }

    /// The one thing to do next with this model, full width.
    @ViewBuilder
    private func modelPrimaryAction(_ model: DownloadableModel, role: DownloadableModel.Category, active: Bool) -> some View {
        switch model.state {
        case .idle:
            if model.platformCompatibility?.supportsCurrentPlatform ?? true {
                KPrimaryButton(
                    label: loc.t(model.isPaused ? "Resume" : "Download"),
                    systemImage: "arrow.down.circle.fill",
                    trailing: ModelsCompactRow.localizedNumbers(model.sizeLabel),
                    showsDFlash2Badge: model.isDFlash2
                ) {
                    HapticManager.impact(.medium)
                    model.start()
                }
            }
        case .downloading, .enumerating:
            if let downloader = model.downloader {
                ModelDetailProgressStrip(downloader: downloader)
            } else {
                progressStrip(progress: model.progress, downloaded: model.downloadedBytes,
                              total: model.totalBytes, file: model.currentFile)
            }
            Button {
                HapticManager.impact(.light)
                model.pause()
            } label: {
                Text(loc.t("Pause")).frame(maxWidth: .infinity)
            }
            .glassButton()
            .controlSize(.large)
        case .ready:
            if active {
                activeLoadControl(for: sectionFor(role))
            } else if canSetActive(model, as: role) {
                KPrimaryButton(
                    label: loc.t(role == .assistant ? "Set as default" : "Set as active"),
                    systemImage: "checkmark.circle"
                ) {
                    setActive(model, as: role)
                }
            } else if model.category == .voice && supportedVoiceEngine(for: model) == nil {
                Text(loc.t(isSpeechToText(model) ? "Speech-to-text · ready" : "No in-app voice engine for this repo yet"))
                    .font(.subheadline)
                    .foregroundStyle(isSpeechToText(model) ? T.good : T.warn)
            }
        case .failed(let message):
            let needsToken = model.lastFailureKind == .tokenRequired || model.lastFailureKind == .tokenRejected
            Text(message)
                .font(.subheadline)
                .foregroundStyle(needsToken ? T.ink2 : T.bad)
                .fixedSize(horizontal: false, vertical: true)
            if needsToken {
                KPrimaryButton(label: loc.t("Set Token"), systemImage: "key.fill") {
                    presentAfterDetails { showingHFTokenSheet = true }
                }
            }
            Button {
                HapticManager.impact(.medium)
                model.start()
            } label: {
                Text(loc.t("Retry")).frame(maxWidth: .infinity)
            }
            .glassButton(prominent: !needsToken)
            .controlSize(.large)
        }
    }

    @ViewBuilder
    private func voiceDetailContent(_ entry: VoiceCatalogEntry) -> some View {
        let model = entry.legacyDownloadID.flatMap { id in center.models.first { $0.id == id } }
        let size = entry.sizeLabel.map(ModelsCompactRow.localizedNumbers)
        let active = isActiveVoiceEntry(entry)
        detailHeader(
            glyph: Section.voice.glyph,
            name: entry.name,
            subtitle: [loc.t(entry.task == .textToSpeech ? "Text to Speech" : "Speech Recognition"), size]
                .compactMap { $0 }.joined(separator: " · "),
            description: entry.summary,
            features: ""
        )
        if entry.id == "tts.apple.system" {
            if active {
                activeLoadControl(for: .voice)
            } else {
                KPrimaryButton(label: loc.t("Select"), systemImage: "checkmark.circle") {
                    VoiceSettingsStore.shared.selectEngine(.appleSystem)
                }
            }
        } else if entry.isDownloadEnabled, let model {
            switch model.state {
            case .ready:
                if let variant = KittenVariant(rawValue: entry.id) {
                    if active {
                        activeLoadControl(for: .voice)
                    } else {
                        KPrimaryButton(label: loc.t("Select & Test"), systemImage: "play.circle") {
                            Task { @MainActor in
                                do {
                                    try await voiceSvc.activateAndTestKittenVariant(variant)
                                    ToastCenter.shared.success("\(entry.name) produced audio")
                                } catch {
                                    ToastCenter.shared.error("Voice test failed", detail: error.localizedDescription)
                                }
                            }
                        }
                    }
                } else {
                    modelPrimaryAction(model, role: .voice, active: active)
                }
            default:
                modelPrimaryAction(model, role: .voice, active: active)
            }
        } else {
            Text(loc.t(entry.statusLabel))
                .font(.subheadline)
                .foregroundStyle(T.warn)
        }
        ModelsListCard(dividerInset: Space.m + Size.glyph + Space.s) {
            if let size { detailInfoRow(loc.t("Size"), size) }
            releasedRow(entry.legacyDownloadID ?? entry.id)
            if let source = entry.sourceURL, let url = URL(string: source) {
                detailActionRow(loc.t("Open Project"), systemImage: "arrow.up.right") {
                    UIApplication.shared.open(url)
                }
            }
            if let model, model.isReady, !model.isRequired {
                detailActionRow(loc.t("Delete model"), systemImage: "trash", role: .destructive) {
                    presentAfterDetails { pendingDelete = model }
                }
            } else if let model, model.hasUnfinishedDownload {
                detailActionRow(loc.t("Cancel download"), systemImage: "xmark.circle", role: .destructive) {
                    presentAfterDetails { pendingDelete = model }
                }
            }
        }
        .accessibilityIdentifier("models.voice.details.\(entry.id)")
    }

    @ViewBuilder
    private func imageDetailContent(_ model: ImageGenerationService.Model) -> some View {
        let size = ModelsCompactRow.localizedNumbers(model.sizeLabel)
        let installed = imageGen.isInstalled(model)
        detailHeader(
            glyph: Section.image.glyph,
            vendor: ModelVendor.infer(from: model.id, displayName: model.displayName),
            name: model.displayName,
            subtitle: [loc.t("Image"), ModelRuntime.mlx.label, size].joined(separator: " · "),
            description: model.subtitle,
            features: ""
        )
        if installed {
            KPrimaryButton(label: loc.t("Open generator"), systemImage: "sparkles") {
                imageGen.select(model.id)
                presentAfterDetails { showImageGen = true }
            }
        } else {
            ImageModelDownloadControl(model: model)
        }
        ModelsListCard(dividerInset: Space.m + Size.glyph + Space.s) {
            detailInfoRow(loc.t("Size"), size)
            releasedRow(model.id)
            let fit = fitValue(model.approxRAMBytes)
            detailInfoRow(loc.t("Memory"), fit.text, valueColor: fit.color)
            if installed {
                detailActionRow(loc.t("Delete model"), systemImage: "trash", role: .destructive) {
                    presentAfterDetails { pendingImageDelete = model }
                }
            }
        }
    }

    /// "In use" plus the one load control that applies right now.
    @ViewBuilder
    private func activeLoadControl(for section: Section) -> some View {
        let control: (phase: LoadPhase, load: () -> Void, unload: () -> Void, cancel: () -> Void)? = {
            switch section {
            case .assistant: return (assistantLoadPhase, loadAssistant, unloadAssistant, cancelAssistantLoad)
            case .lens: return (visionLoadPhase, loadVision, unloadVision, cancelVisionLoad)
            case .voice:
                return currentVoiceEngine == .appleSystem ? nil : (voiceLoadPhase, loadVoice, unloadVoice, cancelVoiceLoad)
            case .image: return nil
            }
        }()
        HStack(spacing: Space.s) {
            inUseLabel
            Spacer(minLength: Space.s)
            if let control {
                switch control.phase {
                case .unloaded, .failed:
                    Button(loc.t("Load"), action: control.load).glassButton(prominent: true)
                case .loading:
                    ProgressView().controlSize(.small)
                    Button(loc.t("Cancel"), action: control.cancel).glassButton()
                case .ready:
                    Button(loc.t("Unload"), action: control.unload).glassButton()
                }
            }
        }
        if case .failed(let message)? = control?.phase {
            Text(message)
                .font(.footnote)
                .foregroundStyle(T.bad)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var inUseLabel: some View {
        Label(loc.t("In use"), systemImage: "checkmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(T.good)
    }

    private func detailHeader(glyph: String, vendor: ModelVendor? = nil, name: String, subtitle: String,
                              description: String?, features: String, isDFlash2: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                if let vendor, vendor != .generic {
                    KVendorThumb(vendor: vendor, size: .card)
                } else {
                    Image(systemName: glyph)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: Size.feature, height: Size.feature)
                        .background(T.accentStrong, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: Space.hair) {
                    HStack(alignment: .center, spacing: Space.xs) {
                        Text(name)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(T.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        if isDFlash2 {
                            KDFlash2Pill()
                        }
                    }
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(T.ink2)
                }
            }
            if let description, !description.isEmpty {
                Text(LocalizedStringKey(description))
                    .font(.body)
                    .foregroundStyle(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !features.isEmpty {
                Text(features)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(T.ink3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func releasedRow(_ id: String) -> some View {
        if let month = ModelReleaseCatalog.label(for: id, locale: loc.resolvedLocale) {
            detailInfoRow(loc.t("Released"), month)
        }
    }

    private func detailInfoRow(_ label: String, _ value: String, valueColor: Color? = nil,
                               monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text(label)
                .font(.body)
                .foregroundStyle(T.ink)
            Spacer(minLength: Space.s)
            Text(value)
                .font(monospaced ? .footnote.monospaced() : .body)
                .foregroundStyle(valueColor ?? T.ink2)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .frame(minHeight: Size.control)
        .accessibilityElement(children: .combine)
    }

    private func detailActionRow(_ title: String, systemImage: String, role: ButtonRole? = nil,
                                 action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack(spacing: Space.s) {
                Image(systemName: systemImage)
                    .frame(width: Size.glyph)
                    .accessibilityHidden(true)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.body)
            .foregroundStyle(role == .destructive ? T.bad : T.accent)
            .padding(.horizontal, Space.m)
            .frame(minHeight: Size.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fitValue(_ footprint: Int64, runtime: ModelRuntime? = nil) -> (text: String, color: Color) {
        let fit = MemoryAdvisor.fit(forFootprint: footprint, runtime: runtime)
        let color: Color = {
            switch fit {
            case .fits: return T.good
            case .tight: return T.warn
            case .over: return T.bad
            }
        }()
        return (loc.t(fit.label).sentenceCased, color)
    }

    private func applyRequestedSection(_ requested: AppBridge.ModelsSection?) {
        guard let requested else { return }
        filterAllCategories = false
        isLibrary = false
        searchTask?.cancel()
        searchText = ""
        switch requested {
        case .assistant: selectedSection = .assistant
        case .lens:      selectedSection = .lens
        case .voice:     selectedSection = .voice
        case .image:     selectedSection = .image
        }
        bridge.requestedModelsSection = nil
    }

    // MARK: - Active downloads (header pill + sheet)

    /// Every HF catalog download currently in flight or failed, across all
    /// categories. Drives the Downloads sheet.
    private var allInFlightDownloads: [DownloadableModel] {
        center.models.filter(\.hasUnfinishedDownload)
    }

    /// Count of downloads actively transferring (enumerating/downloading) —
    /// not failures. Shown in the header pill.
    private var activeDownloadCount: Int {
        center.models.filter { $0.downloader?.state.isActive == true }.count
            + imageGen.directDownloadProgress.count
            + coreAIDownloads.activeCount
    }

    /// Count of paused downloads waiting to be resumed so they stay visible
    /// in the header status bar even when no transfer is actively running.
    private var pausedDownloadCount: Int {
        center.models.filter { $0.isPaused && !$0.state.isActive }.count
    }

    private var hasDownloadFailures: Bool {
        coreAIDownloads.hasFailures || !imageGen.directDownloadErrors.isEmpty || center.models.contains { model in
            if case .failed = model.downloader?.state { return true }
            return false
        }
    }

    private var imageDownloads: [ImageGenerationService.Model] {
        ImageGenerationService.catalog.filter {
            imageGen.isDownloading($0) || imageGen.directDownloadErrors[$0.id] != nil
        }
    }

    private var recentlyCompletedDownloads: [DownloadableModel] {
        recentlyCompletedRepoIDs.compactMap { repoID in
            center.models.first {
                ($0.downloader?.repoID == repoID || $0.sourceRepoID == repoID) && $0.isReady
            }
        }
    }

    private var recentlyCompletedImageDownloads: [ImageGenerationService.Model] {
        recentlyCompletedRepoIDs.compactMap { repoID in
            guard let model = ImageGenerationService.model(forID: repoID), imageGen.isInstalled(model) else { return nil }
            return model
        }
    }

    /// The Downloads "page" — a sheet listing every in-flight / failed
    /// download. Reuses InstallingRow so progress + cancel/retry work exactly
    /// as they do inline in each category.
    private var downloadsSheet: some View {
        let items = allInFlightDownloads
        let images = imageDownloads
        let coreAI = coreAIDownloads.downloads.filter { $0.state != .idle }
        return NavigationStack {
            ScrollView {
                VStack(spacing: Space.cardGap) {
                    if items.isEmpty && images.isEmpty && coreAI.isEmpty && recentlyCompletedDownloads.isEmpty && recentlyCompletedImageDownloads.isEmpty {
                        emptyState(icon: "arrow.down.circle",
                                   title: loc.t("No active downloads"),
                                   subtitle: loc.t("Downloads you start appear here."))
                    } else {
                        if !coreAI.isEmpty {
                            sectionLabel("Core AI", glyph: "cpu", tint: T.accent)
                            ForEach(coreAI) { manager in
                                VStack(alignment: .leading, spacing: Space.s) {
                                    Text(manager.displayName).font(.headline)
                                    CoreAIDownloadControlsView(manager: manager)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if !items.isEmpty {
                            sectionLabel(loc.t("Active").uppercased(), glyph: "arrow.down.circle", tint: T.accent)
                            ForEach(items) { m in
                                if let dl = m.downloader {
                                    InstallingRow(model: m, downloader: dl, theme: T, loc: loc)
                                }
                            }
                        }
                        if !images.isEmpty {
                            sectionLabel(loc.t("Image models").uppercased(), glyph: "photo.stack", tint: T.imageTint)
                            ForEach(images) { model in
                                ImageGenerationModelRow(model: model)
                            }
                        }
                        if !recentlyCompletedDownloads.isEmpty || !recentlyCompletedImageDownloads.isEmpty {
                            sectionLabel(loc.t("Completed").uppercased(), glyph: "checkmark.circle", tint: T.good)
                            ForEach(recentlyCompletedDownloads) { model in
                                CompletedDownloadRow(model: model)
                            }
                            ForEach(recentlyCompletedImageDownloads) { model in
                                ImageGenerationModelRow(model: model)
                            }
                        }
                    }
                }
                .padding(Space.m)
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(loc.t("Downloads"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t("Done"), systemImage: "checkmark") { showDownloads = false }
                        .accessibilityIdentifier("models.downloads.close")
                }
            }
        }
    }

    /// Parses size labels like "1.7 GB", "82 MB", "82M", "~4.4 GB" → bytes.
    /// Labels made by the system follow the region, so "1,39 GB" counts too.
    static func parseSizeToBytes(_ s: String) -> Int64 {
        let lower = s.lowercased()
            .replacingOccurrences(of: "~", with: "")
            .replacingOccurrences(of: ",", with: ".")
        let scan = Scanner(string: lower)
        guard let value = scan.scanDouble() else { return 0 }
        if lower.contains("g") { return Int64(value * 1_000_000_000) }
        if lower.contains("m") { return Int64(value * 1_000_000) }
        if lower.contains("k") { return Int64(value * 1_000) }
        return Int64(value)
    }

    // MARK: - Storage / counts strip
    //
    // README §Models split the four equal-weight stat cards into a two-
    // tile primary row (Storage + Active) and a small inline meta chip
    // row beneath (installed count · family count). Cuts visual noise in
    // half and stops the "0 MB used" + "6 installed" contradiction by
    // sourcing storage from `ModelDownloadCenter.totalStorageUsed`
    // (actual on-disk allocation), not the per-downloader totalBytes
    // expectation which drops to 0 once a download completes.

    private func totalStorageBytes() -> Int64 {
        center.totalStorageUsed
            + coreAIStore.installations.reduce(0) { $0 + $1.manifest.totalDownloadBytes }
    }

    private var installedItemCount: Int {
        Self.visibleInstalledModels(
            from: center.models,
            isActiveOrLoaded: { isLoaded($0, role: $0.category) || isActiveModel($0, as: $0.category) }
        ).count
            + ImageGenerationService.catalog.filter { imageGen.isInstalled($0) }.count
            + coreAIStore.installations.count
    }

    // MARK: - Search bar

    private var searchBar: some View {
        HStack(spacing: WS.rowGap) {
            Image(systemName: "magnifyingglass")
                .wsFont(WS.iconGlyphSize, .regular)
                .foregroundStyle(WS.secondary)
                .accessibilityHidden(true)
            TextField(
                loc.t(isLibrary
                    ? "Search downloaded models…"
                    : "Search online · Hugging Face…"),
                text: $searchText)
                .wsFont(WS.rowTextSize, .regular)
                .foregroundStyle(WS.ink)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit(runSearch)
            if !searchText.isEmpty {
                Button {
                    searchTask?.cancel()
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .wsFont(WS.iconGlyphSize, .regular)
                        .foregroundStyle(WS.secondary)
                        .frame(minWidth: WS.iconSize, minHeight: WS.iconSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WSPressStyle())
                .accessibilityLabel(loc.t("Clear search"))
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
        .accessibilityIdentifier("models.search")
        .onChange(of: searchText) { _, new in
            debouncedSearch(query: new)
        }
    }

    private func debouncedSearch(query: String) {
        searchTask?.cancel()
        guard !isLibrary else { return }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            await search.search(query: q, filter: .all, limit: 30)
        }
    }

    private func runSearch() {
        searchTask?.cancel()
        guard !isLibrary else { return }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchTask = Task { await search.search(query: q, filter: .all, limit: 30) }
    }

    /// True when the user is actively searching Hugging Face.
    private var isSearching: Bool {
        !isLibrary
            && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Section content router

    @ViewBuilder
    private var activeContent: some View {
        if !isSearching, !isLibrary || !filterAllCategories || installedItemCount > 5 {
            catalogControls
        }
        if isLibrary {
            installedList
        } else {
            catalogList
        }
    }

    /// What to show and in which order.
    private var catalogControls: some View {
        HStack(spacing: WS.rowGap) {
            ModelsChoiceMenu(
                label: loc.t("Show"),
                symbol: "line.3.horizontal.decrease",
                identifier: "models.filter",
                selection: Binding<Section?>(
                    get: { filterAllCategories ? nil : selectedSection },
                    set: { show($0) }),
                options: [(nil, loc.t("All"), "square.grid.2x2")]
                    + Section.allCases.map { ($0, loc.t($0.rawValue), $0.glyph) })
            Spacer(minLength: 0)
            if !isLibrary {
                ModelsChoiceMenu(
                    label: loc.t("Sort by"),
                    symbol: "arrow.up.arrow.down",
                    identifier: "models.sort",
                    selection: Binding(
                        get: { catalogSort },
                        set: { sort in withAnimation(AppAnimation.state) { catalogSort = sort } }),
                    options: ModelReleaseCatalog.Sort.allCases.map { ($0, loc.t($0.title), $0.symbol) })
            }
        }
    }

    /// Shows one role, or every role for nil, from the top.
    private func show(_ section: Section?) {
        HapticManager.selection()
        withAnimation(AppAnimation.state) {
            filterAllCategories = section == nil
            if let section { selectedSection = section }
        }
        scroll.scrollTo(edge: .top)
    }

    /// Complete local inventory as Workspace spec cards, loaded first.
    /// Image-generation models use their own service/catalog, so they are
    /// appended explicitly rather than silently disappearing from the count.
    @ViewBuilder
    private var installedList: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Filters are hidden in a short library, so they must not apply there.
        let filterAll = self.filterAllCategories || installedItemCount <= 5
        let visible = Self.visibleInstalledModels(
            from: center.models,
            isActiveOrLoaded: { isLoaded($0, role: $0.category) || isActiveModel($0, as: $0.category) }
        )
        let downloaded = visible.filter { model in
            guard filterAll || model.supportsCategory(selectedSection.category) else { return false }
            guard !query.isEmpty else { return true }
            return model.displayName.localizedCaseInsensitiveContains(query)
                || model.subtitle.localizedCaseInsensitiveContains(query)
                || model.sourceRepoID.localizedCaseInsensitiveContains(query)
        }
        let downloadedImages = ImageGenerationService.catalog.filter { model in
            guard imageGen.isInstalled(model), filterAll || selectedSection == .image else { return false }
            guard !query.isEmpty else { return true }
            return model.displayName.localizedCaseInsensitiveContains(query)
                || model.subtitle.localizedCaseInsensitiveContains(query)
                || model.id.localizedCaseInsensitiveContains(query)
        }
        let showsCoreAI = filterAll || selectedSection == .assistant
        let hasCoreAI = showsCoreAI && coreAIStore.installations.contains(where: {
            $0.assistantModel != nil
                && (query.isEmpty || $0.manifest.displayName.localizedCaseInsensitiveContains(query))
        })

        if downloaded.isEmpty && downloadedImages.isEmpty && !hasCoreAI {
            installedEmptyState(query: query, filterAll: filterAll)
        } else {
            if query.isEmpty && filterAll {
                inUseCard
            }
            // Loaded models surface first, then active-but-idle, then DFlash2
            // ahead of plain siblings with the same base name.
            let sorted = Self.sortInstalledModels(downloaded, rank: installedRank)
            ForEach(sorted) { model in
                installedCard(model, activationCategory: filterAll ? model.category : selectedSection.category)
            }
            ForEach(downloadedImages) { model in
                installedImageCard(model)
            }
            if showsCoreAI {
                CoreAIModelsSectionView(showsCatalog: false, query: query)
            }
        }
    }

    private func installedRank(_ model: DownloadableModel) -> Int {
        if isLoaded(model, role: model.category) { return 0 }
        if isActiveModel(model, as: model.category) { return 1 }
        return 2
    }

    private static func ggufAllowlistSet(for model: DownloadableModel) -> Set<String> {
        let rules = model.downloader?.allTrackedAllowlistRules ?? []
        return Set(rules.filter { $0.lowercased().hasSuffix(".gguf") }.map { $0.lowercased() })
    }

    private static func baseDisplayName(_ name: String) -> String {
        name.replacingOccurrences(of: " · DFlash2", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Suppresses plain shadow cards when a `.ready` DFlash2 superset bundle
    /// lives in the exact same folder and covers all of the plain entry's GGUF
    /// files, unless the plain entry is currently active or loaded.
    static func visibleInstalledModels(
        from models: [DownloadableModel],
        isActiveOrLoaded: (DownloadableModel) -> Bool
    ) -> [DownloadableModel] {
        let ready = models.filter(\.isReady)
        let dflashSupersets: [(destPath: String, ggufRules: Set<String>)] = ready.compactMap { model in
            guard model.isDFlash2,
                  let dest = model.downloader?.destination.standardizedFileURL.path else {
                return nil
            }
            let rules = ggufAllowlistSet(for: model)
            guard !rules.isEmpty else { return nil }
            return (dest, rules)
        }
        return ready.filter { model in
            guard !model.isDFlash2, !isActiveOrLoaded(model),
                  let dest = model.downloader?.destination.standardizedFileURL.path else {
                return true
            }
            let rules = ggufAllowlistSet(for: model)
            guard !rules.isEmpty else { return true }
            let shadowedByDFlash2 = dflashSupersets.contains { superset in
                superset.destPath == dest && superset.ggufRules.isStrictSuperset(of: rules)
            }
            return !shadowedByDFlash2
        }
    }

    /// Sorts installed models by rank (loaded, active, other), then base name,
    /// placing DFlash2 bundles ahead of plain siblings of the same model.
    static func sortInstalledModels(
        _ models: [DownloadableModel],
        rank: (DownloadableModel) -> Int
    ) -> [DownloadableModel] {
        models.sorted { a, b in
            let ra = rank(a), rb = rank(b)
            if ra != rb { return ra < rb }
            let baseA = baseDisplayName(a.displayName)
            let baseB = baseDisplayName(b.displayName)
            let baseCmp = baseA.localizedCaseInsensitiveCompare(baseB)
            if baseCmp != .orderedSame { return baseCmp == .orderedAscending }
            if a.isDFlash2 != b.isDFlash2 { return a.isDFlash2 }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    @ViewBuilder
    private func installedEmptyState(query: String, filterAll: Bool) -> some View {
        WSSectionLabel(loc.t("Installed"))
        if query.isEmpty && filterAll {
            VStack(alignment: .leading, spacing: WS.rowGap) {
                Text(loc.t("No models downloaded yet"))
                    .wsFont(WS.rowTextSize, .semibold)
                    .foregroundStyle(WS.ink)
                Text(loc.t("Import a model from Files or discover a model to download."))
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                WSPrimaryButton(title: loc.t("Guided model setup"), systemImage: "sparkles") {
                    showingGuidedSetup = true
                }
                .accessibilityIdentifier("models.guided.open")
                WSSecondaryButton(title: loc.t("Discover models")) {
                    isLibrary = false
                }
                .accessibilityIdentifier("models.discover.open")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: WS.rowGap) {
                Text(query.isEmpty
                    ? loc.t("No downloaded models in this category")
                    : loc.t("No downloaded models found"))
                    .wsFont(WS.rowTextSize, .semibold)
                    .foregroundStyle(WS.ink)
                Text(query.isEmpty
                    ? loc.t("Import a model from Files or discover a model to download.")
                    : loc.t("Try a broader search."))
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !query.isEmpty {
                    Button(loc.t("Clear search")) { searchText = "" }
                        .wsFont(WS.captionTextSize, .semibold)
                        .foregroundStyle(WS.ink)
                        .frame(minHeight: WS.rowHeight, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Loaded = resident for its role AND this is the active selection.
    private func isLoaded(_ model: DownloadableModel,
                          role: DownloadableModel.Category) -> Bool {
        switch role {
        case .assistant:
            guard assistant.state == .ready || assistant.state == .generating,
                  let loadedID = assistant.loadedModelID else { return false }
            if AssistantModelCatalog.model(forID: model.id) != nil {
                return loadedID == model.id
            }
            return loadedID == LocalModelRegistry.assistantSelectionID(for: model)
                || (loadedID == assistant.activeModel.id && assistant.activeModel.repoID == model.sourceRepoID)
        case .vlm:
            guard isActiveModel(model, as: role) else { return false }
            if case .ready = visionLoadPhase { return true }
            return false
        case .voice:
            guard isActiveModel(model, as: role) else { return false }
            if case .ready = voiceLoadPhase { return true }
            return false
        case .imageGen:
            return false
        }
    }

    private func isLoading(_ model: DownloadableModel,
                           role: DownloadableModel.Category) -> Bool {
        guard isActiveModel(model, as: role) else { return false }
        switch role {
        case .assistant:
            if case .loading = assistantLoadPhase { return true }
            return false
        case .vlm:
            if case .loading = visionLoadPhase { return true }
            return false
        case .voice:
            if case .loading = voiceLoadPhase { return true }
            return false
        case .imageGen:
            return false
        }
    }

    private func cancelLoadFor(_ role: DownloadableModel.Category) {
        switch role {
        case .assistant: cancelAssistantLoad()
        case .vlm:       cancelVisionLoad()
        case .voice:     unloadVoice()
        case .imageGen:  break
        }
    }

    private func loadFor(_ role: DownloadableModel.Category) {
        switch role {
        case .assistant: loadAssistant()
        case .vlm:       loadVision()
        case .voice:     loadVoice()
        case .imageGen:  break
        }
    }

    private func unloadFor(_ role: DownloadableModel.Category) {
        switch role {
        case .assistant: unloadAssistant()
        case .vlm:       unloadVision()
        case .voice:     unloadVoice()
        case .imageGen:  break
        }
    }

    private func cardDisplayName(for model: DownloadableModel) -> String {
        guard model.isDFlash2 else { return model.displayName }
        return model.displayName
            .replacingOccurrences(of: " · DFlash2", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    private func cardBadge(for model: DownloadableModel) -> WSSpecBadge? {
        model.isDFlash2 ? WSSpecBadge(code: "DFLASH2", systemImage: "bolt.fill") : nil
    }

    private func cardSubtitle(
        for model: DownloadableModel,
        role: DownloadableModel.Category,
        trailing: String?
    ) -> String {
        var parts = [loc.t(sectionFor(role).rawValue)]
        if model.isDFlash2 {
            parts.append(loc.t("Fast"))
        } else if model.sourceRepoID.localizedCaseInsensitiveContains("lfm3-omni") {
            parts.append(loc.t("Vision"))
            parts.append(loc.t("Voice"))
        } else if model.sourceRepoID.localizedCaseInsensitiveContains("lfm3-audio") {
            parts.append(loc.t("Voice"))
        }
        if let trailing, !trailing.isEmpty {
            parts.append(trailing)
        }
        return parts.joined(separator: " · ")
    }

    /// One installed model as a bordered spec card. Loaded models show
    /// "Loaded" (tap = unload); active-but-idle and inactive show "Load"
    /// (tap = role load / set-active). Swipe to delete is preserved.
    private func installedCard(
        _ model: DownloadableModel,
        activationCategory: DownloadableModel.Category? = nil
    ) -> some View {
        let role = activationCategory ?? model.category
        let loaded = isLoaded(model, role: role)
        let loading = isLoading(model, role: role)
        let active = isActiveModel(model, as: role)
        let subtitle = cardSubtitle(for: model, role: role, trailing: active ? loc.t("in use") : nil)
        let card = WSSpecCard(
            name: cardDisplayName(for: model),
            subtitle: subtitle,
            vendor: model.vendor,
            badge: cardBadge(for: model),
            specs: WorkspaceModelSpec.cells(model: model),
            onTap: { details = .model(model, role) },
            trailing: {
                if loading {
                    WSMiniButton(title: loc.t("Cancel")) {
                        cancelLoadFor(role)
                    }
                } else {
                    WSMiniButton(title: loaded ? loc.t("Loaded") : loc.t("Load")) {
                        if loaded {
                            unloadFor(role)
                        } else if active {
                            loadFor(role)
                        } else if setActive(model, as: role) {
                            loadFor(role)
                        }
                    }
                }
            })
        return Group {
            if model.isRequired {
                card
            } else {
                SwipeToDeleteContainer(onDelete: { pendingDelete = model }) {
                    card
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("models.installed.\(model.id)")
    }

    /// Space the models take and what is left, like Settings › iPhone Storage.
    private var storageSummary: some View {
        let used = totalStorageBytes()
        let freeOptional = HFModelDownloadManager.freeDiskBytes()
        let free = freeOptional ?? 0
        let fraction = (freeOptional != nil && used + free > 0) ? Double(used) / Double(used + free) : 0
        let summaryText = freeOptional != nil
            ? loc.t("\(used.formattedBytes) used · \(free.formattedBytes) free")
            : used.formattedBytes
        let spokenSummary = freeOptional != nil
            ? loc.t("\(used.formattedBytes) used, \(free.formattedBytes) free")
            : used.formattedBytes
        return Button {
            HapticManager.impact(.light)
            showStorageCleanup = true
        } label: {
            VStack(alignment: .leading, spacing: WS.rowGap) {
                let label = WSSectionLabel(loc.t("Storage"))
                let summary = Text(summaryText)
                    .wsFont(WS.monoSmallSize, .regular, mono: true)
                    .foregroundStyle(WS.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        label
                        Spacer(minLength: WS.hairGap)
                        summary
                    }
                    .lineLimit(1)
                    VStack(alignment: .leading, spacing: WS.hairGap) {
                        label
                        summary
                    }
                }
                WSStorageBar(fraction: fraction)
            }
            .padding(.vertical, WS.hairGap)
            .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityIdentifier("models.storage.summary")
        .accessibilityLabel(Text(spokenSummary))
    }

    /// Which model each feature runs on; a tap opens that feature's picker.
    private var inUseCard: some View {
        VStack(alignment: .leading, spacing: WS.rowGap) {
            WSSectionLabel(loc.t("In use"))
            WSInsetList(rows: [
                WSInsetRow(title: loc.t("Assistant"),
                           value: assistant.loadedModelID != nil
                               ? assistant.activeModel.displayName
                               : AssistantModelCatalog.currentSelection().displayName,
                           identifier: "models.inUse.Assistant") {
                    showingAssistantPicker = true
                },
                WSInsetRow(title: loc.t("Lens"),
                           value: lensInUseName,
                           identifier: "models.inUse.Lens") {
                    showingVisualPicker = true
                },
                WSInsetRow(title: loc.t("Voice"),
                           value: voiceDisplayName,
                           identifier: "models.inUse.Voice") {
                    showingVoicePicker = true
                },
            ])
        }
    }

    private var lensInUseName: String {
        center.models
            .first { $0.supportsCategory(.vlm) && isActiveModel($0, as: .vlm) }?
            .displayName ?? visionDisplayName
    }

    // MARK: - Discovery categories

    // Runtime controls live in each model's details; transfers stay in
    // Downloads. The overview shows the newest models on a shelf and a few per
    // role below it; one role shows its full list, older models folded.

    /// Every candidate for a category (all of them for nil), the best models
    /// that FIT this device first. Downloading and installed models stay in
    /// place (with progress or "Installed") instead of jumping elsewhere.
    private func rankedCandidates(_ category: DownloadableModel.Category?) -> [DownloadableModel] {
        let candidates = center.models.filter { model in category.map(model.supportsCategory) ?? true }
        func rank(_ m: DownloadableModel) -> Int {
            // Lower is better. Compatible + recommended float to the top.
            var score = 0
            switch MemoryAdvisor.fit(forFootprint: modelFootprint(m), runtime: m.runtime) {
            case .fits:  score += 0
            case .tight: score += 100
            case .over:  score += 1000
            }
            if m.capabilities.contains(.recommended) { score -= 40 }
            if m.capabilities.contains(.best)        { score -= 25 }
            if m.capabilities.contains(.newRelease)  { score -= 10 }
            return score
        }
        return candidates.sorted { a, b in
            let ra = rank(a), rb = rank(b)
            if ra != rb { return ra < rb }
            return modelFootprint(a) < modelFootprint(b)
        }
    }

    /// Best available peak-RAM estimate for a model. Prefers the catalog's own
    /// declared `approxRAMBytes` (set for VLM / voice / image entries that
    /// aren't in the assistant preset table), then the id-based estimate, then
    /// the conservative floor. Used for fit badges and the safety filter.
    private func modelFootprint(_ model: DownloadableModel) -> Int64 {
        if let ram = model.approxRAMBytes, ram > 0 { return ram }
        let est = MemoryAdvisor.estimatedFootprint(for: model.id)
        return est > 0 ? est : MemoryAdvisor.unknownFootprintFloor
    }

    /// True when a candidate may be shown to the user. A normal user only ever
    /// sees models that comfortably fit (`.fits`) — so they can never be tempted
    /// into an OOM crash or an incompatible pick. Edge / developer mode adds the
    /// `.tight` models (run right at the limit; experimental). `.over` models
    /// genuinely can't load and are never suggested.
    private func passesSafetyFilter(_ model: DownloadableModel) -> Bool {
        guard model.platformCompatibility?.supportsCurrentPlatform ?? true else {
            return false
        }
        switch MemoryAdvisor.fit(forFootprint: modelFootprint(model), runtime: model.runtime) {
        case .fits:  return true
        case .tight: return settings.showEdgeModels
        case .over:  return false
        }
    }

    private func catalogStatus(_ model: DownloadableModel) -> String {
        switch model.state {
        case .ready: return loc.t("Installed")
        case .failed: return loc.t("Download needs attention")
        case .idle: return model.isPaused ? loc.t("Paused") : ""
        case .downloading, .enumerating: return ""
        }
    }

    /// One catalog model as a list row. A folded version drops the maker's
    /// logo and shows its precision, since its date is the same as the lead's.
    private func catalogRow(
        _ model: DownloadableModel,
        role: DownloadableModel.Category,
        isVersion: Bool
    ) -> some View {
        let quant = WorkspaceModelSpec.quantLabel(
            forID: model.sourceRepoID, subtitle: model.displayName + " " + model.subtitle)
        return ModelsCompactRow(
            name: cardDisplayName(for: model),
            accessibilityName: model.displayName,
            subtitle: ([isVersion ? quant : releaseLabel(model.id)].compactMap { $0 } + [model.sizeLabel])
                .joined(separator: " · "),
            vendor: isVersion ? nil : model.vendor,
            status: catalogStatus(model),
            isDFlash2: model.isDFlash2,
            actionTitle: loc.t("Details"),
            identifier: "models.catalog.\(model.id)",
            downloader: model.state.isActive ? model.downloader : nil,
            onGet: getAction(model),
            action: { details = .model(model, role) }
        )
    }

    /// "New · Dec 2026"
    private func releaseLabel(_ id: String) -> String? {
        guard let month = ModelReleaseCatalog.label(for: id, locale: loc.resolvedLocale) else { return nil }
        return ModelReleaseCatalog.isNew(id) ? loc.t("New") + " · " + month : month
    }

    /// The row's Get button: same action as Download in the details sheet.
    private func getAction(_ model: DownloadableModel) -> (() -> Void)? {
        guard case .idle = model.state, !model.isPaused,
              model.platformCompatibility?.supportsCurrentPlatform ?? true else { return nil }
        return {
            HapticManager.impact(.medium)
            model.start()
        }
    }

    @ViewBuilder
    private var catalogList: some View {
        if isSearching {
            scopedSearchResults()
        } else if filterAllCategories {
            let shelf = newestModels
            if !shelf.isEmpty {
                ModelsShelf(title: loc.t("New models"), items: shelf) { group in
                    shelfCard(group.lead)
                }
            }
            // Only exclude the exact lead card already shown on the shelf so sibling
            // versions (such as DFlash2 bundles) stay visible in the lists below.
            let shown = Set(shelf.map(\.lead.id))
            ForEach(Section.allCases) { section in
                catalogSection(section, isOverview: true, excluding: shown)
            }
            edgeHiddenHint(center.models.filter { !passesSafetyFilter($0) }.count
                + ImageGenerationService.catalog.filter { !isOffered($0) }.count)
        } else {
            catalogSection(selectedSection, isOverview: false, excluding: [])
        }
    }

    /// Models from the last three months that fit this device and aren't
    /// installed yet. Fewer than three don't earn a shelf.
    private var newestModels: [ModelReleaseCatalog.Group<DownloadableModel>] {
        let new = rankedCandidates(nil).filter {
            ModelReleaseCatalog.isNew($0.id) && !$0.isReady && passesSafetyFilter($0)
        }
        let groups = arrange(new, by: .newest).current
        return groups.count < 3 ? [] : Array(groups.prefix(8))
    }

    /// The size the row shows, so "Smallest first" matches what people read.
    static func downloadSize(_ model: DownloadableModel) -> Int64 {
        let bytes = parseSizeToBytes(model.sizeLabel)
        return bytes > 0 ? bytes : .max
    }

    private func arrange(
        _ models: [DownloadableModel], by sort: ModelReleaseCatalog.Sort
    ) -> CatalogGroups<DownloadableModel> {
        ModelReleaseCatalog.arrange(
            models, by: sort, id: \.id, size: { Self.downloadSize($0) }, name: \.displayName)
    }

    private func shelfCard(_ model: DownloadableModel) -> some View {
        let traits = [ModelCapability.vision, .thinking, .tools, .coder, .fast, .multilingual]
            .filter(model.capabilities.contains)
        return ModelShelfCard(
            name: cardDisplayName(for: model),
            traits: traits.prefix(3).map { loc.t($0.label) }.joined(separator: " · "),
            footer: [
                loc.t(sectionFor(model.category).rawValue),
                ModelReleaseCatalog.label(for: model.id, locale: loc.resolvedLocale),
                ModelsCompactRow.localizedNumbers(model.sizeLabel),
            ].compactMap { $0 }.joined(separator: " · "),
            vendor: model.vendor,
            identifier: "models.catalog.\(model.id)",
            action: { details = .model(model, model.category) }
        ) {
            HStack(spacing: Space.xs) {
                if model.isDFlash2 {
                    KDFlash2Pill()
                }
                if model.state.isActive, let downloader = model.downloader {
                    CatalogDownloadPercentBadge(downloader: downloader)
                } else if let get = getAction(model) {
                    GlassGetButton(label: loc.t("Get"), tint: T.accent, action: get)
                        .accessibilityLabel(loc.t("Get") + " " + model.displayName)
                } else {
                    Text(catalogStatus(model))
                        .font(.subheadline)
                        .foregroundStyle(WS.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func catalogSection(_ section: Section, isOverview: Bool, excluding shown: Set<String>) -> some View {
        // The See all button's 44-point target is the gap under the header.
        VStack(alignment: .leading, spacing: isOverview ? 0 : WS.cardSpacing) {
            if isOverview {
                HStack {
                    WSSectionLabel(loc.t(section.rawValue))
                        .accessibilityIdentifier("models.section.\(section.rawValue)")
                    Spacer(minLength: WS.rowGap)
                    Button { show(section) } label: {
                        Text(loc.t("See all"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WS.ink)
                            .minimumInteractiveSize()
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WSPressStyle())
                    .accessibilityLabel(loc.t("See all") + ", " + loc.t(section.rawValue))
                    .accessibilityIdentifier("models.seeAll.\(section.rawValue)")
                }
            }
            switch section {
            case .image:
                let offered = ImageGenerationService.catalog.filter(isOffered)
                catalogGroups(
                    ModelReleaseCatalog.arrange(
                        offered, by: catalogSort, id: \.id, size: { Self.parseSizeToBytes($0.sizeLabel) },
                        name: \.displayName),
                    key: section.rawValue, isOverview: isOverview
                ) { model, _ in imageCatalogRow(model) }
                if !isOverview { edgeHiddenHint(ImageGenerationService.catalog.count - offered.count) }
            case .voice:
                voiceCatalogLists(isOverview: isOverview, excluding: shown)
            case .assistant, .lens:
                let candidates = rankedCandidates(section.category)
                let offered = candidates.filter(passesSafetyFilter)
                catalogGroups(
                    arrange(offered.filter { !shown.contains($0.id) }, by: catalogSort),
                    key: section.rawValue, isOverview: isOverview,
                    hasDFlash2: { $0.isDFlash2 }
                ) { model, isVersion in catalogRow(model, role: section.category, isVersion: isVersion) }
                if section == .assistant {
                    CoreAIModelsSectionView().padding(.top, isOverview ? WS.cardSpacing : 0)
                }
                if !isOverview { edgeHiddenHint(candidates.count - offered.count) }
            }
        }
    }

    private typealias CatalogGroups<Model> = (
        current: [ModelReleaseCatalog.Group<Model>], earlier: [ModelReleaseCatalog.Group<Model>])

    /// One list card. The overview shows the first few models; the full list
    /// ends with a row that unfolds models older than a year.
    @ViewBuilder
    private func catalogGroups<Model, Row: View>(
        _ groups: CatalogGroups<Model>,
        key: String,
        isOverview: Bool,
        hasDFlash2: @escaping (Model) -> Bool = { _ in false },
        @ViewBuilder row: @escaping (_ model: Model, _ isVersion: Bool) -> Row
    ) -> some View {
        let earlierKey = "earlier." + key
        if !groups.current.isEmpty {
            // Voices have no maker logo, so their dividers start further left.
            ModelsListCard(dividerInset: Model.self == VoiceCatalogEntry.self
                ? Space.m : Space.m + Size.tile + Space.s) {
                ForEach(isOverview ? Array(groups.current.prefix(4)) : groups.current) { group in
                    catalogGroup(group, hasDFlash2: hasDFlash2, row: row)
                }
                if !isOverview, !groups.earlier.isEmpty {
                    ModelsDisclosureRow(
                        title: loc.t("Earlier models") + " · \(groups.earlier.count)",
                        isExpanded: expandedGroups.contains(earlierKey),
                        identifier: "models.earlier.\(key)"
                    ) { toggleGroup(earlierKey) }
                    if expandedGroups.contains(earlierKey) {
                        ForEach(groups.earlier) { group in
                            catalogGroup(group, hasDFlash2: hasDFlash2, row: row)
                        }
                    }
                }
            }
        }
    }

    /// A model, and its other versions behind one row.
    private func catalogGroup<Model, Row: View>(
        _ group: ModelReleaseCatalog.Group<Model>,
        hasDFlash2: (Model) -> Bool = { _ in false },
        @ViewBuilder row: @escaping (_ model: Model, _ isVersion: Bool) -> Row
    ) -> some View {
        let versions = Array(group.models.dropFirst())
        let isExpanded = expandedGroups.contains(group.id)
        let inset = Size.tile + Space.s
        return VStack(spacing: 0) {
            row(group.lead, false)
            if !versions.isEmpty {
                ModelsDisclosureRow(
                    title: versions.count == 1
                        ? loc.t("1 more version")
                        : loc.t("\(versions.count) more versions"),
                    leadingInset: inset,
                    isExpanded: isExpanded,
                    showsDFlash2Badge: versions.contains(where: hasDFlash2),
                    identifier: "models.versions.\(group.id)"
                ) { toggleGroup(group.id) }
                if isExpanded {
                    ForEach(versions.indices, id: \.self) { index in
                        Divider().padding(.leading, inset + Space.m)
                        row(versions[index], true).padding(.leading, inset)
                    }
                }
            }
        }
    }

    private func toggleGroup(_ id: String) {
        HapticManager.selection()
        withAnimation(AppAnimation.state) {
            _ = expandedGroups.remove(id) ?? expandedGroups.insert(id).memberAfterInsert
        }
    }

    // MARK: - Production voice catalog

    /// Voices and speech recognition as separate lists: they do different jobs,
    /// and all the recognition models are older than the voices. The built-in
    /// system voices stay first.
    @ViewBuilder
    private func voiceCatalogLists(isOverview: Bool, excluding shown: Set<String>) -> some View {
        let entries = voiceCatalog.entries(query: "")
        let system = entries.filter { $0.id == "tts.apple.system" }
        let offered = entries.filter {
            $0.isDownloadEnabled && !shown.contains($0.legacyDownloadID ?? $0.id)
        }
        ForEach([VoiceCatalogTask.textToSpeech, .speechRecognition], id: \.self) { task in
            let arranged = ModelReleaseCatalog.arrange(
                offered.filter { $0.task == task }, by: catalogSort,
                id: { $0.legacyDownloadID ?? $0.id },
                size: { entry in
                    center.models.first { $0.id == entry.legacyDownloadID }.map { Self.downloadSize($0) } ?? .max
                },
                name: \.name, minimum: 2)
            if !isOverview {
                WSSectionLabel(loc.t(task == .textToSpeech ? "Text to Speech" : "Speech Recognition"))
            }
            catalogGroups(
                task == .textToSpeech
                    ? (system.map { .init(id: $0.id, models: [$0]) } + arranged.current, arranged.earlier)
                    : arranged,
                key: task.rawValue, isOverview: isOverview
            ) { entry, _ in voiceCatalogRow(entry) }
        }
        // Runtimes the app can't play yet are developer information.
        let future = entries.filter { !$0.isDownloadEnabled && $0.id != "tts.apple.system" }
        if !isOverview, settings.showEdgeModels, !future.isEmpty {
            DisclosureGroup(isExpanded: $showFutureVoiceIntegrations) {
                ModelsListCard {
                    ForEach(future) { entry in voiceCatalogRow(entry) }
                }
                .padding(.top, WS.rowGap)
            } label: {
                Text(loc.t("Future Runtime Integrations"))
                    .wsFont(WS.captionTextSize, .semibold)
                    .foregroundStyle(WS.secondary)
            }
        }
    }

    private func isActiveVoiceEntry(_ entry: VoiceCatalogEntry) -> Bool {
        if entry.id == "tts.apple.system" { return currentVoiceEngine == .appleSystem }
        guard let id = entry.legacyDownloadID,
              let model = center.models.first(where: { $0.id == id }) else { return false }
        return isActiveModel(model, as: .voice)
    }

    private func voiceCatalogRow(_ entry: VoiceCatalogEntry) -> some View {
        let model = entry.legacyDownloadID.flatMap { id in center.models.first { $0.id == id } }
        let status: String = {
            if isActiveVoiceEntry(entry) { return loc.t("In use") }
            if let model { return catalogStatus(model) }
            // Built-in or not downloadable here: say why only when it isn't simply available.
            return entry.statusLabel == "Available" ? "" : loc.t(entry.statusLabel)
        }()
        // Both kinds share one section in the overview, so the row says which.
        let kind = loc.t(entry.task == .textToSpeech ? "Text to Speech" : "Speech Recognition")
        return ModelsCompactRow(
            name: entry.name,
            subtitle: [releaseLabel(entry.legacyDownloadID ?? entry.id), entry.sizeLabel, kind]
                .compactMap { $0 }.joined(separator: " · "),
            status: status,
            actionTitle: loc.t("Details"),
            identifier: "modelsVoiceCatalogCard.\(entry.id)",
            downloader: model.flatMap { $0.state.isActive ? $0.downloader : nil },
            onGet: entry.isDownloadEnabled ? model.flatMap(getAction) : nil,
            action: { details = .voice(entry) }
        )
    }

    /// Hint shown when the safety filter is hiding models, with the same
    /// Edge-mode toggle the old toolbar menu carried.
    @ViewBuilder
    private func edgeHiddenHint(_ count: Int) -> some View {
        if count > 0 && !settings.showEdgeModels {
            HStack(alignment: .top, spacing: WS.rowGap) {
                Text("\(count) " + loc.t("model(s) hidden that won't safely fit this device. Turn on Edge mode to try them."))
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Toggle("", isOn: $settings.showEdgeModels)
                    .labelsHidden()
                    .accessibilityLabel(loc.t("Edge / developer mode"))
            }
        }
    }

    /// Image models live in their own catalog (not `center.models`), so they
    /// get a parallel safety filter keyed off their declared RAM footprint.
    private func isOffered(_ model: ImageGenerationService.Model) -> Bool {
        if imageGen.isInstalled(model) { return true }
        switch MemoryAdvisor.fit(forFootprint: model.approxRAMBytes) {
        case .fits:  return true
        case .tight: return settings.showEdgeModels
        case .over:  return false
        }
    }

    private func imageCatalogRow(_ model: ImageGenerationService.Model) -> some View {
        let installed = imageGen.isInstalled(model)
        let downloading = imageGen.isDownloading(model)
        let failed = imageGen.directDownloadErrors[model.id] != nil
        // Same gate as the Download button on the model page: the parental PIN
        // must allow image generation. When it doesn't, the row opens that page.
        let canGet = !installed && !downloading && !failed
            && AgeAssuranceService.shared.allowsImageGeneration
            && ImageGenerationParentalControls.shared.canGenerate && !imageGen.isBusy
        return ModelsCompactRow(
            name: model.displayName,
            subtitle: [releaseLabel(model.id), model.sizeLabel].compactMap { $0 }.joined(separator: " · "),
            vendor: ModelVendor.infer(from: model.id, displayName: model.displayName),
            status: failed ? loc.t("Download needs attention") : installed ? loc.t("Installed") : "",
            actionTitle: loc.t("Details"),
            identifier: "models.image.\(model.id)",
            progress: downloading ? imageGen.downloadProgress(for: model) : nil,
            onGet: canGet ? { imageGen.startDownload(model) } : nil,
            action: { details = .image(model) }
        )
    }

    private func sectionFor(_ role: DownloadableModel.Category) -> Section {
        switch role {
        case .assistant: return .assistant
        case .vlm:       return .lens
        case .voice:     return .voice
        case .imageGen:  return .image
        }
    }

    // MARK: - Scoped Hugging Face search results

    @ViewBuilder
    private func scopedSearchResults() -> some View {
        let results = search.results
        VStack(spacing: Space.s) {
            HStack(spacing: Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.system(.caption2))
                    .foregroundColor(T.accent)
                KCaption(text: loc.t("Hugging Face results").uppercased(), color: T.accent)
                Rectangle().fill(T.rule).frame(height: 1)
            }
            if search.isSearching {
                ProgressView().tint(T.accent).padding(.vertical, Space.m)
            } else if let error = search.lastError {
                VStack(alignment: .leading, spacing: Space.s) {
                    Label(loc.t("Search unavailable"), systemImage: "wifi.exclamationmark")
                        .font(T.sans(15, .semibold))
                        .foregroundStyle(T.ink)
                    Text(error).font(T.sans(13)).foregroundStyle(T.ink2)
                    HStack(spacing: Space.s) {
                        if search.lastErrorKind == .authRequired {
                            Button(loc.t("Set Token")) { showingHFTokenSheet = true }
                                .glassButton(prominent: true)
                        }
                        Button(loc.t("Retry"), action: runSearch).frame(minHeight: 44)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if results.isEmpty {
                emptyState(
                    icon: "magnifyingglass",
                    title: loc.t("No matching models"),
                    subtitle: loc.t("Try a different search term.")
                )
            } else {
                // Same row as the search sheet: compatibility verdict,
                // size/licence preflight, and one shared downloader.
                ForEach(results) { result in
                    HFSearchRow(model: result)
                }
            }
        }
    }

    /// Thin labelled divider used to head a block inside a category page.
    @ViewBuilder
    private func sectionLabel(_ title: String, glyph: String, tint: Color) -> some View {
        HStack(spacing: Space.xs) {
            Image(systemName: glyph)
                .font(.system(.caption2))
                .foregroundColor(tint)
            KCaption(text: title, color: tint)
            Rectangle().fill(T.rule).frame(height: 1)
        }
    }

    // MARK: - Voice row plumbing
    //
    // The voice engine has a simpler state shape than assistant/vision —
    // Apple System Voice is always "ready" and needs no loading; only
    // KittenTTS / Kokoro have load progress and can fail. We collapse
    // both shapes onto the same LoadPhase enum so the row UI stays
    // identical to the other two roles.

    private var currentVoiceEngine: VoiceEngineKind {
        voiceSettings.selectedEngine
    }

    private var voiceDisplayName: String {
        switch currentVoiceEngine {
        case .appleSystem: return LocalizationService.shared.t("Apple System Voice")
        case .kittenTTS:   return LocalizationService.shared.t("KittenTTS (neural)")
        case .kokoro:      return LocalizationService.shared.t("Kokoro (neural)")
        case .paradee:     return LocalizationService.shared.t("Paradee (neural)")
        case .supertonic:  return LocalizationService.shared.t("Supertonic (neural)")
        }
    }

    private var voiceLoadPhase: LoadPhase {
        switch currentVoiceEngine {
        case .appleSystem:
            // System voice has no model to load — always ready, no
            // unload affordance is meaningful. The row will hide the
            // unload button by virtue of always reporting .ready.
            return .ready
        case .kittenTTS:
            return loadPhase(for: voiceSvc.kittenState)
        case .kokoro:
            return loadPhase(for: voiceSvc.kokoroState)
        case .paradee:
            return loadPhase(for: voiceSvc.paradeeState)
        case .supertonic:
            return loadPhase(for: voiceSvc.supertonicState)
        }
    }

    /// Map a VoiceModelState onto the unified LoadPhase enum used by
    /// the active-row UI. .loading collapses to indeterminate because
    /// voice engines don't expose a numeric progress fraction during
    /// load (the entire model is a single CoreML compile + voices.npz
    /// parse, both atomic from the caller's perspective).
    private func loadPhase(for state: VoiceModelState) -> LoadPhase {
        switch state {
        case .unloaded:        return .unloaded
        case .loading:         return .loading(nil, loc.t("Loading voice engine…"))
        case .ready:           return .ready
        case .failed(let msg): return .failed(msg)
        }
    }

    private func canSetActive(
        _ model: DownloadableModel,
        as activationCategory: DownloadableModel.Category? = nil
    ) -> Bool {
        guard model.platformCompatibility?.supportsCurrentPlatform ?? true else {
            return false
        }
        switch activationCategory ?? model.category {
        case .voice:
            return supportedVoiceEngine(for: model) != nil
        case .assistant, .vlm:
            return true
        case .imageGen:
            // Image-generation models run through ImageGenerationService's
            // own curated flow, not a "set as active" role — never offer it.
            return false
        }
    }

    private func supportedVoiceEngine(for model: DownloadableModel) -> VoiceEngineKind? {
        LocalModelRegistry.voiceEngine(for: model)
    }

    /// True for speech-to-text models (Whisper). They're voice-category but
    /// drive dictation / voice conversation, not TTS playback — so a missing
    /// TTS engine binding isn't a problem, they're "ready" once downloaded.
    private func isSpeechToText(_ model: DownloadableModel) -> Bool {
        let s = (model.displayName + " " + model.subtitle).lowercased()
        return s.contains("whisper") || s.contains("stt")
            || s.contains("speech-to-text") || s.contains("speech recognition")
    }

    private func loadVoice() {
        HapticManager.impact(.medium)
        // System voice needs no load; opening the picker is the only
        // way to land on Kitten/Kokoro, so a Load tap on the system row
        // is a no-op. Surface a hint via Toast so the user understands.
        if currentVoiceEngine == .appleSystem {
            ToastCenter.shared.info("System Voice is always ready")
            return
        }
        Task { await voiceSvc.load() }
    }
    private func unloadVoice() {
        HapticManager.impact(.light)
        voiceSvc.unloadAll()
    }
    private func cancelVoiceLoad() {
        HapticManager.impact(.medium)
        voiceSvc.unloadAll()
        ToastCenter.shared.info("Stopped loading \(voiceDisplayName)")
    }

    // MARK: - Active row load phase

    /// Normalised lifecycle the In use control renders against. Folds the two
    /// underlying state enums (CodingAssistantService / MLXVisionService /
    /// FastVLMService.componentStatus) into a single shape so the row UI
    /// doesn't need to know which path it's looking at.
    private enum LoadPhase: Equatable {
        case unloaded              // user hasn't loaded yet → show "Load model"
        case loading(Double?, String)  // 0…1 progress + display message; nil = indeterminate
        case ready                 // model resident → show "Unload"
        case failed(String)        // error → show "Retry"
    }

    private var assistantLoadPhase: LoadPhase {
        let defaultID = AssistantModelCatalog.currentSelection().id
        switch assistant.state {
        case .unloaded:
            // User just tapped Load — the service hasn't flipped to
            // `.loading` yet (safetyBlocker checks, gate acquisition,
            // etc. all happen first). Show indeterminate progress
            // immediately so the tap doesn't feel like it was missed.
            return assistantLoadStarting
                ? .loading(nil, loc.t("Starting…"))
                : .unloaded
        case .loading(let msg):
            return assistant.activeModel.id == defaultID
                ? .loading(Self.percentage(in: msg), msg)
                : .unloaded
        case .ready, .generating:
            return assistant.loadedModelID == defaultID ? .ready : .unloaded
        case .failed(let msg):
            return assistant.activeModel.id == defaultID ? .failed(msg) : .unloaded
        }
    }

    private var visionLoadPhase: LoadPhase {
        // FastVLM uses its own componentStatus rather than the MLXVision
        // state machine — branch on which one the user has selected as
        // active so we display the right pipeline's progress.
        let selectionID = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        if LocalModelRegistry.isDefaultVisionSelection(selectionID) {
            if fastVLM.componentStatus.canGenerate { return .ready }
            if fastVLM.componentStatus.isLoading {
                let msg = fastVLM.loadStatusMessage.isEmpty
                    ? loc.t("Loading FastVLM…")
                    : fastVLM.loadStatusMessage
                // FastVLM.loadProgress is 0 before any callback fires, so
                // treat 0 as "indeterminate" rather than rendering a stuck
                // empty bar.
                let p = fastVLM.loadProgress
                return .loading(p > 0 ? p : nil, msg)
            }
            // Surface the first failed component's message rather than a
            // generic "not loaded" so users see e.g. "weights not
            // downloaded yet" and know what to do.
            for c in [fastVLM.componentStatus.decoder,
                      fastVLM.componentStatus.projector,
                      fastVLM.componentStatus.encoder,
                      fastVLM.componentStatus.tokenizer] {
                if case .failed(let msg) = c { return .failed(msg) }
            }
            // Same immediate-tap feedback as the assistant row — see
            // assistantLoadPhase for the rationale.
            return visionLoadStarting
                ? .loading(nil, loc.t("Starting…"))
                : .unloaded
        }
        if selectedVisionUsesGGUF(selectionID) {
            switch llamaVision.state {
            case .unloaded:
                return visionLoadStarting
                    ? .loading(nil, loc.t("Starting…"))
                    : .unloaded
            case .loading(let msg):
                return .loading(Self.percentage(in: msg), msg)
            case .ready, .generating:
                return llamaVision.activeRepoID == selectionID ? .ready : .unloaded
            case .failed(let msg):
                return .failed(msg)
            }
        }
        switch vision.state {
        case .unloaded:
            return visionLoadStarting
                ? .loading(nil, loc.t("Starting…"))
                : .unloaded
        case .loading(let msg):          return .loading(Self.percentage(in: msg), msg)
        case .ready, .generating:        return .ready
        case .failed(let msg):           return .failed(msg)
        }
    }

    // MARK: - Load / Unload actions

    private func loadAssistant() {
        HapticManager.impact(.medium)
        // load() targets the saved default. When that model is not on the
        // device it downloads through the catalog (progress, pause, delete)
        // rather than invisibly inside load().
        let target = AssistantModelCatalog.currentSelection()
        if assistant.activeExecutionLocation == .localDownloaded,
           !CodingAssistantService.isInstalled(target),
           let entry = center.models.first(where: { $0.id == target.id }) {
            entry.start()
            return
        }
        // Immediate visual ack — flips the row into an indeterminate
        // progress state until the service publishes its own `.loading`
        // (or fails fast). See assistantLoadPhase for how this is read.
        assistantLoadTask?.cancel()
        assistantWatchdog?.cancel()
        assistantWatchdog = nil
        let generation = UUID()
        assistantLoadGeneration = generation
        assistantLoadStarting = true
        assistantLoadTask = Task {
            await assistant.load()
            await MainActor.run {
                guard assistantLoadGeneration == generation else { return }
                assistantLoadStarting = false
                assistantLoadTask = nil
                assistantWatchdog?.cancel(); assistantWatchdog = nil
            }
        }
        assistantWatchdog = armLoadWatchdog(stillLoading: {
            assistantLoadGeneration == generation && assistantLoadTask != nil
        }) {
            guard assistantLoadGeneration == generation else { return }
            cancelAssistantLoad()
            ToastCenter.shared.error("Load timed out",
                detail: "\(assistant.activeModel.displayName) took too long. Check your connection or pick a smaller model.")
        }
    }

    /// Returns a watchdog Task that fires `onTimeout` if `stillLoading()` is
    /// true after the configured timeout. nil when the watchdog is disabled.
    private func armLoadWatchdog(stillLoading: @escaping () -> Bool,
                                 onTimeout: @escaping () -> Void) -> Task<Void, Never>? {
        let secs = AppSettings.shared.modelLoadTimeoutSeconds
        guard secs > 0 else { return nil }
        return Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(secs) * 1_000_000_000)
            if Task.isCancelled { return }
            if stillLoading() { onTimeout() }
        }
    }
    private func unloadAssistant() {
        HapticManager.impact(.light)
        assistant.unload()
    }
    /// Stop an in-flight load. Cancels the launching Task (which interrupts
    /// any `await` inside `assistant.load()`), then calls `unload()` so the
    /// MLX container + GPU cache are flushed cleanly. The downloader is
    /// stopped by the cancelled Task — HubApi watches its parent Task's
    /// cancellation flag and aborts its URLSession download.
    private func cancelAssistantLoad() {
        HapticManager.impact(.medium)
        assistantLoadGeneration = UUID()
        assistantLoadTask?.cancel()
        assistantLoadTask = nil
        assistantWatchdog?.cancel(); assistantWatchdog = nil
        assistantLoadStarting = false
        assistant.unload()
        ToastCenter.shared.info("Stopped loading \(assistant.activeModel.displayName)")
    }
    private func selectedVisionUsesGGUF(_ selectionID: String) -> Bool {
        LocalModelRegistry.visionRuntime(
            forStoredSelectionID: selectionID,
            catalog: center.models
        ) == .llamaCpp
    }

    private func loadVision() {
        HapticManager.impact(.medium)
        visionLoadTask?.cancel()
        visionWatchdog?.cancel()
        visionWatchdog = nil
        let generation = UUID()
        visionLoadGeneration = generation
        visionLoadStarting = true
        let repoID = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        if LocalModelRegistry.isDefaultVisionSelection(repoID) {
            visionLoadTask = Task {
                await fastVLM.load()
                await MainActor.run {
                    guard visionLoadGeneration == generation else { return }
                    visionLoadStarting = false
                    visionLoadTask = nil
                    visionWatchdog?.cancel(); visionWatchdog = nil
                }
            }
        } else if selectedVisionUsesGGUF(repoID) {
            visionLoadTask = Task {
                await llamaVision.switchTo(repoID: repoID)
                await MainActor.run {
                    guard visionLoadGeneration == generation else { return }
                    visionLoadStarting = false
                    visionLoadTask = nil
                    visionWatchdog?.cancel(); visionWatchdog = nil
                }
            }
        } else {
            visionLoadTask = Task {
                await vision.switchTo(repoID: repoID)
                await MainActor.run {
                    guard visionLoadGeneration == generation else { return }
                    visionLoadStarting = false
                    visionLoadTask = nil
                    visionWatchdog?.cancel(); visionWatchdog = nil
                }
            }
        }
        visionWatchdog = armLoadWatchdog(stillLoading: {
            visionLoadGeneration == generation && visionLoadTask != nil
        }) {
            guard visionLoadGeneration == generation else { return }
            cancelVisionLoad()
            ToastCenter.shared.error("Load timed out",
                detail: "\(visionDisplayName) took too long. Check your connection or pick a smaller model.")
        }
    }
    private func unloadVision() {
        HapticManager.impact(.light)
        let repoID = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        if LocalModelRegistry.isDefaultVisionSelection(repoID) {
            fastVLM.unload()
        } else if selectedVisionUsesGGUF(repoID) {
            llamaVision.unload()
        } else {
            vision.unload()
        }
    }
    private func cancelVisionLoad() {
        HapticManager.impact(.medium)
        visionLoadGeneration = UUID()
        visionLoadTask?.cancel()
        visionLoadTask = nil
        visionWatchdog?.cancel(); visionWatchdog = nil
        visionLoadStarting = false
        let repoID = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        if LocalModelRegistry.isDefaultVisionSelection(repoID) {
            fastVLM.unload()
        } else if selectedVisionUsesGGUF(repoID) {
            llamaVision.unload()
        } else {
            vision.unload()
        }
        ToastCenter.shared.info("Stopped loading \(visionDisplayName)")
    }

    /// Pulls a 0…1 fraction out of strings like "Downloading 47%" or
    /// "Preparing 12%". Returns nil for messages that haven't yet
    /// reached a numeric tick so the row falls back to an indeterminate
    /// spinner instead of a stuck-at-zero bar.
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

    private var visionDisplayName: String {
        if LocalModelRegistry.isDefaultVisionSelection(
            LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        ) {
            // FastVLM ships the encoder + config + tokenizer in the bundle
            // but NOT the language-model safetensors — those are fetched
            // from HuggingFace on demand. Call out the "needs download"
            // half explicitly so users don't read "built-in" and wonder why
            // the loader sits at "not loaded" until they tap Load model.
            return LocalizationService.shared.t("FastVLM 0.5B")
        }
        let selectionID = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        return selectionID.split(separator: "/").last.map(String.init)
            ?? selectionID
    }
    // MARK: - Installing section
    //
    // MARK: - Installed section

    private func scanFilesFolder() async {
        guard !isScanningFiles else { return }
        isScanningFiles = true
        HapticManager.impact(.light)
        defer { isScanningFiles = false }

        let result = await LocalModelImportService.shared.scanAppFilesFolder()
        if !result.discovered.isEmpty {
            isLibrary = true
            filterAllCategories = true
            searchText = ""
            HapticManager.impact(.medium)
            let names = result.discovered.prefix(3).map(\.displayName).joined(separator: ", ")
            if result.discovered.count == 1 {
                ToastCenter.shared.success(
                    loc.t("Found 1 model"),
                    detail: names
                )
            } else {
                let count = result.discovered.count
                ToastCenter.shared.success(
                    loc.t("Found \(count) models"),
                    detail: names
                )
            }
        } else if !result.incompleteItems.isEmpty {
            let names = result.incompleteItems.prefix(2).joined(separator: ", ")
            ToastCenter.shared.error(
                loc.t("Incomplete model files"),
                detail: loc.t("Finish copying \(names), then scan again.")
            )
        } else {
            ToastCenter.shared.info(
                loc.t("No new models found"),
                detail: loc.t("Copy a model into this app's Files folder, then tap Scan Files folder.")
            )
        }
    }

    private func importLocalModel(at url: URL) async {
        do {
            let repoID = try await LocalModelImportService.shared.importModel(from: url)
            await MainActor.run {
                center.refreshAllStates()
                isLibrary = true
                filterAllCategories = true
                searchText = ""
                ToastCenter.shared.success("Model imported",
                                            detail: repoID)
                HapticManager.impact(.medium)
            }
        } catch {
            await MainActor.run {
                importError = error.localizedDescription
            }
        }
    }

    /// True when the user has selected this catalog entry as the active
    /// default for its role. Mirrors the same comparison logic used in
    /// `installedRow` so the "ACTIVE" badge surfaces consistently
    /// across Installed and Catalog tabs. Three id shapes have to be
    /// reconciled here: bare preset id, `downloaded:author/name`, and
    /// `imported:local/name` — only the unprefixed tail compares
    /// against the catalog's bare `model.id`.
    private func settingsTarget(
        for model: DownloadableModel
    ) -> AssistantModelSettingsTarget {
        let repositoryID = model.sourceRepoID.isEmpty
            ? model.subtitle
            : model.sourceRepoID
        let preset = AssistantModelCatalog.model(forID: model.id)
            ?? AssistantModelCatalog.presets.first {
                $0.repoID.caseInsensitiveCompare(repositoryID) == .orderedSame
            }
        let inferredCapabilities = ModelCapability.inferred(
            repoID: repositoryID,
            tags: model.capabilities.map(\.rawValue)
        )
        return AssistantModelSettingsTarget(
            displayName: model.displayName,
            repositoryID: repositoryID,
            supportsThinking: preset?.supportsThinking == true
                || model.capabilities.contains(.thinking)
                || inferredCapabilities.contains(.thinking)
        )
    }

    private func isActiveModel(
        _ model: DownloadableModel,
        as activationCategory: DownloadableModel.Category? = nil
    ) -> Bool {
        switch activationCategory ?? model.category {
        case .assistant:
            let currentSelection = LocalModelRegistry.unwrapAssistantSelectionID(settings.assistantModelID)
            if AssistantModelCatalog.model(forID: model.id) != nil,
               AssistantModelCatalog.presets(forRepoID: model.sourceRepoID).count > 1 {
                return currentSelection == model.id
            }
            return currentSelection == model.id || currentSelection == model.sourceRepoID
        case .vlm:
            // FastVLM default = empty cameraVisualModelID; for all
            // others compare against the subtitle (which is the
            // repoID for VLM rows in the catalog).
            let currentSelection = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
            if model.id == LocalModelRegistry.defaultVisionSelectionID {
                return LocalModelRegistry.isDefaultVisionSelection(currentSelection)
            }
            return currentSelection == model.sourceRepoID
                || currentSelection == model.subtitle
                || currentSelection == model.id
        case .imageGen:
            // No persistent "active" image model — generation picks one per run.
            return false
        case .voice:
            let engine = currentVoiceEngine
            guard let modelEngine = supportedVoiceEngine(for: model) else { return false }
            guard engine == modelEngine else { return false }
            if modelEngine == .kittenTTS, let variant = KittenVariant(rawValue: model.id) {
                return voiceSettings.selectedKittenVariant == variant
            }
            return true
        }
    }

    /// Commits `model` as the active selection for `activationCategory` (or its
    /// primary category). Returns `true` when the caller should follow up with
    /// `loadFor(role)`, and `false` when activation already handles loading or
    /// the model has no loadable runtime for this role.
    @discardableResult
    private func setActive(
        _ model: DownloadableModel,
        as activationCategory: DownloadableModel.Category? = nil
    ) -> Bool {
        switch activationCategory ?? model.category {
        case .assistant:
            let storedID = LocalModelRegistry.assistantSelectionID(for: model)
            AppSettings.shared.assistantModelID = storedID
            AppSettings.shared.hasPickedAssistantModel = true
            CodingAssistantService.shared.syncDefaultSelectionFromSettings()
            Diagnostics.shared.notice(
                "set active tapped · models · id=\(storedID) · repoID=\(model.sourceRepoID) · dflash2=\(model.isDFlash2)",
                category: "picker"
            )
            ToastCenter.shared.success(
                loc.t("Default model updated"),
                detail: "\(model.displayName) will be used for new chats."
            )
            HapticManager.impact(.medium)
            return true
        case .vlm:
            let selectionID = model.id == LocalModelRegistry.defaultVisionSelectionID
                ? LocalModelRegistry.defaultVisionSelectionID
                : model.sourceRepoID
            // Use the same pre-warm-and-commit path as the Lens picker. The old
            // direct settings write persisted Gemma before proving it could
            // load, so Lens retried the unsafe model on every visit.
            Task { @MainActor in
                if await VisualModelPickerView.applySelection(selectionID) {
                    ToastCenter.shared.info(loc.t("Set as active"),
                                             detail: model.displayName)
                }
            }
            HapticManager.impact(.medium)
            return false
        case .voice:
            if let variant = KittenVariant(rawValue: model.id) {
                // Commit selection synchronously so the card immediately enters
                // its active/loading state while `activateAndTestKittenVariant`
                // loads and validates audio; no follow-up `loadFor(.voice)`.
                voiceSettings.selectKittenVariant(variant)
                HapticManager.impact(.medium)
                Task { @MainActor in
                    do {
                        try await voiceSvc.activateAndTestKittenVariant(variant)
                        ToastCenter.shared.success("Set as active", detail: "\(model.displayName) produced audio")
                    } catch {
                        ToastCenter.shared.error("Voice test failed", detail: error.localizedDescription)
                    }
                }
                return false
            }
            guard let engine = supportedVoiceEngine(for: model) else {
                ToastCenter.shared.info(
                    "Voice model downloaded",
                    detail: "This repo is stored locally, but iOS Local LLM can only switch between Apple System Voice, KittenTTS, and Kokoro right now."
                )
                return false
            }
            voiceSettings.selectEngine(engine)
            ToastCenter.shared.info(loc.t("Set as active"),
                                     detail: "\(model.displayName) · \(engine.shortName)")
            HapticManager.impact(.medium)
            return true
        case .imageGen:
            // Not activatable as a role; the Images tab drives generation.
            ToastCenter.shared.info(
                "Image-generation model",
                detail: "Open the Images tab to generate with on-device diffusion models."
            )
            return false
        }
    }

    // MARK: - Images section
    //
    // On-device text-to-image. These models live in ImageGenerationService
    // (not ModelDownloadCenter) because they load through the MLX
    // StableDiffusion library rather than the LLM/VLM/voice runtimes. The
    // section lists the supported models with their install state and opens
    // the full generator sheet.

    /// One image-generation model as a spec card. Install state drives the
    /// trailing control: "Open" when installed, "Get" when downloadable,
    /// percent while transferring.
    private func installedImageCard(_ model: ImageGenerationService.Model) -> some View {
        let specs: [WSSpec] = [
            WSSpec(label: "PARAMS",
                   value: WorkspaceModelSpec.paramsLabel(forID: model.id) ?? "—"),
            WSSpec(label: "QUANT", value: "—"),
            WSSpec(label: "SIZE", value: ModelsCompactRow.localizedNumbers(model.sizeLabel)),
            WSSpec(label: "CONTEXT", value: "—"),
        ]
        return WSSpecCard(
            name: model.displayName,
            subtitle: loc.t("Image") + " · " + ModelsCompactRow.localizedNumbers(model.sizeLabel),
            vendor: ModelVendor.infer(from: model.id, displayName: model.displayName),
            specs: specs,
            onTap: { details = .image(model) },
            trailing: {
                WSMiniButton(title: loc.t("Open")) {
                    imageGen.select(model.id)
                    showImageGen = true
                }
            })
        .accessibilityIdentifier("models.image.\(model.id)")
    }

    // MARK: - Download progress

    @ViewBuilder
    private func progressStrip(progress: Double, downloaded: Int64, total: Int64, file: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ProgressView(value: progress)
                .tint(T.accent)
                .progressViewStyle(.linear)
            HStack(spacing: Space.xs) {
                Text("\(Int(progress * 100))%")
                    .fontWeight(.semibold)
                    .foregroundColor(T.ink)
                if total > 0 {
                    Text("\(downloaded.formattedBytes) / \(total.formattedBytes)")
                        .foregroundColor(T.ink2)
                }
                Spacer(minLength: 0)
            }
            .font(.footnote.monospacedDigit())
        }
    }

    // MARK: - View helpers

    // MARK: - Reusable card primitives

    /// Quiet Workspace empty state: glyph, title, subtitle, centered.
    private func emptyState(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: WS.rowGap) {
            Image(systemName: icon)
                .wsFont(WS.emptyGlyphSize, .light)
                .foregroundStyle(WS.secondary)
                .accessibilityHidden(true)
            Text(loc.t(title))
                .wsFont(WS.rowTextSize, .semibold)
                .foregroundStyle(WS.ink)
                .multilineTextAlignment(.center)
            Text(loc.t(subtitle))
                .wsFont(WS.captionTextSize, .regular)
                .foregroundStyle(WS.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, WS.blockGap)
    }
}

// (Int.compactCount lives in HFSearchService.swift.)

/// Live-updating progress strip for the model detail sheet. `ModelsManagerView`
/// observes `ModelDownloadCenter` (which forwards only `$state`), so observing
/// the `HFModelDownloadManager` directly here keeps percentage and byte totals
/// ticking as multi-GB shards transfer.
private struct ModelDetailProgressStrip: View {
    @ObservedObject var downloader: HFModelDownloadManager
    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if downloader.state == .enumerating || downloader.totalBytes <= 0 {
                ProgressView()
                    .tint(T.accent)
                    .progressViewStyle(.linear)
                    .frame(maxWidth: .infinity)
            } else {
                ProgressView(value: downloader.progress)
                    .tint(T.accent)
                    .progressViewStyle(.linear)
            }
            HStack(spacing: Space.xs) {
                Text("\(Int(downloader.progress * 100))%")
                    .fontWeight(.semibold)
                    .foregroundColor(T.ink)
                if downloader.totalBytes > 0 {
                    Text("\(downloader.downloadedBytes.formattedBytes) / \(downloader.totalBytes.formattedBytes)")
                        .foregroundColor(T.ink2)
                }
                Spacer(minLength: 0)
                if downloader.filesTotal > 1 {
                    Text("\(downloader.filesDone)/\(downloader.filesTotal)")
                        .foregroundColor(T.ink3)
                }
            }
            .font(.footnote.monospacedDigit())
        }
    }
}

/// Live-updating percentage badge on catalog cards while a model downloads.
private struct CatalogDownloadPercentBadge: View {
    @ObservedObject var downloader: HFModelDownloadManager

    var body: some View {
        Text(downloader.progress, format: .percent.precision(.fractionLength(0)))
            .wsFont(WS.captionTextSize, .semibold, mono: true)
            .foregroundStyle(WS.secondary)
            .padding(.horizontal, WS.cardPaddingV)
            .frame(minHeight: WS.miniButtonHeight)
    }
}

/// One model in a list: its name, then "Role · Runtime · Size". The trailing
/// side carries the one thing that matters for the row: a Get button,
/// download progress, or a short status such as "In use".
struct ModelsCompactRow: View {
    let name: String
    var accessibilityName: String? = nil
    let subtitle: String
    var vendor: ModelVendor? = nil
    var status: String = ""
    var runtime: ModelRuntime? = nil
    var isDFlash2: Bool = false
    let actionTitle: String
    var identifier: String = ""
    /// Set while downloading, so the percentage follows the transfer.
    var downloader: HFModelDownloadManager? = nil
    var progress: Double? = nil
    var onGet: (() -> Void)? = nil
    let action: () -> Void
    @Environment(\.koduTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject private var localization = LocalizationService.shared

    private var detail: String {
        var parts = subtitle.components(separatedBy: " · ").filter { !$0.isEmpty }
        if let runtime { parts.insert(runtime.label, at: min(1, parts.count)) }
        return Self.localizedNumbers(parts.joined(separator: " · "))
    }

    /// Catalog sizes are written as "~1.25 GB" while measured ones come from
    /// ByteCountFormatter in the user's locale; show both the same way.
    static func localizedNumbers(_ text: String) -> String {
        let separator = LocalizationService.shared.resolvedLocale.decimalSeparator ?? "."
        guard separator != "." else { return text }
        return text.replacingOccurrences(of: #"(\d)\.(\d)"#, with: "$1\(separator)$2", options: .regularExpression)
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Button(action: action) {
                HStack(spacing: Space.s) {
                    if let vendor {
                        KVendorThumb(vendor: vendor, size: .tile)
                    }
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(theme.ink2)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if onGet == nil && progress == nil && downloader == nil {
                        if isDFlash2 {
                            KDFlash2Pill()
                        }
                        if !status.isEmpty {
                            Text(status)
                                .font(.subheadline)
                                .foregroundStyle(theme.ink2)
                                .multilineTextAlignment(.trailing)
                        }
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(theme.ink3)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(actionTitle)
            .accessibilityIdentifier(identifier)

            if let downloader {
                if isDFlash2 {
                    KDFlash2Pill()
                }
                CatalogDownloadPercentBadge(downloader: downloader)
            } else if let progress {
                if isDFlash2 {
                    KDFlash2Pill()
                }
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(theme.ink2)
                    .accessibilityLabel(localization.t("Downloading"))
                    .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
            } else if let onGet {
                if isDFlash2 {
                    KDFlash2Pill()
                }
                GlassGetButton(label: localization.t("Get"), tint: theme.accent, action: onGet)
                    .accessibilityLabel(localization.t("Get") + " " + (accessibilityName ?? name))
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
    }
}

/// Rows on one card with inset dividers, like a grouped list.
struct ModelsListCard<Content: View>: View {
    var dividerInset: CGFloat = Space.m
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    row
                    if row.id != rows.last?.id {
                        Divider().padding(.leading, dividerInset)
                    }
                }
            }
        }
        .background(WS.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(WS.cardBorder, lineWidth: WS.border))
    }
}

// MARK: - Previews

#Preview("Models · Light") {
    ModelsManagerView()
        .preferredColorScheme(.light)
}

#Preview("Models · Dark") {
    ModelsManagerView()
        .preferredColorScheme(.dark)
}
