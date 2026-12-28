import XCTest
@testable import IOSLocalLLM

@MainActor
final class AgeAssuranceServiceTests: XCTestCase {

    func testBracketMappingFollowsAB1043AgeGates() {
        XCTAssertEqual(AgeAssuranceService.AgeBracket.from(lowerBound: nil, upperBound: 12), .under13)
        XCTAssertEqual(AgeAssuranceService.AgeBracket.from(lowerBound: 13, upperBound: 15), .ages13To15)
        XCTAssertEqual(AgeAssuranceService.AgeBracket.from(lowerBound: 16, upperBound: 17), .ages16To17)
        XCTAssertEqual(AgeAssuranceService.AgeBracket.from(lowerBound: 18, upperBound: nil), .adult18Plus)
        // Defensive fallback for ambiguous bounds
        XCTAssertEqual(AgeAssuranceService.AgeBracket.from(lowerBound: nil, upperBound: nil), .under13)
        XCTAssertEqual(AgeAssuranceService.AgeBracket.from(lowerBound: 12, upperBound: 12), .under13)
    }

    func testOptionARestrictsMinorsBelow16AndFiresCallback() {
        var restrictionsTriggered = 0
        let service = AgeAssuranceService(isEntitled: { true }) {
            restrictionsTriggered += 1
        }

        service.applyOutcome(.shared(lowerBound: nil, upperBound: 12, communicationLimitsActive: true))
        XCTAssertEqual(service.status, .shared(.under13, communicationLimitsActive: true))
        XCTAssertTrue(service.isLocalSafeModeActive)
        XCTAssertFalse(service.allowsExternalWebAccess)
        XCTAssertFalse(service.allowsExternalMCPServers)
        XCTAssertFalse(service.allowsImageGeneration)
        XCTAssertNotNil(service.restrictionDetail)
        XCTAssertEqual(restrictionsTriggered, 1)

        service.applyOutcome(.shared(lowerBound: 13, upperBound: 15, communicationLimitsActive: false))
        XCTAssertEqual(service.status, .shared(.ages13To15, communicationLimitsActive: false))
        XCTAssertTrue(service.isLocalSafeModeActive)
        XCTAssertFalse(service.allowsExternalWebAccess)
        XCTAssertFalse(service.allowsExternalMCPServers)
        XCTAssertFalse(service.allowsImageGeneration)
        // Already restricted -> callback does not fire redundantly
        XCTAssertEqual(restrictionsTriggered, 1)
    }

    func testDeclinedSharingEnablesLocalSafeModeAndDoesNotReprompt() async {
        var requestCount = 0
        var restrictionsTriggered = 0
        let service = AgeAssuranceService(isEntitled: { true }) {
            restrictionsTriggered += 1
        }

        await service.evaluate(
            checkRegulatoryEligibility: {
                .init(needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)
            },
            requestAgeRange: {
                requestCount += 1
                return .declinedSharing
            }
        )

        XCTAssertEqual(service.status, .declinedSharing)
        XCTAssertTrue(service.isLocalSafeModeActive)
        XCTAssertFalse(service.allowsExternalWebAccess)
        XCTAssertFalse(service.allowsExternalMCPServers)
        XCTAssertFalse(service.allowsImageGeneration)
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(restrictionsTriggered, 1)

        // Second non-forced evaluate must not re-prompt the user.
        await service.evaluate(
            checkRegulatoryEligibility: {
                .init(needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)
            },
            requestAgeRange: {
                requestCount += 1
                return .shared(lowerBound: 18, upperBound: nil, communicationLimitsActive: false)
            }
        )
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(service.status, .declinedSharing)
    }

