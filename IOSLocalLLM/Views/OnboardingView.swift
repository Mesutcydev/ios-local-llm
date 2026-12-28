import SwiftUI

// MARK: - OnboardingView
// First-launch tour: two illustrated pages, then the model picker. Each page
// opens with an animated phone scene (a chat playing out; then the phone
// locking in while downloads arrive and nothing leaves), and its feature rows
// rise in underneath. Reduce Motion shows every scene in its final state.

struct OnboardingView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.koduTheme) private var T
    @State private var page = 0

    private let pages = OnboardingPage.tour
    // The picker is the page after the tour; it brings its own bottom bar.
    private var pickerIndex: Int { pages.count }
    private var onPickerPage: Bool { page == pickerIndex }

    var body: some View {
        VStack(spacing: 0) {
            header
            TabView(selection: $page) {
                ForEach(pages.indices, id: \.self) { index in
                    OnboardingPageView(page: pages[index], isActive: page == index)
                        .tag(index)
                }
                OnboardingModelPickerView {
                    settings.hasSeenOnboarding = true
                }
                .tag(pickerIndex)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .background(LiquidPinkBackdrop())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !onPickerPage {
                footer.transition(.opacity)
            }
        }
        .animation(AppAnimation.state, value: onPickerPage)
    }

    private var header: some View {
        HStack {
            if !dynamicTypeSize.isAccessibilitySize {
                KWordmark(name: "OnDevice LLM", logoAsset: "app_logo_small")
            }
            Spacer()
            // The picker page has its own "Not now".
            if !onPickerPage {
                Button {
                    settings.hasSeenOnboarding = true
                } label: {
                    Text("Skip".tr)
                        .font(.body)
                        .foregroundStyle(T.ink2)
                        .frame(minWidth: Size.control, minHeight: Size.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("onboarding.skipTour")
            }
        }
        .frame(minHeight: Size.control)
        .padding(.horizontal, Space.m)
    }

    private var footer: some View {
        VStack(spacing: Space.m) {
            HStack(spacing: Space.xs) {
                ForEach(0...pickerIndex, id: \.self) { index in
                    Capsule()
                        .fill(index == page ? T.ink : T.ink4)
                        .frame(width: index == page ? 18 : 6, height: 6)
                }
            }
            .animation(AppAnimation.state, value: page)
            .accessibilityHidden(true)

            Button {
                withAnimation(AppAnimation.state) { page += 1 }
            } label: {
                Text("Continue".tr)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .glassButton(prominent: true)
            .controlSize(.large)
            .accessibilityIdentifier("onboarding.next")
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
        .padding(.bottom, Space.m)
        .background(T.bg)
        // Page content fades out under the bar instead of running into the dots.
        .background(alignment: .top) {
            LinearGradient(colors: [T.bg.opacity(0), T.bg], startPoint: .top, endPoint: .bottom)
                .frame(height: Space.l)
                .offset(y: -Space.l)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Page

private struct OnboardingPage {
    enum Stage { case chat, offline }
    struct Feature {
        let symbol: String
        let title: String
        let detail: String
    }

    let stage: Stage
    let caption: String
    let title: String
    let summary: String
    let features: [Feature]

    static let tour: [OnboardingPage] = [
        OnboardingPage(
            stage: .chat,
            caption: "start with what you need",
            title: "Your AI.\nOn your device.",
            summary: "Chat, understand photos and talk hands-free, all running on this device.",
            features: [
                Feature(symbol: "bubble.left.and.text.bubble.right", title: "Chat",
                        detail: "Ask, write and work with code."),
                Feature(symbol: "camera.viewfinder", title: "Lens",
                        detail: "Understand a photo or what the camera sees."),
                Feature(symbol: "waveform", title: "Voice",
                        detail: "Talk with your assistant, hands-free."),
            ]
        ),
        OnboardingPage(
            stage: .offline,
            caption: "local by default",
            title: "You choose\nwhen to connect.",
            summary: "Downloaded models work offline. Downloads and web search happen only when you ask for them.",
            features: [
                Feature(symbol: "person.crop.circle.badge.xmark", title: "No account",
                        detail: "Nothing to sign up for."),
                Feature(symbol: "arrow.down.circle", title: "Downloads",
                        detail: "Size and license are shown before you install."),
                Feature(symbol: "questionmark.circle", title: "Help",
                        detail: "The User Guide is in Settings."),
            ]
        ),
    ]
}

private struct OnboardingPageView: View {
    let page: OnboardingPage
    let isActive: Bool

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How many feature rows are showing. Revealed from a task rather than an
    /// implicit animation: a page brought in by Continue is still off screen
    /// when it becomes active, and an implicit animation started there stalls.
    @State private var revealed = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                if !dynamicTypeSize.isAccessibilitySize {
                    OnboardingScene(stage: page.stage, isActive: isActive)
                        .frame(maxWidth: .infinity)
                        .padding(.top, Space.s)
                }

                VStack(alignment: .leading, spacing: Space.s) {
                    KCaption(text: page.caption, color: T.ink2)
                    Text(page.title.tr)
                        .font(.largeTitle.bold())
                        .foregroundStyle(T.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(page.summary.tr)
                        .font(.body)
                        .foregroundStyle(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: Space.m) {
                    ForEach(page.features.indices, id: \.self) { index in
                        featureRow(page.features[index])
                            .opacity(index < revealed ? 1 : 0)
                            .offset(y: index < revealed ? 0 : Space.m)
                    }
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.bottom, Space.l)
        }
        .scrollBounceBehavior(.basedOnSize)
        .task(id: isActive) {
            guard isActive, revealed < page.features.count else { return }
            if reduceMotion {
                revealed = page.features.count
                return
            }
            try? await Task.sleep(for: .milliseconds(350))
            while revealed < page.features.count, !Task.isCancelled {
                withAnimation(AppAnimation.state) { revealed += 1 }
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    private func featureRow(_ feature: OnboardingPage.Feature) -> some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: feature.symbol)
                .font(.title2)
                .foregroundStyle(T.accent)
                .frame(width: Size.control)
            VStack(alignment: .leading, spacing: Space.hair) {
                Text(feature.title.tr)
                    .font(.headline)
                    .foregroundStyle(T.ink)
                Text(feature.detail.tr)
                    .font(.subheadline)
                    .foregroundStyle(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Scene

/// A phone drawn in one stroke, with tiles floating around it. Decorative:
/// hidden from VoiceOver, since the page text says the same thing.
private struct OnboardingScene: View {
    let stage: OnboardingPage.Stage
    let isActive: Bool

    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    private static let phone = CGSize(width: 112, height: 224)

    var body: some View {
        ZStack {
            switch stage {
            case .chat:
                tile("bubble.left.and.bubble.right.fill", order: 0, x: -112, y: -62)
                    .symbolEffect(.pulse, isActive: isActive && !reduceMotion)
                tile("camera.viewfinder", order: 1, x: 114, y: -8)
                    .symbolEffect(.breathe, isActive: isActive && !reduceMotion)
                tile("waveform", order: 2, x: -100, y: 70)
                    .symbolEffect(.variableColor.iterative.reversing, isActive: isActive && !reduceMotion)
            case .offline:
                DownloadLink(isActive: isActive && drawn)
                    .opacity(drawn ? 1 : 0)
                tile("icloud.and.arrow.down", order: 0, x: 110, y: -70)
                tile("airplane", order: 1, x: -106, y: 60)
                    .symbolEffect(.wiggle, options: .repeat(.periodic(delay: 2.4)), isActive: isActive && !reduceMotion)
            }
            phone
        }
        .frame(width: 320, height: Self.phone.height + Space.s)
        .accessibilityHidden(true)
        .onChange(of: isActive, initial: true) { _, active in
            guard active, !drawn else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.9)) { drawn = true }
        }
    }

    private var phone: some View {
        let outline = RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
        return ZStack(alignment: .top) {
            outline.fill(T.surface)
            outline
                .trim(from: 0, to: drawn ? 1 : 0)
                .stroke(T.ink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            Capsule()
                .fill(T.ink)
                .frame(width: 30, height: 8)
                .padding(.top, Space.s)
            Group {
                switch stage {
                case .chat: ChatPlayback(isActive: isActive)
                case .offline: LockedScreen(isActive: isActive)
                }
            }
            .padding(.top, Space.l + Space.xs)
            .padding(.horizontal, Space.s)
            .padding(.bottom, Space.m)
            .opacity(drawn ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.4).delay(0.5), value: drawn)
        }
        .frame(width: Self.phone.width, height: Self.phone.height)
        .shadow(color: AppShadow.panelColor, radius: AppShadow.panelRadius, y: AppShadow.panelY)
    }

    /// Pops in after the outline is drawn, then bobs slowly when active and
    /// Reduce Motion is off.
    private func tile(_ symbol: String, order: Int, x: CGFloat, y: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.title3)
            .foregroundStyle(T.accent)
            .frame(width: Size.feature, height: Size.feature)
            .background(Circle().fill(T.surface))
            .overlay(Circle().stroke(T.rule, lineWidth: AppStroke.hairline))
            .shadow(color: AppShadow.panelColor, radius: AppShadow.panelRadius, y: AppShadow.panelY)
            .modifier(OnboardingBobbingModifier(active: isActive && !reduceMotion, order: order))
            .scaleEffect(drawn ? 1 : 0.3)
            .opacity(drawn ? 1 : 0)
            .animation(reduceMotion ? nil : .spring(duration: 0.6, bounce: 0.45).delay(0.45 + Double(order) * 0.12), value: drawn)
            .offset(x: x, y: y)
    }
}

private struct OnboardingBobbingModifier: ViewModifier {
    let active: Bool
    let order: Int

    @ViewBuilder
    func body(content: Content) -> some View {
        if active {
            content.phaseAnimator([false, true]) { view, up in
                view.offset(y: up ? -Space.xs : 0)
            } animation: { _ in
                .easeInOut(duration: 2.0 + Double(order) * 0.4)
            }
        } else {
            content
        }
    }
}

/// One exchange, looping: the question pops in, the model thinks, the answer
/// writes itself out, then the screen clears and it starts again.
private struct ChatPlayback: View {
    let isActive: Bool

    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Beat: Int, CaseIterable { case clear, ask, think, answer, hold }

    var body: some View {
        if reduceMotion || !isActive {
            transcript(.hold)
        } else {
            PhaseAnimator(Beat.allCases) { beat in
                transcript(beat)
            } animation: { beat in
                switch beat {
                case .clear: .easeOut(duration: 0.5)
                case .ask: .spring(duration: 0.6, bounce: 0.35)
                case .think: .easeOut(duration: 1.1)
                case .answer: .easeOut(duration: 1.0)
                case .hold: .linear(duration: 2.2)
                }
            }
        }
    }

    private func transcript(_ beat: Beat) -> some View {
        let asked = beat.rawValue >= Beat.ask.rawValue
        let answered = beat.rawValue >= Beat.answer.rawValue
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Spacer(minLength: 0)
                RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 58, height: 16)
            }
            .scaleEffect(asked ? 1 : 0.4, anchor: .trailing)
            .opacity(asked ? 1 : 0)

            ZStack(alignment: .topLeading) {
                TypingDots(running: beat == .think)
                    .opacity(beat == .think ? 1 : 0)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    ForEach([64, 74, 40], id: \.self) { width in
                        Capsule()
                            .fill(T.ink3)
                            .frame(width: CGFloat(width), height: 4)
                    }
                }
                .padding(Space.xs)
                .background(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).fill(T.surface2))
                .scaleEffect(x: answered ? 1 : 0.15, y: 1, anchor: .leading)
                .opacity(answered ? 1 : 0)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct TypingDots: View {
    let running: Bool
    @Environment(\.koduTheme) private var T

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !running)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: Space.xxs) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(T.ink3)
                        .frame(width: 5, height: 5)
                        .opacity(0.3 + 0.7 * max(0, sin(time * 6 - Double(index) * 0.8)))
                }
            }
            .padding(Space.xs)
            .background(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).fill(T.surface2))
        }
    }
}

/// The chat from page one, dimmed behind a shield that snaps shut.
private struct LockedScreen: View {
    let isActive: Bool
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var snaps = 0

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                        .fill(Color.accentColor.opacity(0.35))
                        .frame(width: 58, height: 16)
                }
                RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                    .fill(T.surface2)
                    .frame(width: 80, height: 34)
                Spacer(minLength: 0)
            }
            .blur(radius: 1.5)
            Image(systemName: "lock.shield.fill")
                .font(.largeTitle)
                .foregroundStyle(T.good)
                .symbolEffect(.bounce.down, options: .default, value: reduceMotion ? 0 : snaps)
        }
        // After the screen has faded in, so the bounce is seen.
        .task(id: isActive) {
            guard isActive, !reduceMotion else { return }
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, !reduceMotion else { return }
            snaps += 1
        }
    }
}

/// A dashed line from the cloud tile into the phone, with a dot that only
/// ever travels inward: models come down, nothing goes up.
private struct DownloadLink: View {
    let isActive: Bool
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // In the scene's 320-wide frame: from below the cloud tile to the phone's edge.
    private let start = CGPoint(x: 262, y: 74)
    private let control = CGPoint(x: 246, y: 112)
    private let end = CGPoint(x: 214, y: 124)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isActive || reduceMotion)) { context in
            let progress = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.6) / 1.6
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.move(to: start)
                    path.addQuadCurve(to: end, control: control)
                }
                .stroke(T.ink4, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [3, 5]))
                if isActive && !reduceMotion {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 7, height: 7)
                        .position(point(at: progress))
                        .opacity(sin(progress * .pi))
                }
            }
        }
        .frame(width: 320, height: 232)
    }

    private func point(at t: Double) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
            y: u * u * start.y + 2 * u * t * control.y + t * t * end.y
        )
    }
}
