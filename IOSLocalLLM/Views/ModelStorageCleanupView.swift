import SwiftUI

// MARK: - Guided model storage cleanup

/// Lets people decide what remains on-device in one pass. Required models are
/// locked on; active models start selected but may be removed because the
/// download center safely resets their role before deleting the files.
struct ModelStorageCleanupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @ObservedObject private var center = ModelDownloadCenter.shared
    @ObservedObject private var loc = LocalizationService.shared
    @State private var items: [ModelStorageCleanupItem] = []
    @State private var keepIDs: Set<String> = []
    @State private var removePartialDownloads = true
    @State private var showRemovalConfirmation = false
    @State private var isCleaning = false
    @State private var didLoad = false

    private var removableItems: [ModelStorageCleanupItem] {
        items.filter { !$0.isRequired && !keepIDs.contains($0.id) }
    }

    private var reclaimableBytes: Int64 {
        removableItems.reduce(0) { $0 + $1.estimatedBytes }
            + (removePartialDownloads ? center.orphanedDownloadBytes : 0)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidPinkBackdrop()
                ScrollView {
                    LazyVStack(spacing: Space.cardGap) {
                        ModelStorageCleanupHeader(
                            installedCount: items.count,
                            selectedCount: keepIDs.count,
                            storageUsed: center.totalStorageUsed
                        )

                        if items.isEmpty {
                            ModelStorageCleanupEmptyState()
                        } else {
                            ModelStorageCleanupSelectionBar(
                                allSelected: items.allSatisfy { keepIDs.contains($0.id) },
                                onSelectAll: selectAll,
                                onKeepActiveOnly: keepActiveAndRequiredOnly
                            )

                            ForEach(items) { item in
                                ModelStorageCleanupRow(
                                    item: item,
                                    isKept: keepIDs.contains(item.id),
                                    onToggle: { toggleKeep(item) }
                                )
                            }
                        }

                        if center.orphanedDownloadBytes > 0 {
                            ModelPartialDownloadCleanupRow(
                                bytes: center.orphanedDownloadBytes,
                                isSelected: removePartialDownloads,
                                onToggle: { removePartialDownloads.toggle() }
                            )
                        }

                        Color.clear.frame(height: 96)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.top, Space.s)
                }
            }
            .navigationTitle(loc.t("Storage Cleanup"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }
                        .disabled(isCleaning)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ModelStorageCleanupActionBar(
                    removalCount: removableItems.count,
                    reclaimableBytes: reclaimableBytes,
                    enabled: !removableItems.isEmpty
                        || (removePartialDownloads && center.orphanedDownloadBytes > 0),
                    isCleaning: isCleaning,
                    onRemove: { showRemovalConfirmation = true }
                )
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .background(.ultraThinMaterial)
            }
            .confirmationDialog(
                loc.t("Remove unselected models?"),
                isPresented: $showRemovalConfirmation,
                titleVisibility: .visible
            ) {
                Button(loc.t("Remove and free \(reclaimableBytes.formattedBytes)"), role: .destructive) {
                    performCleanup()
                }
                Button(loc.t("Cancel"), role: .cancel) {}
            } message: {
                Text(loc.t("Models marked Keep stay on this device. Removed models can be downloaded again later."))
            }
            .onAppear(perform: loadItemsIfNeeded)
        }
    }

    private func loadItemsIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        reloadItems(resetSelection: true)
    }

    private func reloadItems(resetSelection: Bool) {
        center.refreshAllStates()
        let readyModels = center.models.filter(\.isReady)
        items = readyModels
            .map { ModelStorageCleanupItem(model: $0, actualDiskBytes: nil) }
            .sorted(by: ModelStorageCleanupItem.sortOrder)
        if resetSelection {
            keepActiveAndRequiredOnly()
        } else {
            keepIDs = keepIDs.intersection(Set(items.map(\.id)))
        }
        Task { @MainActor in
            let measured = await center.diskBytesByModelID(for: readyModels)
            let refreshedReady = center.models.filter(\.isReady)
            items = refreshedReady
                .map { ModelStorageCleanupItem(model: $0, actualDiskBytes: measured[$0.id]) }
                .sorted(by: ModelStorageCleanupItem.sortOrder)
            if !resetSelection {
                keepIDs = keepIDs.intersection(Set(items.map(\.id)))
            }
        }
    }

    private func selectAll() {
        guard !isCleaning else { return }
        keepIDs = Set(items.map(\.id))
        HapticManager.selection()
    }

    private func keepActiveAndRequiredOnly() {
        guard !isCleaning else { return }
        keepIDs = Set(items.filter { $0.isActive || $0.isRequired }.map(\.id))
        HapticManager.selection()
    }

    private func toggleKeep(_ item: ModelStorageCleanupItem) {
        guard !item.isRequired, !isCleaning else { return }
        if keepIDs.contains(item.id) {
            keepIDs.remove(item.id)
        } else {
            keepIDs.insert(item.id)
        }
        HapticManager.selection()
    }

    private func performCleanup() {
        guard !isCleaning else { return }
        isCleaning = true
        let modelsToRemove: [DownloadableModel] = removableItems.compactMap { item in
            center.models.first(where: { $0.id == item.id })
        }
        let shouldCleanPartials = removePartialDownloads
        Task { @MainActor in
            let result = await center.deleteModelsBatch(
                modelsToRemove,
                cleanupOrphans: shouldCleanPartials
            )
            isCleaning = false
            HapticManager.impact(.medium)
            if result.failures.isEmpty {
                ToastCenter.shared.success(
                    "Storage cleaned",
                    detail: "Freed about \(result.freedBytes.formattedBytes)"
                )
                dismiss()
            } else {
                ToastCenter.shared.error(
                    "Couldn't delete \(result.failures.joined(separator: ", "))",
                    detail: result.freedBytes > 0
                        ? "Freed about \(result.freedBytes.formattedBytes)"
                        : nil
                )
                reloadItems(resetSelection: false)
            }
        }
    }
}

