import SwiftUI

// MARK: - InlineGuidanceBanner
// Quiet, dismissible tip card that explains a screen's key controls on first
// visits, links to the screen's Quick-Help sheet, and disappears cleanly once
// dismissed (restorable in Settings -> Appearance -> Reset onboarding tips).

struct InlineGuidanceBanner: View {
    let screen: QuickHelpScreen
    var cameraSafe: Bool = false
    var onOpenHelp: () -> Void

    @ObservedObject private var tips = TipsManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var content: InlineTipContent {
        GuidanceCatalog.inlineTip(for: screen)
    }

    var body: some View {
        if !tips.isDismissed(content.tipID) {
            let primaryColor: Color = cameraSafe ? .white : T.ink
            let secondaryColor: Color = cameraSafe ? Color.white.opacity(0.82) : T.ink2
            let dismissColor: Color = cameraSafe ? Color.white.opacity(0.72) : T.ink3
            let iconForeground: Color = cameraSafe ? .white : T.accent
            let iconBackground: Color = cameraSafe ? Color.white.opacity(0.16) : T.accentSoft

            HStack(alignment: .top, spacing: Space.s) {
                Image(systemName: content.systemImage)
                    .font(.system(.caption, weight: .semibold))
                    .tileIcon()
                    .foregroundStyle(iconForeground)
                    .frame(width: Size.tile, height: Size.tile)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                            .fill(iconBackground)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(loc.t(content.title))
                        .font(T.sans(13.5, .semibold))
                        .foregroundStyle(primaryColor)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(loc.t(content.message))
                        .font(T.sans(12.5))
                        .foregroundStyle(secondaryColor)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        HapticManager.impact(.light)
                        onOpenHelp()
                    } label: {
                        HStack(spacing: Space.xxs) {
                            Text(loc.t("Quick guide"))
                                .font(T.sans(12.5, .semibold))
                            Image(systemName: "chevron.forward")
                                .font(.system(.caption2, weight: .semibold))
                        }
                        .foregroundStyle(cameraSafe ? .white : T.accent)
                        .frame(minHeight: Size.control)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("guidance.tip.more.\(screen.rawValue)")
                }

                Spacer(minLength: Space.xxs)

                Button {
                    HapticManager.impact(.light)
                    withAnimation(reduceMotion ? nil : AppAnimation.quick) {
                        tips.dismiss(content.tipID)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(.caption, weight: .semibold))
                        .tileIcon()
                        .foregroundStyle(dismissColor)
                        .frame(width: Size.control, height: Size.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc.t("Dismiss tip"))
                .accessibilityIdentifier("guidance.tip.dismiss.\(screen.rawValue)")
            }
            .padding(.leading, Space.m)
            .padding(.trailing, Space.xs)
            .padding(.vertical, Space.s)
            .background {
                if cameraSafe {
                    Color.clear
                        .appPanel(cornerRadius: Radius.card, cameraSafe: true)
                } else {
                    Color.clear
                        .kGlass(
                            cornerRadius: Radius.card,
                            fallbackFill: T.surface,
                            fallbackStroke: T.rule
                        )
                }
            }
            .environment(\.colorScheme, cameraSafe ? .dark : colorScheme)
            .transition(.opacity.combined(with: .move(edge: .top)))
            .accessibilityIdentifier("guidance.tip.\(screen.rawValue)")
        }
    }
}

// MARK: - QuickHelpButton
// Circular glass `?` button matching Home/Voice screen headers.

struct QuickHelpButton: View {
    var accessibilityID: String
    var label: String = "Help"
    var action: () -> Void

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T

    var body: some View {
        Button {
            HapticManager.impact(.light)
            action()
        } label: {
            Image(systemName: "questionmark")
                .font(.system(.body, weight: .medium))
                .foregroundStyle(T.ink2)
                .frame(width: Size.control, height: Size.control)
                .kClearGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(KTactileButtonStyle())
        .accessibilityLabel(loc.t(label))
        .accessibilityIdentifier(accessibilityID)
    }
}

// MARK: - QuickHelpSheet
// Focused, scannable guide for a single screen with one-tap navigation into
// the full searchable User Guide filtered to the matching topic.

struct QuickHelpSheet: View {
    let screen: QuickHelpScreen

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T
    @Environment(\.dismiss) private var dismiss

