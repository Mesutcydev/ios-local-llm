import XCTest
@testable import IOSLocalLLM

final class BackgroundGPULeaseTests: XCTestCase {

    // MARK: - Policy admission tests

    func testPolicyAllowsOnlyEntitledPhysicalIOS26WithGPUAndNoSafetyStop() {
        XCTAssertTrue(
            BackgroundGPULeasePolicy.canRequestLease(
                isOS26OrNewer: true,
                isSimulator: false,
                isCatalyst: false,
                isEntitled: true,
                supportsBackgroundGPU: true,
                hasSafetyStop: false,
                isParentalLockRestricted: false,
                kind: .assistantGeneration
            )
        )
        XCTAssertTrue(
            BackgroundGPULeasePolicy.canRequestLease(
                isOS26OrNewer: true,
                isSimulator: false,
                isCatalyst: false,
                isEntitled: true,
                supportsBackgroundGPU: true,
                hasSafetyStop: false,
                isParentalLockRestricted: false,
                kind: .imageGeneration
            )
        )
    }

    func testPolicyFailsClosedWhenAnyPrerequisiteIsMissing() {
        XCTAssertFalse(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: false, isSimulator: false, isCatalyst: false,
            isEntitled: true, supportsBackgroundGPU: true, hasSafetyStop: false,
            isParentalLockRestricted: false, kind: .assistantGeneration
        ))
        XCTAssertFalse(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: true, isSimulator: true, isCatalyst: false,
            isEntitled: true, supportsBackgroundGPU: true, hasSafetyStop: false,
            isParentalLockRestricted: false, kind: .assistantGeneration
        ))
        XCTAssertFalse(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: true, isSimulator: false, isCatalyst: true,
            isEntitled: true, supportsBackgroundGPU: true, hasSafetyStop: false,
            isParentalLockRestricted: false, kind: .assistantGeneration
        ))
        XCTAssertFalse(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: true, isSimulator: false, isCatalyst: false,
            isEntitled: false, supportsBackgroundGPU: true, hasSafetyStop: false,
            isParentalLockRestricted: false, kind: .assistantGeneration
        ))
        XCTAssertFalse(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: true, isSimulator: false, isCatalyst: false,
            isEntitled: true, supportsBackgroundGPU: false, hasSafetyStop: false,
            isParentalLockRestricted: false, kind: .assistantGeneration
        ))
        XCTAssertFalse(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: true, isSimulator: false, isCatalyst: false,
            isEntitled: true, supportsBackgroundGPU: true, hasSafetyStop: true,
            isParentalLockRestricted: false, kind: .assistantGeneration
        ))
    }

    func testPolicyBlocksImageGenerationWhenParentalLockIsRestricted() {
        XCTAssertFalse(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: true, isSimulator: false, isCatalyst: false,
            isEntitled: true, supportsBackgroundGPU: true, hasSafetyStop: false,
            isParentalLockRestricted: true, kind: .imageGeneration
        ))
        // Parental lock applies to image generation, not text chat.
        XCTAssertTrue(BackgroundGPULeasePolicy.canRequestLease(
            isOS26OrNewer: true, isSimulator: false, isCatalyst: false,
            isEntitled: true, supportsBackgroundGPU: true, hasSafetyStop: false,
            isParentalLockRestricted: true, kind: .assistantGeneration
        ))
    }

    func testTaskIdentifierMatchesPermittedWildcardFormat() {
        let id = UUID(uuidString: "12345678-ABCD-1234-ABCD-1234567890AB")!
        let identifier = BackgroundGPULeasePolicy.taskIdentifier(
            bundleID: "com.example.App",
            id: id
        )
        XCTAssertEqual(identifier, "com.example.App.continued-gpu.12345678ABCD")
        XCTAssertTrue(identifier.hasPrefix("com.example.App.continued-gpu."))
    }

    // MARK: - Coordinator + Gate lifecycle tests

    private final class MockTaskAdapter: BackgroundGPULeaseCoordinator.TaskAdapter {
        var progressUpdates: [(completed: Int64, total: Int64, title: String, subtitle: String?)] = []
        var completions: [Bool] = []

        func updateProgress(completed: Int64, total: Int64, title: String, subtitle: String?) {
            progressUpdates.append((completed, total, title, subtitle))
        }

        func complete(success: Bool) {
            completions.append(success)
        }
    }

    @MainActor
    func testGatePermitsBackgroundWorkOnlyWhileLeaseIsActive() async throws {
        let gate = MLXGenerationGate(testingForegrounded: true)
        var deferredCleanupCount = 0
        let coordinator = BackgroundGPULeaseCoordinator(
            gate: gate,
            onDeferredCleanupNeeded: { deferredCleanupCount += 1 }
        )
        let adapter = MockTaskAdapter()

        let handle = await coordinator.beginSyntheticLeaseForTesting(
            kind: .assistantGeneration,
            subtitle: "Test Model",
            adapter: adapter,
            onExpire: {}
        )
        XCTAssertTrue(handle.isActive)
        XCTAssertEqual(coordinator.activeKind, .assistantGeneration)

        // Transition gate to background while lease is active: work must still succeed.
        await gate.setForegroundStateForTesting(false)
        let result = try await gate.run { 42 }
        XCTAssertEqual(result, 42)

        handle.updateProgress(completed: 32, total: 128, subtitle: "32 tokens")
        XCTAssertEqual(adapter.progressUpdates.last?.completed, 32)
        XCTAssertEqual(adapter.progressUpdates.last?.total, 128)
        XCTAssertEqual(adapter.progressUpdates.last?.subtitle, "32 tokens")

        // Finish lease: adapter completes, deferred cleanup triggers, and gate
        // refuses subsequent background work.
        await handle.finish(success: true)
        XCTAssertFalse(handle.isActive)
        XCTAssertNil(coordinator.activeKind)
        XCTAssertEqual(adapter.completions, [true])
        XCTAssertEqual(deferredCleanupCount, 1)

        do {
            _ = try await gate.run { 99 }
            XCTFail("Backgrounded gate must refuse work once GPU lease is released")
        } catch is MLXGenerationGate.Cancelled {
            // Expected fail-closed behavior.
        }
    }

    @MainActor
    func testExpirationRevokesLeaseCancelsWorkloadAndTriggersDeferredCleanup() async {
        let gate = MLXGenerationGate(testingForegrounded: false)
        var expiredCalled = 0
        var deferredCleanupCount = 0
        let coordinator = BackgroundGPULeaseCoordinator(
            gate: gate,
            onDeferredCleanupNeeded: { deferredCleanupCount += 1 }
        )
        let adapter = MockTaskAdapter()

        let handle = await coordinator.beginSyntheticLeaseForTesting(
            kind: .imageGeneration,
            subtitle: "SDXL Turbo",
            adapter: adapter,
            onExpire: { expiredCalled += 1 }
        )
        XCTAssertEqual(coordinator.activeKind, .imageGeneration)

        await coordinator.expireLease(id: handle.id, reason: "test_expiration")

        XCTAssertEqual(expiredCalled, 1)
        XCTAssertEqual(adapter.completions, [false])
        XCTAssertEqual(deferredCleanupCount, 1)
        XCTAssertNil(coordinator.activeKind)
        XCTAssertFalse(handle.isActive)

        let canSubmit = await gate.canSubmitGPUWork
        XCTAssertFalse(canSubmit)
    }

    @MainActor
    func testSafetyRevokeAllCancelsActiveLease() async {
        let gate = MLXGenerationGate(testingForegrounded: false)
        var expiredCalled = 0
        let coordinator = BackgroundGPULeaseCoordinator(
            gate: gate,
            onDeferredCleanupNeeded: {}
        )
        let adapter = MockTaskAdapter()

        _ = await coordinator.beginSyntheticLeaseForTesting(
            kind: .assistantGeneration,
            subtitle: "Qwen",
            adapter: adapter,
            onExpire: { expiredCalled += 1 }
        )
        await coordinator.revokeAllForSafety(reason: "thermal_critical")

        XCTAssertEqual(expiredCalled, 1)
        XCTAssertEqual(adapter.completions, [false])
        XCTAssertFalse(coordinator.hasActiveLease)
    }

    @MainActor
    func testLateSystemActivationAfterCompletionImmediatelyCompletesTask() async {
        let gate = MLXGenerationGate(testingForegrounded: false)
        let coordinator = BackgroundGPULeaseCoordinator(
            gate: gate,
            onDeferredCleanupNeeded: {}
        )
        let adapter = MockTaskAdapter()

        await coordinator.activateLease(id: UUID(), adapter: adapter)

        XCTAssertEqual(adapter.completions, [true])
        XCTAssertFalse(coordinator.hasActiveLease)
        let canSubmit = await gate.canSubmitGPUWork
        XCTAssertFalse(canSubmit)
    }
}