private struct ModelStorageCleanupItem: Identifiable {
    let id: String
    let displayName: String
    let detail: String
    let category: DownloadableModel.Category
    let estimatedBytes: Int64
    let isRequired: Bool
    let isActive: Bool

    @MainActor
    init(model: DownloadableModel, actualDiskBytes: Int64? = nil) {
        id = model.id
        displayName = model.displayName
        let resolvedBytes: Int64
        if let actualDiskBytes, actualDiskBytes > 0 {
            resolvedBytes = actualDiskBytes
        } else {
            resolvedBytes = Self.parseBytes(model.sizeLabel)
        }
        let displaySize = (actualDiskBytes ?? 0) > 0
            ? resolvedBytes.formattedBytes
            : model.sizeLabel
        detail = "\(displaySize) · \(model.sourceRepoID)"
        category = model.category
        estimatedBytes = resolvedBytes
        isRequired = model.isRequired
        isActive = Self.isActive(model)
    }

    static func sortOrder(_ lhs: ModelStorageCleanupItem, _ rhs: ModelStorageCleanupItem) -> Bool {
        if lhs.isRequired != rhs.isRequired { return lhs.isRequired }
        if lhs.isActive != rhs.isActive { return lhs.isActive }
        return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
    }

    @MainActor
    private static func isActive(_ model: DownloadableModel) -> Bool {
        let settings = AppSettings.shared
        let assistant = LocalModelRegistry.unwrapAssistantSelectionID(settings.assistantModelID)
        let voiceAssistant = LocalModelRegistry.unwrapAssistantSelectionID(settings.voiceConversationModelID)
        let vision = LocalModelRegistry.storedVisionSelectionID(settings.cameraVisualModelID)
        let isSharedCuratedPreset = AssistantModelCatalog.model(forID: model.id) != nil
            && AssistantModelCatalog.presets(forRepoID: model.sourceRepoID).count > 1
        let assistantIDs = isSharedCuratedPreset ? Set([model.id]) : Set([model.id, model.sourceRepoID])
        let visionIDs = Set([model.id, model.sourceRepoID])
        if assistantIDs.contains(assistant) || assistantIDs.contains(voiceAssistant) || visionIDs.contains(vision) {
            return true
        }
        if let engine = model.supportedVoiceEngine,
           settings.voiceEngine == engine.rawValue { return true }
        return false
    }

    private static func parseBytes(_ label: String) -> Int64 {
        let normalized = label.lowercased().replacingOccurrences(of: "~", with: "")
        let scanner = Scanner(string: normalized)
        guard let value = scanner.scanDouble() else { return 0 }
        if normalized.contains("gb") { return Int64(value * 1_000_000_000) }
        if normalized.contains("mb") { return Int64(value * 1_000_000) }
        if normalized.contains("kb") { return Int64(value * 1_000) }
        return Int64(value)
    }
}

private struct ModelStorageCleanupHeader: View {
    let installedCount: Int
    let selectedCount: Int
    let storageUsed: Int64

    @Environment(\.koduTheme) private var T
    @ObservedObject private var loc = LocalizationService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            KCaption(text: "KEEP WHAT YOU USE", color: T.accent)
            Text(loc.t("Models are stored separately from the app"))
                .font(T.display(24, .semibold))
                .foregroundColor(T.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(loc.t("Select the models you want to keep. Required and currently active models start selected; everything else can be removed in one step."))
                .font(T.sans(13))
                .foregroundColor(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                Label(loc.t("\(selectedCount) kept"), systemImage: "checkmark.circle.fill")
                Spacer()
                Text(loc.t("\(installedCount) installed · \(storageUsed.formattedBytes)"))
            }
            .font(T.mono(10, .semibold))
            .foregroundColor(T.ink3)
        }
        .padding(Space.m)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
    }
}

