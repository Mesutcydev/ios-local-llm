import Foundation
import MCPCore
import Security

/// Dedicated Keychain namespace for external MCP server credentials.
/// Isolated from `KeychainStore` so Wipe All Data clears every dynamic server
/// token, header map, and OAuth credential deterministically.
enum MCPCredentialStore {
    static let service = "com.mesutcydev.ioslocalllm.mcp.credentials"

    // MARK: - Bearer Token

    /// Strips accidental surrounding whitespace and a redundant leading `Bearer `
    /// prefix so callers never send `Authorization: Bearer Bearer <token>`.
    static func normalizedBearerToken(_ raw: String) -> String {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.lowercased().hasPrefix("bearer ") {
            token = String(token.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return token
    }

    @discardableResult
    static func setBearerToken(_ token: String, for serverID: UUID) -> Bool {
        let trimmed = normalizedBearerToken(token)
        guard !trimmed.isEmpty else {
            delete(account: bearerAccount(serverID))
            return true
        }
        return setData(Data(trimmed.utf8), account: bearerAccount(serverID))
    }

    static func bearerToken(for serverID: UUID) -> String? {
        guard let raw = data(for: bearerAccount(serverID)).flatMap({ String(data: $0, encoding: .utf8) }) else {
            return nil
        }
        let normalized = normalizedBearerToken(raw)
        return normalized.isEmpty ? nil : normalized
    }

    static func hasBearerToken(for serverID: UUID) -> Bool {
        bearerToken(for: serverID) != nil
    }

    // MARK: - Custom Headers

    @discardableResult
    static func setCustomHeaders(_ headers: [String: String], for serverID: UUID) -> Bool {
        let filtered = headers.reduce(into: [String: String]()) { acc, pair in
            let k = pair.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let v = pair.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty && !v.isEmpty { acc[k] = v }
        }
        guard !filtered.isEmpty else {
            delete(account: headersAccount(serverID))
            return true
        }
        guard let encoded = try? JSONEncoder().encode(filtered) else { return false }
        return setData(encoded, account: headersAccount(serverID))
    }

    static func customHeaders(for serverID: UUID) -> [String: String] {
        guard let raw = data(for: headersAccount(serverID)),
              let decoded = try? JSONDecoder().decode([String: String].self, from: raw) else {
            return [:]
        }
        return decoded
    }

    // MARK: - OAuth 2.1 Token Set & Dynamic Client Registration

    @discardableResult
    static func setOAuthTokens(_ tokens: MCPOAuthTokenSet, for serverID: UUID) -> Bool {
        guard let encoded = try? JSONEncoder().encode(tokens) else { return false }
        return setData(encoded, account: oauthTokensAccount(serverID))
    }

    static func oauthTokens(for serverID: UUID) -> MCPOAuthTokenSet? {
        guard let raw = data(for: oauthTokensAccount(serverID)) else { return nil }
        return try? JSONDecoder().decode(MCPOAuthTokenSet.self, from: raw)
    }

    static func deleteOAuthTokens(for serverID: UUID) {
        delete(account: oauthTokensAccount(serverID))
    }

    @discardableResult
    static func setOAuthClient(_ client: MCPOAuthClientRegistration, for serverID: UUID) -> Bool {
        guard let encoded = try? JSONEncoder().encode(client) else { return false }
        return setData(encoded, account: oauthClientAccount(serverID))
    }

    static func oauthClient(for serverID: UUID) -> MCPOAuthClientRegistration? {
        guard let raw = data(for: oauthClientAccount(serverID)) else { return nil }
        return try? JSONDecoder().decode(MCPOAuthClientRegistration.self, from: raw)
    }

    // MARK: - Deletion

    static func clearBearerToken(for serverID: UUID) {
        delete(account: bearerAccount(serverID))
    }

    static func clearCustomHeaders(for serverID: UUID) {
        delete(account: headersAccount(serverID))
    }

    static func deleteOAuthCredentials(for serverID: UUID) {
        delete(account: oauthTokensAccount(serverID))
        delete(account: oauthClientAccount(serverID))
    }

    static func deleteUnusedCredentials(for serverID: UUID, keeping authMode: MCPAuthMode) {
        switch authMode {
        case .none:
            deleteCredentials(for: serverID)
        case .bearer:
            clearCustomHeaders(for: serverID)
            deleteOAuthCredentials(for: serverID)
        case .customHeaders:
            clearBearerToken(for: serverID)
            deleteOAuthCredentials(for: serverID)
        case .oauth2:
            clearBearerToken(for: serverID)
            clearCustomHeaders(for: serverID)
        }
    }

    static func deleteCredentials(for serverID: UUID) {
        delete(account: bearerAccount(serverID))
        delete(account: headersAccount(serverID))
        delete(account: oauthTokensAccount(serverID))
        delete(account: oauthClientAccount(serverID))
    }

    /// Removes every item stored under the MCP Keychain service and returns how many were confirmed deleted.
    /// Enumerates individual accounts so macOS/Catalyst legacy keychains delete all items cleanly.
    @discardableResult
    static func deleteAll() -> Int {
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(listQuery as CFDictionary, &items)
        var deletedCount = 0

        if status == errSecSuccess, let array = items as? [[String: Any]] {
            for entry in array {
                guard let account = entry[kSecAttrAccount as String] as? String else { continue }
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account
                ]
                if SecItemDelete(query as CFDictionary) == errSecSuccess {
                    deletedCount += 1
                }
            }
        }

        // Loop any remaining entries matching the service (defensive for Catalyst legacy Keychain).
        let fallbackDelete: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        for _ in 0..<256 {
            let delStatus = SecItemDelete(fallbackDelete as CFDictionary)
            if delStatus == errSecSuccess {
                deletedCount += 1
            } else {
                break
            }
        }
        return deletedCount
    }

    // MARK: - Keychain primitives

    private static func bearerAccount(_ id: UUID) -> String { "bearer.\(id.uuidString)" }
    private static func headersAccount(_ id: UUID) -> String { "headers.\(id.uuidString)" }
    private static func oauthTokensAccount(_ id: UUID) -> String { "oauth.tokens.\(id.uuidString)" }
    private static func oauthClientAccount(_ id: UUID) -> String { "oauth.client.\(id.uuidString)" }

    private static func setData(_ data: Data, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus != errSecItemNotFound {
            // Remove any stale/mismatched entry before re-adding cleanly.
            SecItemDelete(query as CFDictionary)
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus != errSecSuccess {
            Diagnostics.shared.breadcrumb(
                "MCP keychain save failed · updateStatus=\(updateStatus) · addStatus=\(addStatus)",
                category: "mcp"
            )
            return false
        }
        return true
    }

    private static func data(for account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