    func testFailedRecheckKeepsLocalSafeModeUntilAppleAnswers() async {
        struct Offline: Error {}
        let required = AgeAssuranceService.RegulatoryEligibility(
            needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)

        for restricted in [
            AgeAssuranceService.CheckOutcome.shared(lowerBound: nil, upperBound: 12, communicationLimitsActive: false),
            .declinedSharing,
        ] {
            let service = AgeAssuranceService(isEntitled: { true }, onRestrictionActivated: {})
            service.applyOutcome(restricted)
            let status = service.status

            await service.evaluate(
                force: true, checkRegulatoryEligibility: { throw Offline() }, requestAgeRange: { .declinedSharing })
            XCTAssertEqual(service.status, status)
            await service.evaluate(
                force: true, checkRegulatoryEligibility: { required }, requestAgeRange: { throw Offline() })
            XCTAssertEqual(service.status, status)
            XCTAssertFalse(service.allowsExternalWebAccess)

            await service.evaluate(
                force: true,
                checkRegulatoryEligibility: { required },
                requestAgeRange: { .shared(lowerBound: 18, upperBound: nil, communicationLimitsActive: false) }
            )
            XCTAssertTrue(service.allowsExternalWebAccess)
        }
    }

    func testFailedEligibilityAndRequestAgeRangeRetryWithBackoffAndFailClosed() async {
        struct Offline: Error {}
        var requests = 0
        var nowUptime: TimeInterval = 1_000
        var restrictionsTriggered = 0
        let service = AgeAssuranceService(
            isEntitled: { true },
            uptime: { nowUptime },
            baseRetryBackoff: 30,
            onRestrictionActivated: { restrictionsTriggered += 1 }
        )
        let failingRequest: () async throws -> AgeAssuranceService.CheckOutcome = {
            requests += 1
            throw Offline()
        }

        // No prompt was shown: the next activation tries again.
        await service.evaluate(checkRegulatoryEligibility: { throw Offline() }, requestAgeRange: failingRequest)
        XCTAssertEqual(service.status, .unavailable)
        XCTAssertFalse(service.hasAttemptedSessionCheck)
        XCTAssertEqual(requests, 0)

        // When eligibility says age range is required and requestAgeRange throws,
        // fail closed into Local Safe Mode and allow retry after backoff.
        await service.evaluate(
            checkRegulatoryEligibility: {
                .init(needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)
            },
            requestAgeRange: failingRequest
        )
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(service.hasAttemptedSessionCheck)
        XCTAssertTrue(service.isLocalSafeModeActive)
        XCTAssertFalse(service.allowsExternalWebAccess)
        XCTAssertFalse(service.allowsExternalMCPServers)
        XCTAssertFalse(service.allowsImageGeneration)
        XCTAssertEqual(restrictionsTriggered, 1)

        // Immediate foreground retry inside the backoff window is suppressed.
        nowUptime += 10
        await service.evaluate(
            checkRegulatoryEligibility: {
                .init(needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)
            },
            requestAgeRange: failingRequest
        )
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(service.isLocalSafeModeActive)

        // After backoff elapses, retry succeeds and lifts Local Safe Mode for 18+.
        nowUptime += 30
        await service.evaluate(
            checkRegulatoryEligibility: {
                .init(needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)
            },
            requestAgeRange: {
                requests += 1
                return .shared(lowerBound: 18, upperBound: nil, communicationLimitsActive: false)
            }
        )
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(service.hasAttemptedSessionCheck)
        XCTAssertFalse(service.isLocalSafeModeActive)
        XCTAssertTrue(service.allowsExternalWebAccess)
    }

    func testFailsClosedWhileRegulatedRequestIsInFlight() async {
        var restrictionsTriggered = 0
        let service = AgeAssuranceService(isEntitled: { true }) {
            restrictionsTriggered += 1
        }
        var activeDuringPrompt = false

        await service.evaluate(
            checkRegulatoryEligibility: {
                .init(needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)
            },
            requestAgeRange: {
                activeDuringPrompt = await MainActor.run { service.isLocalSafeModeActive }
                return .shared(lowerBound: 16, upperBound: 17, communicationLimitsActive: false)
            }
        )

        XCTAssertTrue(activeDuringPrompt)
        XCTAssertEqual(restrictionsTriggered, 1)
        XCTAssertFalse(service.isLocalSafeModeActive)
        XCTAssertTrue(service.allowsExternalWebAccess)
    }

