import MCPCore
import SwiftUI

/// Compact in-chat status strip showing configured MCP server/tool health,
/// a one-tap inline Connect pill when enabled servers are offline, and quick
/// access to the chat MCP hub sheet.
struct MCPChatStatusBar: View {
    let onTap: () -> Void

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T

    private var enabledServers: [MCPServerConfig] {
        manager.servers.filter(\.enabled)
    }

    private var connectedCount: Int {
        enabledServers.filter { manager.state(for: $0.id).isConnected }.count
    }

    private var connectingCount: Int {
        enabledServers.filter { manager.state(for: $0.id) == .connecting }.count
    }

    private var hasAuthRequired: Bool {
        enabledServers.contains {
            if case .authRequired = manager.state(for: $0.id) { return true }
            return false
        }
    }

    private var rugPullCount: Int {
        enabledServers.reduce(0) { total, server in
            guard manager.state(for: server.id).isConnected else { return total }
            return total + (manager.rugPulledTools[server.id]?.count ?? 0)
        }
    }

    private var canQuickConnect: Bool {
        manager.settings.globalEnabled
            && connectedCount == 0
            && connectingCount == 0
            && enabledServers.contains { server in
                switch manager.state(for: server.id) {
                case .disconnected, .error: return true
                case .connecting, .connected, .authRequired: return false
                }
            }
    }

    private var tintColor: Color {
        if !manager.settings.globalEnabled { return T.ink3 }
        if rugPullCount > 0 || hasAuthRequired || connectingCount > 0 { return T.warn }
        if connectedCount > 0 { return T.good }
        return T.ink3
    }

