import SwiftUI

// MARK: - AssistantModelPickerView
// Bottom-sheet picker that lets the user swap which model the chat tab uses.
// Reachable from the Assistant tab's model name pill in the status bar.

struct AssistantModelPickerView: View {

    let downloadedOnly: Bool
    let allowsApplePrivateCloud: Bool

    @ObservedObject private var coreAIStore = CoreAIModelStore.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var center = ModelDownloadCenter.shared
    @ObservedObject private var registry = InstalledModelRegistry.shared
    @ObservedObject private var safety = DeviceSafetyMonitor.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    private enum PendingApplePCCAction {
        case activate
        case setDefault
    }

    @State private var selectedID: String = AssistantModelCatalog.currentSelection().id
    @State private var customRepoID: String = ""
    @State private var localImportMode: LocalModelImportMode?
    @State private var showApplePrivateCloudDisclosure = false
    @State private var pendingApplePCCAction: PendingApplePCCAction = .activate
    @State private var untrackedDownloaders: [String: HFModelDownloadManager] = [:]
    @State private var isImporting = false
    @State private var isScanningFiles = false
    @State private var isActivating = false
    @State private var showsEarlierModels = false

    init(downloadedOnly: Bool = false, allowsApplePrivateCloud: Bool = true) {
        self.downloadedOnly = downloadedOnly
        self.allowsApplePrivateCloud = allowsApplePrivateCloud
    }

    private var recommendedAssistant: AssistantModel? {
        AssistantModelCatalog.model(forID: DeviceTierAdvisor.recommendedModelID)
    }

    /// Models that have actually been pulled onto the device — catalog-pipeline
    /// downloads (center.models) AND community/imported models from the installed
    /// registry. Built-in catalog presets are excluded so the section doesn't
    /// double up. Uses explicit engine/capability/validation checks instead of
    /// fragile name-based heuristics like `.contains("4bit")`.
    private var downloadedModels: [DownloadableModel] {
        // 1. Catalog-pipeline downloads (already center.models). Include
        //    installed multimodal VLMs (Qwen3-VL, LFM3-VL, Gemma 3, etc.)
        //    so users can chat directly with their vision models instead of
        //    routing images through SmolVLM2, while keeping bundled SmolVLM2
        //    and FastVLM out of the chat picker.
        let catalogReady = center.models.filter { m in
            guard m.isReady else { return false }
            guard !m.isRequired else { return false }
            guard m.sourceRepoID.caseInsensitiveCompare(BundledVLMInstaller.bundledRepoID) != .orderedSame else {
                return false
            }
            guard m.category == .assistant || m.category == .vlm else { return false }
            return !AssistantModelCatalog.presets.contains {
                $0.repoID.caseInsensitiveCompare(m.sourceRepoID) == .orderedSame
            }
        }

        var seen = Set<String>()
        var result = catalogReady.filter { seen.insert($0.id).inserted }

        // 2. Registry-only models not in the catalog pipeline. These are
        //    HF Search results, local imports, or community repos that
        //    `buildCatalog()` doesn't have a preset for. Without this merge,
        //    a successfully-downloaded community model with valid files
        //    would be invisible in the picker.
        for rec in registry.records {
            guard seen.insert(rec.repoID).inserted else { continue }
            guard rec.validationState.isActivatable else { continue }
            guard rec.engine == .mlx || rec.engine == .llamaCpp else { continue }
            guard rec.repoID.caseInsensitiveCompare(BundledVLMInstaller.bundledRepoID) != .orderedSame else {
                continue
            }
            let inferredCat = LocalModelRegistry.category(repoID: rec.repoID, pipelineTag: nil)
            guard inferredCat == .assistant || inferredCat == .vlm else { continue }
            guard !AssistantModelCatalog.presets.contains(where: {
                $0.repoID.caseInsensitiveCompare(rec.repoID) == .orderedSame
            }) else { continue }

            let downloader = center.existingDownloader(forRepoID: rec.repoID)
                ?? untrackedDownloaders[rec.repoID.lowercased()]
            var caps = rec.capabilities
            if inferredCat == .vlm || LocalModelRegistry.supportsVision(repoID: rec.repoID, directory: rec.localURL) {
                caps.insert(.vision)
            }
            let wrapper = DownloadableModel(
                id: rec.repoID,
                displayName: rec.displayName,
                subtitle: String("\(rec.engine) · \(rec.quantization ?? "unknown") · \(rec.downloadBytes > 0 ? rec.downloadBytes.formattedBytes : "on disk")"),
                sizeLabel: rec.downloadBytes > 0 ? rec.downloadBytes.formattedBytes : "—",
                category: caps.contains(.vision) ? .vlm : .assistant,
                isRequired: false,
                docURL: "https://huggingface.co/\(rec.repoID)",
                downloader: downloader,
                repoID: rec.repoID,
                capabilities: caps,
                runtime: rec.engine
            )
            result.append(wrapper)
        }

        return result
    }

    /// Populates cached downloaders for registry records not yet tracked by
    /// `ModelDownloadCenter`. Runs outside `body` (on appear / record change)
    /// so rendering never allocates downloaders or runs synchronous disk I/O.
    private func refreshUntrackedDownloaders() {
        var updated = untrackedDownloaders
        let activeKeys = Set(registry.records.map { $0.repoID.lowercased() })
        updated = updated.filter { activeKeys.contains($0.key) }
        for rec in registry.records {
            guard rec.validationState.isActivatable,
                  rec.engine == .mlx || rec.engine == .llamaCpp else { continue }
            let key = rec.repoID.lowercased()
            if center.existingDownloader(forRepoID: rec.repoID) != nil {
                updated.removeValue(forKey: key)
                continue
            }
            if let existing = updated[key], existing.destination == rec.localURL {
                continue
            }
            let downloader = HFModelDownloadManager(repoID: rec.repoID, destination: rec.localURL)
            downloader.checkIfReady()
            updated[key] = downloader
        }
        untrackedDownloaders = updated
    }

