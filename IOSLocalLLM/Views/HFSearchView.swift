import SwiftUI

// MARK: - HFSearchView
// Live search of Hugging Face for downloadable models.
// Results can be downloaded into the app's Documents folder via HFModelDownloadManager.

struct HFSearchView: View {
    @ObservedObject private var loc = LocalizationService.shared
    @ObservedObject private var settings = AppSettings.shared

    @StateObject private var search: HFSearchService
    private let estimateSizes: Bool
    @State private var query: String
    @State private var filter: HFSearchService.Filter
    @State private var debounceTask: Task<Void, Never>?
    @State private var showingHFTokenSheet = false
    /// When true, hide HF results that OnDeviceCompatibility marks as
    /// `.blocked`. On by default — users almost never want to see GGUF or
    /// 70B PyTorch repos in a list filtered to "what I can actually run".
    @State private var showOnlyCompatible: Bool = true

    /// Lets callers pre-seed a category-specific landing page. The download
    /// manager uses this so "browse visual models" and "browse audio models"
    /// open the search already scoped to VLM / TTS / ASR respectively.
    init(initialFilter: HFSearchService.Filter = .mlx, initialQuery: String = "",
         service: HFSearchService? = nil, estimateSizes: Bool = true) {
        _search = StateObject(wrappedValue: service ?? HFSearchService())
        self.estimateSizes = estimateSizes
        _filter = State(initialValue: initialFilter)
        _query  = State(initialValue: initialQuery)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    var body: some View {
        NavigationStack {
            ScrollView {
              VStack(spacing: 0) {
                filterBar
                Rectangle().fill(T.rule).frame(height: 1)
                resultsList
              }
            }
            .refreshable { await search.search(query: query, filter: filter) }
            .background(LiquidPinkBackdrop())
            .navigationTitle("Find Models".tr)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done".tr, systemImage: "checkmark") { dismiss() }
                        .foregroundColor(T.ink)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: loc.t("search models (qwen, llama, kokoro…)"))
            .sheet(isPresented: $showingHFTokenSheet, onDismiss: {
                if HFTokenStore.shared.hasToken && search.lastErrorKind == .authRequired {
                    scheduleSearch()
                }
            }) {
                HFTokenSheet()
                    .preferredColorScheme(settings.resolvedColorScheme)
            }
            .onDisappear { debounceTask?.cancel() }
            .onChange(of: query) { _, _ in scheduleSearch() }
            .onChange(of: filter) { _, _ in scheduleSearch() }
            // Fire on appear when either a query is already set OR the user
            // arrived via a category landing (e.g. browse VLM models) so the
            // list isn't empty until they type something.
            .onAppear {
                if results.isEmpty && (!query.isEmpty || !filter.hfFilters.isEmpty) {
                    scheduleSearch()
                }
            }
        }
    }

    private var results: [HFModelSummary] {
        guard showOnlyCompatible else { return search.results }
        return search.results.filter { m in
            if case .blocked = OnDeviceCompatibility.verdict(for: m) { return false }
            return true
        }
    }

    // MARK: - Filter bar

