import SwiftUI

// MARK: - Shared chrome

struct ActivityCardChrome<Content: View>: View {
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(Space.s)
            .frame(maxWidth: 520, alignment: .leading)
            .glassSurface(.card, cornerRadius: Radius.card)
            .overlay {
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .stroke(T.rule.opacity(0.7), lineWidth: AppStroke.hairline)
            }
            .shadow(color: .black.opacity(T.isDark ? 0.14 : 0.05), radius: 10, y: 4)
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.xs)
            .accessibilityElement(children: .contain)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: Space.s)))
    }
}

private struct ActivityCardHeader: View {
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let symbol: String
    let title: String
    let subtitle: String
    var pulsing: Bool = false

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(T.accent)
                .frame(width: Size.tile, height: Size.tile)
                .background(T.accent.opacity(0.10), in: Circle())
                .symbolEffect(.pulse, isActive: pulsing && !reduceMotion)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.hair) {
                Text(LocalizationService.shared.t(title))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(T.ink)
                Text(LocalizationService.shared.t(subtitle))
                    .font(.caption)
                    .foregroundStyle(T.ink3)
            }
            Spacer(minLength: 8)
        }
    }
}

// MARK: - Live status (blends with bubble meta)

struct AssistantLiveStatusRow: View {
    let title: String
    var symbol: String? = nil

    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Space.xs) {
            Circle()
                .fill(T.accent)
                .frame(width: 6, height: 6)
                .opacity(reduceMotion ? 0.7 : 0.9)
                .accessibilityHidden(true)
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(.caption2, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(T.sans(11.5, .medium))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(T.ink3)
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.hair)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

// MARK: - Streaming status (kept for call sites that still pass content)

struct AssistantStreamingStatusCard: View {
    let content: String
    let detectedToolName: String?

    private var status: AssistantActivity.Status {
        AssistantActivity.streamingStatus(content: content, detectedToolName: detectedToolName)
    }

    var body: some View {
        AssistantLiveStatusRow(
            title: AssistantActivity.statusTitle(status),
            symbol: {
                switch status {
                case .preparingTool(let name), .runningTool(let name), .awaitingApproval(let name):
                    return AssistantActivity.symbol(forTool: name)
                default:
                    return nil
                }
            }()
        )
    }
}

// MARK: - Running tool

struct AssistantRunningToolCard: View {
    let name: String
    var progressText: String? = nil

    private var labelTitle: String {
        let base = AssistantActivity.statusTitle(.runningTool(name))
        if let progressText, !progressText.isEmpty {
            return "\(base) · \(progressText)"
        }
        return base
    }

    var body: some View {
        AssistantLiveStatusRow(
            title: labelTitle,
            symbol: AssistantActivity.symbol(forTool: name)
        )
        .accessibilityLabel(labelTitle)
    }
}

// MARK: - Web / generic approval

struct AssistantApprovalCard: View {
    let toolName: String
    let reason: String
    let detail: String
    var warningBanner: String? = nil
    var alwaysAllowLabel: String? = nil
    var allowLabel: String? = nil
    let onAllowOnce: () -> Void
    let onAlwaysAllow: (() -> Void)?
    let onDecline: () -> Void

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T

    var body: some View {
        ActivityCardChrome {
            VStack(alignment: .leading, spacing: Space.s) {
                ActivityCardHeader(
                    symbol: AssistantActivity.symbol(forTool: toolName),
                    title: AssistantActivity.statusTitle(.awaitingApproval(toolName)),
                    subtitle: loc.t("Nothing is sent until you choose")
                )
                if let warningBanner, !warningBanner.isEmpty {
                    Text(warningBanner)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(T.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(loc.t(reason))
                    .font(.footnote)
                    .foregroundStyle(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical) {
                    Text(detail)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(T.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.s)
                }
                .frame(maxHeight: 180)
                .background(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).fill(T.surface))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                        .stroke(T.rule, lineWidth: 0.5)
                )
                VStack(spacing: Space.s) {
                    Button(action: {
                        HapticManager.impact(.medium)
                        onAllowOnce()
                    }) {
                        Text(allowLabel ?? loc.t("Allow once"))
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .glassButton(prominent: true)
                    .controlSize(.large)
                    .accessibilityLabel(allowLabel ?? "Allow this \(AssistantActivity.displayName(forTool: toolName)) once")

                    if let onAlwaysAllow {
                        let secondaryTitle = alwaysAllowLabel ?? loc.t("Always allow")
                        Button(action: {
                            HapticManager.impact(.light)
                            onAlwaysAllow()
                        }) {
                            Text(secondaryTitle)
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .glassButton()
                        .controlSize(.large)
                        .accessibilityLabel(secondaryTitle)
                    }

                    Button(action: {
                        HapticManager.impact(.light)
                        onDecline()
                    }) {
                        Text("Not now")
                            .font(.subheadline)
                            .foregroundStyle(T.ink2)
                            .frame(maxWidth: .infinity, minHeight: Size.control)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Decline and continue offline")
                }
            }
        }
    }
}

// MARK: - File approval

struct AssistantFileApprovalCard: View {
    let prompt: String
    let onChoose: () -> Void
    let onDecline: () -> Void

    @Environment(\.koduTheme) private var T

    var body: some View {
        ActivityCardChrome {
            VStack(alignment: .leading, spacing: Space.s) {
                ActivityCardHeader(
                    symbol: "doc.text",
                    title: AssistantActivity.statusTitle(.awaitingApproval("file_read")),
                    subtitle: "The file stays on this device"
                )
                Text(prompt)
                    .font(.footnote)
                    .foregroundStyle(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: {
                    HapticManager.impact(.medium)
                    onChoose()
                }) {
                    Text("Choose file")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .glassButton(prominent: true)
                .controlSize(.large)
                .accessibilityLabel("Choose a file for the assistant")

                Button(action: {
                    HapticManager.impact(.light)
                    onDecline()
                }) {
                    Text("Not now")
                        .font(.subheadline)
                        .foregroundStyle(T.ink2)
                        .frame(maxWidth: .infinity, minHeight: Size.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Decline file access")
            }
        }
    }
}

// MARK: - Image generation

struct AssistantImageGenerationCard: View {
    @Environment(\.koduTheme) private var T
    let status: AssistantActivity.ImageStatus

    private var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    var body: some View {
        ActivityCardChrome {
            VStack(alignment: .leading, spacing: Space.s) {
                ActivityCardHeader(
                    symbol: "photo.on.rectangle.angled",
                    title: "Image generation",
                    subtitle: AssistantActivity.imageGenerationSubtitle(status),
                    pulsing: !isFailed
                )
                // The Image tab's live progress bar. Loading and checking have
                // no fraction; the pulsing header symbol covers them. The
                // service's statusMessage went stale across phases ("Loading
                // SD-Turbo…" under "Generating · 100%"), so only a failure
                // adds a detail line.
                switch status {
                case .downloading(let fraction), .generating(let fraction):
                    ProgressView(value: fraction).tint(T.accent)
                case .failed(let message) where !message.isEmpty:
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                default:
                    EmptyView()
                }
            }
        }
        .accessibilityLabel(AssistantActivity.imageGenerationSubtitle(status))
    }
}

// MARK: - Citations

struct AssistantCitationCard: View {
    let citations: [WebSourceCitation]
    let citedIndices: Set<Int>

    var body: some View {
        let visible = citations.filter { citedIndices.contains($0.index) }
        if !visible.isEmpty {
            ActivityCardChrome {
                VStack(alignment: .leading, spacing: Space.s) {
                    ActivityCardHeader(
                        symbol: "quote.opening",
                        title: AssistantActivity.citationTitle(visibleCount: visible.count),
                        subtitle: "Quoted from this turn's web results"
                    )
                    ForEach(visible) { citation in
                        WebSourceRowView(citation: citation)
                    }
                }
            }
        }
    }
}
