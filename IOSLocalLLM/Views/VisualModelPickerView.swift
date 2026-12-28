import SwiftUI

// MARK: - VisualModelPickerView
// Camera-side picker: choose which vision model the camera tab uses.
//
// Default is built-in Apple Vision OCR. The user can select a compatible
// VLM they've downloaded (Qwen2-VL, SmolVLM, Paligemma, Gemma 3 Vision, etc.).
// Selecting the default restores text recognition.

struct VisualModelPickerView: View {

    @ObservedObject private var center = ModelDownloadCenter.shared
    @ObservedObject private var loc = LocalizationService.shared
    @ObservedObject private var settings = AppSettings.shared
    // NB: deliberately NOT observing MLXVisionService.shared. While the
    // picker is open the live caption auto-loop in the lens behind it
    // keeps ticking vision.state between .ready and .generating, which
    // re-renders the picker every few seconds. Combined with the
    // `.id(downloadTick)` rebuild trick that subtree-tear-down made the
    // sheet feel locked-up — tapping a downloaded VLM row appeared to
    // freeze the whole sheet because SwiftUI was rebuilding it under
    // your finger. We read vision.state lazily from the statusCard
    // instead; if it shows a stale state for a beat, the next render
    // (triggered by selectedID changing or the user dismissing) picks
    // up the fresh value.
    private var vision: MLXVisionService { MLXVisionService.shared }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var selectedID: String
    @State private var fastVLMStatus: FastVLMService.InstallStatus = .notInstalled
    @State private var showComparison = false
    @State private var isApplyingSelection = false
    /// VLM the user tapped to download from the "available" section. When its
    /// download finishes we auto-activate it — the one-tap "download & use"
    /// flow that matches the voice picker.
    @State private var pendingDownloadID: String?

    init() {
        _selectedID = State(initialValue: LocalModelRegistry.storedVisionSelectionID(
            AppSettings.shared.cameraVisualModelID
        ))
    }

    /// VLM-category downloaded models. Deduped by repoID. Uses the stricter
    /// per-backend runnability check (GGUF pair, MLX safetensors+config) on
    /// top of `isReady`, so a half-installed model can't be picked.
    private var downloadedVLMs: [DownloadableModel] {
        var seen = Set<String>()
        return center.models.filter { m in
            guard m.supportsCategory(.vlm) else { return false }
            // The FastVLM entry is required + handled by the default row.
            guard !m.isRequired else { return false }
            guard VisualModelInstallStatus.runStatus(for: m).isReady else { return false }
            return seen.insert(m.sourceRepoID).inserted
        }
    }

    /// True when a previous selection points to an MLX VLM no longer on disk
    /// (deleted in Models tab, reset, etc.). Used to surface a hint at the top
    /// so the user understands why the radio appears parked on FastVLM.
    private var hasStaleMLXSelection: Bool {
        !LocalModelRegistry.isDefaultVisionSelection(selectedID) &&
        !downloadedVLMs.contains(where: { $0.id == selectedID || $0.sourceRepoID == selectedID })
    }

