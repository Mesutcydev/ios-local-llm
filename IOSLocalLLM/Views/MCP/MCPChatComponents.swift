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
