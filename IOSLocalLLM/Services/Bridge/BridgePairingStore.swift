import Foundation
import CryptoKit
import Security

// Stores bearer tokens for paired Mac clients in the Keychain.
// One item per token; the token is used as the account key.
final class BridgePairingStore {
    static let shared = BridgePairingStore()
    private static let service = "com.codelens.bridge.pairings"
    private init() {}

    /// Three new optional fields landed with the agent channel:
    ///   • `macBearerToken` — bearer the Mac issued to us; we present
    ///     it on outbound `/v1/agent/*` calls back to that Mac.
    ///   • `macHost` / `macAgentPort` — where to send those calls.
    /// All three are optional so Keychain rows written before the
    /// agent feature still decode (Codable defaults them to nil).
    /// Rows missing `macBearerToken` simply can't be used as agent
    /// targets — the UI shows "re-pair to enable agent" in that case.
    struct Client: Codable {
        let token: String
        let clientName: String
        let pairedAt: Date
        var macBearerToken: String? = nil
        var macHost:        String? = nil
        var macAgentPort:   UInt16? = nil
        /// SHA-256 ("sha256:<hex>") of the Mac's self-signed TLS leaf
        /// cert, learned out-of-band from the pairing QR. When present,
        /// outbound /v1/agent calls go over HTTPS pinned to this value;
        /// nil means a legacy plaintext Mac (http fallback).
        var macCertFingerprint: String? = nil
        /// Last successful inbound bearer use. Persisted at most hourly.
        var lastUsedAt: Date? = nil
        /// Optional expiry. Nil means non-expiring (rows paired before the
        /// field existed and current minting still leaves it unset); when
        /// present, expired rows are rejected and removed.
        var expiresAt: Date? = nil
    }

    private let touchLock = NSLock()
    private var lastTouchWrite: [String: Date] = [:]
    private static let touchInterval: TimeInterval = 3600

    // MARK: - Write

    func save(
        token: String,
        clientName: String,
        macBearerToken: String? = nil,
        macHost: String? = nil,
        macAgentPort: UInt16? = nil,
        macCertFingerprint: String? = nil
    ) throws {
        // The Mac dedupes paired iPhones by `iphoneName` — when the
        // user re-pairs, the Mac rotates `macBearerToken` and drops
        // the prior row. Mirror that here: any pre-existing keychain
        // row for the same `clientName` (any token) is stale and would
        // make `firstAgentClient()` non-deterministically return a
        // bearer the Mac no longer accepts → 401. Drop them first.
        deleteAll(matchingClientName: clientName)

        let client = Client(
            token:          token,
            clientName:     clientName,
            pairedAt:       Date(),
            macBearerToken: macBearerToken,
            macHost:        macHost,
            macAgentPort:   macAgentPort,
            macCertFingerprint: macCertFingerprint
        )
        try persist(client)
    }

