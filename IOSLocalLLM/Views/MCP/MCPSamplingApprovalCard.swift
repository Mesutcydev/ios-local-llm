import MCPCore
import SwiftUI

struct MCPSamplingApprovalCard: View {
    let request: PendingMCPSampling
    let isRunning: Bool
    let onAllow: () -> Void
    let onDecline: () -> Void

    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var safetyMonitor = DeviceSafetyMonitor.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T
    @State private var hasSubmitted = false

    private var prepared: MCPSamplingPreparedPayload {
        MCPSamplingPreparedPayload.prepare(from: request.params)
    }

    private var canApprove: Bool {
        assistant.activeExecutionLocation == .localDownloaded
            && assistant.state == .ready
            && safetyMonitor.stopReason == nil
            && !hasSubmitted
    }

    private var blockedReason: String? {
        if assistant.activeExecutionLocation != .localDownloaded {
            return loc.t("Select a local downloaded model to approve sampling. Apple Private Cloud is never used.")
        }
        if let stop = safetyMonitor.stopReason {
            return "\(stop.title): \(stop.detail)"
        }
        if assistant.state != .ready {
            return loc.t("Load a local model in Assistant before approving sampling.")
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KCaption(text: "MCP SAMPLING REQUEST")
                        KPageTitle(title: "Run local model?", size: 24)
                        Text(
                            loc.t("Server \"{{0}}\" ({{1}}) asked your device to generate a completion using your local model. The generated text will be sent back to that server.")
                                .replacingOccurrences(of: "{{0}}", with: request.serverName)
                                .replacingOccurrences(of: "{{1}}", with: request.serverHost)
                        )
                        .font(T.sans(13))
                        .foregroundColor(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Space.m)

                    KSection(title: "target model") {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(verbatim: assistant.activeDisplayName)
                                .font(T.sans(14, .semibold))
                                .foregroundColor(T.ink)
                            Text(
                                loc.t("Max tokens: {{0}} · Local model only")
                                    .replacingOccurrences(of: "{{0}}", with: "\(min(max(1, request.params.maxTokens), 512))")
                            )
                            .font(T.mono(11))
                            .foregroundColor(T.ink3)
                            if isRunning {
                                HStack(spacing: Space.xs) {
                                    ProgressView().controlSize(.small)
                                    Text(loc.t("Generating…"))
                                        .font(T.sans(12))
                                        .foregroundColor(T.ink2)
                                }
                                .accessibilityElement(children: .combine)
                            } else if let blockedReason {
                                Text(blockedReason)
                                    .font(T.sans(12))
                                    .foregroundColor(T.warn)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.m)
                    }

                    if prepared.hasAnyTruncation {
                        KSection(title: "notice") {
                            VStack(alignment: .leading, spacing: Space.xxs) {
                                Text(loc.t("Part of this sampling prompt was truncated to stay within safety limits. Only the text shown below will be sent to the local model."))
                                    .font(T.sans(12, .medium))
                                    .foregroundColor(T.warn)
                                    .fixedSize(horizontal: false, vertical: true)
                                if prepared.omittedMessageCount > 0 {
                                    Text(
                                        loc.t("{{0}} additional message(s) omitted.")
                                            .replacingOccurrences(of: "{{0}}", with: "\(prepared.omittedMessageCount)")
                                    )
                                    .font(T.mono(10))
                                    .foregroundColor(T.ink3)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Space.m)
                        }
                    }

                    if let systemPrompt = prepared.systemPrompt, !systemPrompt.isEmpty {
                        KSection(title: "system prompt") {
                            ScrollView(.vertical) {
                                Text(verbatim: systemPrompt)
                                    .font(T.mono(11))
                                    .foregroundColor(T.ink)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(Space.m)
                            }
                            .frame(maxHeight: 140)
                        }
                    }

                    KSection(title: "messages") {
                        ScrollView(.vertical) {
                            VStack(alignment: .leading, spacing: Space.s) {
                                ForEach(Array(prepared.messages.enumerated()), id: \.offset) { _, msg in
                                    VStack(alignment: .leading, spacing: Space.hair) {
                                        Text(verbatim: msg.role.uppercased())
                                            .font(T.mono(10, .semibold))
                                            .tracking(TextScale.capsTracking)
                                            .foregroundColor(T.accent)
                                        Text(verbatim: msg.text)
                                            .font(T.sans(12))
                                            .foregroundColor(T.ink)
                                            .textSelection(.enabled)
                                    }
                                }
                                if prepared.omittedMessageCount > 0 {
                                    Text(
                                        loc.t("… {{0}} more message(s) omitted")
                                            .replacingOccurrences(of: "{{0}}", with: "\(prepared.omittedMessageCount)")
                                    )
                                    .font(T.mono(10))
                                    .foregroundColor(T.ink3)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Space.m)
                        }
                        .frame(maxHeight: 220)
                    }

                    VStack(spacing: Space.s) {
                        if isRunning {
                            Button(action: onDecline) {
                                Text(loc.t("Stop"))
                                    .font(T.sans(14, .semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .glassButton()
                            .controlSize(.large)
                            .accessibilityIdentifier("mcp.sampling.stop")
                        } else {
                            Button {
                                guard canApprove else { return }
                                hasSubmitted = true
                                onAllow()
                            } label: {
                                Text(loc.t("Allow Once"))
                                    .font(T.sans(14, .semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .glassButton(prominent: true)
                            .controlSize(.large)
                            .disabled(!canApprove)

                            Button {
                                guard !hasSubmitted else { return }
                                hasSubmitted = true
                                onDecline()
                            } label: {
                                Text(loc.t("Decline"))
                                    .font(T.sans(14))
                                    .frame(maxWidth: .infinity, minHeight: Size.control)
                                    .foregroundColor(T.ink3)
                            }
                            .buttonStyle(.plain)
                            .disabled(hasSubmitted)
                        }
                    }
                    .padding(.horizontal, Space.m)
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Space.m)
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .onChange(of: request.id) { _, _ in
                hasSubmitted = false
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
