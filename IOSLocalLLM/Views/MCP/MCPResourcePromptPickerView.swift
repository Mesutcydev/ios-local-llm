import MCPCore
import SwiftUI

struct MCPResourcePromptPickerView: View {
    /// A binding, so the first presentation doesn't read the value from before
    /// it was set (it opened Resources when the status bar asked for Servers).
    @Binding var initialTab: PickerTab?
    let onAttachResource: (String, String) -> Void
    let onInsertPrompt: (String) -> Void
    let onOpenSettings: () -> Void

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var appSettings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @State private var selectedTab: PickerTab = .servers
    @State private var didSelectInitialTab = false
    @State private var activePrompt: (server: MCPServerConfig, prompt: MCPPrompt)?
    @State private var activeTemplate: (server: MCPServerConfig, template: MCPResourceTemplate)?
    @State private var fieldValues: [String: String] = [:]
    @State private var activeCompletionField: String = ""
    @State private var completions: [String] = []
    @State private var completionTask: Task<Void, Never>?
    @State private var fetchTask: Task<Void, Never>?
    @State private var statusError: String?
    @State private var isLoading = false

    enum PickerTab: String, CaseIterable, Identifiable {
        case servers, resources, prompts
        var id: String { rawValue }
    }

    private var connectedServers: [MCPServerConfig] {
        manager.servers.filter { $0.enabled && manager.state(for: $0.id).isConnected }
    }

    private var totalResourceCount: Int {
        connectedServers.reduce(0) { total, server in
            total + (manager.resourcesByServer[server.id]?.count ?? 0)
                + (manager.templatesByServer[server.id]?.count ?? 0)
        }
    }

    private var totalPromptCount: Int {
        connectedServers.reduce(0) { total, server in
            total + (manager.promptsByServer[server.id]?.count ?? 0)
        }
    }

    private var hasAnyResources: Bool { totalResourceCount > 0 }
    private var hasAnyPrompts: Bool { totalPromptCount > 0 }