    /// Removes the row for a single token. Used by per-client revoke and
    /// by `isValid` when a row has expired.
    /// Stores a SHA-256 hash of the bearer token in Keychain `kSecAttrAccount`
    /// so the raw secret lives solely inside encrypted `kSecValueData`.
    private static func accountKey(for token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func tokensMatch(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(SHA256.hash(data: Data(lhs.utf8)))
        let b = Array(SHA256.hash(data: Data(rhs.utf8)))
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    func remove(token: String) {
        for account in [Self.accountKey(for: token), token] {
            SecItemDelete([
                kSecClass:       kSecClassGenericPassword,
                kSecAttrService: BridgePairingStore.service,
                kSecAttrAccount: account
            ] as CFDictionary)
        }
        touchLock.lock()
        lastTouchWrite[token] = nil
        touchLock.unlock()
    }

    private func persist(_ client: Client) throws {
        let data = try JSONEncoder().encode(client)
        let hashedAccount = Self.accountKey(for: client.token)
        // Clean up any legacy raw-token account row if migrating.
        SecItemDelete([
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: BridgePairingStore.service,
            kSecAttrAccount: client.token
        ] as CFDictionary)
        let attrs: [CFString: Any] = [
            kSecClass:          kSecClassGenericPassword,
            kSecAttrService:    BridgePairingStore.service,
            kSecAttrAccount:    hashedAccount,
            kSecValueData:      data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemDelete([
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: BridgePairingStore.service,
            kSecAttrAccount: hashedAccount
        ] as CFDictionary)
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else { throw PairingError.saveFailed(status) }
    }

    /// Remove every keychain row whose decoded `clientName` matches.
    /// Used by `save` to keep one row per paired Mac.
    private func deleteAll(matchingClientName name: String) {
        for client in clients() where client.clientName == name {
            remove(token: client.token)
        }
    }

    // MARK: - Lookup

    /// First stored client whose `clientName` matches. Used by the
    /// agent client to pick up Mac connection info + bearer for
    /// outbound calls. Returns nil if no row matches OR the matched
    /// row predates the agent feature (no macBearerToken stored).
    func clientForAgent(named clientName: String) -> Client? {
        clients().first {
            $0.clientName == clientName && $0.macBearerToken != nil
        }
    }

    /// First stored client paired with a usable agent target. Used by
    /// the UI to surface "the Mac you can agent against" when there's
    /// exactly one paired Mac.
    func firstAgentClient() -> Client? {
        clients().first { $0.macBearerToken != nil }
    }

    // MARK: - Read

    func isValid(token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let hashedAccount = Self.accountKey(for: token)
        var result: AnyObject?
        var matchedLegacy = false
        let hashedStatus = SecItemCopyMatching([
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: BridgePairingStore.service,
            kSecAttrAccount: hashedAccount,
            kSecReturnData:  true,
            kSecMatchLimit:  kSecMatchLimitOne
        ] as CFDictionary, &result)
        if hashedStatus != errSecSuccess {
            let legacyStatus = SecItemCopyMatching([
                kSecClass:       kSecClassGenericPassword,
                kSecAttrService: BridgePairingStore.service,
                kSecAttrAccount: token,
                kSecReturnData:  true,
                kSecMatchLimit:  kSecMatchLimitOne
            ] as CFDictionary, &result)
            guard legacyStatus == errSecSuccess else { return false }
            matchedLegacy = true
        }
        guard let data = result as? Data,
              let client = try? JSONDecoder().decode(Client.self, from: data),
              Self.tokensMatch(client.token, token) else {
            return false
        }
        if let expiresAt = client.expiresAt, expiresAt <= Date() {
            remove(token: token)
            return false
        }
        if matchedLegacy {
            // Migrate legacy raw-token account key to hashed account key.
            try? persist(client)
        }
        touch(token: token, client: client)
        return true
    }

    /// Records last use, persisted at most once per hour per token so a
    /// busy API client doesn't hammer the Keychain.
    private func touch(token: String, client: Client) {
        let now = Date()
        touchLock.lock()
        let last = lastTouchWrite[token] ?? .distantPast
        let shouldWrite = last.addingTimeInterval(Self.touchInterval) <= now
        if shouldWrite { lastTouchWrite[token] = now }
        touchLock.unlock()
        guard shouldWrite else { return }
        var updated = client
        updated.lastUsedAt = now
        try? persist(updated)
    }

    func clients() -> [Client] {
        let query: [CFString: Any] = [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: BridgePairingStore.service,
            kSecReturnData:  true,
            kSecMatchLimit:  kSecMatchLimitAll
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [Data] else { return [] }
        return items.compactMap { try? JSONDecoder().decode(Client.self, from: $0) }
    }

    /// Collapse same-`clientName` rows down to the most recent one,
    /// preferring entries that carry a `macBearerToken` (the agent
    /// channel needs it; a row without it is from a legacy build and
    /// can only serve inbound inference). Idempotent. Safe to call on
    /// every UI refresh — does nothing when no dupes exist.
    func dedupeByClientName() {
        let all = clients()
        let grouped = Dictionary(grouping: all, by: { $0.clientName })
        for (_, group) in grouped where group.count > 1 {
            let keep = group
                .sorted {
                    // Prefer rows with a Mac bearer; tie-break on
                    // newest `pairedAt`.
                    if ($0.macBearerToken != nil) != ($1.macBearerToken != nil) {
                        return $0.macBearerToken != nil
                    }
                    return $0.pairedAt > $1.pairedAt
                }
                .first
            for row in group where row.token != keep?.token {
                remove(token: row.token)
            }
        }
    }

    // MARK: - Delete

    func deleteAll() {
        for client in clients() {
            remove(token: client.token)
        }
        // Enumerate any remaining raw Keychain entries under this service
        // (including undecodable rows) and delete each explicitly, since
        // macOS/Catalyst SecItemDelete may remove only a single match.
        let query: [CFString: Any] = [
            kSecClass:            kSecClassGenericPassword,
            kSecAttrService:      BridgePairingStore.service,
            kSecReturnAttributes: true,
            kSecMatchLimit:       kSecMatchLimitAll
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let rows = result as? [[CFString: Any]] {
            for row in rows {
                if let account = row[kSecAttrAccount] as? String {
                    SecItemDelete([
                        kSecClass:       kSecClassGenericPassword,
                        kSecAttrService: BridgePairingStore.service,
                        kSecAttrAccount: account
                    ] as CFDictionary)
                }
            }
        }
        SecItemDelete([
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: BridgePairingStore.service
        ] as CFDictionary)
        touchLock.lock()
        lastTouchWrite.removeAll()
        touchLock.unlock()
    }

    // MARK: - Errors

    enum PairingError: LocalizedError {
        case saveFailed(OSStatus)
        var errorDescription: String? {
            if case .saveFailed(let s) = self { return "Keychain save failed: \(s)" }
            return nil
        }
    }
}
