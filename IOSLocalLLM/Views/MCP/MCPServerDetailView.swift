import MCPCore
import SwiftUI

struct MCPServerDetailView: View {
    let serverID: UUID
    var onAttachResource: ((String, String) -> Void)? = nil
    var onInsertPrompt: ((String) -> Void)? = nil

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var activityLog = MCPActivityLogger.shared
    @ObservedObject private var appSettings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared
    @State private var ageAssurance = AgeAssuranceService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var selectedTab: DetailTab = .tools
    @State private var showingEditor = false
    @State private var showingActivity = false
    @State private var confirmingDelete = false
    @State private var isRefreshing = false
    @State private var isPinging = false
    @State private var isAuthenticatingOAuth = false
    @State private var actionStatus: String?
    @State private var actionFailed = false
    @State private var testingTool: MCPTool?
    @State private var viewingResource: MCPResource?
    @State private var viewingTemplate: MCPResourceTemplate?
    @State private var viewingPrompt: MCPPrompt?
    @State private var newRootURI = ""
    @State private var rootError: String?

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
    private var instructions: String? { manager.serverInstructions[serverID] }
    private var recentEntries: [MCPActivityEntry] {
        Array(activityLog.entries.filter { $0.serverID == serverID }.prefix(10))
    }

    private func tabLabel(_ base: String, count: Int) -> String {
        count > 0 ? "\(loc.t(base)) (\(count))" : loc.t(base)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let config {
                    statusHeader(config)
                    Picker(loc.t("Section"), selection: $selectedTab) {
                        Text(verbatim: tabLabel("Tools", count: tools.count)).tag(DetailTab.tools)
                        Text(verbatim: tabLabel("Resources", count: resources.count + templates.count)).tag(DetailTab.resources)
                        Text(verbatim: tabLabel("Prompts", count: prompts.count)).tag(DetailTab.prompts)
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
                    Menu {
                        Button {
                            showingEditor = true
                        } label: {
                            Label(loc.t("Edit Server"), systemImage: "slider.horizontal.3")
                        }
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label(loc.t("Delete Server"), systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(loc.t("More options"))
                }
            }
        }
        .sheet(isPresented: $showingEditor) {
            if let config {
                let wasAuthRequired: Bool = {
                    if case .authRequired = state { return true }
                    return false
                }()
                MCPServerEditorView(
                    existing: config,
                    onSavedServer: { savedID in
                        if wasAuthRequired, manager.server(for: savedID)?.enabled == true {
                            Task { await manager.connect(serverID: savedID) }
                        }
                    }
                ) {}
                .preferredColorScheme(appSettings.resolvedColorScheme)
            }
        }
        .sheet(isPresented: $showingActivity) {
            MCPActivityLogView()
                .preferredColorScheme(appSettings.resolvedColorScheme)
        }
        .sheet(item: $testingTool) { tool in
            MCPToolTesterSheet(serverID: serverID, tool: tool)
                .preferredColorScheme(appSettings.resolvedColorScheme)
        }
        .sheet(item: $viewingResource) { resource in
            MCPResourceReaderSheet(
                serverID: serverID,
                uri: resource.uri,
                title: resource.displayTitle,
                onAttach: onAttachResource
            )
            .preferredColorScheme(appSettings.resolvedColorScheme)
        }
        .sheet(item: $viewingTemplate) { template in
            MCPTemplateBuilderSheet(
                serverID: serverID,
                template: template,
                onAttach: onAttachResource
            )
            .preferredColorScheme(appSettings.resolvedColorScheme)
        }
        .sheet(item: $viewingPrompt) { prompt in
            MCPPromptPreviewSheet(
                serverID: serverID,
                prompt: prompt,
                onInsert: onInsertPrompt
            )
            .preferredColorScheme(appSettings.resolvedColorScheme)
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

    // MARK: - Connection Section

    private func statusHeader(_ config: MCPServerConfig) -> some View {
        KSection(title: "connection") {
            VStack(alignment: .leading, spacing: Space.s) {
                statusLabel
                Text(verbatim: config.urlString)
                    .font(T.mono(11))
                    .foregroundColor(T.ink2)
                    .textSelection(.enabled)

                if let instructions, !instructions.isEmpty {
                    DisclosureGroup(loc.t("Server instructions (untrusted)")) {
                        Text(verbatim: instructions)
                            .font(T.sans(12))
                            .foregroundColor(T.ink2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, Space.xxs)
                    }
                    .font(T.sans(12, .medium))
                    .tint(T.accent)
                }

                Toggle(loc.t("Server enabled"), isOn: Binding(
                    get: { config.enabled },
                    set: { enabled in
                        Task { await manager.setServerEnabled(serverID: serverID, enabled: enabled) }
                    }
                ))
                .font(T.sans(13))
                .tint(T.accent)

                if manager.hostsLinuxVM(serverID: serverID) {
                    Toggle(isOn: Binding(
                        get: { config.showsLivePreview },
                        set: { manager.setLivePreview(serverID: serverID, shown: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: Space.hair) {
                            Text(loc.t("Live VM preview")).font(T.sans(13))
                            Text(loc.t("Shows the VM's screen and commands in chat while a model uses it."))
                                .font(T.sans(11))
                                .foregroundColor(T.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(T.accent)
                    .accessibilityIdentifier("mcp.server.livePreview")
                }

                HStack(spacing: Space.s) {
                    if state.isConnected {
                        Button {
                            actionStatus = nil
                            actionFailed = false
                            isRefreshing = true
                            Task {
                                defer { isRefreshing = false }
                                await manager.refreshCapabilities(serverID: serverID)
                            }
                        } label: {
                            Label(loc.t(isRefreshing ? "Refreshing…" : "Refresh"), systemImage: "arrow.clockwise")
                                .font(T.sans(12, .semibold))
                        }
                        .glassButton()
                        .disabled(isRefreshing || !ageAssurance.allowsExternalMCPServers)

                        Button {
                            actionStatus = nil
                            actionFailed = false
                            isPinging = true
                            Task {
                                defer { isPinging = false }
                                do {
                                    let ms = try await manager.ping(serverID: serverID)
                                    actionStatus = loc.t("Pong · {{0}} ms")
                                        .replacingOccurrences(of: "{{0}}", with: "\(ms)")
                                } catch {
                                    actionFailed = true
                                    actionStatus = error.localizedDescription
                                }
                            }
                        } label: {
                            Label(loc.t("Ping"), systemImage: "dot.radiowaves.left.and.right")
                                .font(T.sans(12, .semibold))
                        }
                        .glassButton()
                        .disabled(isPinging || !ageAssurance.allowsExternalMCPServers)

                        Button(loc.t("Disconnect"), role: .destructive) {
                            actionStatus = nil
                            Task { await manager.disconnect(serverID: serverID) }
                        }
                        .font(T.sans(12, .semibold))
                        .glassButton()
                    } else {
                        Button {
                            actionStatus = nil
                            Task { await manager.connect(serverID: serverID) }
                        } label: {
                            Text(loc.t(state == .connecting ? "Connecting…" : "Connect"))
                        }
                        .glassButton(prominent: true)
                        .disabled(state == .connecting || !config.enabled || !ageAssurance.allowsExternalMCPServers)
                    }
                }

                if case .authRequired = state, config.authMode != .oauth2 {
                    Button {
                        showingEditor = true
                    } label: {
                        Label(loc.t("Update credentials"), systemImage: "key.fill")
                            .font(T.sans(12, .semibold))
                    }
                    .glassButton(prominent: true)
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
                    .disabled(isAuthenticatingOAuth || !ageAssurance.allowsExternalMCPServers)
                }

                if let actionStatus {
                    Text(verbatim: actionStatus)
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
            HStack(spacing: Space.xs) {
                Text(
                    loc.t("Connected · {{0}} · {{1}}")
                        .replacingOccurrences(of: "{{0}}", with: info?.title ?? info?.name ?? "MCP")
                        .replacingOccurrences(of: "{{1}}", with: transport.rawValue)
                )
                .font(T.sans(12, .semibold))
                .foregroundColor(T.good)
                .lineLimit(1)
                Spacer(minLength: Space.xxs)
                Text(verbatim: version)
                    .font(.caption2.monospaced())
                    .foregroundColor(T.ink3)
                    .padding(.horizontal, Space.xs)
                    .padding(.vertical, Space.hair)
                    .background(T.ink.opacity(0.08), in: Capsule())
            }
        case .authRequired(let msg):
            Text(loc.t("Auth required: {{0}}").replacingOccurrences(of: "{{0}}", with: msg))
                .font(T.sans(12)).foregroundColor(T.warn)
        case .error(let msg):
            Text(verbatim: msg).font(T.sans(12)).foregroundColor(T.bad)
        }
    }

    // MARK: - Tools Tab

    @ViewBuilder
    private func toolsSection(_ config: MCPServerConfig) -> some View {
        MCPPausedToolsSection(serverID: serverID)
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
                    annotationBadge("Paused", color: T.warn)
                }
                Spacer(minLength: Space.xxs)
                if state.isConnected && !rugPulled {
                    Button(loc.t("Test")) {
                        testingTool = tool
                    }
                    .font(T.sans(11, .semibold))
                    .glassButton()
                    .disabled(!ageAssurance.allowsExternalMCPServers)
                    .accessibilityIdentifier("mcp.tool.test.\(tool.name)")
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

    // MARK: - Resources Tab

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
                            Button {
                                viewingResource = res
                            } label: {
                                VStack(alignment: .leading, spacing: Space.hair) {
                                    HStack(spacing: Space.xs) {
                                        Text(verbatim: res.displayTitle)
                                            .font(T.sans(13, .semibold))
                                            .foregroundColor(T.ink)
                                        if updated.contains(res.uri) {
                                            Circle()
                                                .fill(T.accent)
                                                .frame(width: Space.xs, height: Space.xs)
                                                .accessibilityLabel(loc.t("Updated"))
                                        }
                                    }
                                    Text(verbatim: res.uri)
                                        .font(T.mono(10))
                                        .foregroundColor(T.ink3)
                                    if let desc = res.description, !desc.isEmpty {
                                        Text(verbatim: desc)
                                            .font(T.sans(11))
                                            .foregroundColor(T.ink2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!state.isConnected)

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
                            } else if state.isConnected {
                                Image(systemName: "chevron.forward")
                                    .font(.caption2)
                                    .foregroundColor(T.ink3)
                                    .padding(.top, Space.xxs)
                            }
                        }
                        if res.id != resources.last?.id || !templates.isEmpty {
                            Divider().overlay(T.rule)
                        }
                    }
                    ForEach(templates) { tpl in
                        Button {
                            viewingTemplate = tpl
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: Space.hair) {
                                    Text(verbatim: tpl.displayTitle)
                                        .font(T.sans(13, .semibold))
                                        .foregroundColor(T.ink)
                                    Text(verbatim: tpl.uriTemplate)
                                        .font(T.mono(10))
                                        .foregroundColor(T.accent)
                                    if let desc = tpl.description, !desc.isEmpty {
                                        Text(verbatim: desc)
                                            .font(T.sans(11))
                                            .foregroundColor(T.ink2)
                                    }
                                }
                                Spacer()
                                if state.isConnected {
                                    Image(systemName: "chevron.forward")
                                        .font(.caption2)
                                        .foregroundColor(T.ink3)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!state.isConnected)
                        if tpl.id != templates.last?.id {
                            Divider().overlay(T.rule)
                        }
                    }
                }
                .padding(Space.m)
            }
        }
    }

    // MARK: - Prompts Tab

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
                        Button {
                            viewingPrompt = prompt
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: Space.hair) {
                                    Text(verbatim: prompt.displayTitle)
                                        .font(T.sans(13, .semibold))
                                        .foregroundColor(T.ink)
                                    Text(verbatim: prompt.name)
                                        .font(T.mono(10))
                                        .foregroundColor(T.ink3)
                                    if let desc = prompt.description, !desc.isEmpty {
                                        Text(verbatim: desc)
                                            .font(T.sans(11))
                                            .foregroundColor(T.ink2)
                                    }
                                }
                                Spacer()
                                if state.isConnected {
                                    Image(systemName: "chevron.forward")
                                        .font(.caption2)
                                        .foregroundColor(T.ink3)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!state.isConnected)
                        if prompt.id != prompts.last?.id {
                            Divider().overlay(T.rule)
                        }
                    }
                }
                .padding(Space.m)
            }
        }
    }

    // MARK: - Info Tab (Capabilities, Roots & Recent Activity)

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

            KSection(title: "roots") {
                VStack(alignment: .leading, spacing: Space.s) {
                    if config.roots.isEmpty {
                        Text(loc.t("No roots configured."))
                            .font(T.sans(12))
                            .foregroundColor(T.ink3)
                    } else {
                        ForEach(config.roots) { root in
                            HStack(spacing: Space.s) {
                                Text(verbatim: root.uri)
                                    .font(T.mono(11))
                                    .foregroundColor(T.ink)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button(role: .destructive) {
                                    let updated = config.roots.filter { $0.uri != root.uri }
                                    manager.updateRoots(serverID: serverID, roots: updated)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .frame(width: Size.tile, height: Size.tile)
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(T.bad)
                                .accessibilityLabel(loc.t("Remove"))
                            }
                        }
                    }
                    Divider().overlay(T.rule)
                    HStack(spacing: Space.s) {
                        TextField("file:///path/to/workspace", text: $newRootURI)
                            .font(T.mono(11))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(Space.s)
                            .frame(minHeight: Size.control)
                            .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                            .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                        Button(loc.t("Add root")) {
                            addRoot(to: config)
                        }
                        .font(T.sans(12, .semibold))
                        .glassButton()
                        .disabled(newRootURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let rootError {
                        Text(verbatim: rootError)
                            .font(T.sans(11))
                            .foregroundColor(T.bad)
                    }
                }
                .padding(Space.m)
            }

            KSection(title: "recent activity") {
                VStack(alignment: .leading, spacing: Space.s) {
                    if recentEntries.isEmpty {
                        Text(loc.t("No MCP activity yet"))
                            .font(T.sans(12))
                            .foregroundColor(T.ink3)
                    } else {
                        ForEach(recentEntries) { entry in
                            VStack(alignment: .leading, spacing: Space.hair) {
                                HStack {
                                    Text(verbatim: entry.kind.rawValue.uppercased())
                                        .font(T.mono(10, .semibold))
                                        .tracking(TextScale.capsTracking)
                                        .foregroundColor(entry.kind == .error ? T.bad : (entry.kind == .rugPull || entry.kind == .redacted ? T.warn : T.accent))
                                    Spacer()
                                    Text(entry.timestamp.formatted(date: .omitted, time: .shortened))
                                        .font(T.mono(10))
                                        .foregroundColor(T.ink3)
                                }
                                if let target = entry.targetName, !target.isEmpty {
                                    Text(verbatim: target)
                                        .font(T.mono(11))
                                        .foregroundColor(T.ink)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                if let note = entry.note, !note.isEmpty {
                                    Text(verbatim: note)
                                        .font(T.sans(11))
                                        .foregroundColor(T.ink3)
                                        .lineLimit(1)
                                }
                            }
                            if entry.id != recentEntries.last?.id {
                                Divider().overlay(T.rule)
                            }
                        }
                    }
                    Button {
                        showingActivity = true
                    } label: {
                        Label(loc.t("MCP Activity Log"), systemImage: "list.bullet.rectangle")
                            .font(T.sans(12, .semibold))
                    }
                    .glassButton()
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

    private func addRoot(to config: MCPServerConfig) {
        let trimmed = newRootURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "file",
              !url.path.isEmpty else {
            rootError = loc.t("Each root must use a valid file:// URI (for example file:///workspace).")
            return
        }
        guard !config.roots.contains(where: { $0.uri == trimmed }) else {
            newRootURI = ""
            rootError = nil
            return
        }
        let updated = config.roots + [MCPRoot(uri: trimmed)]
        manager.updateRoots(serverID: serverID, roots: updated)
        newRootURI = ""
        rootError = nil
    }
}