    private func tabTitle(_ base: String, count: Int) -> String {
        count > 0 ? "\(loc.t(base)) (\(count))" : loc.t(base)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(loc.t("Section"), selection: $selectedTab) {
                    Text(verbatim: tabTitle("Servers", count: manager.servers.count)).tag(PickerTab.servers)
                    Text(verbatim: tabTitle("Resources", count: totalResourceCount)).tag(PickerTab.resources)
                    Text(verbatim: tabTitle("Prompts", count: totalPromptCount)).tag(PickerTab.prompts)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, Space.m)
                .padding(.top, Space.s)

                ScrollView {
                    VStack(spacing: 0) {
                        if selectedTab == .servers {
                            serversTabContent
                        } else if connectedServers.isEmpty {
                            emptyState
                        } else if let tpl = activeTemplate {
                            templateForm(server: tpl.server, template: tpl.template)
                        } else if let prm = activePrompt {
                            promptForm(server: prm.server, prompt: prm.prompt)
                        } else {
                            switch selectedTab {
                            case .servers:
                                EmptyView()
                            case .resources:
                                if hasAnyResources { resourcesList } else { noItemsState(message: "No resources advertised by connected servers.") }
                            case .prompts:
                                if hasAnyPrompts { promptsList } else { noItemsState(message: "No prompts advertised by connected servers.") }
                            }
                        }
                        if let statusError {
                            Text(statusError)
                                .font(T.sans(12))
                                .foregroundColor(T.bad)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(Space.m)
                        }
                    }
                    .frame(maxWidth: AppLayout.readingWidth)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, Space.l)
                }
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(loc.t("MCP Context"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if activePrompt != nil || activeTemplate != nil {
                        Button(loc.t("Back")) {
                            resetFormState()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }
                }
            }
            .onAppear {
                guard !didSelectInitialTab else { return }
                didSelectInitialTab = true
                if let initialTab {
                    selectedTab = initialTab
                } else {
                    selectedTab = connectedServers.isEmpty ? .servers : .resources
                }
            }
            .onChange(of: selectedTab) { _, _ in
                resetFormState()
            }
            .onDisappear {
                completionTask?.cancel()
                completionTask = nil
                fetchTask?.cancel()
                fetchTask = nil
            }
        }
    }

    private func resetFormState() {
        completionTask?.cancel()
        completionTask = nil
        fetchTask?.cancel()
        fetchTask = nil
        activePrompt = nil
        activeTemplate = nil
        fieldValues = [:]
        activeCompletionField = ""
        completions = []
        statusError = nil
        isLoading = false
    }

    // MARK: - Servers Tab

    private var serversTabContent: some View {
        VStack(spacing: 0) {
            KSection(title: "status") {
                VStack(alignment: .leading, spacing: Space.s) {
                    Toggle(loc.t("Enable MCP tools in chat"), isOn: Binding(
                        get: { manager.settings.globalEnabled },
                        set: { manager.setGlobalEnabled($0) }
                    ))
                    .font(T.sans(14))
                    .tint(T.accent)

                    Text(
                        loc.t("{{0}} connected · {{1}} active tools")
                            .replacingOccurrences(of: "{{0}}", with: "\(manager.connectedServerCount)")
                            .replacingOccurrences(of: "{{1}}", with: "\(manager.activeMCPToolCount)")
                    )
                    .font(T.mono(11))
                    .foregroundColor(T.ink3)
                }
                .padding(Space.m)
            }

            ForEach(connectedServers) { MCPPausedToolsSection(serverID: $0.id) }

            KSection(title: "configured servers") {
                if manager.servers.isEmpty {
                    VStack(spacing: Space.s) {
                        Image(systemName: "server.rack")
                            .font(.title2)
                            .foregroundColor(T.ink3)
                        Text(loc.t("No MCP servers added yet."))
                            .font(T.sans(13))
                            .foregroundColor(T.ink3)
                        Button(loc.t("Open MCP Settings")) {
                            onOpenSettings()
                            dismiss()
                        }
                        .glassButton(prominent: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(Space.m)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(manager.servers.enumerated()), id: \.element.id) { index, server in
                            if index > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                            chatServerRow(server)
                        }
                    }
                }
            }

            if !manager.servers.isEmpty {
                Button {
                    onOpenSettings()
                    dismiss()
                } label: {
                    Label(loc.t("Manage MCP Servers"), systemImage: "gearshape")
                        .font(T.sans(13, .semibold))
                        .frame(maxWidth: .infinity)
                }
                .glassButton()
                .padding(.horizontal, Space.m)
                .padding(.top, Space.m)
            }

            VzrmcpLinkSection()
        }
    }

    private func chatServerRow(_ server: MCPServerConfig) -> some View {
        let state = manager.state(for: server.id)
        let dotColor: Color = {
            switch state {
            case .connected: return T.good
            case .connecting, .authRequired: return T.warn
            case .error: return T.bad
            case .disconnected: return T.ink3
            }
        }()
        let subtitle: String = {
            if !server.enabled {
                return "\(loc.t("Disabled")) · \(server.hostDisplay)"
            }
            if state.isConnected {
                let toolCount = manager.toolsByServer[server.id]?.count ?? 0
                return loc.t("Connected · {{0}} tools")
                    .replacingOccurrences(of: "{{0}}", with: "\(toolCount)")
            }
            switch state {
            case .connecting: return loc.t("Connecting…")
            case .authRequired: return loc.t("Sign in required")
            case .error: return loc.t("Connection error")
            case .disconnected, .connected: return "\(loc.t("Disconnected")) · \(server.hostDisplay)"
            }
        }()

        return HStack(spacing: Space.s) {
            NavigationLink {
                MCPServerDetailView(
                    serverID: server.id,
                    onAttachResource: { name, text in
                        onAttachResource(name, text)
                        dismiss()
                    },
                    onInsertPrompt: { text in
                        onInsertPrompt(text)
                        dismiss()
                    }
                )
                .preferredColorScheme(appSettings.resolvedColorScheme)
            } label: {
                HStack(spacing: Space.s) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: Space.xs, height: Space.xs)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(verbatim: server.name)
                            .font(T.sans(14, .semibold))
                            .foregroundColor(T.ink)
                        Text(verbatim: subtitle)
                            .font(T.mono(11))
                            .foregroundColor(T.ink3)
                            .lineLimit(1)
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
                    ProgressView().controlSize(.small)
                } else {
                    Text(loc.t(state.isConnected ? "Disconnect" : "Connect"))
                        .font(T.sans(12, .semibold))
                }
            }
            .glassButton()
            .disabled(state == .connecting || !server.enabled)
        }
        .padding(Space.m)
    }

    // MARK: - Empty States

    private var emptyState: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "server.rack")
                .font(.title)
                .foregroundColor(T.ink3)
            Text(loc.t("No connected MCP servers"))
                .font(T.sans(14, .semibold))
                .foregroundColor(T.ink2)
            Text(loc.t("Connect a server in MCP Settings to attach resources or insert server prompts."))
                .font(T.sans(12))
                .foregroundColor(T.ink3)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Space.l)
            Button(loc.t("Open MCP Settings")) {
                onOpenSettings()
                dismiss()
            }
            .glassButton(prominent: true)
            .padding(.top, Space.xs)
        }
        .padding(.top, Space.xxl)
    }

    private func noItemsState(message: String) -> some View {
        VStack(spacing: Space.s) {
            Image(systemName: "tray")
                .font(.title)
                .foregroundColor(T.ink3)
            Text(loc.t(message))
                .font(T.sans(13))
                .foregroundColor(T.ink3)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Space.l)
        }
        .padding(.top, Space.xxl)
    }

    // MARK: - Resources & Prompts Lists

    private var resourcesList: some View {
        VStack(spacing: 0) {
            ForEach(connectedServers) { server in
                let resources = manager.resourcesByServer[server.id] ?? []
                let templates = manager.templatesByServer[server.id] ?? []
                if !resources.isEmpty || !templates.isEmpty {
                    KSection(title: server.name, verbatim: true) {
                        VStack(spacing: 0) {
                            ForEach(Array(resources.enumerated()), id: \.element.id) { idx, resource in
                                if idx > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                                Button {
                                    fetchResource(server: server, uri: resource.uri, title: resource.displayTitle)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: Space.hair) {
                                            Text(verbatim: resource.displayTitle).font(T.sans(13, .semibold)).foregroundColor(T.ink)
                                            Text(verbatim: resource.uri).font(T.mono(10)).foregroundColor(T.ink3).lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "paperclip").foregroundColor(T.accent)
                                    }
                                    .padding(Space.m)
                                    .frame(minHeight: Size.control)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isLoading)
                            }
                            if !resources.isEmpty && !templates.isEmpty {
                                Rectangle().fill(T.rule).frame(height: 1)
                            }
                            ForEach(Array(templates.enumerated()), id: \.element.id) { idx, template in
                                if idx > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                                Button {
                                    fieldValues = [:]
                                    activeCompletionField = template.variableNames.first ?? ""
                                    completions = []
                                    statusError = nil
                                    activeTemplate = (server, template)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: Space.hair) {
                                            Text(verbatim: template.displayTitle).font(T.sans(13, .semibold)).foregroundColor(T.ink)
                                            Text(verbatim: template.uriTemplate).font(T.mono(10)).foregroundColor(T.accent).lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.forward").foregroundColor(T.ink3)
                                    }
                                    .padding(Space.m)
                                    .frame(minHeight: Size.control)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    private var promptsList: some View {
        VStack(spacing: 0) {
            ForEach(connectedServers) { server in
                let prompts = manager.promptsByServer[server.id] ?? []
                if !prompts.isEmpty {
                    KSection(title: server.name, verbatim: true) {
                        VStack(spacing: 0) {
                            ForEach(Array(prompts.enumerated()), id: \.element.id) { idx, prompt in
                                if idx > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                                Button {
                                    if (prompt.arguments ?? []).isEmpty {
                                        fetchPrompt(server: server, prompt: prompt, args: [:])
                                    } else {
                                        fieldValues = [:]
                                        activeCompletionField = prompt.arguments?.first?.name ?? ""
                                        completions = []
                                        statusError = nil
                                        activePrompt = (server, prompt)
                                    }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: Space.hair) {
                                            Text(verbatim: prompt.displayTitle).font(T.sans(13, .semibold)).foregroundColor(T.ink)
                                            if let desc = prompt.description, !desc.isEmpty {
                                                Text(verbatim: desc).font(T.sans(11)).foregroundColor(T.ink3).lineLimit(2)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: "text.badge.plus").foregroundColor(T.accent)
                                    }
                                    .padding(Space.m)
                                    .frame(minHeight: Size.control)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isLoading)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Forms

    private func templateForm(server: MCPServerConfig, template: MCPResourceTemplate) -> some View {
        KSection(title: template.displayTitle, verbatim: true) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text(verbatim: template.uriTemplate).font(T.mono(11)).foregroundColor(T.ink2)
                ForEach(template.variableNames, id: \.self) { name in
                    TextField(name, text: Binding(
                        get: { fieldValues[name] ?? "" },
                        set: { value in
                            fieldValues[name] = value
                            activeCompletionField = name
                            scheduleCompletion(
                                serverID: server.id,
                                ref: .resource(uri: template.uriTemplate),
                                name: name,
                                value: value
                            )
                        }
                    ))
                    .font(T.mono(12))
                    .padding(Space.s)
                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                }
                completionChips(for: activeCompletionField)
                Button(loc.t("Attach Resource")) {
                    for name in template.variableNames where (fieldValues[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        statusError = loc.t("Fill in required field '{{0}}'.").replacingOccurrences(of: "{{0}}", with: name)
                        return
                    }
                    let expanded = template.expanding(values: fieldValues)
                    fetchResource(server: server, uri: expanded, title: template.displayTitle)
                }
                .glassButton(prominent: true)
                .disabled(isLoading)
            }
            .padding(Space.m)
        }
    }

    private func promptForm(server: MCPServerConfig, prompt: MCPPrompt) -> some View {
        KSection(title: prompt.displayTitle, verbatim: true) {
            VStack(alignment: .leading, spacing: Space.s) {
                if let desc = prompt.description, !desc.isEmpty {
                    Text(verbatim: desc).font(T.sans(12)).foregroundColor(T.ink2)
                }
                ForEach(prompt.arguments ?? []) { arg in
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(verbatim: arg.required == true ? "\(arg.name) *" : arg.name)
                            .font(T.sans(12, .medium)).foregroundColor(T.ink)
                        TextField(arg.description ?? arg.name, text: Binding(
                            get: { fieldValues[arg.name] ?? "" },
                            set: { value in
                                fieldValues[arg.name] = value
                                activeCompletionField = arg.name
                                scheduleCompletion(
                                    serverID: server.id,
                                    ref: .prompt(name: prompt.name),
                                    name: arg.name,
                                    value: value
                                )
                            }
                        ))
                        .font(T.sans(13))
                        .padding(Space.s)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                    }
                }
                completionChips(for: activeCompletionField)
                Button(loc.t("Insert Prompt")) {
                    var nonEmptyArgs: [String: String] = [:]
                    for arg in prompt.arguments ?? [] {
                        let value = (fieldValues[arg.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if value.isEmpty {
                            if arg.required == true {
                                statusError = loc.t("Fill in required field '{{0}}'.").replacingOccurrences(of: "{{0}}", with: arg.name)
                                return
                            }
                        } else {
                            nonEmptyArgs[arg.name] = value
                        }
                    }
                    fetchPrompt(server: server, prompt: prompt, args: nonEmptyArgs)
                }
                .glassButton(prominent: true)
                .disabled(isLoading)
            }
            .padding(Space.m)
        }
    }

    private func scheduleCompletion(serverID: UUID, ref: MCPCompletionReference, name: String, value: String) {
        completionTask?.cancel()
        let contextSnapshot = fieldValues
        completionTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let values = await manager.complete(
                serverID: serverID,
                ref: ref,
                argument: MCPCompletionArgument(name: name, value: value),
                context: MCPCompletionContext(arguments: contextSnapshot)
            )
            guard !Task.isCancelled, activeCompletionField == name else { return }
            completions = values
        }
    }

    @ViewBuilder
    private func completionChips(for fieldName: String) -> some View {
        if !completions.isEmpty && !fieldName.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Space.xs) {
                    ForEach(completions.prefix(8), id: \.self) { suggestion in
                        Button(suggestion) {
                            fieldValues[fieldName] = suggestion
                        }
                        .font(T.mono(11))
                        .glassButton()
                    }
                }
            }
        }
    }

    private func fetchResource(server: MCPServerConfig, uri: String, title: String) {
        fetchTask?.cancel()
        isLoading = true
        statusError = nil
        fetchTask = Task {
            defer {
                isLoading = false
                fetchTask = nil
            }
            do {
                let raw = try await manager.readResource(serverID: server.id, uri: uri)
                guard !Task.isCancelled else { return }
                let hasText = raw.contents.contains { $0.text != nil }
                if !hasText && !raw.contents.isEmpty {
                    let mime = raw.contents.first?.mimeType ?? "binary"
                    statusError = loc.t("Binary resource ({{0}}) cannot be attached as text.")
                        .replacingOccurrences(of: "{{0}}", with: mime)
                    return
                }
                let sanitized = MCPContentSanitizer.sanitize(raw.renderedText, maxChars: FileAttachmentService.perFileByteCap).sanitized
                onAttachResource("\(server.name): \(title)", sanitized)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusError = error.localizedDescription
            }
        }
    }

    private func fetchPrompt(server: MCPServerConfig, prompt: MCPPrompt, args: [String: String]) {
        fetchTask?.cancel()
        isLoading = true
        statusError = nil
        fetchTask = Task {
            defer {
                isLoading = false
                fetchTask = nil
            }
            do {
                let text = try await manager.getPrompt(serverID: server.id, name: prompt.name, arguments: args)
                guard !Task.isCancelled else { return }
                onInsertPrompt(text)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusError = error.localizedDescription
            }
        }
    }
}
