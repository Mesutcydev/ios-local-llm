import MCPCore
import SwiftUI

// MARK: - Host

/// Sits between the conversation and the composer. Owns when the preview may
/// read the VM (on screen, app not in the background) and the full-screen view.
struct LinuxVMPreviewHost: View {
    @Bindable var preview: LinuxVMPreviewController
    /// The keyboard is up or the window is short: show one row, not the screen.
    let needsRoom: Bool

    @ObservedObject private var mcpManager = MCPManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var zoom

    var body: some View {
        VStack(spacing: 0) {
            if preview.isPresented {
                LinuxVMPreviewCard(preview: preview, isCompact: needsRoom || preview.isCollapsed, zoom: zoom)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .bottom)
                                .combined(with: .scale(scale: 0.94, anchor: .bottom))
                                .combined(with: .opacity)
                    )
            }
        }
        .layoutPriority(1)
        .animation(reduceMotion ? AppAnimation.quick : AppAnimation.state, value: preview.isPresented)
        .animation(reduceMotion ? nil : AppAnimation.state, value: needsRoom)
        .onAppear { preview.setVisible(scenePhase != .background) }
        .onDisappear { preview.setVisible(false) }
        .onChange(of: scenePhase) { _, phase in preview.setVisible(phase != .background) }
        .onChange(of: mcpManager.servers) { _, _ in preview.recheckServerAccess() }
        .fullScreenCover(isPresented: $preview.isFullScreen) {
            LinuxVMScreenView(preview: preview)
                .navigationTransition(.zoom(sourceID: "vm.screen", in: zoom))
        }
    }
}

// MARK: - Card

private struct LinuxVMPreviewCard: View {
    let preview: LinuxVMPreviewController
    let isCompact: Bool
    let zoom: Namespace.ID

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Namespace private var layout