    private var filterBar: some View {
        VStack(spacing: Space.s) {
            HStack {
                Menu {
                    ForEach(HFSearchService.Filter.allCases) { f in
                        Button {
                            filter = f
                            HapticManager.impact(.light)
                        } label: {
                            if filter == f {
                                Label(f.rawValue, systemImage: "checkmark")
                            } else {
                                Text(f.rawValue)
                            }
                        }
                    }
                } label: {
                    Label(filter.rawValue, systemImage: "line.3.horizontal.decrease")
                        .font(T.sans(14, .medium))
                        .foregroundColor(T.ink)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.s)
                        .frame(minHeight: 44)
                        .kGlassCapsule(fallbackFill: T.surface, fallbackStroke: T.glassBorder)
                }

                Spacer()

                // Show "N of M" when the compatibility filter is hiding some,
                // so filtered-out results aren't silently uncounted.
                Text(results.count == search.results.count
                     ? "\(results.count) \((results.count == 1 ? "model" : "models").tr)"
                     : "\(results.count) / \(search.results.count)")
                    .font(T.sans(12))
                    .foregroundColor(T.ink3)
            }

            Toggle(isOn: $showOnlyCompatible) {
                VStack(alignment: .leading, spacing: Space.hair) {
                    Text("Fits this device".tr)
                        .font(T.sans(14, .medium))
                        .foregroundColor(T.ink)
                    Text("Hide models that cannot run on this device".tr)
                        .font(T.sans(11))
                        .foregroundColor(T.ink3)
                }
            }
            .toggleStyle(.switch)
            .tint(T.accent)
            .onChange(of: showOnlyCompatible) { _, _ in
                HapticManager.impact(.light)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    // MARK: - Results list

    @ViewBuilder
    private var resultsList: some View {
        if search.isSearching && results.isEmpty {
            // Skeleton rows for native-feeling loading
            Group {
                LazyVStack(spacing: Space.s) {
                    ForEach(0..<5, id: \.self) { _ in
                        SearchRowSkeleton()
                    }
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }
        } else if let err = search.lastError {
            VStack(spacing: Space.s) {
                Image(systemName: search.lastErrorKind == .authRequired ? "key.fill" : "wifi.exclamationmark")
                    .font(.system(.title))
                    .foregroundColor(T.ink3)
                KMono(text: LocalizedStringKey(loc.t("search failed")), size: 12, color: T.ink2)
                HStack(spacing: Space.s) {
                    if search.lastErrorKind == .authRequired {
                        Button(loc.t("Set Token")) { showingHFTokenSheet = true }
                            .glassButton(prominent: true)
                    }
                    Button(loc.t("Retry")) { scheduleSearch() }
                        .glassButton()
                }
                Text(err)
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Space.l)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && filter == .all {
            promotedSuggestions
        } else if results.isEmpty {
            VStack(spacing: Space.s) {
                Image(systemName: "magnifyingglass")
                    .font(.system(.title))
                    .foregroundColor(T.ink3)
                KMono(text: LocalizedStringKey(loc.t("no matches")), size: 12, color: T.ink2)
                KMono(text: LocalizedStringKey(loc.t("try a different query or filter.")), size: 10, color: T.ink3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Group {
                LazyVStack(spacing: Space.s) {
                    ForEach(results) { model in
                        HFSearchRow(
                            model: model,
                            estimateSize: estimateSizes,
                            sizeFetcher: { await search.estimatedSize(for: $0) }
                        )
                    }
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
            }

        }
    }

    // MARK: - Promoted suggestions when no query

    private var promotedSuggestions: some View {
        Group {
            VStack(alignment: .leading, spacing: Space.s) {
                KCaption(text: "Suggestions")
                    .padding(.horizontal, Space.m)
                    .padding(.top, Space.s)

                VStack(spacing: 0) {
                    ForEach(Array(curated.enumerated()), id: \.offset) { i, q in
                        if i > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                        Button {
                            query = q
                            HapticManager.impact(.light)
                        } label: {
                            HStack(spacing: Space.s) {
                                Image(systemName: "sparkle.magnifyingglass")
                                    .font(.system(.caption, weight: .medium))
                                    .foregroundColor(T.accent)
                                Text(q)
                                    .font(T.sans(14))
                                    .foregroundColor(T.ink)
                                Spacer()
                                Image(systemName: "arrow.up.left")
                                    .font(.system(.caption2))
                                    .foregroundColor(T.ink3)
                            }
                            .padding(.horizontal, Space.m)
                            .padding(.vertical, Space.s)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.glassBorder)
                .padding(.horizontal, Space.m)

                infoBox
                    .padding(.horizontal, Space.m)
                    .padding(.top, Space.s)
            }
            .padding(.bottom, Space.m)
        }
    }

    private let curated: [String] = [
        "mlx-community qwen", "mlx-community llama", "mlx-community mistral",
        "mlx-community gemma", "mlx-community phi", "kokoro tts",
        "whisper coreml"
    ]

    private var infoBox: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Image(systemName: "iphone.gen3")
                    .font(.system(.footnote, weight: .medium))
                    .foregroundColor(T.good)
                Text(loc.t("Built for on-device use"))
                    .font(T.sans(13, .semibold))
                    .foregroundColor(T.ink)
            }
            Text(loc.t("Results filtered to on-device runtimes by default — MLX, Core ML, and supported GGUF vision repos. Files are stored privately in the app's Documents folder."))
                .font(T.sans(11))
                .foregroundColor(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.m)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.glassBorder)
    }

    // MARK: - Debounced search

    private func scheduleSearch() {
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)   // 350 ms
            if Task.isCancelled { return }
            await search.search(query: query, filter: filter)
        }
    }
}

// MARK: - HFSearchRow

struct HFSearchRow: View {
    @ObservedObject private var loc = LocalizationService.shared
    @ObservedObject private var settings = AppSettings.shared
    let model: HFModelSummary
    private let estimateSize: Bool
    private let sizeFetcher: ((String) async -> Int64?)?

    @State private var isExpanded = false
    @State private var estimatedSize: Int64? = nil
    @State private var didFetchSize = false

    @StateObject private var downloader: HFModelDownloadManager
    @State private var didStartDownload = false
    @State private var showPreflight = false
    @State private var confirmingCancel = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.koduTheme) private var T

    init(
        model: HFModelSummary,
        estimateSize: Bool = true,
        sizeFetcher: ((String) async -> Int64?)? = nil
    ) {
        self.estimateSize = estimateSize
        self.sizeFetcher = sizeFetcher
        self.model = model
        // Reuse an existing catalog-registered downloader when possible so
        // search and download-center views share the same progress state.
        if let existing = ModelDownloadCenter.shared.existingDownloader(forRepoID: model.id) {
            self._downloader = StateObject(wrappedValue: existing)
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dest = docs.appendingPathComponent("HFModels", isDirectory: true)
                .appendingPathComponent(model.id.replacingOccurrences(of: "/", with: "_"))
            self._downloader = StateObject(wrappedValue:
                HFModelDownloadManager(repoID: model.id, destination: dest))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            let headerLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.s))
                : AnyLayout(HStackLayout(alignment: .top, spacing: Space.s))
            headerLayout {
                Image(systemName: pipelineIcon)
                    .foregroundColor(T.accent)
                    .font(.system(.body, weight: .semibold))
                    .frame(width: Size.control, height: Size.control)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .fill(T.accentSoft)
                    )

                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(model.modelName)
                        .font(T.display(16, .semibold))
                        .foregroundStyle(T.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(model.author)
                        .font(T.sans(11))
                        .foregroundColor(T.ink3)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: Space.hair) {
                    HStack(spacing: Space.xs) {
                        HStack(spacing: Space.hair) {
                            Image(systemName: "arrow.down")
                                .font(.system(.caption2))
                            Text(model.downloads.compactCount)
                                .font(T.mono(9))
                        }
                        HStack(spacing: Space.hair) {
                            Image(systemName: "heart")
                                .font(.system(.caption2))
                            Text(model.likes.compactCount)
                                .font(T.mono(9))
                        }
                    }
                    .foregroundColor(T.ink3)
                    if let size = estimatedSize {
                        Text(size.formattedBytes)
                            .font(T.sans(11, .medium))
                            .foregroundColor(T.ink2)
                    }
                }
            }

            compatibilityBadge

            if !chipTags.isEmpty {
                KFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(chipTags, id: \.self) { tag in
                        Text(tag)
                            .font(T.sans(11, .medium))
                            .foregroundColor(tagColor(tag).contentColor)
                            .padding(.horizontal, Space.s)
                            .padding(.vertical, Space.xxs)
                            .background(Capsule().fill(tagColor(tag).background))
                            .overlay(Capsule()
                                .stroke(tagColor(tag).contentColor.opacity(0.22), lineWidth: 0.5))
                    }
                }
            }

            Rectangle().fill(T.rule).frame(height: 1)

            let actionsLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.s))
                : AnyLayout(HStackLayout(spacing: Space.s))
            actionsLayout {
                downloadButton

                Spacer()

                if let url = model.hfURL {
                    Link(destination: url) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(.caption, weight: .medium))
                            .foregroundColor(T.ink2)
                            .frame(width: Size.control, height: Size.control)
                            .background(Circle().fill(T.surface2))
                    }
                    .accessibilityLabel(loc.t("Open model on Hugging Face"))
                    .accessibilityValue(model.modelName)
                }

                Button {
                    isExpanded.toggle()
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(T.ink2)
                        .frame(width: Size.control, height: Size.control)
                        .background(Circle().fill(T.surface2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc.t(isExpanded ? "Hide model details" : "Show model details"))
                .accessibilityValue(model.modelName)
            }

            if case .failed(let message) = downloader.state, !message.isEmpty {
                Text(message.tr)
                    .font(T.sans(11))
                    .foregroundColor(T.bad)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isExpanded { expandedDetail }
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.glassBorder)
        .sheet(isPresented: $showPreflight) {
            installationPreflight
                .preferredColorScheme(settings.resolvedColorScheme)
        }
        .alert(loc.t("Are you sure?"), isPresented: $confirmingCancel) {
            Button(loc.t("Cancel"), role: .cancel) {}
            Button(loc.t("Delete"), role: .destructive) {
                cancelAndRemoveDownload()
            }
        } message: {
            Text(loc.t("This frees up disk space. The model can be downloaded again later."))
        }
        .task {
            if estimateSize && !didFetchSize {
                didFetchSize = true
                if let sizeFetcher {
                    estimatedSize = await sizeFetcher(model.id)
                } else {
                    estimatedSize = await HFSearchService.estimatedSize(for: model.id)
                }
            }
        }
    }

    private func cancelAndRemoveDownload() {
        if let catalogModel = ModelDownloadCenter.shared.models.first(where: {
            $0.id == model.id || $0.sourceRepoID == model.id
        }) {
            ModelDownloadCenter.shared.handleDeletion(of: catalogModel)
        } else {
            downloader.cancel()
            Task { try? await downloader.delete() }
        }
    }

    private func beginDownload() {
                downloader.start()
                didStartDownload = true
                // Register in the catalog so the user can find it later
                ModelDownloadCenter.shared.registerCustom(
                    repoID: model.id,
                    displayName: model.modelName,
                    subtitle: model.id,
                    category: categoryGuess,
                    sizeLabel: estimatedSize?.formattedBytes ?? "?",
                    docURL: model.hfURL?.absoluteString,
                    downloader: downloader
                )
                HapticManager.impact(.medium)
    }

    private var installationPreflight: some View {
        NavigationStack {
            Form {
                Section(model.modelName) {
                    Text(model.id)
                    LabeledContent("Format".tr, value: chipTags.first ?? "Check repository".tr)
                    LabeledContent("Estimated download".tr, value: estimatedSize?.formattedBytes ?? "Unknown".tr)
                    LabeledContent("Available storage".tr, value: HFModelDownloadManager.freeDiskBytes()?.formattedBytes ?? "Unknown".tr)
                    if let params = OnDeviceCompatibility.paramCount(repoID: model.id) {
                        LabeledContent("Estimated memory".tr, value: OnDeviceCompatibility.estimatedFootprint(
                            params: params, tags: model.tags, repoID: model.id).formattedBytes)
                    } else {
                        LabeledContent("Estimated memory".tr, value: "Unknown".tr)
                    }
                    Text("Size is a repository estimate and may include multiple variants. Runtime memory also depends on context length and other active features.".tr)
                }
                Section("Device compatibility".tr) { compatibilityBadge(showDetail: true) }
                Section("License".tr) {
                    Text(model.licenseTag ?? "No license tag supplied. Review the repository's license before downloading.".tr)
                    if let url = model.hfURL { Link("Review model and license".tr, destination: url) }
                }
                Section {
                    Button("Download model".tr) { showPreflight = false; beginDownload() }
                    Text("Downloads use your network. Installation does not change the active model; choose it in Models once it is ready.".tr)
                }
            }
            .navigationTitle("Before downloading".tr)
            .accessibilityIdentifier("model.downloadPreflight")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel".tr, systemImage: "xmark") { showPreflight = false } } }
        }
    }

    // MARK: - Sub-views

    /// Compatibility verdict — the workspace-card strip used by the app's
    /// other hint banners: neutral surface + hairline rule, a small
    /// semantically tinted icon tile, and ink copy. The caution reads from
    /// the icon tile alone; a full-width tinted wash (the old peach slab)
    /// read as an alien element against the monochrome glass cards and
    /// format chips.
    @ViewBuilder
    private var compatibilityBadge: some View {
        compatibilityBadge(showDetail: isExpanded)
    }

    @ViewBuilder
    private func compatibilityBadge(showDetail: Bool) -> some View {
        let verdict = OnDeviceCompatibility.verdict(for: model)
        // The runtime/quant ("MLX 4-bit") is already shown as a chip below the
        // row, so the verdict strip states only the verdict — no duplication.
        switch verdict {
        case .runnable(let notes):
            verdictStrip(symbol: "checkmark.circle.fill",
                         text: DeviceCopy.runsOnDevice,
                         detail: notes, color: T.good, showDetail: showDetail)
        case .marginal(let notes):
            // Memory marginals start with "Tight fit (…)" from the RAM gate;
            // unsupported-architecture marginals ("Pipeline matches … but
            // architecture not in our supported list") are not a memory
            // verdict, so they must not inherit the "tight fit" copy.
            let label = notes.lowercased().hasPrefix("tight fit")
                ? "tight fit"
                : "may not load"
            verdictStrip(symbol: "exclamationmark.triangle.fill",
                         text: label,
                         detail: notes, color: T.warn, showDetail: showDetail)
        case .blocked(let reason):
            verdictStrip(symbol: "xmark.octagon.fill",
                         text: DeviceCopy.wontRunOnDevice,
                         detail: reason, color: T.bad, showDetail: showDetail)
        }
    }

    @ViewBuilder
    private func verdictStrip(symbol: String, text: String, detail: String,
                              color: Color, showDetail: Bool) -> some View {
        HStack(alignment: .center, spacing: Space.s) {
            Image(systemName: symbol)
                .font(.system(.footnote, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: Size.tile, height: Size.tile)
                .background(
                    RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                        .fill(color.opacity(0.10))
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Space.hair) {
                Text(text.tr)
                    .font(T.sans(12.5, .semibold))
                    .foregroundStyle(T.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if showDetail {
                    Text(detail.tr)
                        .font(T.sans(11.5))
                        .foregroundStyle(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .fill(T.surface))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(T.rule, lineWidth: AppStroke.hairline))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.tr)
        .accessibilityHint(detail.tr)
        .accessibilityIdentifier("model.compatibility.\(model.id)")
    }

    @ViewBuilder
    private var downloadButton: some View {
        let state: HFModelDownloadManager.DownloadState = downloader.state
        let verdict = OnDeviceCompatibility.verdict(for: model)
        let isBlocked: Bool = { if case .blocked = verdict { return true } else { return false } }()
        if categoryGuess == .imageGen {
            // Diffusion models can only be installed from the curated Images
            // tab — surface that here instead of a (broken) generic download.
            HStack(spacing: Space.xxs) {
                Image(systemName: "wand.and.stars")
                    .font(.system(.caption, weight: .semibold))
                Text(loc.t("Images tab"))
                    .font(T.sans(13, .semibold))
            }
            .foregroundColor(T.accent2)
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
                .frame(minHeight: 44)
            .background(Capsule().fill(T.accent2.opacity(0.12)))
        } else {
        switch state {
        case .idle, .failed:
            if state == .idle && downloader.isPaused {
                HStack(spacing: Space.xs) {
                    Button {
                        downloader.start()
                        HapticManager.impact(.medium)
                    } label: {
                        Text(loc.t("Resume"))
                            .font(T.sans(13, .semibold))
                    }
                    .glassButton(prominent: true)
                    Button {
                        confirmingCancel = true
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(.caption2, weight: .bold))
                            .foregroundColor(T.warn)
                            .frame(width: Size.control, height: Size.control)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(loc.t("Cancel download"))
                    .accessibilityValue(model.modelName)
                }
            } else {
                let isFailed: Bool = { if case .failed = state { return true } else { return false } }()
                Button {
                    showPreflight = true
                } label: {
                    HStack(spacing: Space.xxs) {
                        Image(systemName: isFailed ? "arrow.clockwise" : "arrow.down")
                            .font(.system(.caption, weight: .semibold))
                        Text((isFailed ? "retry" : (isBlocked ? "incompatible" : "download")).tr)
                            .font(T.sans(13, .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .glassButton(prominent: true)
                .accessibilityIdentifier("model.download.\(model.id)")
                .disabled(isBlocked)
                .opacity(isBlocked ? 0.6 : 1)
            }
        case .enumerating:
            HStack(spacing: Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.system(.caption2))
                Text(loc.t("checking…"))
                    .font(T.mono(10))
                Button {
                    confirmingCancel = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(.caption2, weight: .bold))
                        .foregroundColor(T.warn)
                        .frame(width: Size.control, height: Size.control)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc.t("Cancel download"))
                .accessibilityValue(model.modelName)
            }
            .foregroundColor(T.ink3)
        case .downloading:
            HStack(spacing: Space.xs) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(T.surface2).frame(height: 2)
                        Rectangle().fill(T.accent)
                            .frame(width: geo.size.width * downloader.progress, height: 2)
                    }
                }
                .frame(width: 80, height: 2)
                KMono(text: String(format: "%.0f%%", downloader.progress * 100),
                       size: 10, weight: .semibold, color: T.accent)
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.18), value: downloader.progress)
                Button {
                    downloader.pause()
                    HapticManager.impact(.light)
                } label: {
                    Image(systemName: "pause.fill")
                        .font(.system(.caption2, weight: .bold))
                        .foregroundColor(T.ink2)
                        .frame(width: Size.control, height: Size.control)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc.t("Pause"))
                .accessibilityValue(model.modelName)
                Button { confirmingCancel = true } label: {
                    Image(systemName: "xmark")
                        .font(.system(.caption2, weight: .bold))
                        .foregroundColor(T.warn)
                        .frame(width: Size.control, height: Size.control)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc.t("Cancel download"))
                .accessibilityValue(model.modelName)
            }
        case .ready:
            KStatusBadge(glyph: .ready, label: "downloaded", color: T.good)
        }
        }
    }

    private var expandedDetail: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Rectangle().fill(T.rule).frame(height: 1)
                .padding(.vertical, Space.xxs)

            if let license = model.licenseTag {
                KMono(text: LocalizedStringKey(loc.t("license · \(license)")), size: 10, color: T.ink2)
            }
            if let ts = model.lastModified {
                let formattedDate = ts.formatted(date: .abbreviated, time: .omitted)
                KMono(text: LocalizedStringKey(loc.t("updated · \(formattedDate)")),
                       size: 10, color: T.ink2)
            }
            // (Compatibility is stated authoritatively by the always-visible
            // verdict pill above — the old expanded dot used a weaker heuristic
            // that could contradict it, so it's been removed.)
            KMono(text: "→ HFModels/\(model.id.replacingOccurrences(of: "/", with: "_"))",
                   size: 9, color: T.ink3)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .padding(.top, Space.hair)
    }

    // MARK: - Helpers

    private var categoryGuess: DownloadableModel.Category {
        LocalModelRegistry.category(for: model)
    }

    private var pipelineIcon: String {
        switch model.pipelineTag {
        case "text-generation":          return "text.bubble"
        case "image-text-to-text":       return "eye.and.bubble"
        case "text-to-speech":           return "speaker.wave.2"
        case "automatic-speech-recognition": return "mic"
        case "image-classification":     return "photo"
        default:                         return "cube"
        }
    }

    /// A compact selection of the most useful tags for display.
    private var chipTags: [String] {
        var picked: [String] = []
        if model.isMLX    { picked.append("MLX") }
        if model.isCoreML { picked.append("Core ML") }
        if model.isGGUF   { picked.append("GGUF") }
        if let l = model.licenseTag { picked.append(l) }
        if let p = model.pipelineTag {
            picked.append(p.replacingOccurrences(of: "-", with: " "))
        }
        return Array(picked.prefix(5))
    }

    private struct TagStyle { let background: Color; let contentColor: Color }
    private func tagColor(_ tag: String) -> TagStyle {
        switch tag.lowercased() {
        case "mlx":     return TagStyle(background: T.accent.opacity(0.10), contentColor: T.accent)
        case "core ml": return TagStyle(background: T.good.opacity(0.10),   contentColor: T.good)
        // GGUF is a supported runtime (llama.cpp), not a warning — the old
        // amber chip painted the format tag the same brown as a memory risk.
        case "gguf":    return TagStyle(background: T.accent.opacity(0.10), contentColor: T.accent)
        default:        return TagStyle(background: T.surface2,             contentColor: T.ink2)
        }
    }
}

// MARK: - SearchRowSkeleton
// Studio-styled skeleton row with a soft pulse while the search request runs.

struct SearchRowSkeleton: View {
    @Environment(\.koduTheme) private var T

    var body: some View {
        HStack(spacing: Space.s) {
            // Each shape gets the shimmer modifier individually so the
            // gradient sweep masks the actual placeholder geometry rather
            // than a uniform rectangle behind everything. The cumulative
            // effect reads as "filling in" rather than "fading".
            RoundedRectangle(cornerRadius: 3)
                .fill(T.surface2)
                .frame(width: Size.glyph, height: Size.glyph)
                .shimmer(duration: 1.4)
            VStack(alignment: .leading, spacing: Space.xs) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(T.surface2)
                    .frame(height: 12)
                    .frame(maxWidth: .infinity)
                    .shimmer(duration: 1.4)
                RoundedRectangle(cornerRadius: 2)
                    .fill(T.surface2)
                    .frame(width: 110, height: 9)
                    .shimmer(duration: 1.4)
            }
            Spacer()
            RoundedRectangle(cornerRadius: 4)
                .fill(T.surface2)
                .frame(width: 70, height: 24)
                .shimmer(duration: 1.4)
        }
        .padding(Space.m)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
    }
}
