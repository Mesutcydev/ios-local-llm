import SwiftUI

struct MCPSettingsView: View {
    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var activityLog = MCPActivityLogger.shared
    @ObservedObject private var appSettings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared
    @State private var ageAssurance = AgeAssuranceService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let existing: MCPServerConfig?
        let autoOpenQR: Bool
    }

    @State private var editorTarget: EditorTarget?
    @State private var showingActivity = false
    @State private var serverPendingDelete: MCPServerConfig?

    private var budgetWarning: String? {
        guard manager.activeMCPToolCount > 0 else { return nil }
        let budget = assistant.currentInputBudget
        if budget < ToolPromptBuilder.minimumMCPInputBudgetTokens {
            return loc.t("Active model context ({{0}} tokens) is too small for MCP tool schemas. Switch to a larger model to expose MCP tools.")
                .replacingOccurrences(of: "{{0}}", with: "\(budget)")
        }
        let budgetedCount = ToolPromptBuilder.planMCPTools(
            from: ToolRegistry.shared.activeMCPTools,
            inputBudgetTokens: budget
        ).tools.count
        if budgetedCount < manager.activeMCPToolCount {
            return loc.t("Showing {{0}} of {{1}} active MCP tools to stay within the active model's prompt budget.")
                .replacingOccurrences(of: "{{0}}", with: "\(budgetedCount)")
                .replacingOccurrences(of: "{{1}}", with: "\(manager.activeMCPToolCount)")
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    if !ageAssurance.allowsExternalMCPServers {
                        localSafeModeSection
                    }
                    if !manager.settings.hasAcceptedPrivacyDisclosure {
                        privacySection
                    }
                    statusSection
                    serversSection
                    VzrmcpLinkSection()
                    actionsSection
                    activitySection
                    if manager.settings.hasAcceptedPrivacyDisclosure {
                        privacyFootnote
                    }
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        editorTarget = EditorTarget(existing: nil, autoOpenQR: false)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(loc.t("Add MCP server"))
                    .accessibilityIdentifier("mcp.add")
                    .disabled(!ageAssurance.allowsExternalMCPServers)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }
                        .foregroundColor(T.ink)
                }
            }
            .sheet(item: $editorTarget) { target in
                MCPServerEditorView(
                    existing: target.existing,
                    startWithQRScanner: target.autoOpenQR,
                    onSavedServer: { savedID in
                        if target.autoOpenQR,
                           let saved = manager.server(for: savedID),
                           saved.enabled,
                           saved.authMode != .oauth2 {
                            Task { await manager.connect(serverID: savedID) }
                        }
                    }
                ) {}
                .preferredColorScheme(appSettings.resolvedColorScheme)
            }
            .sheet(isPresented: $showingActivity) {
                MCPActivityLogView()
                    .preferredColorScheme(appSettings.resolvedColorScheme)
            }
            .confirmationDialog(
                loc.t("Delete MCP server?"),
                isPresented: Binding(
                    get: { serverPendingDelete != nil },
                    set: { if !$0 { serverPendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let server = serverPendingDelete {
                    Button(loc.t("Delete Server"), role: .destructive) {
                        serverPendingDelete = nil
                        Task { await manager.deleteServer(id: server.id) }
                    }
                }
                Button(loc.t("Cancel"), role: .cancel) { serverPendingDelete = nil }
            } message: {
                Text(loc.t("This removes the server configuration and deletes its stored credentials from the Keychain."))
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            KCaption(text: "MODEL CONTEXT PROTOCOL")
            KPageTitle(title: "MCP Servers", size: 28)
            Text(loc.t("Connect external Streamable HTTP or legacy SSE servers to extend your assistant with tools, resources, and prompts."))
                .font(T.sans(13))
                .foregroundColor(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xxs)
    }

    private var localSafeModeSection: some View {
        KSection(title: "local_safe_mode") {
            Label("External MCP servers are paused in Local Safe Mode.", systemImage: "shield.lefthalf.filled")
                .font(.footnote)
                .foregroundStyle(T.ink2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Space.m)
        }
    }

    private var privacySection: some View {
        KSection(title: "privacy & security") {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(loc.t("MCP servers are external endpoints you configure explicitly. Tool calls and resource reads send data to that server and require your approval by default. Server sessions close when the app moves to the background."))
                    .font(T.sans(12))
                    .foregroundColor(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Button(loc.t("Acknowledge")) {
                    manager.acceptPrivacyDisclosure()
                }
                .font(T.sans(12, .semibold))
                .glassButton(prominent: true)
                .padding(.top, Space.xxs)
            }
            .padding(Space.m)
        }
    }

    private var privacyFootnote: some View {
        Text(loc.t("Tokens, custom headers, and OAuth sessions stay in device-only Keychain. Sessions close when the app backgrounds."))
            .font(T.sans(11))
            .foregroundColor(T.ink3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.m)
            .padding(.top, Space.s)
    }

    private var statusSection: some View {
        KSection(title: "status") {
            VStack(alignment: .leading, spacing: Space.s) {
                Toggle(loc.t("Enable MCP tools in chat"), isOn: Binding(
                    get: { manager.settings.globalEnabled },
                    set: { manager.setGlobalEnabled($0) }
                ))
                .font(T.sans(14))
                .tint(T.accent)

                Text(
                    loc.t("{{0}} connected · {{1}} active tools · ~{{2}} prompt tokens")
                        .replacingOccurrences(of: "{{0}}", with: "\(manager.connectedServerCount)")
                        .replacingOccurrences(of: "{{1}}", with: "\(manager.activeMCPToolCount)")
                        .replacingOccurrences(of: "{{2}}", with: "\(manager.estimatedToolPromptTokens(forInputBudget: assistant.currentInputBudget))")
                )
                .font(T.mono(11))
                .foregroundColor(T.ink3)

                if let budgetWarning {
                    Text(budgetWarning)
                        .font(T.sans(12))
                        .foregroundColor(T.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Space.m)
        }
    }

    private var serversSection: some View {
        KSection(title: "configured servers") {
            if manager.servers.isEmpty {
                VStack(spacing: Space.s) {
                    Image(systemName: "server.rack")
                        .font(.title2)
                        .foregroundColor(T.ink3)
                        .accessibilityHidden(true)
                    Text(loc.t("No MCP servers added yet."))
                        .font(T.sans(13, .medium))
                        .foregroundColor(T.ink2)
                    Text(loc.t("Add an HTTPS or local-network MCP endpoint to inspect its tools, resources, and prompts."))
                        .font(T.sans(12))
                        .foregroundColor(T.ink3)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(Space.m)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(manager.servers.enumerated()), id: \.element.id) { index, server in
                        if index > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                        serverRow(server)
                    }
                }
            }
        }
    }

    private var actionsSection: some View {
        KSection(title: "add & pair") {
            VStack(spacing: 0) {
                Button {
                    editorTarget = EditorTarget(existing: nil, autoOpenQR: false)
                } label: {
                    HStack(spacing: Space.s) {
                        Image(systemName: "plus")
                            .foregroundColor(T.accent)
                            .frame(width: Size.tile, height: Size.tile)
                            .background(T.accent.opacity(T.isDark ? 0.18 : 0.10), in: RoundedRectangle(cornerRadius: Radius.inner))
                        Text(loc.t("Add MCP server"))
                            .font(T.sans(14, .medium))
                            .foregroundColor(T.ink)
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption2)
                            .foregroundColor(T.ink3)
                    }
                    .padding(Space.m)
                    .frame(minHeight: Size.control)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!ageAssurance.allowsExternalMCPServers)
                .accessibilityIdentifier("mcp.servers.add")

                Rectangle().fill(T.rule).frame(height: 1)

                Button {
                    editorTarget = EditorTarget(existing: nil, autoOpenQR: BridgeQRScannerView.isAvailable)
                } label: {
                    HStack(spacing: Space.s) {
                        Image(systemName: "qrcode.viewfinder")
                            .foregroundColor(T.accent)
                            .frame(width: Size.tile, height: Size.tile)
                            .background(T.accent.opacity(T.isDark ? 0.18 : 0.10), in: RoundedRectangle(cornerRadius: Radius.inner))
                        Text(loc.t("Scan QR / Pair local hub"))
                            .font(T.sans(14, .medium))
                            .foregroundColor(T.ink)
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption2)
                            .foregroundColor(T.ink3)
                    }
                    .padding(Space.m)
                    .frame(minHeight: Size.control)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!ageAssurance.allowsExternalMCPServers)
                .accessibilityIdentifier("mcp.servers.pair")
            }
        }
    }

    private func serverRow(_ server: MCPServerConfig) -> some View {
        let state = manager.state(for: server.id)
        let dotColor: Color = {
            switch state {
            case .connected: return T.good
            case .connecting, .authRequired: return T.warn
            case .error: return T.bad
            case .disconnected: return T.ink3
            }
        }()
        let stateDescription: String = {
            if !server.enabled { return loc.t("Disabled") }
            switch state {
            case .connected: return loc.t("Connected")
            case .connecting: return loc.t("Connecting…")
            case .authRequired: return loc.t("Sign in required")
            case .error: return loc.t("Connection error")
            case .disconnected: return loc.t("Disconnected")
            }
        }()
        let protocolVersion: String? = {
            if case .connected(let version, _, _) = state { return version }
            return nil
        }()
        let summaryText: String = {
            if !server.enabled {
                return "\(stateDescription) · \(server.hostDisplay)"
            }
            if state.isConnected {
                let toolsCount = manager.toolsByServer[server.id]?.count ?? 0
                let resourcesCount = manager.resourcesByServer[server.id]?.count ?? 0
                let promptsCount = manager.promptsByServer[server.id]?.count ?? 0
                return loc.t("Connected · {{0}} tools · {{1}} resources · {{2}} prompts")
                    .replacingOccurrences(of: "{{0}}", with: "\(toolsCount)")
                    .replacingOccurrences(of: "{{1}}", with: "\(resourcesCount)")
                    .replacingOccurrences(of: "{{2}}", with: "\(promptsCount)")
            }
            return "\(stateDescription) · \(server.hostDisplay)"
        }()
        let rowDetail: String? = {
            switch state {
            case .authRequired(let msg): return msg
            case .error(let msg): return msg
            default: return nil
            }
        }()
        let rugPullCount = manager.rugPulledTools[server.id]?.count ?? 0

        return HStack(spacing: Space.s) {
            NavigationLink {
                MCPServerDetailView(serverID: server.id)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: state.isConnected ? "checkmark.circle" : "server.rack")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(dotColor)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(dotColor.opacity(T.isDark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: Radius.inner))
                        .accessibilityLabel(stateDescription)

                    VStack(alignment: .leading, spacing: Space.hair) {
                        HStack(spacing: Space.xs) {
                            Text(verbatim: server.name)
                                .font(T.sans(14, .semibold))
                                .foregroundColor(T.ink)
                                .lineLimit(1)
                            if let protocolVersion {
                                Text(verbatim: protocolVersion)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(T.ink3)
                                    .padding(.horizontal, Space.xs)
                                    .padding(.vertical, Space.hair)
                                    .background(T.ink.opacity(0.08), in: Capsule())
                            }
                        }
                        Text(verbatim: summaryText)
                            .font(T.mono(11))
                            .foregroundColor(T.ink3)
                            .lineLimit(1)
                        if rugPullCount > 0 {
                            Text(
                                loc.t("{{0}} tool schema change(s) paused")
                                    .replacingOccurrences(of: "{{0}}", with: "\(rugPullCount)")
                            )
                            .font(T.sans(11))
                            .foregroundColor(T.warn)
                        } else if let rowDetail {
                            Text(verbatim: rowDetail)
                                .font(T.sans(11))
                                .foregroundColor(state == .error(rowDetail) ? T.bad : T.warn)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: Space.xs)
                }
                .frame(minHeight: Size.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Task {
                    if state.isConnected {
                        await manager.disconnect(serverID: server.id)
                    } else {
                        await manager.connect(serverID: server.id)
                    }
                }
            } label: {
                if state == .connecting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(loc.t(state.isConnected ? "Disconnect" : "Connect"))
                        .font(T.sans(12, .semibold))
                }
            }
            .glassButton()
            .disabled(state == .connecting || !server.enabled || (!state.isConnected && !ageAssurance.allowsExternalMCPServers))
            .accessibilityLabel(loc.t(state.isConnected ? "Disconnect" : "Connect"))
        }
        .padding(Space.m)
        .contextMenu {
            Button {
                editorTarget = EditorTarget(existing: server, autoOpenQR: false)
            } label: {
                Label(loc.t("Edit Server"), systemImage: "slider.horizontal.3")
            }
            if state.isConnected {
                Button {
                    Task { await manager.refreshCapabilities(serverID: server.id) }
                } label: {
                    Label(loc.t("Refresh"), systemImage: "arrow.clockwise")
                }
            }
            if server.enabled && (state.isConnected || ageAssurance.allowsExternalMCPServers) {
                let actionSymbol = state.isConnected ? "xmark.circle" : "bolt"
                Button {
                    Task {
                        if state.isConnected {
                            await manager.disconnect(serverID: server.id)
                        } else {
                            await manager.connect(serverID: server.id)
                        }
                    }
                } label: {
                    Label(loc.t(state.isConnected ? "Disconnect" : "Connect"), systemImage: actionSymbol)
                }
            }
            Divider()
            Button(role: .destructive) {
                serverPendingDelete = server
            } label: {
                Label(loc.t("Delete Server"), systemImage: "trash")
            }
        }
    }

    private var activitySection: some View {
        KSection(title: "audit log") {
            Button {
                showingActivity = true
            } label: {
                HStack {
                    Image(systemName: "list.bullet.rectangle")
                        .foregroundColor(T.accent)
                    Text(loc.t("MCP Activity Log"))
                        .font(T.sans(14))
                        .foregroundColor(T.ink)
                    Spacer()
                    Text("\(activityLog.entries.count)")
                        .font(T.mono(11))
                        .foregroundColor(T.ink3)
                    Image(systemName: "chevron.forward")
                        .font(.caption2)
                        .foregroundColor(T.ink3)
                }
                .padding(Space.m)
                .frame(minHeight: Size.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - MCPQRScannerSheet

struct MCPQRScannerSheet: View {
    @Binding var isPresented: Bool
    let onScanned: (String) -> Void
    @ObservedObject private var loc = LocalizationService.shared
    @State private var ageAssurance = AgeAssuranceService.shared
    @Environment(\.koduTheme) private var T
    @State private var cameraReady = false
    @State private var scannerStatusMessage: String?

    var body: some View {
        ZStack(alignment: .top) {
            if !ageAssurance.allowsExternalMCPServers {
                LiquidPinkBackdrop()
                Text("External MCP servers are paused in Local Safe Mode.")
                    .font(T.mono(14))
                    .foregroundColor(T.ink2)
                    .multilineTextAlignment(.center)
                    .padding(Space.m)
            } else if !BridgeQRScannerView.isAvailable {
                LiquidPinkBackdrop()
                Text("Camera scanner not available on this device.")
                    .font(T.mono(14))
                    .foregroundColor(T.ink2)
                    .multilineTextAlignment(.center)
                    .padding(Space.m)
            } else if let status = scannerStatusMessage {
                LiquidPinkBackdrop()
                Text(verbatim: status)
                    .font(T.mono(14))
                    .foregroundColor(T.ink2)
                    .multilineTextAlignment(.center)
                    .padding(Space.m)
            } else if isPresented && cameraReady {
                BridgeQRScannerView(
                    onScanned: { payload in
                        Diagnostics.shared.breadcrumb("QR scanner matched · source=mcp", category: "assistant")
                        isPresented = false
                        onScanned(payload)
                    },
                    onStatusMessage: { message in
                        scannerStatusMessage = message
                    }
                )
                .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
                if isPresented {
                    VStack(spacing: Space.s) {
                        Spacer()
                        ProgressView()
                            .tint(.white)
                        Text(loc.t("Preparing…"))
                            .font(T.mono(13))
                            .foregroundColor(.white.opacity(0.85))
                        Spacer()
                    }
                }
            }

            HStack {
                Spacer()
                Button {
                    isPresented = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(.title))
                        .foregroundColor(.white.opacity(0.88))
                        .shadow(radius: 4)
                }
                .buttonStyle(.plain)
                .padding(Space.m)
                .accessibilityLabel("Close QR scanner")
            }

            VStack {
                Spacer()
                Text("Point at the QR code in vzrmcp → Connect")
                    .font(T.mono(13, .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                    .background(Color.black.opacity(0.58).clipShape(Capsule()))
                    .padding(.bottom, 60)
            }
        }
        .task {
            Diagnostics.shared.breadcrumb(
                "QR scanner open · source=mcp · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
                category: "assistant"
            )
            await CodingAssistantService.shared.pauseBackgroundWorkForCamera(reason: "mcp-qr")
            guard !Task.isCancelled else { return }
            cameraReady = true
        }
        .onDisappear {
            Diagnostics.shared.breadcrumb(
                "QR scanner closed · source=mcp · footprint=\(MemoryAdvisor.physFootprint) · headroom=\(MemoryAdvisor.availableMemoryForModel)",
                category: "assistant"
            )
        }
    }
}