private struct ModelStorageCleanupSelectionBar: View {
    let allSelected: Bool
    let onSelectAll: () -> Void
    let onKeepActiveOnly: () -> Void

    @Environment(\.koduTheme) private var T
    @ObservedObject private var loc = LocalizationService.shared

    var body: some View {
        HStack(spacing: Space.s) {
            Text(loc.t("Keep"))
                .font(T.sans(13, .semibold))
                .foregroundColor(T.ink)
            Spacer()
            Button(loc.t("Active only"), action: onKeepActiveOnly)
            Button(loc.t(allSelected ? "All selected" : "Select all"), action: onSelectAll)
                .disabled(allSelected)
        }
        .font(T.sans(12, .semibold))
        .foregroundColor(T.accent)
        .padding(.horizontal, Space.xxs)
    }
}

private struct ModelStorageCleanupRow: View {
    let item: ModelStorageCleanupItem
    let isKept: Bool
    let onToggle: () -> Void

    @Environment(\.koduTheme) private var T
    @ObservedObject private var loc = LocalizationService.shared

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: Space.s) {
                Image(systemName: categoryGlyph)
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundColor(isKept ? T.accent : T.ink3)
                    .frame(width: Size.control, height: Size.control)
                    .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill((isKept ? T.accent : T.ink3).opacity(0.10)))
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.xs) {
                        Text(item.displayName)
                            .font(T.sans(14, .semibold))
                            .foregroundColor(T.ink)
                            .lineLimit(2)
                        if item.isActive {
                            Text(loc.t("ACTIVE"))
                                .font(T.mono(8, .bold))
                                .foregroundColor(T.good)
                        }
                    }
                    Text(item.detail)
                        .font(T.mono(9.5))
                        .foregroundColor(T.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Space.xxs)
                if item.isRequired {
                    Label(loc.t("Required"), systemImage: "lock.fill")
                        .font(T.mono(9, .semibold))
                        .foregroundColor(T.warn)
                } else {
                    Image(systemName: isKept ? "checkmark.circle.fill" : "circle")
                        .font(.system(.title2, weight: .semibold))
                        .foregroundColor(isKept ? T.accent : T.ink3)
                }
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
        }
        .buttonStyle(.plain)
        .disabled(item.isRequired)
        .accessibilityLabel("\(item.displayName), \(loc.t(isKept ? "Keep" : "Remove"))")
    }

    private var categoryGlyph: String {
        switch item.category {
        case .assistant: return "brain"
        case .vlm: return "eye"
        case .voice: return "waveform"
        case .imageGen: return "wand.and.stars"
        }
    }
}

private struct ModelPartialDownloadCleanupRow: View {
    let bytes: Int64
    let isSelected: Bool
    let onToggle: () -> Void

    @Environment(\.koduTheme) private var T
    @ObservedObject private var loc = LocalizationService.shared

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: Space.s) {
                Image(systemName: "arrow.down.circle.dotted")
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundColor(T.warn)
                    .frame(width: Size.control, height: Size.control)
                    .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(T.warn.opacity(0.10)))
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(loc.t("Partial downloads"))
                        .font(T.sans(14, .semibold))
                        .foregroundColor(T.ink)
                    Text(loc.t("Cancelled files and resumable transfer cache · \(bytes.formattedBytes)"))
                        .font(T.mono(9.5))
                        .foregroundColor(T.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(.title2, weight: .semibold))
                    .foregroundColor(isSelected ? T.warn : T.ink3)
            }
            .padding(Space.m)
            .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
        }
        .buttonStyle(.plain)
    }
}

private struct ModelStorageCleanupActionBar: View {
    let removalCount: Int
    let reclaimableBytes: Int64
    let enabled: Bool
    let isCleaning: Bool
    let onRemove: () -> Void

    var body: some View {
        KPrimaryButton(
            label: isCleaning
                ? "Finishing model cleanup…"
                : (removalCount > 0 ? "Remove \(removalCount) models" : "Clear partial downloads"),
            systemImage: isCleaning ? "hourglass" : "trash",
            trailing: reclaimableBytes.formattedBytes,
            action: onRemove,
            disabled: !enabled || isCleaning
        )
    }
}

private struct ModelStorageCleanupEmptyState: View {
    @ObservedObject private var loc = LocalizationService.shared

    var body: some View {
        ContentUnavailableView(
            loc.t("No downloaded models"),
            systemImage: "externaldrive",
            description: Text(loc.t("Downloaded models will appear here when there is storage to manage."))
        )
        .padding(.vertical, Space.xl)
    }
}
