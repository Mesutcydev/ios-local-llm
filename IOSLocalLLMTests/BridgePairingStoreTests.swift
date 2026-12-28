import XCTest
import CryptoKit
import Security
@testable import IOSLocalLLM

final class BridgePairingStoreTests: XCTestCase {

    override func tearDown() {
        BridgePairingStore.shared.deleteAll()
        super.tearDown()
    }

    func test_isValid_returnsFalseForUnknownToken() {
        XCTAssertFalse(BridgePairingStore.shared.isValid(token: "not-a-real-token"))
    }

    func test_saveAndValidate_roundTrip() throws {
        let token = UUID().uuidString + UUID().uuidString
        try BridgePairingStore.shared.save(token: token, clientName: "Test Mac")
        XCTAssertTrue(BridgePairingStore.shared.isValid(token: token))
        XCTAssertEqual(BridgePairingStore.shared.clients().count, 1)
    }

    func test_deleteAll_removesAllClients() throws {
        try BridgePairingStore.shared.save(token: "token-a", clientName: "Mac A")
        try BridgePairingStore.shared.save(token: "token-b", clientName: "Mac B")
        XCTAssertEqual(BridgePairingStore.shared.clients().count, 2)

        BridgePairingStore.shared.deleteAll()

        XCTAssertTrue(BridgePairingStore.shared.clients().isEmpty)
        XCTAssertFalse(BridgePairingStore.shared.isValid(token: "token-a"))
    }

    func test_dedupeByClientName_removesHashedDuplicateRowsAndKeepsAgentCapableRow() throws {
        let staleToken = "stale-token-" + UUID().uuidString
        let activeToken = "active-token-" + UUID().uuidString
        let service = "com.codelens.bridge.pairings"

        func hashedAccount(_ token: String) -> String {
            let digest = SHA256.hash(data: Data(token.utf8))
            return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
        }

        func insertHashedRow(_ client: BridgePairingStore.Client) throws {
            let data = try JSONEncoder().encode(client)
            let attrs: [CFString: Any] = [
                kSecClass:          kSecClassGenericPassword,
                kSecAttrService:    service,
                kSecAttrAccount:    hashedAccount(client.token),
                kSecValueData:      data,
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let status = SecItemAdd(attrs as CFDictionary, nil)
            XCTAssertEqual(status, errSecSuccess)
        }

        let stale = BridgePairingStore.Client(
            token: staleToken,
            clientName: "Shared Mac",
            pairedAt: Date().addingTimeInterval(-3600),
            macBearerToken: nil
        )
        let active = BridgePairingStore.Client(
            token: activeToken,
            clientName: "Shared Mac",
            pairedAt: Date(),
            macBearerToken: "mac-bearer-xyz"
        )
        try insertHashedRow(stale)
        try insertHashedRow(active)
        XCTAssertEqual(BridgePairingStore.shared.clients().count, 2)

        BridgePairingStore.shared.dedupeByClientName()

        let remaining = BridgePairingStore.shared.clients()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.token, activeToken)
        XCTAssertTrue(BridgePairingStore.shared.isValid(token: activeToken))
        XCTAssertFalse(BridgePairingStore.shared.isValid(token: staleToken))
    }
}
