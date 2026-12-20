import MCPCore
import SwiftUI

struct MCPServerDetailView: View {
    let serverID: UUID

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var appSettings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @State private var selectedTab: DetailTab = .tools
    @State private var showingEditor = false
    @State private var confirmingDelete = false
    @State private var isRefreshing = false
    @State private var isAuthenticatingOAuth = false
    @State private var actionStatus: String?
    @State private var actionFailed = false

    enum DetailTab: String, CaseIterable, Identifiable {
        case tools, resources, prompts, info
        var id: String { rawValue }
    }

    private var config: MCPServerConfig? { manager.server(for: serverID) }
    private var state: MCPManager.ConnectionState { manager.state(for: serverID) }
    private var tools: [MCPTool] { manager.toolsByServer[serverID] ?? [] }
    private var resources: [MCPResource] { manager.resourcesByServer[serverID] ?? [] }
    private var templates: [MCPResourceTemplate] { manager.templatesByServer[serverID] ?? [] }
    private var prompts: [MCPPrompt] { manager.promptsByServer[serverID] ?? [] }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let config {
                    statusHeader(config)
                    Picker(loc.t("Section"), selection: $selectedTab) {
                        Text(loc.t("Tools")).tag(DetailTab.tools)
                        Text(loc.t("Resources")).tag(DetailTab.resources)
                        Text(loc.t("Prompts")).tag(DetailTab.prompts)
                        Text(loc.t("Info")).tag(DetailTab.info)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, Space.m)
                    .padding(.top, Space.s)

                    switch selectedTab {
                    case .tools: toolsSection(config)
                    case .resources: resourcesSection
                    case .prompts: promptsSection
                    case .info: infoSection(config)
                    }
                } else {
                    Text(loc.t("Server not found."))
                        .font(T.sans(14))
                        .foregroundColor(T.ink3)
                        .padding(Space.l)
                }
            }
            .frame(maxWidth: AppLayout.readingWidth)
            .frame(maxWidth: .infinity)
            .padding(.bottom, Space.l)
        }
        .background(LiquidPinkBackdrop())
        .navigationTitle(config?.name ?? loc.t("MCP Server"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            if config != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Edit")) { showingEditor = true }
                }
            }
        }
        .sheet(isPresented: $showingEditor) {
            if let config {
                MCPServerEditorView(existing: config) {}
                    .preferredColorScheme(appSettings.resolvedColorScheme)
            }
        }
        .confirmationDialog(
            loc.t("Delete MCP server?"),
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button(loc.t("Delete Server"), role: .destructive) {
                Task {
                    await manager.deleteServer(id: serverID)
                    dismiss()
                }
            }
            Button(loc.t("Cancel"), role: .cancel) {}
        } message: {
            Text(loc.t("This removes the server configuration and deletes its stored credentials from the Keychain."))
        }
    }

    private func statusHeader(_ config: MCPServerConfig) -> some View {
        KSection(title: "connection") {
            VStack(alignment: .leading, spacing: Space.s) {
                Text(verbatim: config.urlString)
                    .font(T.mono(11))
                    .foregroundColor(T.ink2)
                    .textSelection(.enabled)
                statusLabel
                Toggle(loc.t("Server enabled"), isOn: Binding(
                    get: { config.enabled },
                    set: { enabled in
                        Task { await manager.setServerEnabled(serverID: serverID, enabled: enabled) }
                    }
                ))
                .font(T.sans(13))
                .tint(T.accent)

                HStack(spacing: Space.s) {
                    if state.isConnected {
                        Button {
                            actionStatus = nil
                            isRefreshing = true
                            Task {
                                defer { isRefreshing = false }
                                await manager.refreshCapabilities(serverID: serverID)
                            }
                        } label: {
                            Text(loc.t(isRefreshing ? "Refreshing…" : "Refresh"))
                        }
                        .glassButton()
                        .disabled(isRefreshing)

                        Button(loc.t("Disconnect"), role: .destructive) {
                            actionStatus = nil
                            Task { await manager.disconnect(serverID: serverID) }
                        }
                        .glassButton()
                    } else {
                        Button {
                            actionStatus = nil
                            Task { await manager.connect(serverID: serverID) }
                        } label: {
                            Text(loc.t(state == .connecting ? "Connecting…" : "Connect"))
                        }
                        .glassButton(prominent: true)
                        .disabled(state == .connecting || !config.enabled)
                    }
                    if config.authMode == .oauth2 {
                        Button {
                            isAuthenticatingOAuth = true
                            actionStatus = nil
                            actionFailed = false
                            Task {
                                defer { isAuthenticatingOAuth = false }
                                do {
                                    try await manager.authenticateOAuth(serverID: serverID)
                                    actionStatus = loc.t("OAuth sign-in succeeded.")
                                } catch is CancellationError {
                                    actionStatus = loc.t("Sign-in cancelled.")
                                    actionFailed = false
                                } catch {
                                    actionFailed = true
                                    actionStatus = error.localizedDescription
                                }
                            }
                        } label: {
                            Text(loc.t(isAuthenticatingOAuth ? "Signing in…" : "OAuth Sign In"))
                        }
                        .glassButton()
                        .disabled(isAuthenticatingOAuth)
                    }
                }
                if let actionStatus {
                    Text(actionStatus)
                        .font(T.sans(11))
                        .foregroundColor(actionFailed ? T.bad : T.good)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Space.m)
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch state {
        case .disconnected:
            Text(loc.t("Disconnected")).font(T.sans(12, .medium)).foregroundColor(T.ink3)
        case .connecting:
            Text(loc.t("Connecting…")).font(T.sans(12, .medium)).foregroundColor(T.warn)
        case .connected(let version, let info, let transport):
            Text(
                loc.t("Connected · {{0}} · {{1}} · {{2}}")
                    .replacingOccurrences(of: "{{0}}", with: info?.name ?? "MCP")
                    .replacingOccurrences(of: "{{1}}", with: version)
                    .replacingOccurrences(of: "{{2}}", with: transport.rawValue)
            )
            .font(T.mono(11)).foregroundColor(T.good)
        case .authRequired(let msg):
            Text(loc.t("Auth required: {{0}}").replacingOccurrences(of: "{{0}}", with: msg))
                .font(T.sans(12)).foregroundColor(T.warn)
        case .error(let msg):
            Text(msg).font(T.sans(12)).foregroundColor(T.bad)
        }
    }

    private func toolsSection(_ config: MCPServerConfig) -> some View {
        KSection(title: "discovered tools") {
            if tools.isEmpty {
                Text(loc.t(state.isConnected ? "No tools advertised by this server." : "Connect to discover tools from this server."))
                    .font(T.sans(13))
                    .foregroundColor(T.ink3)
                    .padding(Space.m)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(tools.enumerated()), id: \.element.id) { idx, tool in
                        if idx > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                        toolRow(config: config, tool: tool)
                    }
                }
            }
        }
    }

    private func toolRow(config: MCPServerConfig, tool: MCPTool) -> some View {
        let isEnabled = !config.disabledToolNames.contains(tool.name)
        let rugPulled = manager.isRugPulled(serverID: serverID, toolName: tool.name)

        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .top, spacing: Space.s) {
                VStack(alignment: .leading, spacing: Space.hair) {
                    Text(verbatim: tool.displayTitle)
                        .font(T.sans(14, .semibold))
                        .foregroundColor(T.ink)
                    Text(verbatim: tool.name)
                        .font(T.mono(10))
                        .foregroundColor(T.ink3)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { isEnabled },
                    set: { manager.toggleTool(serverID: serverID, toolName: tool.name, enabled: $0) }
                ))
                .labelsHidden()
                .tint(T.accent)
                .accessibilityLabel(
                    loc.t("Enable tool {{0}}").replacingOccurrences(of: "{{0}}", with: tool.displayTitle)
                )
            }
            if let desc = tool.description, !desc.isEmpty {
                Text(verbatim: desc)
                    .font(T.sans(12))
                    .foregroundColor(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Space.xs) {
                if tool.annotations?.readOnlyHint == true {
                    annotationBadge("Read-only hint", color: T.good)
                }
                if tool.annotations?.destructiveHint == true {
                    annotationBadge("Destructive hint", color: T.bad)
                }
                if tool.annotations?.idempotentHint == true {
                    annotationBadge("Idempotent hint", color: T.ink2)
                }
                if tool.annotations?.openWorldHint == true {
                    annotationBadge("Open-world hint", color: T.warn)
                }
                if rugPulled {
                    annotationBadge("Schema changed", color: T.warn)
                }
            }
            if rugPulled {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(loc.t("This tool's definition changed since you last connected. It is paused until you review and trust the update."))
                        .font(T.sans(11))
                        .foregroundColor(T.warn)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(loc.t("Trust updated schema")) {
                        manager.acknowledgeRugPull(serverID: serverID, toolName: tool.name)
                    }
                    .font(T.sans(12, .semibold))
                    .glassButton()
                }
            }
            DisclosureGroup(loc.t("Input schema")) {
                ScrollView(.vertical) {
                    Text(verbatim: tool.inputSchema.canonicalJSONString(prettyPrinted: true))
                        .font(T.mono(10))
                        .foregroundColor(T.ink2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, Space.xs)
                }
                .frame(maxHeight: 200)
            }
            .font(T.sans(11, .medium))
            .tint(T.accent)
        }
        .padding(Space.m)
    }

    private func annotationBadge(_ key: String, color: Color) -> some View {
        Text(loc.t(key))
            .font(T.mono(10, .semibold))
            .foregroundColor(color)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(color.opacity(0.12), in: Capsule())
    }

    private var resourcesSection: some View {
        let supportsSubscribe = manager.serverCapabilities[serverID]?.supportsResourceSubscribe == true
        let subscribed = manager.subscribedResourceURIs[serverID] ?? []
        let updated = manager.updatedResourceURIs[serverID] ?? []

        return KSection(title: "resources & templates") {
            if resources.isEmpty && templates.isEmpty {
                Text(loc.t("No resources advertised by this server."))
                    .font(T.sans(13))
                    .foregroundColor(T.ink3)
                    .padding(Space.m)
            } else {
                VStack(alignment: .leading, spacing: Space.s) {
                    ForEach(resources) { res in
                        HStack(alignment: .top, spacing: Space.s) {
                            VStack(alignment: .leading, spacing: Space.hair) {
                                HStack(spacing: Space.xs) {
                                    Text(verbatim: res.displayTitle).font(T.sans(13, .semibold)).foregroundColor(T.ink)
                                    if updated.contains(res.uri) {
                                        Circle().fill(T.accent).frame(width: Space.xs, height: Space.xs)
                                            .accessibilityLabel(loc.t("Updated"))
                                    }
                                }
                                Text(verbatim: res.uri).font(T.mono(10)).foregroundColor(T.ink3)
                                if let desc = res.description, !desc.isEmpty {
                                    Text(verbatim: desc).font(T.sans(11)).foregroundColor(T.ink2)
                                }
                            }
                            Spacer()
                            if supportsSubscribe && state.isConnected {
                                let isSub = subscribed.contains(res.uri)
                                Button(loc.t(isSub ? "Unsubscribe" : "Subscribe")) {
                                    Task {
                                        if isSub {
                                            try? await manager.unsubscribeResource(serverID: serverID, uri: res.uri)
                                        } else {
                                            try? await manager.subscribeResource(serverID: serverID, uri: res.uri)
                                        }
                                    }
                                }
                                .font(T.sans(11, .semibold))
                                .glassButton()
                            }
                        }
                        if res.id != resources.last?.id || !templates.isEmpty {
                            Divider().overlay(T.rule)
                        }
                    }
                    ForEach(templates) { tpl in
                        VStack(alignment: .leading, spacing: Space.hair) {
                            Text(verbatim: tpl.displayTitle).font(T.sans(13, .semibold)).foregroundColor(T.ink)
                            Text(verbatim: tpl.uriTemplate).font(T.mono(10)).foregroundColor(T.accent)
                            if let desc = tpl.description, !desc.isEmpty {
                                Text(verbatim: desc).font(T.sans(11)).foregroundColor(T.ink2)
                            }
                        }
                        if tpl.id != templates.last?.id {
                            Divider().overlay(T.rule)
                        }
                    }
                }
                .padding(Space.m)
            }
        }
    }

    private var promptsSection: some View {
        KSection(title: "prompts") {
            if prompts.isEmpty {
                Text(loc.t("No prompts advertised by this server."))
                    .font(T.sans(13))
                    .foregroundColor(T.ink3)
                    .padding(Space.m)
            } else {
                VStack(alignment: .leading, spacing: Space.s) {
                    ForEach(prompts) { prompt in
                        VStack(alignment: .leading, spacing: Space.hair) {
                            Text(verbatim: prompt.displayTitle).font(T.sans(13, .semibold)).foregroundColor(T.ink)
                            Text(verbatim: prompt.name).font(T.mono(10)).foregroundColor(T.ink3)
                            if let desc = prompt.description, !desc.isEmpty {
                                Text(verbatim: desc).font(T.sans(11)).foregroundColor(T.ink2)
                            }
                        }
                        if prompt.id != prompts.last?.id {
                            Divider().overlay(T.rule)
                        }
                    }
                }
                .padding(Space.m)
            }
        }
    }

    private func infoSection(_ config: MCPServerConfig) -> some View {
        let yesLabel = loc.t("yes")
        let noLabel = loc.t("no")
        let policyLabel = config.approvalPolicy == .askEveryTime ? loc.t("Ask every time") : loc.t("Allow read-only hints")
        let lanLabel = config.allowInsecureLANHTTP ? loc.t("Enabled") : loc.t("Disabled")

        return VStack(spacing: 0) {
            KSection(title: "capabilities & security") {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(loc.t("Approval policy: {{0}}").replacingOccurrences(of: "{{0}}", with: policyLabel))
                        .font(T.sans(12)).foregroundColor(T.ink)
                    Text(loc.t("Plain LAN HTTP: {{0}}").replacingOccurrences(of: "{{0}}", with: lanLabel))
                        .font(T.sans(12)).foregroundColor(T.ink)
                    if !config.tlsPinSHA256.isEmpty {
                        Text(loc.t("TLS pin: {{0}}").replacingOccurrences(of: "{{0}}", with: config.tlsPinSHA256))
                            .font(T.mono(10)).foregroundColor(T.ink2)
                    }
                    if !config.roots.isEmpty {
                        Divider().overlay(T.rule)
                        Text(loc.t("Configured roots"))
                            .font(T.sans(12, .medium)).foregroundColor(T.ink)
                        ForEach(config.roots) { root in
                            Text(verbatim: root.uri)
                                .font(T.mono(10)).foregroundColor(T.ink2)
                        }
                    }
                    if let caps = manager.serverCapabilities[serverID] {
                        Divider().overlay(T.rule)
                        Text(
                            loc.t("Tools: {{0}} · Resources: {{1}} · Prompts: {{2}}")
                                .replacingOccurrences(of: "{{0}}", with: caps.supportsTools ? yesLabel : noLabel)
                                .replacingOccurrences(of: "{{1}}", with: caps.supportsResources ? yesLabel : noLabel)
                                .replacingOccurrences(of: "{{2}}", with: caps.supportsPrompts ? yesLabel : noLabel)
                        )
                        .font(T.mono(11)).foregroundColor(T.ink2)
                        Text(
                            loc.t("Subscribe: {{0}} · Logging: {{1}} · Completions: {{2}}")
                                .replacingOccurrences(of: "{{0}}", with: caps.supportsResourceSubscribe ? yesLabel : noLabel)
                                .replacingOccurrences(of: "{{1}}", with: caps.supportsLogging ? yesLabel : noLabel)
                                .replacingOccurrences(of: "{{2}}", with: caps.supportsCompletions ? yesLabel : noLabel)
                        )
                        .font(T.mono(11)).foregroundColor(T.ink2)

                        if caps.supportsLogging && state.isConnected {
                            Divider().overlay(T.rule)
                            HStack {
                                Text(loc.t("Server log level"))
                                    .font(T.sans(12, .medium)).foregroundColor(T.ink)
                                Spacer()
                                Picker(loc.t("Server log level"), selection: Binding<MCPLogLevel>(
                                    get: { manager.loggingLevels[serverID] ?? .info },
                                    set: { level in
                                        Task { try? await manager.setLoggingLevel(serverID: serverID, level: level) }
                                    }
                                )) {
                                    ForEach(MCPLogLevel.allCases, id: \.self) { level in
                                        Text(verbatim: level.rawValue).tag(level)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                            }
                        }
                    }
                }
                .padding(Space.m)
            }

            Button(role: .destructive) {
                confirmingDelete = true
            } label: {
                Text(loc.t("Delete Server"))
                    .font(T.sans(14, .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Space.s)
                    .foregroundColor(T.bad)
            }
            .glassButton()
            .padding(.horizontal, Space.m)
            .padding(.top, Space.m)
        }
    }
}
