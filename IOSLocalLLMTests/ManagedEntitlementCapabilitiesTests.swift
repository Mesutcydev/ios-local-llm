import XCTest
@testable import IOSLocalLLM

final class ManagedEntitlementCapabilitiesTests: XCTestCase {

    // MARK: - Foundation Model Adapter policy

    func testAdapterPolicyGatingAcrossOSVersionsAndEntitlements() {
        XCTAssertEqual(
            FoundationModelAdapterPolicy.evaluateAvailability(
                osMajorVersion: 25, isEntitled: true, isBaseModelAvailable: true
            ),
            .unsupportedOS
        )
        XCTAssertEqual(
            FoundationModelAdapterPolicy.evaluateAvailability(
                osMajorVersion: 27, isEntitled: true, isBaseModelAvailable: true
            ),
            .obsoletedOnOS27
        )
        XCTAssertEqual(
            FoundationModelAdapterPolicy.evaluateAvailability(
                osMajorVersion: 26, isEntitled: false, isBaseModelAvailable: true
            ),
            .entitlementUnavailable
        )
        XCTAssertEqual(
            FoundationModelAdapterPolicy.evaluateAvailability(
                osMajorVersion: 26, isEntitled: true, isBaseModelAvailable: false
            ),
            .baseModelUnavailable
        )
        XCTAssertEqual(
            FoundationModelAdapterPolicy.evaluateAvailability(
                osMajorVersion: 26, isEntitled: true, isBaseModelAvailable: true
            ),
            .ready
        )
    }

    func testAdapterPackageValidationRejectsBadURLsAndAcceptsExistingFMAdapter() throws {
        let remote = URL(string: "https://example.com/model.fmadapter")!
        if case .failure(.invalidAdapterPackage) = FoundationModelAdapterPolicy.validateLocalPackage(at: remote) {
            // expected
        } else {
            XCTFail("Remote URL must be rejected")
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdapterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wrongExt = tmpDir.appendingPathComponent("weights.gguf")
        try Data("x".utf8).write(to: wrongExt)
        if case .failure(.invalidAdapterPackage) = FoundationModelAdapterPolicy.validateLocalPackage(at: wrongExt) {
            // expected
        } else {
            XCTFail("Non-.fmadapter extension must be rejected")
        }

        let missing = tmpDir.appendingPathComponent("missing.fmadapter")
        if case .failure(.invalidAdapterPackage) = FoundationModelAdapterPolicy.validateLocalPackage(at: missing) {
            // expected
        } else {
            XCTFail("Missing file must be rejected")
        }

        let valid = tmpDir.appendingPathComponent("coding.fmadapter")
        try FileManager.default.createDirectory(at: valid, withIntermediateDirectories: true)
        let validated = try FoundationModelAdapterPolicy.validateLocalPackage(at: valid).get()
        XCTAssertEqual(validated.lastPathComponent, "coding.fmadapter")
    }

    func testUnprovisionedAdapterServiceFailsClosed() async {
        guard !AppleFoundationModelAdapterService.isProvisionedForCurrentBuild else { return }
        XCTAssertTrue(AppleFoundationModelAdapterService.compatibleAdapterIdentifiers(forAssetName: "coding").isEmpty)
        do {
            _ = try await AppleFoundationModelAdapterService.answer(
                to: "hello",
                adapterAssetName: "coding"
            )
            XCTFail("Unprovisioned builds must refuse adapter execution")
        } catch let error as FoundationModelAdapterPolicy.AdapterError {
            XCTAssertTrue(
                error == .notProvisioned || error == .obsoletedOnOS27 || error == .unsupportedOS,
                "Unexpected error: \(error)"
            )
        } catch {
            XCTFail("Unexpected non-AdapterError: \(error)")
        }
    }

    // MARK: - CarPlay Voice Conversation policy

    func testCarPlayVoicePolicyStaysWithinFiveStateCapAndMapsAllPhases() {
        XCTAssertLessThanOrEqual(
            CarPlayVoiceStateID.allCases.count,
            CarPlayVoicePolicy.maxVoiceControlStates
        )
        XCTAssertEqual(CarPlayVoicePolicy.stateID(for: .idle), .idle)
        XCTAssertEqual(CarPlayVoicePolicy.stateID(for: .listening), .listening)
        XCTAssertEqual(CarPlayVoicePolicy.stateID(for: .thinking), .thinking)
        XCTAssertEqual(CarPlayVoicePolicy.stateID(for: .speaking), .speaking)
        XCTAssertEqual(CarPlayVoicePolicy.stateID(for: .paused), .paused)
        XCTAssertEqual(CarPlayVoicePolicy.stateID(for: .failed("offline")), .paused)

        XCTAssertFalse(CarPlayVoicePolicy.primaryActionShouldStop(for: .idle))
        XCTAssertFalse(CarPlayVoicePolicy.primaryActionShouldStop(for: .paused))
        XCTAssertTrue(CarPlayVoicePolicy.primaryActionShouldStop(for: .listening))
        XCTAssertTrue(CarPlayVoicePolicy.primaryActionShouldStop(for: .thinking))
        XCTAssertTrue(CarPlayVoicePolicy.primaryActionShouldStop(for: .speaking))
    }

    func testCarPlayActivationRequiresEntitlementAndPhysicalIOS() {
        XCTAssertTrue(CarPlayVoicePolicy.canActivateCarPlay(isEntitled: true, isIOS: true, isCatalyst: false))
        XCTAssertFalse(CarPlayVoicePolicy.canActivateCarPlay(isEntitled: false, isIOS: true, isCatalyst: false))
        XCTAssertFalse(CarPlayVoicePolicy.canActivateCarPlay(isEntitled: true, isIOS: true, isCatalyst: true))
        XCTAssertFalse(CarPlayVoicePolicy.canActivateCarPlay(isEntitled: true, isIOS: false, isCatalyst: false))
    }

    // MARK: - EntitlementsProbe keys

    func testEntitlementsProbeParsesManagedCapabilityKeys() throws {
        let xml = try PropertyListSerialization.data(fromPropertyList: [
            "Entitlements": [
                EntitlementsProbe.foundationModelAdapterKey: true,
                EntitlementsProbe.carPlayVoiceConversationKey: true
            ]
        ], format: .xml, options: 0)
        let profile = try XCTUnwrap(EntitlementsProbe.provisioningProfilePlist(in: xml))
        let entitlements = profile["Entitlements"] as? [String: Bool]
        XCTAssertEqual(entitlements?[EntitlementsProbe.foundationModelAdapterKey], true)
        XCTAssertEqual(entitlements?[EntitlementsProbe.carPlayVoiceConversationKey], true)
    }
}
