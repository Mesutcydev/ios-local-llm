import SwiftUI
import UIKit
import XCTest
@testable import IOSLocalLLM

final class CodeBlockFileTests: XCTestCase {
    func testPreviewIsOfferedOnlyForHTML() {
        XCTAssertTrue(CodeBlockFile.isHTML(language: "html", code: "<p>hi</p>"))
        XCTAssertTrue(CodeBlockFile.isHTML(language: "HTML title=index.html", code: ""))
        XCTAssertTrue(CodeBlockFile.isHTML(language: "", code: "\n<!DOCTYPE html>\n<html></html>"))
        XCTAssertFalse(CodeBlockFile.isHTML(language: "swift", code: "let page = \"<html>\""))
        XCTAssertFalse(CodeBlockFile.isHTML(language: "", code: "let x = 1"))
    }

    func testSavedFileNameFollowsTheFenceTag() {
        XCTAssertEqual(CodeBlockFile.filename(language: "python", code: ""), "code.py")
        XCTAssertEqual(CodeBlockFile.filename(language: "Swift", code: ""), "code.swift")
        XCTAssertEqual(CodeBlockFile.filename(language: "", code: "<html></html>"), "code.html")
        XCTAssertEqual(CodeBlockFile.filename(language: "", code: "plain"), "code.txt")
        // A model-written tag must never steer the path.
        XCTAssertEqual(CodeBlockFile.filename(language: "../../etc/passwd", code: ""), "code.txt")
    }

    func testScrollMetricsDetectsStrandedOffsetAfterStreamCollapse() {
        // Streaming wrapped HTML was 5,600 pt tall; rendered CodeBlock collapsed to 1,700 pt
        // while the scroll offset remained near the old bottom (4,900 pt).
        let stranded = ConversationScrollMetrics.evaluate(
            contentOffsetY: 4_900,
            containerHeight: 700,
            contentHeight: 1_700
        )
        XCTAssertTrue(stranded.isStrandedPastBottom)
        XCTAssertTrue(stranded.isNearBottom)

        // Normal resting position at the bottom of the rendered reply is not stranded.
        let resting = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_000,
            containerHeight: 700,
            contentHeight: 1_700
        )
        XCTAssertFalse(resting.isStrandedPastBottom)
        XCTAssertTrue(resting.isNearBottom)

        // Reading near the top of the conversation is neither stranded nor near bottom.
        let top = ConversationScrollMetrics.evaluate(
            contentOffsetY: 0,
            containerHeight: 700,
            contentHeight: 1_700
        )
        XCTAssertFalse(top.isStrandedPastBottom)
        XCTAssertFalse(top.isNearBottom)