    var body: some View {
        ActivityCardChrome {
            if isCompact { compactRow } else { expanded }
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("vm.preview.card")
    }

    private var expanded: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: 0) {
                titles
                Spacer(minLength: Space.xs)
                if preview.status?.hasScreen == true {
                    iconButton(
                        preview.face == .screen ? "terminal" : "macwindow",
                        label: loc.t(preview.face == .screen ? "Show terminal" : "Show screen"),
                        id: "vm.preview.face"
                    ) { preview.show(preview.face == .screen ? .terminal : .screen) }
                }
                iconButton("chevron.down", label: loc.t("Collapse"), id: "vm.preview.collapse") {
                    preview.isCollapsed = true
                }
                iconButton("xmark", label: loc.t("Close"), id: "vm.preview.close") { preview.dismiss() }
            }
            media
            stepLine
        }
    }

    private var compactRow: some View {
        HStack(spacing: Space.s) {
            Button {
                animated { preview.isCollapsed = false }
                KeyboardDismiss.now()
            } label: {
                HStack(spacing: Space.s) {
                    thumbnail
                    VStack(alignment: .leading, spacing: Space.hair) {
                        titleText
                        stepLine
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(T.ink3)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: Size.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(loc.t("Expand"))
            .accessibilityIdentifier("vm.preview.expand")
        }
    }

    // MARK: Header

    private var titles: some View {
        VStack(alignment: .leading, spacing: Space.hair) {
            titleText
            HStack(spacing: Space.xs) {
                Image(systemName: "circle.fill")
                    .font(.caption2)
                    .imageScale(.small)
                    .foregroundStyle(stateColor)
                    .symbolEffect(.pulse, isActive: preview.step != nil && !reduceMotion)
                    .accessibilityHidden(true)
                Text(verbatim: stateText)
                    .font(.caption)
                    .foregroundStyle(T.ink3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var titleText: some View {
        Text(verbatim: title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(T.ink)
            .lineLimit(1)
    }

    private var title: String {
        if preview.face == .screen, let page = preview.status?.pageTitle, !page.isEmpty { return page }
        return loc.t("Linux VM")
    }

    private var stateText: String {
        let state = LinuxVMPreviewText.state(preview, loc: loc)
        guard preview.face == .screen, preview.link == .live,
              let host = URL(string: preview.status?.pageURL ?? "")?.host() else { return state }
        return "\(state) · \(host)"
    }

    private var stateColor: Color {
        if preview.isPaused { return T.ink3 }
        switch preview.link {
        case .reconnecting: return T.warn
        case .disconnected: return T.ink3
        case .denied: return T.bad
        case .live: break
        }
        switch preview.status?.state {
        case .running: return T.good
        case .starting, .buildingImage: return T.warn
        case .error: return T.bad
        default: return T.ink3
        }
    }

    // MARK: Media

    private var media: some View {
        ZStack {
            Color.black
            if preview.link == .denied {
                notice("lock", loc.t("This server doesn't share the VM's screen with this device."))
            } else if preview.face == .terminal {
                LinuxVMTerminal(history: preview.status?.history ?? [], running: runningCommand)
                    .transition(.opacity)
            } else if let frame = preview.frame {
                screenButton(frame).transition(.opacity)
            } else {
                notice("macwindow", loc.t("The VM's browser hasn't opened a page yet."))
            }
            if preview.isPaused { pausedCover }
        }
        // A small picture of a screen: its text doesn't grow with the app's.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .aspectRatio(LinuxVMPreviewController.screenAspect, contentMode: .fit)
        .clipShape(mediaShape)
        .overlay(mediaShape.strokeBorder(T.rule, lineWidth: AppStroke.hairline))
        .matchedGeometryEffect(id: "media", in: layout)
        .matchedTransitionSource(id: "vm.screen", in: zoom)
        .animation(reduceMotion ? nil : AppAnimation.state, value: preview.face)
        .animation(reduceMotion ? nil : AppAnimation.quick, value: preview.frame == nil)
        .animation(AppAnimation.quick, value: preview.isPaused)
    }

    private var mediaShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
    }

    private func screenButton(_ frame: UIImage) -> some View {
        Button { preview.isFullScreen = true } label: {
            Image(uiImage: frame)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .opacity(preview.link == .live ? 1 : 0.5)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(Space.xs)
                }
        }
        .buttonStyle(WSPressStyle())
        .accessibilityLabel(loc.t("Live screen of the Linux VM"))
        .accessibilityValue(preview.status?.pageTitle ?? "")
        .accessibilityHint(loc.t("Open full screen"))
        .accessibilityIdentifier("vm.preview.screen")
    }

    private var pausedCover: some View {
        VStack(spacing: Space.s) {
            Text(loc.t("Preview paused so the VM can go to sleep."))
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
            Button(loc.t("Resume")) { preview.resume() }
                .font(.footnote.weight(.semibold))
                .glassButton(prominent: true)
                .accessibilityIdentifier("vm.preview.resume")
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.7))
    }

    private func notice(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: Space.s) {
            Image(systemName: symbol).font(.title3)
            Text(verbatim: text).font(.footnote).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white.opacity(0.7))
        .padding(Space.m)
        .accessibilityElement(children: .combine)
    }

    private var thumbnail: some View {
        ZStack {
            Color.black
            if preview.face == .screen, let frame = preview.frame {
                Image(uiImage: frame).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "terminal")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .aspectRatio(LinuxVMPreviewController.screenAspect, contentMode: .fit)
        .frame(height: Size.control)
        .clipShape(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                .strokeBorder(T.rule, lineWidth: AppStroke.hairline)
        )
        .matchedGeometryEffect(id: "media", in: layout)
        .accessibilityHidden(true)
    }

    // MARK: Step

    private var runningCommand: String? {
        guard let step = preview.step, step.kind == .run, !step.detail.isEmpty else { return nil }
        return step.detail
    }

    /// What the model is doing now, or the VM's size when it is doing nothing.
    private var stepLine: some View {
        HStack(spacing: Space.xs) {
            if let step = preview.step {
                Image(systemName: LinuxVMPreviewText.symbol(step.kind))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(T.accent)
                    .accessibilityHidden(true)
                Text(verbatim: LinuxVMPreviewText.action(step, loc: loc))
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
                Spacer(minLength: Space.xs)
                Text(step.startedAt, style: .timer)
                    .monospacedDigit()
                    .foregroundStyle(T.ink3)
                    .fixedSize()
            } else {
                Text(verbatim: idleText).lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .font(.caption)
        .foregroundStyle(T.ink2)
        .id(preview.step?.id)
        .transition(.opacity)
        .animation(reduceMotion ? nil : AppAnimation.quick, value: preview.step?.id)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vm.preview.step")
    }

    private var idleText: String {
        guard let status = preview.status, status.state == .running else {
            return LinuxVMPreviewText.state(preview, loc: loc)
        }
        var parts = [loc.t("Idle")]
        if status.cpus > 0 { parts.append("\(status.cpus) CPU") }
        if status.memoryMB > 0 {
            let (bytes, overflow) = Int64(status.memoryMB).multipliedReportingOverflow(by: 1_048_576)
            if !overflow {
                parts.append(bytes.formatted(.byteCount(style: .memory)))
            }
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Parts

    private func iconButton(
        _ symbol: String, label: String, id: String, action: @escaping () -> Void
    ) -> some View {
        Button {
            HapticManager.impact(.light)
            animated(action)
        } label: {
            Image(systemName: symbol)
                .font(.footnote.weight(.semibold))
                .tileIcon()
                .foregroundStyle(T.ink2)
                .contentTransition(.symbolEffect(.replace))
                .minimumInteractiveSize()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func animated(_ change: () -> Void) {
        withAnimation(reduceMotion ? nil : AppAnimation.state, change)
    }
}

// MARK: - Text

enum LinuxVMPreviewText {
    @MainActor
    static func state(_ preview: LinuxVMPreviewController, loc: LocalizationService) -> String {
        if preview.isPaused { return loc.t("Paused") }
        switch preview.link {
        case .reconnecting: return loc.t("Reconnecting…")
        case .disconnected: return loc.t("Disconnected")
        case .denied: return loc.t("Not shared")
        case .live: break
        }
        switch preview.status?.state {
        case .running: return loc.t("Live")
        case .starting: return loc.t("Starting…")
        case .buildingImage: return loc.t("Building the VM…")
        case .stopped, .notCreated: return loc.t("Stopped")
        case .error: return loc.t("Error")
        case .unknown, nil: return loc.t("Connecting…")
        }
    }

    @MainActor
    static func action(_ step: LinuxVMStep, loc: LocalizationService) -> String {
        func fill(_ key: String, _ fallback: String) -> String {
            step.detail.isEmpty ? loc.t(fallback) : loc.t(key).replacingOccurrences(of: "{{0}}", with: step.detail)
        }
        switch step.kind {
        case .run: return fill("Running {{0}}", "Running a command")
        case .readFile: return fill("Reading {{0}}", "Reading a file")
        case .writeFile: return fill("Writing {{0}}", "Writing a file")
        case .listFiles: return fill("Listing {{0}}", "Listing files")
        case .openPage: return fill("Opening {{0}}", "Opening a page")
        case .click: return fill("Clicking {{0}}", "Clicking in the page")
        case .readPage: return loc.t("Reading the page")
        case .type: return loc.t("Typing in the page")
        case .scroll: return loc.t("Scrolling the page")
        case .page: return loc.t("Working in the page")
        case .start: return loc.t("Starting the VM")
        case .stop: return loc.t("Stopping the VM")
        case .check: return loc.t("Checking the VM")
        case .task: return fill("Working through {{0}} steps", "Working in the VM")
        }
    }

    static func symbol(_ kind: LinuxVMStep.Kind) -> String {
        switch kind {
        case .run: "terminal"
        case .readFile, .writeFile: "doc.text"
        case .listFiles: "folder"
        case .openPage, .readPage, .page: "globe"
        case .click: "cursorarrow.click"
        case .type: "keyboard"
        case .scroll: "arrow.up.arrow.down"
        case .start: "power"
        case .stop: "stop.circle"
        case .check: "server.rack"
        case .task: "checklist"
        }
    }

    /// Terminal colour and cursor codes have no meaning in a plain `Text`.
    static func plain(_ output: String) -> String {
        output
            .replacing(#/\u{1B}\[[0-9;?]*[ -\/]*[@-~]/#, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Terminal

private struct LinuxVMTerminal: View {
    let history: [LinuxVMStatus.Command]
    let running: String?

    @ObservedObject private var loc = LocalizationService.shared

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xs) {
                if history.isEmpty, running == nil {
                    Text(loc.t("No commands yet.")).foregroundStyle(.white.opacity(0.6))
                }
                ForEach(history) { entry in
                    prompt(entry.command)
                    let output = LinuxVMPreviewText.plain(String(entry.output.suffix(2000)))
                    if !output.isEmpty {
                        Text(verbatim: output).foregroundStyle(.white.opacity(0.72))
                    }
                    if !entry.ok, let code = entry.exitCode, code != 0 {
                        Text(verbatim: "exit \(code)").foregroundStyle(.red)
                    }
                }
                if let running {
                    HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                        prompt(running)
                        ProgressView().controlSize(.mini).tint(.white)
                    }
                }
            }
            .font(.system(.caption2, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.s)
        }
        .defaultScrollAnchor(.bottom)
        // Shell text reads left to right in every interface language.
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityIdentifier("vm.preview.terminal")
    }

    private func prompt(_ command: String) -> some View {
        Text(verbatim: "$ \(command)")
            .fontWeight(.semibold)
            .foregroundStyle(.white)
            .lineLimit(4)
    }
}