    private var summaryText: String {
        _ = manager.registryRevision
        if !manager.settings.globalEnabled {
            return loc.t("MCP off · {{0}} configured")
                .replacingOccurrences(of: "{{0}}", with: "\(manager.servers.count)")
        }
        if connectedCount > 0 {
            return loc.t("{{0}} MCP · {{1}} tools")
                .replacingOccurrences(of: "{{0}}", with: "\(connectedCount)")
                .replacingOccurrences(of: "{{1}}", with: "\(manager.activeMCPToolCount)")
        }
        if connectingCount > 0 {
            return loc.t("Connecting MCP…")
        }
        return loc.t("MCP ready · {{0}} disconnected")
            .replacingOccurrences(of: "{{0}}", with: "\(enabledServers.count)")
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Button(action: onTap) {
                HStack(spacing: Space.s) {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(tintColor)
                        .frame(width: Size.glyph, height: Size.glyph)
                        .accessibilityHidden(true)

                    Text(verbatim: summaryText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(T.ink2)
                        .lineLimit(1)

                    if rugPullCount > 0 {
                        Text(
                            loc.t("{{0}} paused")
                                .replacingOccurrences(of: "{{0}}", with: "\(rugPullCount)")
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(T.warn)
                        .padding(.horizontal, Space.xs)
                        .padding(.vertical, Space.hair)
                        .background(T.warn.opacity(T.isDark ? 0.20 : 0.12), in: Capsule())
                    }

                    Spacer(minLength: Space.xxs)
                }
                .frame(minHeight: Size.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("mcp.chat.statusBar")

            if connectingCount > 0 {
                ProgressView()
                    .controlSize(.small)
                    .tint(T.warn)
                    .accessibilityHidden(true)
            } else if canQuickConnect {
                Button {
                    HapticManager.impact(.light)
                    Task { await manager.connectAllEnabledDisconnected() }
                } label: {
                    Text(loc.t("Connect"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(T.accent)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.xs)
                        .background(
                            Capsule().fill(T.accent.opacity(T.isDark ? 0.18 : 0.10))
                        )
                        .frame(minHeight: Size.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mcp.chat.connect")
            }

            Button(action: onTap) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(T.ink3)
                    .frame(minWidth: Size.tile, minHeight: Size.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, Space.m)
        .frame(minHeight: Size.control)
        .overlay(alignment: .bottom) {
            Rectangle().fill(T.rule).frame(height: AppStroke.hairline)
        }
    }
}

/// Tools a server added or changed after it was trusted, with what they say
/// they do and a way to turn them on. Empty when nothing is paused.
struct MCPPausedToolsSection: View {
    let serverID: UUID

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T
    /// The tools on screen when "Trust all" was tapped; only those get trusted.
    @State private var confirming: [MCPTool]?

    private var paused: [MCPTool] { manager.pausedTools(serverID: serverID) }

    var body: some View {
        if !paused.isEmpty {
            KSection(title: "paused tools") {
                VStack(alignment: .leading, spacing: Space.s) {
                    Text(loc.t("These tools are new or changed since you trusted this server. The assistant can't use them until you do."))
                        .font(T.sans(12))
                        .foregroundColor(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    if paused.count > 1 {
                        Button {
                            confirming = paused
                        } label: {
                            Text(loc.t("Trust all {{0}}").replacingOccurrences(of: "{{0}}", with: "\(paused.count)"))
                                .font(T.sans(13, .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .glassButton(prominent: true)
                        .controlSize(.large)
                        .accessibilityIdentifier("mcp.paused.trustAll")
                    }
                }
                .padding(Space.m)
                ForEach(paused) { tool in
                    Rectangle().fill(T.rule).frame(height: AppStroke.hairline)
                    row(tool)
                }
            }
            .confirmationDialog(
                loc.t("Trust all {{0}}").replacingOccurrences(of: "{{0}}", with: "\(confirming?.count ?? 0)"),
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible,
                presenting: confirming
            ) { tools in
                Button(loc.t("Trust")) { manager.trustTools(tools, serverID: serverID) }
            } message: { tools in
                Text(verbatim: tools.map(trustSummaryLabel).joined(separator: ", "))
            }
        }
    }

    private func trustSummaryLabel(_ tool: MCPTool) -> String {
        var flags: [String] = []
        if tool.annotations?.destructiveHint == true { flags.append(loc.t("destructive")) }
        if tool.annotations?.readOnlyHint == true { flags.append(loc.t("read-only")) }
        if tool.annotations?.openWorldHint == true { flags.append(loc.t("open-world")) }
        if flags.isEmpty { return tool.displayTitle }
        return "\(tool.displayTitle) (\(flags.joined(separator: ", ")))"
    }

    private func annotationChip(_ key: String, color: Color) -> some View {
        Text(loc.t(key))
            .font(T.mono(10, .semibold))
            .foregroundColor(color)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func row(_ tool: MCPTool) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .top, spacing: Space.s) {
                VStack(alignment: .leading, spacing: Space.hair) {
                    HStack(spacing: Space.xs) {
                        Text(verbatim: tool.displayTitle)
                            .font(T.sans(14, .semibold))
                            .foregroundColor(T.ink)
                        Text(loc.t(manager.isNewTool(serverID: serverID, toolName: tool.name) ? "New" : "Changed"))
                            .font(T.mono(10, .semibold))
                            .foregroundColor(T.warn)
                    }
                    if let description = tool.description, !description.isEmpty {
                        Text(verbatim: description)
                            .font(T.sans(12))
                            .foregroundColor(T.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: Space.xs)
                Button(loc.t("Trust")) { manager.trustTools([tool], serverID: serverID) }
                    .font(T.sans(12, .semibold))
                    .glassButton()
                    .accessibilityLabel("\(loc.t("Trust")) \(tool.displayTitle)")
                    .accessibilityIdentifier("mcp.paused.trust.\(tool.name)")
            }

            if tool.annotations?.readOnlyHint == true
                || tool.annotations?.destructiveHint == true
                || tool.annotations?.idempotentHint == true
                || tool.annotations?.openWorldHint == true {
                HStack(spacing: Space.xs) {
                    if tool.annotations?.readOnlyHint == true {
                        annotationChip("Read-only hint", color: T.good)
                    }
                    if tool.annotations?.destructiveHint == true {
                        annotationChip("Destructive hint", color: T.bad)
                    }
                    if tool.annotations?.idempotentHint == true {
                        annotationChip("Idempotent hint", color: T.ink2)
                    }
                    if tool.annotations?.openWorldHint == true {
                        annotationChip("Open-world hint", color: T.warn)
                    }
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
                .frame(maxHeight: Size.control * 4)
            }
            .font(T.sans(11, .medium))
            .tint(T.accent)
        }
        .padding(Space.m)
    }
}

/// Points to vzrmcp, the Mac app that gives this assistant tools, on GitHub.
/// Built like the rows around it, so it reads as part of the page.
struct VzrmcpLinkSection: View {
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T

    var body: some View {
        KSection(title: "open source") {
            Link(destination: URL(string: "https://github.com/Mesutcydev/vzrmcp")!) {
                HStack(spacing: Space.s) {
                    Image("vzrmcp_app_icon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: Size.control, height: Size.control)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .stroke(T.rule, lineWidth: 1)
                        )
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(verbatim: "vzrmcp")
                            .font(T.sans(14, .medium))
                            .foregroundColor(T.ink)
                        Text(loc.t("A free Mac app that gives your assistant web search, shared folders and a Linux VM."))
                            .font(T.sans(12))
                            .foregroundColor(T.ink3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Space.xs)
                    Image(systemName: "arrow.up.right")
                        .font(.caption2)
                        .foregroundColor(T.ink3)
                        .accessibilityHidden(true)
                }
                .padding(Space.m)
                .frame(minHeight: Size.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(loc.t("View on GitHub"))
            .accessibilityIdentifier("mcp.vzrmcp.github")
        }
    }
}
