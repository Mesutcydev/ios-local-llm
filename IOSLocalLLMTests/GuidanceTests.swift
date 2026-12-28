import XCTest
@testable import IOSLocalLLM

final class GuidanceTests: XCTestCase {

    func testGuidanceCatalogCoversEveryTopicAndScreen() {
        let articleTopics = Set(GuidanceCatalog.articles.map(\.topic))
        for topic in GuidanceTopic.allCases {
            XCTAssertTrue(articleTopics.contains(topic), "Missing article for topic \(topic.rawValue)")
        }

        for screen in QuickHelpScreen.allCases {
            let quickHelp = GuidanceCatalog.quickHelp(for: screen)
            XCTAssertEqual(quickHelp.screen, screen)
            XCTAssertFalse(quickHelp.title.isEmpty)
            XCTAssertFalse(quickHelp.overview.isEmpty)
            XCTAssertGreaterThanOrEqual(quickHelp.steps.count, 3)
            XCTAssertFalse(quickHelp.goodToKnow.isEmpty)

            let inlineTip = GuidanceCatalog.inlineTip(for: screen)
            XCTAssertEqual(inlineTip.screen, screen)
            XCTAssertFalse(inlineTip.title.isEmpty)
            XCTAssertFalse(inlineTip.message.isEmpty)
        }
    }

    func testGuidanceCatalogSearchFiltersByTopicAndKeywords() {
        let all = GuidanceCatalog.filteredArticles(topic: nil, query: "")
        XCTAssertEqual(all.count, GuidanceCatalog.articles.count)

        let lensOnly = GuidanceCatalog.filteredArticles(topic: .lens, query: "")
        XCTAssertEqual(lensOnly.map(\.topic), [.lens])

        let apiHits = GuidanceCatalog.filteredArticles(topic: nil, query: "openai bearer")
        XCTAssertTrue(apiHits.contains { $0.topic == .localAPI })

        let macHits = GuidanceCatalog.filteredArticles(topic: nil, query: "qr fingerprint")
        XCTAssertTrue(macHits.contains { $0.topic == .macBridge })

        let scopedMismatch = GuidanceCatalog.filteredArticles(topic: .voice, query: "stable diffusion")
        XCTAssertTrue(scopedMismatch.isEmpty)
    }

    func testGettingStartedProgressEvaluation() {
        let initial = GettingStartedProgress.evaluate(
            hasAssistantModel: false,
            hasConversation: false,
            hasVisitedLensOrVoice: false,
            hasOpenedGuide: false
        )
        XCTAssertEqual(initial.completedCount, 0)
        XCTAssertEqual(initial.totalCount, 4)
        XCTAssertEqual(initial.fraction, 0, accuracy: 0.001)
        XCTAssertFalse(initial.isAllComplete)

        let partial = GettingStartedProgress.evaluate(
            hasAssistantModel: true,
            hasConversation: true,
            hasVisitedLensOrVoice: false,
            hasOpenedGuide: false
        )
        XCTAssertEqual(partial.completedCount, 2)
        XCTAssertEqual(partial.fraction, 0.5, accuracy: 0.001)
        XCTAssertFalse(partial.isAllComplete)

        let complete = GettingStartedProgress.evaluate(
            hasAssistantModel: true,
            hasConversation: true,
            hasVisitedLensOrVoice: true,
            hasOpenedGuide: true
        )
        XCTAssertEqual(complete.completedCount, 4)
        XCTAssertEqual(complete.fraction, 1.0, accuracy: 0.001)
        XCTAssertTrue(complete.isAllComplete)
    }

    @MainActor
    func testTipsManagerPersistsAndResetsAllState() throws {
        let suiteName = "GuidanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = TipsManager(defaults: defaults)
        XCTAssertFalse(manager.isDismissed(.assistantTools))
        XCTAssertFalse(manager.hasVisited(.lens))
        XCTAssertFalse(manager.isChecklistCollapsed)

        manager.dismiss(.assistantTools)
        manager.dismiss(.homeChecklist)
        manager.markVisited(.lens)
        manager.isChecklistCollapsed = true

        // Verify persistence across instances backed by the same defaults suite.
        let reloaded = TipsManager(defaults: defaults)
        XCTAssertTrue(reloaded.isDismissed(.assistantTools))
        XCTAssertTrue(reloaded.isDismissed(.homeChecklist))
        XCTAssertTrue(reloaded.hasVisited(.lens))
        XCTAssertTrue(reloaded.isChecklistCollapsed)

        reloaded.resetAll()
        XCTAssertFalse(reloaded.isDismissed(.assistantTools))
        XCTAssertFalse(reloaded.isDismissed(.homeChecklist))
        XCTAssertFalse(reloaded.hasVisited(.lens))
        XCTAssertFalse(reloaded.isChecklistCollapsed)

        let afterReset = TipsManager(defaults: defaults)
        XCTAssertTrue(afterReset.dismissed.isEmpty)
        XCTAssertTrue(afterReset.visited.isEmpty)
        XCTAssertFalse(afterReset.isChecklistCollapsed)
    }
}
