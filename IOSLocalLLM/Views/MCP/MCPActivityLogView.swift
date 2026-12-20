import SwiftUI

struct MCPActivityLogView: View {
    @ObservedObject private var log = MCPActivityLogger.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @State private var confirmingClear = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if log.entries.isEmpty {
                        emptyState
                    } else {
                        ForEach(log.entries) { entry in
                            row(entry)
                            Rectangle().fill(T.rule).frame(height: 1)
                        }
                    }
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(loc.t("MCP Activity"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }
                        .foregroundColor(T.ink)
                }
                if !log.entries.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(loc.t("Clear"), role: .destructive) { confirmingClear = true }
                            .foregroundColor(T.bad)
                    }
                }
            }
            .confirmationDialog(
                loc.t("Clear MCP activity log?"),
                isPresented: $confirmingClear,
                titleVisibility: .visible
            ) {
                Button(loc.t("Clear"), role: .destructive) { log.clear() }
                Button(loc.t("Cancel"), role: .cancel) {}
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "server.rack")
                .font(.title)
                .foregroundColor(T.ink3)
            Text(loc.t("No MCP activity yet"))
                .font(T.sans(14, .semibold))
                .foregroundColor(T.ink2)
            Text(loc.t("Connection, tool, resource, prompt, and security events appear here. Secrets and payloads are never logged."))
                .font(T.sans(12))
                .foregroundColor(T.ink3)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Space.l)
        }
        .padding(.top, Space.xxl)
        .frame(maxWidth: .infinity)
    }

    private func label(for kind: MCPActivityEntry.Kind) -> String {
        switch kind {
        case .connect: return loc.t("Connected")
        case .toolsList: return loc.t("Tools list")
        case .toolCall: return loc.t("Tool call")
        case .resourceRead: return loc.t("Resource read")
        case .promptGet: return loc.t("Prompt")
        case .sampling: return loc.t("Sampling")
        case .elicitation: return loc.t("Input request")
        case .oauth: return loc.t("OAuth")
        case .rugPull: return loc.t("Schema changed")
        case .redacted: return loc.t("Sanitized")
        case .serverLog: return loc.t("Server log")
        case .error: return loc.t("Error")
        }
    }

    private func row(_ entry: MCPActivityEntry) -> some View {
        let color: Color = {
            switch entry.kind {
            case .error: return T.bad
            case .rugPull, .redacted: return T.warn
            case .toolCall, .sampling, .elicitation: return T.accent
            case .serverLog: return T.ink3
            case .connect, .oauth, .toolsList, .resourceRead, .promptGet: return T.good
            }
        }()

        return VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.xs) {
                Text(label(for: entry.kind).uppercased())
                    .font(T.mono(10, .semibold))
                    .tracking(TextScale.capsTracking)
                    .foregroundColor(color)
                Text(verbatim: "· \(entry.serverName)")
                    .font(T.mono(10))
                    .foregroundColor(T.ink2)
                Spacer()
                Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(T.mono(10))
                    .foregroundColor(T.ink3)
            }
            if let target = entry.targetName, !target.isEmpty {
                Text(verbatim: target)
                    .font(T.mono(11, .medium))
                    .foregroundColor(T.ink)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            HStack(spacing: Space.s) {
                Text(verbatim: entry.host)
                    .font(T.mono(10))
                    .foregroundColor(T.ink3)
                if let code = entry.statusCode {
                    Text(verbatim: "HTTP \(code)")
                        .font(T.mono(10))
                        .foregroundColor(T.ink3)
                }
                if let bytes = entry.bytesIn {
                    Text(verbatim: "\(bytes) B")
                        .font(T.mono(10))
                        .foregroundColor(T.ink3)
                }
                if let ms = entry.durationMs {
                    Text(verbatim: "\(ms) ms")
                        .font(T.mono(10))
                        .foregroundColor(T.ink3)
                }
            }
            if let note = entry.note, !note.isEmpty {
                Text(verbatim: note)
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .accessibilityElement(children: .combine)
    }
}