        // Short conversation with navigation bar top inset rests at -topInset.
        let short = ConversationScrollMetrics.evaluate(
            contentOffsetY: -98,
            containerHeight: 700,
            contentHeight: 220,
            topInset: 98
        )
        XCTAssertFalse(short.isStrandedPastBottom)
        XCTAssertTrue(short.isNearBottom)
    }

    func testBlockParserPreservesHTMLFenceContainingDoubleDollarAndThinkTags() {
        let html = """
        <!doctype html>
        <html>
        <body>
        <script>
        const $$ = (sel) => document.querySelectorAll(sel);
        const label = "<think>not reasoning</think>";
        requestAnimationFrame(() => console.log($$("div"), label));
        </script>
        </body>
        </html>
        """
        let reply = "Here is your animation:\n```html\n\(html)\n```\nDone!"
        let blocks = AssistantMarkdownBlockParser.parse(reply)

        XCTAssertEqual(blocks, [
            .text("Here is your animation:\n"),
            .code("html", html + "\n"),
            .text("Done!"),
        ])
    }

    func testBlockParserHandlesUnterminatedMathBeforeCodeFence() {
        let reply = "Cost is $$50\n```html\n<div>anim</div>\n```"
        let blocks = AssistantMarkdownBlockParser.parse(reply)

        XCTAssertEqual(blocks, [
            .text("Cost is $$"),
            .text("50\n"),
            .code("html", "<div>anim</div>\n"),
        ])
    }

    func testBlockParserParsesThinkCodeAndMathInSourceOrder() {
        let reply = """
        <think>Plan an animation</think>
        Intro
        ```html
        <div>ok</div>
        ```
        $$E = mc^2$$
        """
        let blocks = AssistantMarkdownBlockParser.parse(reply)

        XCTAssertEqual(blocks, [
            .thinking("Plan an animation", false),
            .text("Intro\n"),
            .code("html", "<div>ok</div>\n"),
            .math("E = mc^2"),
        ])
    }

    // MARK: - ConversationAutoFollowState tests

    func testAutoFollowNeverDisablesOnFastStreamingBurst() {
        var state = ConversationAutoFollowState()

        // Start with content fitting inside a 700 pt viewport.
        let initial = ConversationScrollMetrics.evaluate(
            contentOffsetY: 0,
            containerHeight: 700,
            contentHeight: 400
        )
        XCTAssertEqual(state.scrollGeometryChanged(to: initial, hasMessages: true), .none)
        XCTAssertTrue(state.isFollowing)
        XCTAssertFalse(state.showsJumpToLatest)

        // Sudden 500 pt burst of streamed lines pushes content far past the 96 pt near-bottom threshold.
        let burst = ConversationScrollMetrics.evaluate(
            contentOffsetY: 0,
            containerHeight: 700,
            contentHeight: 1_200
        )
        XCTAssertFalse(burst.isNearBottom)
        let action = state.scrollGeometryChanged(to: burst, hasMessages: true)
        XCTAssertEqual(action, .followBottom(targetOffsetY: 500, animated: true))
        XCTAssertTrue(state.isFollowing, "Content growth must never disengage auto-follow")
        XCTAssertFalse(state.showsJumpToLatest, "Jump button must not flicker while following")

        // Mid-animation frames move contentOffsetY toward 500 without changing maxOffsetY:
        // must NOT spam duplicate scroll requests.
        _ = state.scrollPhaseChanged(from: .idle, to: .animating, metrics: nil, hasMessages: true)
        let midFrame = ConversationScrollMetrics.evaluate(
            contentOffsetY: 220,
            containerHeight: 700,
            contentHeight: 1_200
        )
        XCTAssertEqual(state.scrollGeometryChanged(to: midFrame, hasMessages: true), .none)

        // Another line wraps mid-animation: maxOffsetY advances 500 -> 524, so we retarget smoothly.
        let nextLine = ConversationScrollMetrics.evaluate(
            contentOffsetY: 310,
            containerHeight: 700,
            contentHeight: 1_224
        )
        XCTAssertEqual(
            state.scrollGeometryChanged(to: nextLine, hasMessages: true),
            .followBottom(targetOffsetY: 524, animated: true)
        )
        XCTAssertTrue(state.isFollowing)
    }

    func testAutoFollowYieldsImmediatelyOnUserUpwardDragAndResumesAtBottom() {
        var state = ConversationAutoFollowState()

        // Resting at the bottom of a 2,000 pt transcript.
        let atBottom = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_300,
            containerHeight: 700,
            contentHeight: 2_000
        )
        _ = state.scrollGeometryChanged(to: atBottom, hasMessages: true)
        XCTAssertTrue(state.isFollowing)

        // User touches down and starts dragging upward just 25 pt (still within 96 pt of bottom).
        XCTAssertEqual(
            state.scrollPhaseChanged(from: .idle, to: .tracking, metrics: atBottom, hasMessages: true),
            .none
        )
        XCTAssertEqual(
            state.scrollPhaseChanged(from: .tracking, to: .interacting, metrics: atBottom, hasMessages: true),
            .none
        )
        let draggedUp = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_275,
            containerHeight: 700,
            contentHeight: 2_000
        )
        XCTAssertEqual(state.scrollGeometryChanged(to: draggedUp, hasMessages: true), .none)
        XCTAssertFalse(state.isFollowing, "Upward user drag must immediately disengage auto-follow")

        // User lifts finger without momentum: must NOT yank them back down.
        XCTAssertEqual(
            state.scrollPhaseChanged(from: .interacting, to: .idle, metrics: draggedUp, hasMessages: true),
            .none
        )
        XCTAssertFalse(state.isFollowing)

        // Streaming continues below them (content grows +400 pt): stays parked where user is reading.
        let streamedBelow = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_275,
            containerHeight: 700,
            contentHeight: 2_400
        )
        XCTAssertEqual(state.scrollGeometryChanged(to: streamedBelow, hasMessages: true), .none)
        XCTAssertFalse(state.isFollowing)
        XCTAssertTrue(state.showsJumpToLatest)

        // User drags back down to the bottom and releases.
        _ = state.scrollPhaseChanged(from: .idle, to: .interacting, metrics: streamedBelow, hasMessages: true)
        let draggedToBottom = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_692,
            containerHeight: 700,
            contentHeight: 2_400
        )
        _ = state.scrollGeometryChanged(to: draggedToBottom, hasMessages: true)
        let settleAction = state.scrollPhaseChanged(
            from: .interacting,
            to: .idle,
            metrics: draggedToBottom,
            hasMessages: true
        )
        XCTAssertTrue(state.isFollowing, "Returning to the bottom should re-engage auto-follow")
        XCTAssertFalse(state.showsJumpToLatest)
        XCTAssertEqual(settleAction, .followBottom(targetOffsetY: 1_700, animated: true))
    }

    func testRubberBandOverscrollPastBottomDoesNotDisableAutoFollow() {
        var state = ConversationAutoFollowState()
        let atBottom = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_300,
            containerHeight: 700,
            contentHeight: 2_000
        )
        _ = state.scrollGeometryChanged(to: atBottom, hasMessages: true)

        _ = state.scrollPhaseChanged(from: .idle, to: .interacting, metrics: atBottom, hasMessages: true)
        let overscrolled = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_350,
            containerHeight: 700,
            contentHeight: 2_000
        )
        _ = state.scrollGeometryChanged(to: overscrolled, hasMessages: true)
        // Rebounding back from 1350 -> 1300 moves offsetY downward numerically
        // but must not look like an upward drag away from bottom.
        _ = state.scrollPhaseChanged(from: .interacting, to: .decelerating, metrics: overscrolled, hasMessages: true)
        _ = state.scrollGeometryChanged(to: atBottom, hasMessages: true)
        _ = state.scrollPhaseChanged(from: .decelerating, to: .idle, metrics: atBottom, hasMessages: true)
        XCTAssertTrue(state.isFollowing)
    }

    func testSendingNewTurnWhileScrolledUpReengagesAutoFollow() {
        var state = ConversationAutoFollowState()
        let scrolledUp = ConversationScrollMetrics.evaluate(
            contentOffsetY: 100,
            containerHeight: 700,
            contentHeight: 2_000
        )
        _ = state.scrollPhaseChanged(from: .idle, to: .interacting, metrics: scrolledUp, hasMessages: true)
        _ = state.scrollGeometryChanged(to: scrolledUp, hasMessages: true)
        _ = state.scrollPhaseChanged(from: .interacting, to: .idle, metrics: scrolledUp, hasMessages: true)
        XCTAssertFalse(state.isFollowing)

        // User sends a new message -> re-engage immediately.
        let sendAction = state.beginFollowingTurn(hasMessages: true)
        XCTAssertTrue(state.isFollowing)
        XCTAssertEqual(sendAction, .followBottom(targetOffsetY: 1_300, animated: true))

        // Appending user + empty assistant bubbles grows contentHeight by 220 pt: follows again!
        let afterAppend = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_300,
            containerHeight: 700,
            contentHeight: 2_220
        )
        XCTAssertEqual(
            state.scrollGeometryChanged(to: afterAppend, hasMessages: true),
            .followBottom(targetOffsetY: 1_520, animated: true)
        )
    }

    func testStrandedOffsetAfterStreamCollapseSnapsImmediately() {
        var state = ConversationAutoFollowState()
        let stranded = ConversationScrollMetrics.evaluate(
            contentOffsetY: 4_900,
            containerHeight: 700,
            contentHeight: 1_700
        )
        XCTAssertEqual(
            state.scrollGeometryChanged(to: stranded, hasMessages: true),
            .snapToBottom(targetOffsetY: 1_000)
        )
    }

    @MainActor
    func testLiveSwiftUIScrollViewAutoFollowsStreamingTranscript() async throws {
        final class StreamModel: ObservableObject {
            @Published var messages: [ChatMessage] = [
                ChatMessage(role: .user, content: "Explain how Metal command buffers work."),
                ChatMessage(role: .assistant, content: "Starting reply...", isStreaming: true),
            ]
            var latestGeometry: ScrollGeometry?
            var latestMetrics: ConversationScrollMetrics?
            var scrollTriggerCount: Int = 0
            var sawJumpButtonDuringFollow: Bool = false
            var triggerNewTurn: (() -> Void)?
            var simulateUserScrollUp: (() -> Void)?
            var triggerJumpToLatest: (() -> Void)?
            var currentIsFollowing: Bool = true
            var currentShowsJumpButton: Bool = false
            var trace: [String] = []
        }

        struct ProbeView: View {
            @ObservedObject var model: StreamModel
            @State private var scrollPosition = ScrollPosition(edge: .bottom)
            @State private var tracker = ConversationScrollTracker()

            var body: some View {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(model.messages) { msg in
                                Text(msg.content)
                                    .font(.body)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(16)
                                    .id(msg.id)
                            }
                            Color.clear
                                .frame(height: 12)
                                .id("bottom-anchor")
                        }
                    }
                    .scrollPosition($scrollPosition)
                    .onAppear {
                        model.triggerNewTurn = {
                            let action = tracker.state.beginFollowingTurn(hasMessages: !model.messages.isEmpty)
                            syncModel()
                            apply(action, metrics: tracker.state.lastMetrics, largeJump: true)
                        }
                        model.simulateUserScrollUp = {
                            guard let current = tracker.state.lastMetrics else { return }
                            let upOffset = max(-current.topInset, current.contentOffsetY - 400)
                            let upMetrics = ConversationScrollMetrics.evaluate(
                                contentOffsetY: upOffset,
                                containerHeight: current.containerHeight,
                                contentHeight: current.contentHeight,
                                topInset: current.topInset,
                                bottomInset: current.bottomInset
                            )
                            _ = tracker.state.scrollPhaseChanged(
                                from: .idle,
                                to: .interacting,
                                metrics: current,
                                hasMessages: true
                            )
                            _ = tracker.state.scrollGeometryChanged(to: upMetrics, hasMessages: true)
                            _ = tracker.state.scrollPhaseChanged(
                                from: .interacting,
                                to: .idle,
                                metrics: upMetrics,
                                hasMessages: true
                            )
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                scrollPosition.scrollTo(y: max(0, upOffset + current.topInset))
                            }
                            syncModel()
                        }
                        model.triggerJumpToLatest = {
                            let action = tracker.state.jumpToLatest(hasMessages: !model.messages.isEmpty)
                            syncModel()
                            apply(action, metrics: tracker.state.lastMetrics, largeJump: true)
                        }
                    }
                    .onScrollPhaseChange { oldPhase, newPhase, context in
                        let metrics = ConversationScrollMetrics.evaluate(
                            contentOffsetY: context.geometry.contentOffset.y,
                            containerHeight: context.geometry.containerSize.height,
                            contentHeight: context.geometry.contentSize.height,
                            topInset: context.geometry.contentInsets.top,
                            bottomInset: context.geometry.contentInsets.bottom
                        )
                        model.latestGeometry = context.geometry
                        model.latestMetrics = metrics
                        let action = tracker.state.scrollPhaseChanged(
                            from: ConversationScrollPhase(oldPhase),
                            to: ConversationScrollPhase(newPhase),
                            metrics: metrics,
                            hasMessages: !model.messages.isEmpty
                        )
                        model.trace.append("phase \(oldPhase)->\(newPhase) off=\(Int(metrics.contentOffsetY)) max=\(Int(metrics.maxOffsetY)) fol=\(tracker.state.isFollowing) act=\(action)")
                        if tracker.state.phase.isUserDriven {
                            tracker.cancelPendingFlush()
                        }
                        syncModel()
                        schedule(action, largeJump: false)
                    }
                    .onScrollGeometryChange(for: ScrollGeometry.self) { geometry in
                        geometry
                    } action: { _, geometry in
                        model.latestGeometry = geometry
                        let metrics = ConversationScrollMetrics.evaluate(
                            contentOffsetY: geometry.contentOffset.y,
                            containerHeight: geometry.containerSize.height,
                            contentHeight: geometry.contentSize.height,
                            topInset: geometry.contentInsets.top,
                            bottomInset: geometry.contentInsets.bottom
                        )
                        model.latestMetrics = metrics
                        let action = tracker.state.scrollGeometryChanged(
                            to: metrics,
                            hasMessages: !model.messages.isEmpty
                        )
                        if action != .none || model.trace.count < 8 || model.messages[1].content.contains("Line 7") {
                            model.trace.append("geom off=\(Int(metrics.contentOffsetY)) h=\(Int(metrics.contentHeight)) max=\(Int(metrics.maxOffsetY)) ph=\(tracker.state.phase) fol=\(tracker.state.isFollowing) act=\(action)")
                        }
                        syncModel()
                        schedule(action, largeJump: false)
                    }
                    .navigationTitle("Chat")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }

            private func schedule(_ action: ConversationScrollAction, largeJump: Bool) {
                guard action != .none else { return }
                tracker.enqueue(action, largeJump: largeJump) { queuedAction, latestMetrics, isLargeJump in
                    syncModel()
                    apply(queuedAction, metrics: latestMetrics, largeJump: isLargeJump)
                }
            }

            private func syncModel() {
                model.currentIsFollowing = tracker.state.isFollowing
                model.currentShowsJumpButton = tracker.state.showsJumpToLatest
                if tracker.state.isFollowing && tracker.state.showsJumpToLatest {
                    model.sawJumpButtonDuringFollow = true
                }
            }

            private func apply(
                _ action: ConversationScrollAction,
                metrics: ConversationScrollMetrics?,
                largeJump: Bool
            ) {
                switch action {
                case .none:
                    break
                case .followBottom:
                    model.scrollTriggerCount += 1
                    withAnimation(largeJump ? AppAnimation.state : .smooth(duration: 0.2)) {
                        if let metrics {
                            scrollPosition.scrollTo(y: metrics.bottomScrollPositionY)
                        } else {
                            scrollPosition.scrollTo(edge: .bottom)
                        }
                    }
                case .snapToBottom:
                    model.scrollTriggerCount += 1
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        if let metrics {
                            scrollPosition.scrollTo(y: metrics.bottomScrollPositionY)
                        } else {
                            scrollPosition.scrollTo(edge: .bottom)
                        }
                    }
                }
            }
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let model = StreamModel()
        let host = UIHostingController(rootView: ProbeView(model: model))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // Let initial layout settle.
        try await Task.sleep(for: .milliseconds(250))

        // Phase 1: Stream 55 lines rapidly (~35ms per line, > 2.5x viewport height).
        for i in 1...55 {
            model.messages[1].content += "\nLine \(i): On-device streaming token chunk for scroll auto-follow verification."
            try await Task.sleep(for: .milliseconds(35))
        }

        // Allow critically damped spring to settle.
        try await Task.sleep(for: .milliseconds(450))

        let geometryAfterStream = try XCTUnwrap(model.latestGeometry, "ScrollGeometry should have reported")
        let metricsAfterStream = try XCTUnwrap(model.latestMetrics)

        XCTAssertGreaterThan(
            geometryAfterStream.contentSize.height,
            geometryAfterStream.containerSize.height * 1.5,
            "Streamed text should overflow viewport"
        )
        XCTAssertGreaterThan(model.scrollTriggerCount, 0, "Auto-follow should have driven scrolling")
        XCTAssertFalse(model.sawJumpButtonDuringFollow, "Jump button must never appear while following")
        XCTAssertTrue(model.currentIsFollowing)
        XCTAssertLessThanOrEqual(
            metricsAfterStream.distanceFromBottom,
            4,
            "ScrollView should smoothly follow all the way to the bottom! geometry=\(geometryAfterStream) metrics=\(metricsAfterStream) triggers=\(model.scrollTriggerCount)"
        )

        // Phase 2: User scrolls up while streaming continues — must stay parked & show jump button!
        model.simulateUserScrollUp?()
        try await Task.sleep(for: .milliseconds(150))
        let parkedOffset = try XCTUnwrap(model.latestMetrics?.contentOffsetY)

        for i in 56...75 {
            model.messages[1].content += "\nLine \(i): Streaming while user is reading earlier context."
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(250))

        let metricsWhileReading = try XCTUnwrap(model.latestMetrics)
        XCTAssertFalse(model.currentIsFollowing, "Must remain unfollowed while user reads above")
        XCTAssertTrue(model.currentShowsJumpButton, "Jump button should be visible while reading above")
        XCTAssertLessThanOrEqual(
            abs(metricsWhileReading.contentOffsetY - parkedOffset),
            8,
            "User reading position must not be yanked down! parked=\(parkedOffset) actual=\(metricsWhileReading.contentOffsetY)"
        )

        // Phase 3: User taps Jump to Latest -> returns to bottom and resumes following!
        model.triggerJumpToLatest?()
        try await Task.sleep(for: .milliseconds(450))

        for i in 76...85 {
            model.messages[1].content += "\nLine \(i): Resumed auto-follow after tapping Jump to Latest."
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(450))

        let finalMetrics = try XCTUnwrap(model.latestMetrics)
        XCTAssertTrue(model.currentIsFollowing, "Should be following again after Jump to Latest")
        XCTAssertFalse(model.currentShowsJumpButton)
        XCTAssertLessThanOrEqual(
            finalMetrics.distanceFromBottom,
            4,
            "Should end right at bottom after resuming follow! finalMetrics=\(finalMetrics)\nTRACE:\n\(model.trace.suffix(40).joined(separator: "\n"))"
        )

        // Phase 4: Reply finishes and collapses drastically (streaming HTML -> short rendered CodeBlock).
        model.messages[1].content = "```html\n<div>collapsed preview</div>\n```"
        model.messages[1].isStreaming = false
        try await Task.sleep(for: .milliseconds(350))

        let postCollapseMetrics = try XCTUnwrap(model.latestMetrics)
        XCTAssertFalse(
            postCollapseMetrics.isStrandedPastBottom,
            "Should never remain stranded past bottom after stream collapse! metrics=\(postCollapseMetrics)"
        )
    }

    @MainActor
    func testStreamingAutoFollowModifierStartsAtTopAndFollowsWhenActive() async throws {
        final class PanelModel: ObservableObject {
            @Published var isStreaming = false
            @Published var output = "Extracted header\n" + (1...30).map { "Code line \($0)" }.joined(separator: "\n")
            var latestMetrics: ConversationScrollMetrics?
        }

        struct PanelProbe: View {
            @ObservedObject var model: PanelModel

            var body: some View {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.output)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(16)
                    }
                }
                .streamingAutoFollow(isActive: model.isStreaming, followTrigger: model.isStreaming)
                .onScrollGeometryChange(for: ConversationScrollMetrics.self) { geometry in
                    ConversationScrollMetrics.evaluate(
                        contentOffsetY: geometry.contentOffset.y,
                        containerHeight: geometry.containerSize.height,
                        contentHeight: geometry.contentSize.height,
                        topInset: geometry.contentInsets.top,
                        bottomInset: geometry.contentInsets.bottom
                    )
                } action: { _, metrics in
                    model.latestMetrics = metrics
                }
            }
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let model = PanelModel()
        let host = UIHostingController(rootView: PanelProbe(model: model))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 600)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(200))
        let initial = try XCTUnwrap(model.latestMetrics)
        XCTAssertGreaterThan(initial.distanceFromBottom, 50, "Inactive panel should stay anchored at top")

        // Begin streaming model output — should auto-follow to the bottom.
        model.isStreaming = true
        for i in 1...40 {
            model.output += "\nStreamed explanation line \(i) describing the captured code."
            try await Task.sleep(for: .milliseconds(25))
        }
        // The last scroll is animated, so a busy machine needs longer to settle.
        for _ in 0..<50 where (model.latestMetrics?.distanceFromBottom ?? .infinity) > 4 {
            try await Task.sleep(for: .milliseconds(100))
        }

        let final = try XCTUnwrap(model.latestMetrics)
        XCTAssertLessThanOrEqual(
            final.distanceFromBottom,
            4,
            "Active StreamingAutoFollowModifier should follow right to bottom! final=\(final)"
        )
    }

    func testScrollMetricsAccountsForNavigationBarTopInsetAndTabBarBottomInset() {
        // Real iPhone 17 Pro NavigationStack + TabView geometry:
        // bounds = 852, topInset = 116, bottomInset = 83 -> containerSize.height = 653.
        // At exact bottom of 2,705 pt content: contentOffset.y = 2705 - 653 - 116 = 1936.
        let atBottom = ConversationScrollMetrics.evaluate(
            contentOffsetY: 1_936,
            containerHeight: 653,
            contentHeight: 2_705,
            topInset: 116,
            bottomInset: 83
        )
        XCTAssertEqual(atBottom.maxOffsetY, 1_936, accuracy: 0.5)
        XCTAssertEqual(atBottom.distanceFromBottom, 0, accuracy: 0.5)
        XCTAssertEqual(atBottom.bottomScrollPositionY, 2_052, accuracy: 0.5)
        XCTAssertTrue(atBottom.isNearBottom, "Resting at exact bottom must be near bottom even when topInset > 96")
        XCTAssertFalse(atBottom.isStrandedPastBottom)
        XCTAssertTrue(atBottom.hasOverflow)

        // At very top (-topInset = -116): distance from bottom is 2,052 pt.
        let atTop = ConversationScrollMetrics.evaluate(
            contentOffsetY: -116,
            containerHeight: 653,
            contentHeight: 2_705,
            topInset: 116,
            bottomInset: 83
        )
        XCTAssertEqual(atTop.distanceFromBottom, 2_052, accuracy: 0.5)
        XCTAssertFalse(atTop.isNearBottom)
        XCTAssertFalse(atTop.isStrandedPastBottom)
    }
}