    func testAges16PlusAndNotRequiredAllowOptionalFeatures() {
        var restrictionsTriggered = 0
        let service = AgeAssuranceService(isEntitled: { true }) {
            restrictionsTriggered += 1
        }

        for outcome in [
            AgeAssuranceService.CheckOutcome.notRequired,
            .unavailable,
            .shared(lowerBound: 16, upperBound: 17, communicationLimitsActive: false),
            .shared(lowerBound: 18, upperBound: nil, communicationLimitsActive: false),
        ] {
            service.applyOutcome(outcome)
            XCTAssertFalse(service.isLocalSafeModeActive)
            XCTAssertTrue(service.allowsExternalWebAccess)
            XCTAssertTrue(service.allowsExternalMCPServers)
            XCTAssertTrue(service.allowsImageGeneration)
            XCTAssertNil(service.restrictionDetail)
        }
        XCTAssertEqual(restrictionsTriggered, 0)
    }

    func testUnentitledBuildSkipsOSRequestGracefully() async {
        var eligibilityCalled = false
        var requestCalled = false
        let service = AgeAssuranceService(isEntitled: { false })

        await service.evaluate(
            checkRegulatoryEligibility: {
                eligibilityCalled = true
                return .init(needsAgeRange: true, parentalConsentForChanges: false, adultNotificationForChanges: false)
            },
            requestAgeRange: {
                requestCalled = true
                return .declinedSharing
            }
        )

        XCTAssertFalse(eligibilityCalled)
        XCTAssertFalse(requestCalled)
        XCTAssertEqual(service.status, .unavailable)
        XCTAssertTrue(service.hasAttemptedSessionCheck)
        XCTAssertFalse(service.isLocalSafeModeActive)
    }

    func testWebToolServiceRespectsAgeAssuranceGate() async {
        var collectorCalled = false
        let service = WebToolService(
            persistSettings: false,
            allowsExternalWebAccess: { false },
            pageCollector: { _ in
                collectorCalled = true
                return []
            }
        )
        service.settings.mode = .alwaysAllow
        service.settings.acceptPrivacyDisclosure()

        let decision = service.decide(for: "latest swift version")
        guard case .noWebNeeded = decision else {
            return XCTFail("Expected .noWebNeeded when Local Safe Mode disables web access, got \(decision)")
        }

        let result = await service.runWebTool(for: .query("latest swift"), originalMessage: "latest swift")
        guard case .failure(.webAccessDisabled) = result else {
            return XCTFail("Expected .webAccessDisabled when Local Safe Mode disables web access")
        }
        XCTAssertFalse(collectorCalled)
    }

    func testImageGenerationServiceRespectsAgeAssuranceGate() throws {
        let model = try XCTUnwrap(ImageGenerationService.model(forID: "stabilityai/sd-turbo"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let controls = ImageGenerationParentalControls(read: { nil }, write: { _ in })
        let service = ImageGenerationService(
            repositoryRoot: root,
            parentalControls: controls,
            allowsImageGenerationByAge: { false },
            downloadFile: { _, destination, _ in
                XCTFail("Age-restricted image feature must not start a download")
                return destination
            }
        )

        XCTAssertFalse(service.canGenerateInCurrentPolicy)
        service.startDownload(model)
        XCTAssertFalse(service.isDownloading(model))
        service.generate(prompt: "A sunset over mountains")
        XCTAssertNil(service.image)
    }

    func testEntitlementKeyMatchesAppleContract() {
        XCTAssertEqual(EntitlementsProbe.declaredAgeRangeKey, "com.apple.developer.declared-age-range")
    }
}