    /// Complete downloaded-only list used by chat and API/server surfaces.
    /// Unlike the regular picker section, this includes downloaded catalog
    /// presets too. Sibling presets that share one repository/folder (such as
    /// Qwen4 NVFP4 and NVFP4 Fast) are resolved by their on-disk file
    /// allowlists and deduplicated by preset id rather than repoID.
    private var downloadedOnlyAssistantModels: [AssistantModel] {
        Self.resolveDownloadedAssistantModels(
            records: registry.records,
            catalogModels: center.models,
            coreAIModels: CoreAIInferenceService.availabilityReason == nil
                ? coreAIStore.installations.compactMap(\.assistantModel)
                : [],
            activeModelID: assistant.activeModel.id,
            existingDownloader: { center.existingDownloader(forRepoID: $0) },
            untrackedDownloader: { repoID, _ in untrackedDownloaders[repoID.lowercased()] },
            wrapDownloadable: { assistantModel(from: $0) }
        )
    }

    @MainActor
    static func resolveDownloadedAssistantModels(
        records: [InstalledModelRecord],
        catalogModels: [DownloadableModel],
        coreAIModels: [AssistantModel] = [],
        activeModelID: String,
        existingDownloader: (String) -> HFModelDownloadManager? = { _ in nil },
        untrackedDownloader: ((String, URL) -> HFModelDownloadManager?)? = nil,
        wrapDownloadable: ((DownloadableModel) -> AssistantModel)? = nil
    ) -> [AssistantModel] {
        let makeUntracked: (String, URL) -> HFModelDownloadManager? = untrackedDownloader ?? { repoID, destination in
            let downloader = HFModelDownloadManager(repoID: repoID, destination: destination)
            downloader.checkIfReady()
            return downloader
        }
        let wrap: (DownloadableModel) -> AssistantModel = wrapDownloadable ?? { model in
            LocalModelRegistry
                .descriptor(for: model, forcedRole: .assistant)
                .assistantModel
                ?? LocalModelRegistry.customAssistantDescriptor(
                    repoID: model.id,
                    origin: LocalModelRegistry.origin(for: model)
                ).assistantModel!
        }
        var seenPresetIDs = Set<String>()
        var seenCustomRepos = Set<String>()
        var result: [AssistantModel] = []

        for record in records {
            guard record.validationState.isActivatable else { continue }
            guard record.engine == .mlx || record.engine == .llamaCpp else { continue }
            guard record.repoID.caseInsensitiveCompare(BundledVLMInstaller.bundledRepoID) != .orderedSame else {
                continue
            }
            let recordCategory = LocalModelRegistry.category(
                repoID: record.repoID,
                pipelineTag: nil
            )
            guard recordCategory == .assistant || recordCategory == .vlm else {
                continue
            }

            let installedPresets = AssistantModelCatalog.installedPresets(
                forRepoID: record.repoID,
                in: record.localURL
            )
            if !installedPresets.isEmpty {
                for preset in installedPresets where seenPresetIDs.insert(preset.id).inserted {
                    result.append(preset)
                }
            } else {
                let key = record.repoID.lowercased()
                guard seenCustomRepos.insert(key).inserted else { continue }
                let downloader = existingDownloader(record.repoID)
                    ?? makeUntracked(record.repoID, record.localURL)
                var caps = record.capabilities
                if recordCategory == .vlm
                    || LocalModelRegistry.supportsVision(repoID: record.repoID, directory: record.localURL) {
                    caps.insert(.vision)
                }
                let wrapper = DownloadableModel(
                    id: record.repoID,
                    displayName: record.displayName,
                    subtitle: "\(record.engine) · \(record.quantization ?? "unknown") · \(record.downloadBytes > 0 ? record.downloadBytes.formattedBytes : "on disk")",
                    sizeLabel: record.downloadBytes > 0
                        ? record.downloadBytes.formattedBytes
                        : "—",
                    category: caps.contains(.vision) ? .vlm : .assistant,
                    isRequired: false,
                    docURL: "https://huggingface.co/\(record.repoID)",
                    downloader: downloader,
                    repoID: record.repoID,
                    capabilities: caps,
                    runtime: record.engine
                )
                result.append(wrap(wrapper))
            }
        }

        // Catalog state still contributes ready models that have not reached
        // the registry yet during a just-finished download. Include installed
        // multimodal VLMs (excluding bundled SmolVLM2 / required FastVLM) so
        // vision-capable downloads can run natively in Chat.
        for downloadable in catalogModels
        where downloadable.isReady
            && !downloadable.isRequired
            && downloadable.sourceRepoID.caseInsensitiveCompare(BundledVLMInstaller.bundledRepoID) != .orderedSame
            && (downloadable.category == .assistant || downloadable.category == .vlm) {
            if let preset = AssistantModelCatalog.model(forID: downloadable.id) {
                if seenPresetIDs.insert(preset.id).inserted {
                    result.append(preset)
                }
                continue
            }
            if let destination = downloadable.downloader?.destination {
                let installedPresets = AssistantModelCatalog.installedPresets(
                    forRepoID: downloadable.sourceRepoID,
                    in: destination
                )
                if !installedPresets.isEmpty {
                    for preset in installedPresets where seenPresetIDs.insert(preset.id).inserted {
                        result.append(preset)
                    }
                    continue
                }
            }
            let key = downloadable.sourceRepoID.lowercased()
            guard seenCustomRepos.insert(key).inserted else { continue }
            result.append(wrap(downloadable))
        }

        result.append(contentsOf: coreAIModels)
        return result.sorted {
            let lhsActive = $0.id == activeModelID
            let rhsActive = $1.id == activeModelID
            if lhsActive != rhsActive { return lhsActive }
            let lhsBase = $0.displayName.replacingOccurrences(of: " · DFlash2", with: "")
                .trimmingCharacters(in: .whitespaces)
            let rhsBase = $1.displayName.replacingOccurrences(of: " · DFlash2", with: "")
                .trimmingCharacters(in: .whitespaces)
            let baseCmp = lhsBase.localizedCaseInsensitiveCompare(rhsBase)
            if baseCmp != .orderedSame { return baseCmp == .orderedAscending }
            if $0.isDFlash2 != $1.isDFlash2 { return $0.isDFlash2 }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    if allowsApplePrivateCloud && ApplePrivateCloud.isSupportedOnCurrentOS {
                        ApplePrivateCloudPickerSection(
                            status: assistant.applePrivateCloudStatus,
                            isActive: assistant.activeExecutionLocation == .applePrivateCloud,
                            isDefault: settings.assistantModelID == ApplePrivateCloud.modelID,
                            isActivating: isActivating,
                            showsSetDefault: downloadedOnly,
                            reasoningLevel: settings.applePCCReasoningLevel,
                            onSelect: chooseApplePrivateCloud,
                            onSetDefault: setApplePrivateCloudAsDefault,
                            onReasoningChange: {
                                settings.applePCCReasoningLevel = $0
                            },
                            onShowLimitOptions: ApplePrivateCloud.showLimitIncreaseOptions
                        )
                    }
                    if downloadedOnly {
                        if downloadedOnlyAssistantModels.isEmpty {
                            VStack(spacing: Space.m) {
                                ContentUnavailableView(
                                    "No downloaded assistant models",
                                    systemImage: "internaldrive",
                                    description: Text(
                                        "Download an assistant model from the Models tab first."
                                    )
                                )
                                Button {
                                    dismiss()
                                    Task { @MainActor in
                                        try? await Task.sleep(for: .milliseconds(250))
                                        AppBridge.shared.requestTab(.models)
                                    }
                                } label: {
                                    Label("Browse Models", systemImage: "cube.box")
                                        .font(T.sans(15, .semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .glassButton(prominent: true)
                                .controlSize(.large)
                                .tint(T.accent)
                                .padding(.horizontal, Space.l)
                            }
                            .padding(.top, Space.xl)
                        } else {
                            modelSection(title: "Downloaded") {
                                LazyVStack(spacing: Space.s) {
                                    ForEach(downloadedOnlyAssistantModels) { model in
                                        row(for: model)
                                    }
                                }
                            }
                        }
                    } else {
                        if let warning = safety.statusLabel,
                           safety.thermalState != .nominal || safety.lowPowerMode {
                            thermalBanner(text: warning)
                        }
                        if let recommendedAssistant {
                            recommendedSection(model: recommendedAssistant)
                        }
                        // Models the user has already pulled onto the device sit
                        // directly under "recommended" — surfacing what's ready to
                        // switch to instantly, above the full preset catalog.
                        if !downloadedModels.isEmpty {
                            downloadedSection
                        }
                        if CoreAIInferenceService.availabilityReason == nil,
                           !coreAIStore.installations.isEmpty {
                            modelSection(title: "Core AI") {
                                ForEach(coreAIStore.installations.compactMap(\.assistantModel)) { model in
                                    row(for: model)
                                }
                            }
                        }
                        presetsSection
                        importSection
                        customSection
                    }
                }
                .padding(.bottom, Space.l)
            }
            .sheet(item: $localImportMode) { mode in
                LocalModelDocumentPicker(
                    mode: mode,
                    onPick: { url in
                        localImportMode = nil
                        Task { await importLocal(url) }
                    },
                    onCancel: { localImportMode = nil }
                )
            }
            .sheet(isPresented: $showApplePrivateCloudDisclosure) {
                ApplePrivateCloudPrivacyDisclosureView {
                    settings.applePCCPrivacyConsentVersion =
                        ApplePrivateCloud.privacyDisclosureVersion
                    switch pendingApplePCCAction {
                    case .activate:
                        activateApplePrivateCloud()
                    case .setDefault:
                        commitApplePrivateCloudAsDefault()
                    }
                }
                .preferredColorScheme(settings.resolvedColorScheme)
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }.foregroundColor(T.ink)
                }
            }
            .onAppear {
                selectedID = assistant.activeSelectionID
                refreshUntrackedDownloaders()
                if ApplePrivateCloud.isSupportedOnCurrentOS {
                    Task { await assistant.refreshApplePrivateCloudStatus() }
                }
            }
            .onChange(of: registry.records) { _, _ in
                refreshUntrackedDownloaders()
            }
            .onChange(of: center.models.count) { _, _ in
                refreshUntrackedDownloaders()
            }
        }
    }

    private func chooseApplePrivateCloud() {
        guard !isActivating else { return }
        HapticManager.impact(.light)
        if settings.hasCurrentApplePCCPrivacyConsent {
            activateApplePrivateCloud()
        } else {
            pendingApplePCCAction = .activate
            showApplePrivateCloudDisclosure = true
        }
    }

    private func activateApplePrivateCloud() {
        selectedID = ApplePrivateCloud.modelID
        isActivating = true
        Task {
            let selected = await assistant.selectApplePrivateCloud(
                persistAsDefault: !downloadedOnly
            )
            isActivating = false
            if selected { dismiss() }
        }
    }

    private func setApplePrivateCloudAsDefault() {
        guard !isActivating else { return }
        if settings.hasCurrentApplePCCPrivacyConsent {
            commitApplePrivateCloudAsDefault()
        } else {
            pendingApplePCCAction = .setDefault
            showApplePrivateCloudDisclosure = true
        }
    }

    private func commitApplePrivateCloudAsDefault() {
        settings.assistantModelID = ApplePrivateCloud.modelID
        settings.hasPickedAssistantModel = true
        CodingAssistantService.shared.syncDefaultSelectionFromSettings()
        HapticManager.impact(.medium)
        ToastCenter.shared.success(
            "Default model updated",
            detail: "\(ApplePrivateCloud.displayName) will be used for new chats."
        )
    }

    // MARK: - Thermal banner

    @ViewBuilder
    private func thermalBanner(text: String) -> some View {
        let color: Color = {
            switch safety.statusColor {
            case "red":    return T.bad
            case "orange": return T.warn
            default:       return T.ink2
            }
        }()
        HStack(spacing: Space.s) {
            Image(systemName: "thermometer.medium")
                .font(.system(.subheadline, weight: .semibold))
                .foregroundColor(color)
            VStack(alignment: .leading, spacing: Space.hair) {
                Text(text)
                    .font(T.mono(11, .semibold))
                    .foregroundColor(color)
                KMono(
                    text: "loading a model right now may worsen the state. consider waiting.",
                    size: 9, color: T.ink3
                )
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(Space.s)
        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(color.opacity(0.4), lineWidth: 1))
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            KCaption(text: "ASSISTANT")
            KPageTitle(
                title: downloadedOnly
                    ? (allowsApplePrivateCloud ? "Switch model" : "Choose API model")
                    : "Choose default model",
                size: 28
            )
            Text(
                downloadedOnly
                    ? (allowsApplePrivateCloud
                       ? "Choose a model for this conversation, or set one as the default for new chats."
                       : "Only models installed on this device can serve local API requests.")
                    : "New conversations and future launches will start with this model."
            )
                .font(T.sans(13))
                .foregroundColor(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Space.hair)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
    }

    private func recommendedSection(model: AssistantModel) -> some View {
        modelSection(title: "Recommended") {
            Button {
                guard !isActivating else { return }
                selectedID = model.id
                HapticManager.impact(.light)
                isActivating = true
                Task {
                    await activate(model)
                    isActivating = false
                    dismiss()
                }
            } label: {
                HStack(alignment: .top, spacing: Space.s) {
                    Image(systemName: "sparkles")
                        .font(.system(.body, weight: .semibold))
                        .foregroundColor(T.accent)
                        .frame(width: Size.feature, height: Size.feature)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .fill(T.accentSoft)
                        )

                    VStack(alignment: .leading, spacing: Space.xs) {
                        HStack(alignment: .center, spacing: Space.xs) {
                            KModelName(model.displayName,
                                       font: T.display(17, .semibold),
                                       color: T.ink)
                            if model.id == assistant.activeModel.id,
                               assistant.state == .ready {
                                KActivePill(text: "active")
                            } else {
                                KActivePill(text: "recommended")
                            }
                        }
                        KFlowLayout(horizontalSpacing: 6, verticalSpacing: 5) {
                            assistantFormatPill(text: DeviceTierAdvisor.current.label)
                            if model.approxRAMBytes > 0 {
                                assistantRamPill(
                                    bytes: model.approxRAMBytes,
                                    verdict: MemoryAdvisor.verdictWithCurrentlyLoaded(for: model.id)
                                )
                            }
                        }
                        Text(DeviceTierAdvisor.rationale)
                            .font(T.sans(12))
                            .foregroundColor(T.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.forward")
                        .font(.system(.caption, weight: .semibold))
                        .foregroundColor(T.accent)
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isActivating)
        }
    }

    // MARK: - Activation

    /// Switches to `model`. A model that is not on the device used to be
    /// fetched invisibly while it loaded, into a cache the Models tab never
    /// listed. It now starts an ordinary Models download instead, with
    /// progress, pause and delete.
    private func activate(_ model: AssistantModel) async {
        if !downloadedOnly, model.runtime != .coreAI, !CodingAssistantService.isInstalled(model) {
            startDownload(of: model)
            return
        }
        await assistant.switchTo(
            model,
            persistAsDefault: !downloadedOnly,
            allowDownload: !downloadedOnly
        )
    }

    private func startDownload(of model: AssistantModel) {
        let isPreset = AssistantModelCatalog.presets.contains { $0.id == model.id }
        func catalogEntry() -> DownloadableModel? {
            if let exact = center.models.first(where: { $0.id == model.id }) {
                return exact
            }
            guard !isPreset else { return nil }
            return center.models.first {
                $0.sourceRepoID.caseInsensitiveCompare(model.repoID) == .orderedSame
            }
        }
        if catalogEntry() == nil {
            // A repo typed by hand: register it like a search download.
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let destination = docs.appendingPathComponent("HFModels", isDirectory: true)
                .appendingPathComponent(model.repoID.replacingOccurrences(of: "/", with: "_"))
            center.registerCustom(
                repoID: model.repoID,
                displayName: model.displayName,
                subtitle: model.repoID,
                category: .assistant,
                sizeLabel: "—",
                docURL: "https://huggingface.co/\(model.repoID)",
                downloader: HFModelDownloadManager(repoID: model.repoID, destination: destination)
            )
        }
        guard let entry = catalogEntry() else {
            ToastCenter.shared.error("Can't load selected model")
            return
        }
        entry.start()
        // start() explains itself when the memory or platform gate refuses.
        guard entry.state.isActive else { return }
        if isPreset {
            settings.assistantModelID = model.id
            settings.hasPickedAssistantModel = true
        }
        ToastCenter.shared.info("Download started", detail: model.displayName)
    }

    // MARK: - Presets

    private var presetsSection: some View {
        let visiblePresets = AssistantModelCatalog.presets.filter { model in
            guard model.platformCompatibility?.supportsCurrentPlatform ?? true else {
                return false
            }
            switch MemoryAdvisor.fit(forFootprint: MemoryAdvisor.estimatedFootprint(for: model.id), runtime: model.runtime) {
            case .fits:  return true
            case .tight: return settings.showEdgeModels
            case .over:  return false
            }
        }
        let recommendedID = recommendedAssistant?.id
        // Newest first, like the Models screen; models older than a year fold.
        // Downloaded ones are already listed above.
        let groups = ModelReleaseCatalog.arrange(
            visiblePresets.filter { $0.id != recommendedID }, by: .newest, id: \.id,
            size: { MemoryAdvisor.estimatedFootprint(for: $0.id) }, name: \.displayName)
        return modelSection(title: "Models") {
            LazyVStack(spacing: Space.s) {
                ForEach(groups.current.flatMap(\.models)) { model in
                    row(for: model)
                }
                if !groups.earlier.isEmpty {
                    ModelsDisclosureRow(
                        title: LocalizationService.shared.t("Earlier models") + " · \(groups.earlier.flatMap(\.models).count)",
                        isExpanded: showsEarlierModels,
                        identifier: "assistant.picker.earlier"
                    ) { withAnimation(AppAnimation.state) { showsEarlierModels.toggle() } }
                    if showsEarlierModels {
                        ForEach(groups.earlier.flatMap(\.models)) { model in
                            row(for: model)
                        }
                    }
                }
            }
        }
    }

    private func modelSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                KCaption(text: title)
                Rectangle().fill(T.rule).frame(height: 1)
            }
            content()
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.l)
    }

    @ViewBuilder
    private func row(for model: AssistantModel) -> some View {
        let isSelected = selectedID == model.id
        let verdict = MemoryAdvisor.verdictWithCurrentlyLoaded(for: model.id)
        let vendor = ModelVendor.infer(from: model.repoID, displayName: model.displayName)
        let footprint = MemoryAdvisor.estimatedFootprint(for: model.id)
        let avgTPS = ModelUsageTracker.shared.avgTPS(for: model.id)
        let isDefault = settings.assistantModelID == model.id

        VStack(alignment: .trailing, spacing: Space.s) {
            Button {
                guard !isActivating else { return }
                selectedID = model.id
                HapticManager.impact(.light)
                isActivating = true
                Task {
                    Diagnostics.shared.breadcrumb(
                        "set active tapped · preset · id=\(model.id) · repoID=\(model.repoID)",
                        category: "picker"
                    )
                    await activate(model)
                    isActivating = false
                    dismiss()
                }
            } label: {
                VStack(alignment: .leading, spacing: Space.s) {
                    HStack(alignment: .top, spacing: Space.s) {
                        KVendorThumb(vendor: vendor, size: .card)

                        VStack(alignment: .leading, spacing: Space.xxs) {
                            HStack(alignment: .center, spacing: Space.xs) {
                                KModelName(model.displayName,
                                           font: T.display(17, .semibold),
                                           color: T.ink)
                                if model.isDFlash2 {
                                    KDFlash2Pill()
                                }
                                if model.id == assistant.activeModel.id,
                                   assistant.state == .ready {
                                    KActivePill(text: "active")
                                }
                                if isDefault {
                                    KActivePill(text: "default")
                                }
                            }
                            Text(LocalizedStringKey(model.subtitle))
                                .font(T.sans(12))
                                .foregroundColor(T.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(model.repoID)
                                .font(T.mono(9.5))
                                .foregroundColor(T.ink3)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: 4)

                        ZStack {
                            Circle()
                                .stroke(isSelected ? T.accent : T.rule2, lineWidth: 2)
                                .frame(width: Size.glyph, height: Size.glyph)
                            if isSelected {
                                Circle()
                                    .fill(T.accent)
                                    .frame(width: 12, height: 12)
                            }
                        }
                        .padding(.top, Space.hair)
                    }

                    KFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        assistantFormatPill(text: model.runtime.label)
                        ForEach(model.displayCapabilities, id: \.rawValue) { cap in
                            KCapabilityPill(capability: cap, size: .compact)
                        }
                        if footprint > 0 {
                            assistantRamPill(bytes: footprint, verdict: verdict)
                        }
                        if let compatibility = model.platformCompatibility {
                            assistantCompatibilityPill(compatibility)
                        }
                        if let tps = avgTPS, tps > 0 {
                            assistantPerfPill(tokensPerSecond: tps)
                        }
                        ForEach(model.tags.filter { tag in
                            !model.displayCapabilities.contains { capability in
                                capability.label.caseInsensitiveCompare(tag) == .orderedSame
                            }
                        }, id: \.self) { tag in
                            KTag(text: tag, size: 9)
                        }
                    }
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .stroke(isSelected ? T.accent.opacity(0.35) : Color.clear,
                                lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            }
            .buttonStyle(.plain)

            if downloadedOnly {
                Button {
                    settings.assistantModelID = model.id
                    settings.hasPickedAssistantModel = true
                    CodingAssistantService.shared.syncDefaultSelectionFromSettings()
                    HapticManager.impact(.medium)
                    ToastCenter.shared.success(
                        "Default model updated",
                        detail: "\(model.displayName) will be used for new chats."
                    )
                } label: {
                    Label(
                        isDefault ? "Default model" : "Set as default",
                        systemImage: isDefault ? "star.fill" : "star"
                    )
                    .font(T.sans(12, .semibold))
                    .foregroundColor(isDefault ? T.accent : T.ink2)
                }
                .buttonStyle(.plain)
                .disabled(isDefault)
                .accessibilityHint("Use this model automatically for new conversations")
            }
        }
    }

    // MARK: - Badge helpers (parallel to VisualModelPickerView's)

    @ViewBuilder
    private func assistantFormatPill(text: String) -> some View {
        Text(text.uppercased())
            .font(T.mono(8.5, .semibold))
            .tracking(TextScale.capsTracking)
            .foregroundColor(T.ink2)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(Capsule().fill(T.ink2.opacity(0.10)))
            .overlay(Capsule().stroke(T.ink2.opacity(0.28), lineWidth: 0.5))
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func assistantRamPill(bytes: Int64, verdict: MemoryAdvisor.Verdict) -> some View {
        let color: Color = {
            switch verdict {
            case .fitsComfortably: return Color(red: 0.255, green: 0.722, blue: 0.392)
            case .marginal:        return Color(red: 0.961, green: 0.486, blue: 0.149)
            case .wontFit:         return T.bad
            }
        }()
        HStack(spacing: Space.xxs) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(bytes.formattedBytes)
                .font(T.mono(8.5, .semibold))
                .foregroundColor(T.ink2)
        }
        .padding(.horizontal, Space.xs)
        .padding(.vertical, Space.hair)
        .background(Capsule().fill(color.opacity(0.10)))
        .overlay(Capsule().stroke(color.opacity(0.32), lineWidth: 0.5))
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func assistantPerfPill(tokensPerSecond: Double) -> some View {
        let label = String(format: "%.0f tok/s", tokensPerSecond)
        HStack(spacing: Space.xxs) {
            Image(systemName: "bolt.fill")
                .font(.system(.caption2, weight: .bold))
            Text(label)
                .font(T.mono(8.5, .semibold))
        }
        .foregroundColor(T.accent)
        .padding(.horizontal, Space.xs)
        .padding(.vertical, Space.hair)
        .background(Capsule().fill(T.accent.opacity(0.10)))
        .overlay(Capsule().stroke(T.accent.opacity(0.32), lineWidth: 0.5))
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func assistantCompatibilityPill(_ compatibility: ModelPlatformCompatibility) -> some View {
        HStack(spacing: Space.xxs) {
            Image(systemName: compatibility.symbol)
                .font(.system(.caption2, weight: .semibold))
            Text(LocalizedStringKey(compatibility.label))
                .font(T.mono(8.5, .semibold))
        }
        .foregroundColor(T.ink2)
        .padding(.horizontal, Space.xs)
        .padding(.vertical, Space.hair)
        .background(Capsule().fill(T.ink2.opacity(0.08)))
        .overlay(Capsule().stroke(T.ink2.opacity(0.24), lineWidth: 0.5))
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityHint(Text(LocalizedStringKey(compatibility.detail)))
    }

    // MARK: - Downloaded (HF Search + custom repos + local imports)

    private var downloadedSection: some View {
        modelSection(title: "Downloaded") {
            LazyVStack(spacing: Space.s) {
                ForEach(downloadedModels) { model in
                    row(for: assistantModel(from: model))
                }
            }
        }
    }

    /// Wraps a DownloadableModel into the AssistantModel shape the picker
    /// row expects. id prefix distinguishes downloaded entries from preset /
    /// custom-typed / imported ones so MemoryAdvisor and selection bookkeeping
    /// stay consistent.
    private func assistantModel(from m: DownloadableModel) -> AssistantModel {
        LocalModelRegistry
            .descriptor(for: m, forcedRole: .assistant)
            .assistantModel
            ?? LocalModelRegistry.customAssistantDescriptor(repoID: m.id,
                                                            origin: LocalModelRegistry.origin(for: m))
                .assistantModel!
    }

    // MARK: - Import from Files

    private var importSection: some View {
        KSection(title: "from_files") {
            VStack(spacing: 0) {
                Menu {
                    Button {
                        localImportMode = .folder
                        HapticManager.impact(.light)
                    } label: {
                        Label(LocalizationService.shared.t("Import folder"), systemImage: "folder.badge.plus")
                    }
                    Button {
                        localImportMode = .file
                        HapticManager.impact(.light)
                    } label: {
                        Label(LocalizationService.shared.t("Import file"), systemImage: "doc.badge.plus")
                    }
                } label: {
                    HStack(spacing: Space.s) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.system(.subheadline, weight: .medium))
                            .foregroundColor(T.good)
                            .frame(width: Size.tile, height: Size.tile)
                            .background(RoundedRectangle(cornerRadius: Radius.inner)
                                .fill(T.good.opacity(0.12)))
                        VStack(alignment: .leading, spacing: Space.hair) {
                            Text("import from files")
                                .font(T.mono(13, .semibold))
                                .foregroundColor(T.ink)
                            KMono(text: "load an mlx folder, .mlpackage, or .mlmodel",
                                   size: 10, color: T.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if isImporting {
                            ProgressView().tint(T.good).scaleEffect(0.7)
                        } else {
                            Image(systemName: "chevron.forward")
                                .font(.system(.caption2))
                                .foregroundColor(T.ink3)
                        }
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isImporting || isScanningFiles)

                Divider()
                    .overlay(T.rule)
                    .padding(.leading, Space.m + Size.tile + Space.s)

                Button {
                    Task { await scanFilesFolder() }
                } label: {
                    HStack(spacing: Space.s) {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.system(.subheadline, weight: .medium))
                            .foregroundColor(T.accent)
                            .frame(width: Size.tile, height: Size.tile)
                            .background(RoundedRectangle(cornerRadius: Radius.inner)
                                .fill(T.accent.opacity(0.12)))
                        VStack(alignment: .leading, spacing: Space.hair) {
                            Text(LocalizationService.shared.t(isScanningFiles ? "Scanning Files folder…" : "Scan Files folder"))
                                .font(T.mono(13, .semibold))
                                .foregroundColor(T.ink)
                            KMono(text: LocalizationService.shared.t("Recognize models copied into this app's Files folder."),
                                   size: 10, color: T.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if isScanningFiles {
                            ProgressView().tint(T.accent).scaleEffect(0.7)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(.caption2))
                                .foregroundColor(T.ink3)
                        }
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isImporting || isScanningFiles)
                .accessibilityIdentifier("assistantPicker.scanFiles.button")
            }
        }
    }

    private func scanFilesFolder() async {
        guard !isScanningFiles else { return }
        isScanningFiles = true
        HapticManager.impact(.light)
        defer { isScanningFiles = false }

        let loc = LocalizationService.shared
        let result = await LocalModelImportService.shared.scanAppFilesFolder()
        if !result.discovered.isEmpty {
            HapticManager.impact(.medium)
            let names = result.discovered.prefix(3).map(\.displayName).joined(separator: ", ")
            if result.discovered.count == 1 {
                ToastCenter.shared.success(loc.t("Found 1 model"), detail: names)
            } else {
                let count = result.discovered.count
                ToastCenter.shared.success(loc.t("Found \(count) models"), detail: names)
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

    private func importLocal(_ url: URL) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let repoID = try await LocalModelImportService.shared.importModel(from: url)
            // Switch the assistant to the imported model automatically
            // Resolve through the newly registered catalog entry so its
            // on-disk runtime (.llamaCpp for GGUF) is preserved. Synthesizing
            // only from the opaque local/ id defaulted imported GGUFs to MLX.
            let model: AssistantModel
            if let entry = center.models.first(where: { $0.id == repoID }),
               let resolved = LocalModelRegistry
                    .descriptor(for: entry, forcedRole: .assistant, forcedOrigin: .imported)
                    .assistantModel {
                model = resolved
            } else {
                model = LocalModelRegistry
                    .customAssistantDescriptor(repoID: repoID, origin: .imported)
                    .assistantModel!
            }
            await assistant.switchTo(
                model,
                persistAsDefault: !downloadedOnly,
                allowDownload: !downloadedOnly
            )
            dismiss()
        } catch {
            ToastCenter.shared.error("Import failed",
                                      detail: error.localizedDescription)
        }
    }

    // MARK: - Custom

    static func isValidRepoID(_ raw: String) -> Bool {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let pattern = #"^[A-Za-z0-9._-]+$"#
        for part in parts {
            let segment = String(part)
            guard !segment.isEmpty,
                  segment != ".",
                  segment != "..",
                  !segment.contains(".."),
                  segment.range(of: pattern, options: .regularExpression) != nil else {
                return false
            }
        }
        return true
    }

    private var customSection: some View {
        KSection(title: "custom_repo") {
            VStack(alignment: .leading, spacing: Space.s) {
                KMono(text: "load any mlx-compatible model directly from huggingface.",
                       size: 10, color: T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("author/repo (e.g. mlx-community/...)",
                          text: $customRepoID)
                    .font(T.mono(11))
                    .foregroundColor(T.ink)
                    .padding(Space.s)
                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface2))
                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button {
                    guard !isActivating else { return }
                    let trimmed = customRepoID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard Self.isValidRepoID(trimmed) else {
                        ToastCenter.shared.error("Invalid repo ID",
                                                  detail: "Format: author/repo-name")
                        return
                    }
                    let custom = LocalModelRegistry
                        .customAssistantDescriptor(repoID: trimmed, origin: .custom)
                        .assistantModel!
                    HapticManager.impact(.medium)
                    isActivating = true
                    Task {
                        await activate(custom)
                        isActivating = false
                        dismiss()
                    }
                } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(.caption2, weight: .medium))
                        Text("load this repo")
                            .font(T.mono(11, .semibold))
                    }
                }
                .glassButton(prominent: true)
                .disabled(isActivating)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ApplePrivateCloudPickerSection: View {
    let status: ApplePCCStatus
    let isActive: Bool
    let isDefault: Bool
    let isActivating: Bool
    let showsSetDefault: Bool
    let reasoningLevel: ApplePCCReasoningLevel
    let onSelect: () -> Void
    let onSetDefault: () -> Void
    let onReasoningChange: (ApplePCCReasoningLevel) -> Void
    let onShowLimitOptions: () -> Void

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                KCaption(text: "APPLE PRIVATE CLOUD")
                Rectangle().fill(T.rule).frame(height: 1)
            }

            VStack(alignment: .trailing, spacing: Space.s) {
                Button(action: onSelect) {
                    HStack(alignment: .top, spacing: Space.s) {
                        Image(systemName: "apple.intelligence")
                            .font(.system(.title2, weight: .semibold))
                            .foregroundStyle(T.accent)
                            .frame(width: Size.feature, height: Size.feature)
                            .background(
                                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                    .fill(T.accentSoft)
                            )

                        VStack(alignment: .leading, spacing: Space.xs) {
                            HStack(spacing: Space.xs) {
                                KModelName(
                                    ApplePrivateCloud.displayName,
                                    font: T.display(17, .semibold),
                                    color: T.ink
                                )
                                if isActive { KActivePill(text: "active") }
                                if isDefault { KActivePill(text: "default") }
                            }
                            Text(ApplePrivateCloud.subtitle)
                                .font(T.sans(12))
                                .foregroundStyle(T.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                            Label(statusTitle, systemImage: statusSymbol)
                                .font(T.mono(10, .semibold))
                                .foregroundStyle(statusColor)
                            Text(statusDetail)
                                .font(T.sans(11))
                                .foregroundStyle(T.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 4)

                        if isActivating {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.forward")
                                .font(.system(.caption, weight: .semibold))
                                .foregroundStyle(T.accent)
                        }
                    }
                    .padding(Space.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
                    .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isActivating)
                .accessibilityHint("Reviews privacy disclosure before first use")

                if status == .limitReached {
                    Button("Show Options", action: onShowLimitOptions)
                        .font(T.sans(12, .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(T.accent)
                }

                Picker(
                    "Reasoning",
                    selection: Binding(
                        get: { reasoningLevel },
                        set: onReasoningChange
                    )
                ) {
                    ForEach(ApplePCCReasoningLevel.allCases, id: \.rawValue) { level in
                        Text(reasoningLabel(level)).tag(level)
                    }
                }
                .pickerStyle(.menu)
                .font(T.sans(12, .semibold))

                if showsSetDefault {
                    Button(action: onSetDefault) {
                        Label(
                            isDefault ? "Default model" : "Set as default",
                            systemImage: isDefault ? "star.fill" : "star"
                        )
                        .font(T.sans(12, .semibold))
                        .foregroundStyle(isDefault ? T.accent : T.ink2)
                    }
                    .buttonStyle(.plain)
                    .disabled(isDefault || isActivating)
                }
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.l)
    }

    private var statusTitle: String {
        switch status {
        case .ready: return LocalizationService.shared.t("Available")
        case .approachingLimit: return LocalizationService.shared.t("Available · nearing daily limit")
        case .limitReached: return LocalizationService.shared.t("Daily limit reached")
        case .unsupportedOS: return LocalizationService.shared.t("Requires iOS 27")
        case .unsupportedDevice: return LocalizationService.shared.t("Device not eligible")
        case .appleIntelligenceUnavailable: return LocalizationService.shared.t("Apple Intelligence unavailable")
        case .offline: return LocalizationService.shared.t("Offline")
        case .temporarilyUnavailable: return LocalizationService.shared.t("Temporarily unavailable")
        case .entitlementUnavailable: return LocalizationService.shared.t("Not enabled for this build")
        case .unknown: return LocalizationService.shared.t("Availability unknown")
        }
    }

    private func reasoningLabel(_ level: ApplePCCReasoningLevel) -> String {
        switch level {
        case .automatic: return LocalizationService.shared.t("Automatic reasoning")
        case .light: return LocalizationService.shared.t("Light reasoning")
        case .moderate: return LocalizationService.shared.t("Moderate reasoning")
        case .deep: return LocalizationService.shared.t("Deep reasoning")
        }
    }

    private var statusDetail: String {
        switch status {
        case .ready, .approachingLimit:
            return LocalizationService.shared.t("Uses a network connection. No model download or local memory load.")
        case .limitReached:
            return LocalizationService.shared.t("Choose Show Options or continue with any downloaded local model.")
        case .offline:
            return LocalizationService.shared.t("Connect to the internet, then reopen this picker to refresh.")
        default:
            return LocalizationService.shared.t("Downloaded local models remain available.")
        }
    }

    private var statusSymbol: String {
        switch status {
        case .ready: return "checkmark.circle.fill"
        case .approachingLimit: return "exclamationmark.circle.fill"
        case .limitReached: return "hourglass.circle.fill"
        case .offline: return "wifi.slash"
        default: return "info.circle.fill"
        }
    }

    private var statusColor: Color {
        switch status {
        case .ready: return T.good
        case .approachingLimit: return T.warn
        case .limitReached: return T.bad
        default: return T.ink3
        }
    }
}

private struct ApplePrivateCloudPrivacyDisclosureView: View {
    let onAccept: () -> Void

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    Image(systemName: "lock.icloud.fill")
                        .font(.system(size: Space.xl, weight: .semibold))
                        .foregroundStyle(T.accent)

                    Text("Use Apple Private Cloud")
                        .font(T.display(28, .semibold))
                        .foregroundStyle(T.ink)

                    Text(
                        "When selected, the conversation content needed for your request is sent to Apple Private Cloud Compute for processing."
                    )
                    .font(T.sans(15))
                    .foregroundStyle(T.ink2)

                    VStack(alignment: .leading, spacing: Space.s) {
                        disclosureRow(
                            symbol: "text.bubble",
                            text: "This can include recent messages, system instructions, and text extracted from files, web pages, or images."
                        )
                        disclosureRow(
                            symbol: "network",
                            text: "A network connection is required. Requests do not run entirely on this device."
                        )
                        disclosureRow(
                            symbol: "arrow.triangle.2.circlepath",
                            text: "You can switch back to a downloaded local model at any time."
                        )
                    }

                    Button {
                        onAccept()
                        dismiss()
                    } label: {
                        Text("Agree and Continue")
                            .font(T.sans(15, .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .glassButton(prominent: true)
                    .controlSize(.large)
                    .tint(T.accent)
                }
                .padding(Space.l)
            }
            .background(LiquidPinkBackdrop())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
        }
    }

    private func disclosureRow(symbol: String, text: String) -> some View {
        Label {
            Text(loc.t(text))
                .font(T.sans(13))
                .foregroundStyle(T.ink2)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(T.accent)
        }
    }
}
