import XCTest
@testable import IOSLocalLLM

final class BridgePairingSecurityTests: XCTestCase {
    @MainActor
    func testQRWithoutValidCertificateCannotReachPairingConfirmation() throws {
        var payload: [String: Any] = ["v": 1, "macHost": "192.168.1.2",
            "pairingPort": 8765, "nonce": "test-nonce", "macName": "Test Mac"]
        func qr() throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        }
        XCTAssertNil(BridgeManager.shared.pendingPairing(from: try qr()))
        payload["macCertFingerprint"] = "sha256:invalid"
        XCTAssertNil(BridgeManager.shared.pendingPairing(from: try qr()))
        payload["macCertFingerprint"] = "sha256:" + String(repeating: "a", count: 64)
        XCTAssertNotNil(BridgeManager.shared.pendingPairing(from: try qr()))
    }

    @MainActor
    func testDirectPairingCallRefusesLegacyQRBeforeStartingServer() async throws {
        let data = try JSONSerialization.data(withJSONObject: ["v": 1,
            "macHost": "192.168.1.2", "pairingPort": 8765,
            "nonce": "test-nonce", "macName": "Test Mac"])
        await BridgeManager.shared.pairWithMac(qrJSON: String(decoding: data, as: UTF8.self))
        guard case .failed(let message) = BridgeManager.shared.pairingPhase else {
            return XCTFail("A legacy QR must be refused")
        }
        XCTAssertTrue(message.contains("Encrypted pairing"))
    }

    @MainActor
    func testIsValidMacHostRejectsPublicInternetHostsAndAllowsLAN() {
        XCTAssertTrue(BridgeManager.isValidMacHost("192.168.1.42"))
        XCTAssertTrue(BridgeManager.isValidMacHost("10.0.0.5"))
        XCTAssertTrue(BridgeManager.isValidMacHost("172.16.4.10"))
        XCTAssertTrue(BridgeManager.isValidMacHost("100.80.12.4"))
        XCTAssertTrue(BridgeManager.isValidMacHost("my-mac.local"))
        XCTAssertTrue(BridgeManager.isValidMacHost("localhost"))

        XCTAssertFalse(BridgeManager.isValidMacHost("evil.example.com"))
        XCTAssertFalse(BridgeManager.isValidMacHost("8.8.8.8"))
        XCTAssertFalse(BridgeManager.isValidMacHost("1.1.1.1"))
        XCTAssertFalse(BridgeManager.isValidMacHost("172.32.0.1"))
        XCTAssertFalse(BridgeManager.isValidMacHost(".local"))
        XCTAssertFalse(BridgeManager.isValidMacHost("192.168.1.1:8443/path"))
    }

    @MainActor
    func testBridgeAgentModeCommandBoundaryDoesNotMatchMacrosOrMath() {
        let mode = BridgeAgentMode.shared
        XCTAssertTrue(mode.isMacCommand("/mac"))
        XCTAssertTrue(mode.isMacCommand("/mac summarize this"))
        XCTAssertTrue(mode.isMacCommand("/m"))
        XCTAssertTrue(mode.isMacCommand("/m check workspace"))
        XCTAssertEqual(mode.stripCommand(from: "/m check workspace"), "check workspace")
        XCTAssertEqual(mode.stripCommand(from: "/mac"), "")

        XCTAssertFalse(mode.isMacCommand("/macros list"))
        XCTAssertFalse(mode.isMacCommand("/math 2+2"))
        XCTAssertFalse(mode.isMacCommand("/mnt/data"))
        XCTAssertEqual(mode.stripCommand(from: "/macros list"), "/macros list")
    }
}