    private var content: QuickHelpContent {
        GuidanceCatalog.quickHelp(for: screen)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KCaption(text: "QUICK GUIDE")
                        Text(loc.t(content.title))
                            .font(T.display(26, .semibold))
                            .foregroundStyle(T.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(loc.t(content.overview))
                            .font(T.sans(14))
                            .foregroundStyle(T.ink2)
                            .padding(.top, Space.xxs)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(spacing: 0) {
                        ForEach(Array(content.steps.enumerated()), id: \.element.id) { index, step in
                            if index > 0 {
                                Divider()
                                    .padding(.leading, Space.m + Size.tile + Space.s)
                            }
                            HStack(alignment: .top, spacing: Space.s) {
                                Image(systemName: step.systemImage)
                                    .font(.system(.caption, weight: .semibold))
                                    .foregroundStyle(T.accent)
                                    .frame(width: Size.tile, height: Size.tile)
                                    .background(
                                        RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                                            .fill(T.accentSoft)
                                    )
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: Space.hair) {
                                    Text(loc.t(step.title))
                                        .font(T.sans(14.5, .semibold))
                                        .foregroundStyle(T.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(loc.t(step.detail))
                                        .font(T.sans(13))
                                        .foregroundStyle(T.ink2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(Space.m)
                        }
                    }
                    .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)

                    HStack(alignment: .top, spacing: Space.s) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(.callout))
                            .foregroundStyle(T.accent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: Space.hair) {
                            Text(loc.t("Good to know"))
                                .font(T.sans(13.5, .semibold))
                                .foregroundStyle(T.ink)
                            Text(loc.t(content.goodToKnow))
                                .font(T.sans(12.5))
                                .foregroundStyle(T.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(Space.m)
                    .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)

                    NavigationLink {
                        UserGuideView(initialTopic: screen.topic)
                    } label: {
                        HStack(spacing: Space.s) {
                            Image(systemName: "book.closed")
                                .font(.system(.body, weight: .semibold))
                                .foregroundStyle(T.accent)
                            Text(loc.t("Open full User Guide"))
                                .font(T.sans(15, .semibold))
                                .foregroundStyle(T.ink)
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.system(.caption, weight: .semibold))
                                .foregroundStyle(T.ink3)
                        }
                        .padding(Space.m)
                        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("guidance.quickhelp.fullguide")
                }
                .padding(Space.m)
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }
                        .accessibilityIdentifier("guidance.quickhelp.close")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - GettingStartedCard
// Subtle, collapsible, dismissible getting-started checklist on Home.

struct GettingStartedCard: View {
    let progress: GettingStartedProgress
    let onSelectAction: (GettingStartedStep.Action) -> Void

    @ObservedObject private var tips = TipsManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !tips.isDismissed(.homeChecklist), !progress.isAllComplete {
            VStack(alignment: .leading, spacing: WS.rowGap) {
                HStack(spacing: WS.rowGap) {
                    Button {
                        HapticManager.impact(.light)
                        withAnimation(reduceMotion ? nil : AppAnimation.state) {
                            tips.isChecklistCollapsed.toggle()
                        }
                    } label: {
                        HStack(spacing: WS.rowGap) {
                            VStack(alignment: .leading, spacing: WS.hairGap) {
                                Text(loc.t("Getting started").uppercased(with: loc.resolvedLocale))
                                    .wsFont(WS.sectionLabelSize, .semibold, tracking: WS.capsKerning)
                                    .foregroundStyle(WS.secondary)
                                Text(loc.t("\(progress.completedCount) / \(progress.totalCount) completed"))
                                    .wsFont(WS.captionTextSize, .regular, mono: true)
                                    .foregroundStyle(WS.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Image(systemName: tips.isChecklistCollapsed
                                  ? "chevron.down" : "chevron.up")
                                .wsFont(WS.iconGlyphSize, .medium)
                                .foregroundStyle(WS.secondary)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: WS.iconSize)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WSPressStyle())
                    .accessibilityLabel(loc.t(tips.isChecklistCollapsed
                        ? "Expand checklist" : "Collapse checklist"))
                    .accessibilityIdentifier("home.checklist.toggle")

                    Button {
                        HapticManager.impact(.light)
                        withAnimation(reduceMotion ? nil : AppAnimation.quick) {
                            tips.dismiss(.homeChecklist)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .wsFont(WS.iconGlyphSize, .medium)
                            .foregroundStyle(WS.secondary)
                            .frame(width: WS.iconSize,
                                   height: WS.iconSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WSPressStyle())
                    .accessibilityLabel(loc.t("Hide getting started"))
                    .accessibilityIdentifier("home.checklist.dismiss")
                }

                WSStorageBar(fraction: progress.fraction)

                if !tips.isChecklistCollapsed {
                    VStack(spacing: 0) {
                        ForEach(Array(progress.steps.enumerated()), id: \.element.id) { index, step in
                            if index > 0 {
                                Rectangle()
                                    .fill(WS.hairline)
                                    .frame(height: WS.border)
                                    .padding(.leading, WS.iconSize + WS.rowGap)
                            }
                            Button {
                                HapticManager.impact(.light)
                                onSelectAction(step.action)
                            } label: {
                                HStack(spacing: WS.rowGap) {
                                    Image(systemName: step.isComplete
                                          ? "checkmark" : step.systemImage)
                                        .wsFont(WS.iconGlyphSize, .medium)
                                        .foregroundStyle(step.isComplete
                                            ? WS.secondary : WS.ink)
                                        .frame(width: WS.iconSize)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: WS.hairGap) {
                                        Text(loc.t(step.title))
                                            .wsFont(WS.rowTextSize, .regular)
                                            .foregroundStyle(step.isComplete
                                                ? WS.secondary : WS.ink)
                                            .strikethrough(step.isComplete,
                                                           color: WS.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(loc.t(step.detail))
                                            .wsFont(WS.captionTextSize, .regular)
                                            .foregroundStyle(WS.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: WS.hairGap)
                                    if !step.isComplete {
                                        Image(systemName: "chevron.forward")
                                            .wsFont(WS.chevronSize, .semibold)
                                            .foregroundStyle(WS.secondary)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.vertical, WS.rowGap)
                                .frame(minHeight: WS.rowHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(WSPressStyle())
                            .accessibilityIdentifier("home.checklist.step.\(step.id)")
                        }
                    }
                    .padding(.top, WS.rowGap)
                    .transition(.opacity)
                }
            }
            .padding(WS.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .wsCard()
            .accessibilityIdentifier("home.checklist")
        }
    }
}