    /// Catalog VLMs not yet on disk — listed so the user can download them
    /// right here instead of bouncing to the Model Center. Excludes the
    /// built-in FastVLM (its own row) and anything already runnable (those
    /// are in `downloadedVLMs`). Needs a downloader to be actionable.
    private var availableVLMs: [DownloadableModel] {
        var seen = Set<String>()
        return center.models.filter { m in
            guard m.supportsCategory(.vlm), !m.isRequired, m.downloader != nil else { return false }
            guard !VisualModelInstallStatus.runStatus(for: m).isReady else { return false }
            return seen.insert(m.sourceRepoID).inserted
        }
        .sorted { ModelReleaseCatalog.isNewer($0.id, than: $1.id) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    if hasStaleMLXSelection { staleSelectionCard }
                    defaultRow
                    if !downloadedVLMs.isEmpty {
                        downloadedSection
                    }
                    if !availableVLMs.isEmpty {
                        availableSection
                    }
                    compareCard
                    browseMoreCard
                    hintCard
                    statusCard
                }
                .padding(.bottom, Space.l)
                // NB: previous shape was `.id(downloadTick)` on this VStack
                // to force a full subtree rebuild when a download finished.
                // That worked but tore the picker apart on every tick —
                // including mid-tap — which felt like the sheet was frozen
                // when a row was selected. center.models is already
                // @Published, so SwiftUI rebuilds the affected rows on its
                // own when a download completes; no manual id-bump needed.
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Close"), systemImage: "xmark") { dismiss() }
                    .foregroundColor(T.ink)
                }
            }
            // Re-poll on-disk state and re-render whenever any HF download
            // finishes — without this the picker stayed empty even after a
            // VLM finished downloading while the sheet was open.
            .onReceive(NotificationCenter.default.publisher(
                for: .hfModelDownloadCompleted)
            ) { _ in
                center.refreshAllStates()
                fastVLMStatus = FastVLMService.installStatus()
                // One-tap "download & use": when the model the user tapped in
                // the available section finishes, activate it automatically.
                if let pending = pendingDownloadID,
                   let m = center.models.first(where: { $0.sourceRepoID == pending }),
                   VisualModelInstallStatus.runStatus(for: m).isReady {
                    pendingDownloadID = nil
                    Task { @MainActor in
                        if await Self.applySelection(pending) { selectedID = pending }
                    }
                }
            }
            .onAppear {
                fastVLMStatus = FastVLMService.installStatus()
            }
            .sheet(isPresented: $showComparison) {
                VisualModelComparisonView()
                    .preferredColorScheme(settings.resolvedColorScheme)
            }
        }
    }

    /// Card-style launcher for the A/B comparison sheet. Lives below the
    /// downloaded section so it sits where the user is after picking;
    /// promoting it to a primary nav slot is overkill for a power-user
    /// feature.
    private var compareCard: some View {
        Button {
            HapticManager.impact(.light)
            showComparison = true
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: "rectangle.split.2x1.fill")
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundColor(T.accent)
                    .frame(width: Size.tile, height: Size.tile)
                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.accentSoft))
                VStack(alignment: .leading, spacing: Space.hair) {
                    Text(loc.t("compare models"))
                        .font(T.mono(12, .semibold))
                        .foregroundColor(T.ink)
                    KMono(text: loc.t("run two VLMs on the same image side by side"),
                          size: 10, color: T.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.forward")
                    .font(.system(.caption2))
                    .foregroundColor(T.ink3)
            }
            .padding(Space.s)
        }
        .buttonStyle(.plain)
        .kGlass(cornerRadius: Radius.inner, fallbackFill: T.surface)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
    }

    // MARK: - Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            KCaption(text: loc.t("CAMERA"))
            KPageTitle(title: loc.t("vision model"), size: 28)
            KMono(text: loc.t("tap a row to switch instantly"),
                  size: 11, color: T.ink3)
                .padding(.top, Space.hair)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xxs)
    }

    private var defaultRow: some View {
        KSection(title: loc.t("default")) {
            Button {
                Task { await applySelectionAndDismiss(LocalModelRegistry.defaultVisionSelectionID) }
            } label: {
                HStack(spacing: Space.s) {
                    radio(selected: LocalModelRegistry.isDefaultVisionSelection(selectedID))
                    Image(systemName: "text.viewfinder")
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(loc.t("Text recognition (OCR)")).font(T.mono(13, .semibold))
                        Text(loc.t("No download. Choose a vision model below for image descriptions."))
                            .font(T.mono(10)).foregroundStyle(T.ink3)
                    }
                    Spacer()
                }
                .padding(Space.m)
            }
            .buttonStyle(.plain)
            .disabled(isApplyingSelection)
        }
    }

    /// Standard badge stack shown under the model name on every row:
    /// format pill, vision-capability pill, RAM estimate, perf history,
    /// and a coloured dot reflecting the MemoryAdvisor verdict. Each
    /// piece collapses when it has nothing to show, so half-installed
    /// rows degrade gracefully.
    @ViewBuilder
    private func badgeRow(
        formatLabel: String,
        ramBytes: Int64,
        verdict: MemoryAdvisor.Verdict,
        tokensPerSecond: Double?
    ) -> some View {
        HStack(spacing: Space.xs) {
            formatPill(text: formatLabel)
            KCapabilityPill(capability: .vision, size: .compact)
            if ramBytes > 0 {
                ramPill(bytes: ramBytes, verdict: verdict)
            }
            if let tps = tokensPerSecond {
                perfPill(tokensPerSecond: tps)
            }
        }
    }

    /// Perf pill — average tokens/sec for this model across recorded
    /// runs. Hidden when there is no history yet (avoids a "0 tok/s"
    /// lie on a fresh download).
    @ViewBuilder
    private func perfPill(tokensPerSecond: Double) -> some View {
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

    /// Neutral pill used to label the inference backend (MLX / GGUF /
    /// Core ML + MLX). Visually parallel to KCapabilityPill but in the
    /// theme's ink color so it doesn't compete with semantic markers.
    @ViewBuilder
    private func formatPill(text: String) -> some View {
        Text(text.uppercased())
            .font(T.mono(8.5, .semibold))
            .tracking(TextScale.capsTracking)
            .foregroundColor(T.ink2)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(
                Capsule().fill(T.ink2.opacity(0.10))
            )
            .overlay(
                Capsule().stroke(T.ink2.opacity(0.28), lineWidth: 0.5)
            )
            .fixedSize(horizontal: true, vertical: false)
    }

    /// RAM estimate pill with a verdict-coloured leading dot (green = fits
    /// comfortably, amber = marginal, red = won't fit on this device).
    @ViewBuilder
    private func ramPill(bytes: Int64, verdict: MemoryAdvisor.Verdict) -> some View {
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

    /// FastVLM verdict — kept as a computed property so callers don't have
    /// to know about the `verdictWithCurrentlyLoaded` MainActor requirement.
    private var fastVLMVerdict: MemoryAdvisor.Verdict {
        MemoryAdvisor.verdictWithCurrentlyLoaded(for: FastVLMService.modelID)
    }

    /// Small inline pill used for install-state badges. Mirrors KActivePill's
    /// look but tinted by whether the state is a warning vs neutral.
    @ViewBuilder
    private func statusBadge(text: String, warning: Bool) -> some View {
        Text(text)
            .font(T.mono(9, .semibold))
            .foregroundColor(warning ? T.bad : T.ink2)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill((warning ? T.bad : T.ink2).opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke((warning ? T.bad : T.ink2).opacity(0.25), lineWidth: 0.5)
            )
    }

    /// Shown when the previously selected MLX VLM is no longer on disk
    /// (e.g. deleted from Models tab). Explains why the picker appears parked
    /// on FastVLM and offers a one-tap clear.
    private var staleSelectionCard: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(loc.t("previous selection unavailable"))
                .font(T.mono(9, .semibold))
                .foregroundColor(T.bad)
            Text(loc.t("The VLM you previously picked was deleted or moved. Pick a model below, or re-download it from the Model Center."))
                .font(T.sans(11))
                .foregroundColor(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
            KMono(text: selectedID, size: 9, color: T.ink3)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.bad.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.bad.opacity(0.4), lineWidth: 1))
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
    }

    /// Footer card pointing users at the Download Center to add more visual
    /// models. Direct deep-link is intentionally avoided here so the sheet
    /// stays single-purpose — it just hints; tap the path in the Models tab.
    private var browseMoreCard: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(loc.t("want more models?"))
                .font(T.mono(9, .semibold))
                .foregroundColor(T.ink3)
            Text(loc.t("Browse Qwen3-VL, Gemma 3 Vision, SmolVLM2 and more in Models → Download Center. The picker updates automatically when a download finishes."))
                .font(T.sans(11))
                .foregroundColor(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .kGlass(cornerRadius: Radius.inner, fallbackFill: T.surface)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
    }

    private var downloadedSection: some View {
        KSection(title: loc.t("downloaded_vlms")) {
            ForEach(Array(downloadedVLMs.enumerated()), id: \.offset) { i, m in
                if i > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                row(for: m)
            }
        }
    }

    // MARK: - Available to download (inline)

    private var availableSection: some View {
        KSection(title: loc.t("available")) {
            ForEach(Array(availableVLMs.enumerated()), id: \.element.id) { i, m in
                if i > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                availableRow(for: m)
            }
        }
    }

    /// A not-yet-downloaded catalog VLM. Tapping starts the download in place
    /// and marks it pending; the `.hfModelDownloadCompleted` handler activates
    /// it when the files land. Mirrors the voice picker's one-tap flow.
    @ViewBuilder
    private func availableRow(for m: DownloadableModel) -> some View {
        let vendor = ModelVendor.infer(from: m.sourceRepoID)
        let ram = VisualModelInstallStatus.ramEstimate(for: m)
        let verdict = VisualModelInstallStatus.memoryVerdict(for: m)
        if let downloader = m.downloader {
            VisualAvailableModelRow(
                model: m,
                downloader: downloader,
                vendor: vendor,
                badgeContent: {
                    badgeRow(
                        formatLabel: VisualModelInstallStatus.formatLabel(for: m),
                        ramBytes: ram,
                        verdict: verdict,
                        tokensPerSecond: nil
                    )
                },
                onStart: {
                    pendingDownloadID = m.sourceRepoID
                    m.start()
                    HapticManager.impact(.medium)
                }
            )
        }
    }

    @ViewBuilder
    private func row(for m: DownloadableModel) -> some View {
        let isSelected = selectedID == m.id || selectedID == m.sourceRepoID
        let vendor = ModelVendor.infer(from: m.sourceRepoID)
        let format = VisualModelInstallStatus.formatLabel(for: m)
        let ram = VisualModelInstallStatus.ramEstimate(for: m)
        let verdict = VisualModelInstallStatus.memoryVerdict(for: m)
        Button {
            Task { await applySelectionAndDismiss(m.sourceRepoID) }
        } label: {
            HStack(alignment: .top, spacing: Space.s) {
                radio(selected: isSelected).padding(.top, Space.hair)
                KVendorThumb(vendor: vendor, size: .row)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                        // KModelName: soft-break + scale + 2-line wrap.
                        // VLM names tend to be the longest in the catalog
                        // (e.g. "ggml-org/SmolVLM2-500M-Video-Instruct-GGUF")
                        // so this picker was the worst offender for clipped
                        // suffixes before the upgrade.
                        KModelName(m.displayName,
                                   font: T.mono(13, .semibold),
                                   color: T.ink)
                        if m.isDFlash2 {
                            KDFlash2Pill()
                        }
                        if isSelected {
                            KActivePill(text: loc.t("active"))
                        }
                    }
                    badgeRow(
                        formatLabel: format,
                        ramBytes: ram,
                        verdict: verdict,
                        tokensPerSecond: VisualModelInstallStatus.avgTokensPerSecond(for: m)
                    )
                    KMono(text: m.sourceRepoID, size: 9, color: T.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if case .wontFit(let warning) = verdict {
                        KMono(text: warning, size: 9, color: T.bad)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if case .marginal(let warning) = verdict {
                        KMono(text: warning, size: 9, color: Color(red: 0.961, green: 0.486, blue: 0.149))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
        }
        .buttonStyle(.plain)
        .disabled(isApplyingSelection)
    }

    @ViewBuilder
    private func radio(selected: Bool) -> some View {
        ZStack {
            Circle()
                .stroke(selected ? T.accent : T.rule2, lineWidth: 1.5)
                .frame(width: Size.glyph, height: Size.glyph)
            if selected {
                Circle().fill(T.accent).frame(width: 9, height: 9)
            }
        }
    }

    // MARK: - Hint + status

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(loc.t("tip"))
                .font(T.mono(9, .semibold))
                .foregroundColor(T.ink3)
            Text(loc.t("Apple Vision OCR recognizes text without a download. Choose a compatible vision model for image descriptions if your device has enough memory."))
                .font(T.sans(11))
                .foregroundColor(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Text(loc.t("Download more VLMs in the Download Center → browse visual models."))
                .font(T.sans(11))
                .foregroundColor(T.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .kGlass(cornerRadius: Radius.inner, fallbackFill: T.surface)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
    }

    @ViewBuilder
    private var statusCard: some View {
        switch vision.state {
        case .loading(let msg):
            HStack(spacing: Space.s) {
                ProgressView().tint(T.accent).scaleEffect(0.7)
                Text(msg).font(T.mono(11)).foregroundColor(T.ink2)
            }
            .padding(Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.accentSoft))
            .padding(.horizontal, Space.m)
            .padding(.top, Space.s)
        case .failed(let msg):
            Text(msg)
                .font(T.mono(11))
                .foregroundColor(T.bad)
                .padding(Space.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.bad.opacity(0.10)))
                .padding(.horizontal, Space.m)
                .padding(.top, Space.s)
        default:
            EmptyView()
        }
    }

    // MARK: - Apply

    private func applySelectionAndDismiss(_ id: String) async {
        guard !isApplyingSelection else { return }
        isApplyingSelection = true
        selectedID = id
        HapticManager.impact(.light)
        let didApply = await Self.applySelection(id)
        isApplyingSelection = false
        if didApply {
            dismiss()
        } else {
            selectedID = LocalModelRegistry.storedVisionSelectionID(
                AppSettings.shared.cameraVisualModelID
            )
        }
    }

    /// Commit a camera-VLM selection. Shared with the lens top-bar menu
    /// in `CameraRootView` so picking from the menu and picking from this
    /// sheet have identical side-effects: AppSettings is updated, the
    /// non-matching backend is unloaded to free RAM, and the chosen
    /// backend is pre-warmed via its own `switchTo`. The picker rows and
    /// the lens top-strip menu both funnel through here so activation stays
    /// consistent no matter where the user switches models.
    @MainActor
    @discardableResult
    static func applySelection(_ selectedID: String) async -> Bool {
        let vision = MLXVisionService.shared
        if LocalModelRegistry.isDefaultVisionSelection(selectedID) {
            // Apple Vision OCR needs no downloaded research weights.
            vision.unload()
            LlamaCppVLMService.shared.unload()
            LocalModelRegistry.setVisionSelection(selectedID)
            AppSettings.shared.hasPickedCameraVisualModel = true
            ToastCenter.shared.info("Text recognition is now active")
            return true
        } else {
            // Hot-swap to a downloaded VLM. Two checks guard the path:
            //   1. The model must still be in the catalog AND pass the
            //      stricter `runStatus` gate (covers GGUF half-pairs and
            //      mid-sheet deletes that the simple `isReady` flag misses).
            //   2. We pre-warm the CORRECT backend service. AnalysisService
            //      routes GGUF repoIDs to LlamaCppVLMService at analysis
            //      time, but pre-warming the wrong one (MLX for a GGUF
            //      repo) would just churn — and worse, leave a confused
            //      "loading…" state on screen until the user re-triggers.
            let center = ModelDownloadCenter.shared
            guard let model = center.models.first(where: {
                $0.id == selectedID || $0.sourceRepoID == selectedID
            }),
                  VisualModelInstallStatus.runStatus(for: model).isReady else {
                ToastCenter.shared.error(
                    "Model not installed",
                    detail: "Download \(selectedID) in the Model Center before using it."
                )
                return false
            }
            switch VisualModelInstallStatus.backend(for: model) {
            case .gguf:
                // GGUF VLMs run through llama.cpp + mtmd. Drop any MLX
                // residency so the GPU isn't holding two pipelines at once.
                vision.unload()
                await LlamaCppVLMService.shared.switchTo(repoID: selectedID)
                if case .ready = LlamaCppVLMService.shared.state,
                   LlamaCppVLMService.shared.activeRepoID == selectedID {
                    LocalModelRegistry.setVisionSelection(selectedID)
                    AppSettings.shared.hasPickedCameraVisualModel = true
                    ToastCenter.shared.info("Switched to \(model.displayName)")
                    return true
                }
                return false
            case .mlx:
                let required = LensInferenceLoop.requiredVisionLoadBytes(repoID: selectedID)
                let available = UInt64(max(0, MemoryAdvisor.availableMemoryForModel))
                guard LensInferenceLoop.canSafelyLoadVision(
                    repoID: selectedID,
                    availableBytes: available
                ) else {
                    Diagnostics.shared.notice(
                        "Lens rejected · \(selectedID) · required=\(Int64(required).formattedBytes) · available=\(Int64(available).formattedBytes) · text-only model cannot serve as Lens",
                        category: "lens"
                    )
                    // Revert to the currently valid Lens selection. Never
                    // retain a text-only model (Bonsai-27B) as the Lens
                    // preference — it was rejected by VLM preflight and
                    // must not appear as the active vision model.
                    // settings.cameraVisualModelID already holds the correct
                    // safe value (setVisionSelection was never called for the
                    // rejected model); the picker UI will re-read it.
                    ToastCenter.shared.info(
                        "Keep this model in Assistant",
                        detail: "Its text runtime fits, but image analysis needs more memory. Lens will keep using the current smaller visual model."
                    )
                    return false
                }
                // Drop any GGUF residency to free RAM before MLX takes
                // over. switchTo() short-circuits when already loaded.
                LlamaCppVLMService.shared.unload()
                // Selecting the same repository in both pickers does not prove
                // the runtime is shared. Lens must drain any independently
                // owned Assistant text container before loading vision.
                await vision.switchTo(repoID: selectedID)
                if case .ready = vision.state, vision.activeRepoID == selectedID {
                    LocalModelRegistry.setVisionSelection(selectedID)
                    AppSettings.shared.hasPickedCameraVisualModel = true
                    ToastCenter.shared.info("Switched to \(model.displayName)")
                    return true
                }
                return false
            case .fastVLM:
                // FastVLM is the "default" row; selectedID-non-empty
                // should never resolve to it, but be tolerant in case
                // catalog wiring changes.
                vision.unload()
                LlamaCppVLMService.shared.unload()
                LocalModelRegistry.setVisionSelection(selectedID)
                AppSettings.shared.hasPickedCameraVisualModel = true
                return true
            }
        }
    }
}

/// Child row observing `HFModelDownloadManager` directly so download progress
/// ticks live in the Vision picker (`ModelDownloadCenter` only forwards `$state`).
private struct VisualAvailableModelRow<BadgeContent: View>: View {
    let model: DownloadableModel
    @ObservedObject var downloader: HFModelDownloadManager
    let vendor: ModelVendor
    @ViewBuilder let badgeContent: () -> BadgeContent
    let onStart: () -> Void

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T

    private var isDownloading: Bool {
        downloader.state == .downloading || downloader.state == .enumerating
    }

    var body: some View {
        Button {
            guard !isDownloading else { return }
            onStart()
        } label: {
            HStack(alignment: .top, spacing: Space.s) {
                Image(systemName: isDownloading ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .font(.system(.callout))
                    .foregroundColor(T.accent)
                    .frame(width: Size.glyph, height: Size.glyph)
                    .padding(.top, Space.hair)
                KVendorThumb(vendor: vendor, size: .row)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(alignment: .center, spacing: Space.xs) {
                        KModelName(model.displayName,
                                   font: T.mono(13, .semibold),
                                   color: T.ink)
                        if model.isDFlash2 {
                            KDFlash2Pill()
                        }
                    }
                    badgeContent()
                    KMono(text: model.sourceRepoID, size: 9, color: T.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isDownloading {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            if downloader.state == .enumerating || downloader.totalBytes <= 0 {
                                ProgressView()
                                    .tint(T.accent)
                                    .progressViewStyle(.linear)
                            } else {
                                ProgressView(value: downloader.progress)
                                    .tint(T.accent)
                                    .progressViewStyle(.linear)
                            }
                            KMono(
                                text: downloader.state == .enumerating
                                    ? loc.t("preparing…")
                                    : "\(loc.t("downloading")) \(Int(downloader.progress * 100))%",
                                size: 10,
                                color: T.ink2
                            )
                        }
                    } else if downloader.isPaused {
                        KMono(text: "\(loc.t("Paused")) · \(Int(downloader.progress * 100))%",
                              size: 10, color: T.accent)
                    } else {
                        KMono(text: "\(model.sizeLabel) · \(loc.t("tap to download & use"))",
                              size: 10, color: T.accent)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDownloading)
    }
}
