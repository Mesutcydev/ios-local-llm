import SwiftUI

// MARK: - LegalAcceptanceView
// Full-screen gate on first launch and whenever the legal version is bumped.
// One screen, one tap: the point of each document in plain words, the full
// text a tap away, and a pinned Agree and Continue. Agreeing records the
// legal version, the AI disclaimer and the device-safety notice together.

struct LegalAcceptanceView: View {

    @ObservedObject private var loc = LocalizationService.shared
    @ObservedObject private var legal = LegalAcceptanceManager.shared
    @Environment(\.koduTheme) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reading: LegalDocument?
    @State private var shown = false
    @State private var agreed = false

    let onAccepted: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                if !dynamicTypeSize.isAccessibilitySize {
                    DocumentFan(shown: shown, agreed: agreed)
                        .frame(maxWidth: .infinity)
                }

                VStack(alignment: .leading, spacing: Space.s) {
                    Text("Before\nyou start.".tr)
                        .font(.largeTitle.bold())
                        .foregroundStyle(T.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Four short points. Tap one to read it in full.".tr)
                        .font(.body)
                        .foregroundStyle(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: Space.s) {
                    ForEach(Array(LegalDocument.allCases.enumerated()), id: \.element) { index, document in
                        row(document)
                            .opacity(shown ? 1 : 0)
                            .offset(y: shown ? 0 : Space.m)
                            .animation(
                                reduceMotion ? nil : AppAnimation.state.delay(0.2 + Double(index) * 0.07),
                                value: shown
                            )
                    }
                }

                // At accessibility sizes a pinned bar would cover half the
                // screen, so Agree ends the page instead.
                if dynamicTypeSize.isAccessibilitySize { agreeControls }
            }
            .padding(.horizontal, Space.m)
            .padding(.top, Space.l)
            .padding(.bottom, Space.m)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(LiquidPinkBackdrop())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !dynamicTypeSize.isAccessibilitySize { agreeBar }
        }
        .sheet(item: $reading) { document in
            LegalDocumentView(
                title: document.documentName,
                markdown: document.markdown,
                externalURL: document.externalURL
            )
        }
        .onAppear { shown = true }
    }

    // MARK: - Pieces

    private func row(_ document: LegalDocument) -> some View {
        Button {
            reading = document
        } label: {
            HStack(alignment: .top, spacing: Space.m) {
                Image(systemName: document.symbol)
                    .font(.title3)
                    .foregroundStyle(document.tint(T))
                    .frame(width: Size.feature, height: Size.feature)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .fill(document.tint(T).opacity(0.12))
                    )
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(document.title.tr)
                        .font(.headline)
                        .foregroundStyle(T.ink)
                    Text(document.summary.tr)
                        .font(.subheadline)
                        .foregroundStyle(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Space.xxs) {
                        Text(document.documentName.tr)
                        Image(systemName: "chevron.forward")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(T.accent)
                }
                Spacer(minLength: 0)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the full document".tr)
        .accessibilityIdentifier("legal.document.\(document.rawValue)")
    }

    private var agreeControls: some View {
        VStack(spacing: Space.s) {
            Button(action: agree) {
                Text("Agree and Continue".tr)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .glassButton(prominent: true)
            .controlSize(.large)
            .disabled(agreed)
            .accessibilityIdentifier("legal.agree")

            Text("By agreeing, you accept all four documents. You can read them again in Settings → Legal.".tr)
                .font(.footnote)
                .foregroundStyle(T.ink3)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var agreeBar: some View {
        agreeControls
            .padding(.horizontal, Space.m)
            .padding(.top, Space.s)
            .padding(.bottom, Space.m)
            .background(T.bg)
            // Rows fade out under the bar instead of being cut off.
            .background(alignment: .top) {
                LinearGradient(colors: [T.bg.opacity(0), T.bg], startPoint: .top, endPoint: .bottom)
                    .frame(height: Space.l)
                    .offset(y: -Space.l)
                    .allowsHitTesting(false)
            }
    }

    private func agree() {
        guard !agreed else { return }
        HapticManager.notification(.success)
        withAnimation(reduceMotion ? nil : .spring(duration: 0.5, bounce: 0.3)) { agreed = true }
        Task { @MainActor in
            // Let the seal land before the gate closes.
            if !reduceMotion { try? await Task.sleep(for: .milliseconds(650)) }
            legal.acceptLegal()
            legal.acceptDisclaimer()
            legal.acceptDeviceSafety()
            onAccepted()
        }
    }
}

// MARK: - Documents

private enum LegalDocument: String, CaseIterable, Identifiable {
    case privacy, ai, device, license

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .privacy: "lock.shield.fill"
        case .ai: "exclamationmark.bubble.fill"
        case .device: "thermometer.medium"
        case .license: "doc.text.fill"
        }
    }

    func tint(_ T: KoduTheme) -> Color {
        switch self {
        case .privacy: T.good
        case .ai: T.warn
        case .device: T.bad
        case .license: T.accent
        }
    }

    var title: String {
        switch self {
        case .privacy: "Stays on your device"
        case .ai: "AI can be wrong — always verify"
        case .device: "Your device may get warm"
        case .license: "Open source, as is"
        }
    }

    var summary: String {
        switch self {
        case .privacy: "Models run here. No account, ads, analytics or tracking. Downloads and web search happen only when you use them."
        case .ai: "Check facts, advice and code before you rely on them."
        case .device: "Big models use a lot of power. Replies get shorter or pause when the device is hot."
        case .license: "The app is MIT-licensed and comes without warranty. Each model keeps its own license."
        }
    }

    var documentName: String {
        switch self {
        case .privacy: "Privacy Policy"
        case .ai: "AI Disclaimer"
        case .device: "Device Safety"
        case .license: "License & Safety"
        }
    }

    var markdown: String {
        switch self {
        case .privacy: LegalDocuments.privacyPolicy
        case .ai: LegalDocuments.aiDisclaimer
        case .device: LegalDocuments.deviceSafetyNotice
        case .license: LegalDocuments.eula
        }
    }

    var externalURL: String? {
        switch self {
        case .privacy: LegalDocuments.privacyPolicyURL
        case .license: LegalDocuments.eulaURL
        case .ai, .device: nil
        }
    }
}

// MARK: - Fan

/// The four documents fanned out like cards. On Agree they gather into one
/// stack and a seal lands on top. Decorative: hidden from VoiceOver.
private struct DocumentFan: View {
    let shown: Bool
    let agreed: Bool

    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let angles: [Double] = [-15, -5, 5, 15]
    private static let offsets: [CGFloat] = [-72, -24, 24, 72]
    private static let lifts: [CGFloat] = [10, 0, 0, 10]

    private var spread: Bool { (shown || reduceMotion) && !agreed }

    var body: some View {
        ZStack {
            ForEach(Array(LegalDocument.allCases.enumerated()), id: \.element) { index, document in
                card(document)
                    .rotationEffect(.degrees(spread ? Self.angles[index] : 0), anchor: .bottom)
                    .offset(x: spread ? Self.offsets[index] : 0, y: spread ? Self.lifts[index] : 0)
                    .opacity(shown || reduceMotion ? 1 : 0)
                    .animation(
                        reduceMotion ? nil : .spring(duration: 0.7, bounce: 0.35).delay(Double(index) * 0.05),
                        value: spread
                    )
            }
            Image(systemName: "checkmark.seal.fill")
                .font(.largeTitle)
                .imageScale(.large)
                .foregroundStyle(T.good)
                .background(Circle().fill(T.surface).padding(Space.xs))
                .scaleEffect(agreed ? 1 : 0.3)
                .opacity(agreed ? 1 : 0)
                .offset(y: -Space.xs)
                .symbolEffect(.bounce, value: agreed)
        }
        .frame(height: 112)
        .accessibilityHidden(true)
    }

    private func card(_ document: LegalDocument) -> some View {
        VStack(spacing: Space.xs) {
            Image(systemName: document.symbol)
                .font(.title3)
                .foregroundStyle(document.tint(T))
            VStack(spacing: Space.xxs) {
                Capsule().fill(T.ink4).frame(width: 32, height: 3)
                Capsule().fill(T.ink4).frame(width: 22, height: 3)
            }
        }
        .frame(width: 64, height: 86)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(T.surface))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .stroke(T.rule, lineWidth: AppStroke.hairline)
        )
        .shadow(color: AppShadow.panelColor, radius: AppShadow.panelRadius, y: AppShadow.panelY)
    }
}
