import Foundation
import MCPCore

enum MCPAuthMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case bearer
    case customHeaders
    case oauth2

    var id: String { rawValue }
}

enum MCPApprovalPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case askEveryTime
    case allowReadOnly

    var id: String { rawValue }
}

struct MCPServerConfig: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var slug: String
    var urlString: String
    var transportMode: MCPTransportMode
    var authMode: MCPAuthMode
    var allowInsecureLANHTTP: Bool
    var tlsPinSHA256: String
    var approvalPolicy: MCPApprovalPolicy
    var enabled: Bool
    var disabledToolNames: Set<String>
    var pinnedToolHashes: [String: String]
    var hasCompletedInitialToolPin: Bool
    var customHeaderNames: [String]
    var oauthClientID: String
    var oauthScopes: String
    var oauthTokenEndpoint: String
    var oauthResourceURI: String
    var roots: [MCPRoot]
    var maxToolOutputChars: Int
    /// Show the live preview card in chat when this server hosts a Linux VM.
    var showsLivePreview: Bool

    init(
        id: UUID = UUID(),
        name: String,
        slug: String? = nil,
        urlString: String,
        transportMode: MCPTransportMode = .auto,
        authMode: MCPAuthMode = .none,
        allowInsecureLANHTTP: Bool = false,
        tlsPinSHA256: String = "",
        approvalPolicy: MCPApprovalPolicy = .askEveryTime,
        enabled: Bool = true,
        disabledToolNames: Set<String> = [],
        pinnedToolHashes: [String: String] = [:],
        hasCompletedInitialToolPin: Bool? = nil,
        customHeaderNames: [String] = [],
        oauthClientID: String = "",
        oauthScopes: String = "",
        oauthTokenEndpoint: String = "",
        oauthResourceURI: String = "",
        roots: [MCPRoot] = [],
        maxToolOutputChars: Int = 12_000,
        showsLivePreview: Bool = true
    ) {
        self.id = id
        self.name = name
        self.slug = slug ?? MCPNamespace.slugify(name, maxLength: 18)
        self.urlString = urlString
        self.transportMode = transportMode
        self.authMode = authMode
        self.allowInsecureLANHTTP = allowInsecureLANHTTP
        self.tlsPinSHA256 = tlsPinSHA256
        self.approvalPolicy = approvalPolicy
        self.enabled = enabled
        self.disabledToolNames = disabledToolNames
        self.pinnedToolHashes = pinnedToolHashes
        self.hasCompletedInitialToolPin = hasCompletedInitialToolPin ?? !pinnedToolHashes.isEmpty
        self.customHeaderNames = customHeaderNames
        self.oauthClientID = oauthClientID
        self.oauthScopes = oauthScopes
        self.oauthTokenEndpoint = oauthTokenEndpoint
        self.oauthResourceURI = oauthResourceURI
        self.roots = roots
        self.maxToolOutputChars = maxToolOutputChars
        self.showsLivePreview = showsLivePreview
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let name = try c.decodeIfPresent(String.self, forKey: .name) ?? "MCP Server"
        let urlString = try c.decodeIfPresent(String.self, forKey: .urlString) ?? ""
        self.id = id
        self.name = name
        self.slug = try c.decodeIfPresent(String.self, forKey: .slug) ?? MCPNamespace.slugify(name, maxLength: 18)
        self.urlString = urlString
        self.transportMode = try c.decodeIfPresent(MCPTransportMode.self, forKey: .transportMode) ?? .auto
        self.authMode = try c.decodeIfPresent(MCPAuthMode.self, forKey: .authMode) ?? .none
        self.allowInsecureLANHTTP = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureLANHTTP) ?? false
        self.tlsPinSHA256 = try c.decodeIfPresent(String.self, forKey: .tlsPinSHA256) ?? ""
        self.approvalPolicy = try c.decodeIfPresent(MCPApprovalPolicy.self, forKey: .approvalPolicy) ?? .askEveryTime
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.disabledToolNames = try c.decodeIfPresent(Set<String>.self, forKey: .disabledToolNames) ?? []
        let decodedPinned = try c.decodeIfPresent([String: String].self, forKey: .pinnedToolHashes) ?? [:]
        self.pinnedToolHashes = decodedPinned
        self.hasCompletedInitialToolPin = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedInitialToolPin) ?? !decodedPinned.isEmpty
        self.customHeaderNames = try c.decodeIfPresent([String].self, forKey: .customHeaderNames) ?? []
        self.oauthClientID = try c.decodeIfPresent(String.self, forKey: .oauthClientID) ?? ""
        self.oauthScopes = try c.decodeIfPresent(String.self, forKey: .oauthScopes) ?? ""
        self.oauthTokenEndpoint = try c.decodeIfPresent(String.self, forKey: .oauthTokenEndpoint) ?? ""
        self.oauthResourceURI = try c.decodeIfPresent(String.self, forKey: .oauthResourceURI) ?? ""
        self.roots = try c.decodeIfPresent([MCPRoot].self, forKey: .roots) ?? []
        self.maxToolOutputChars = try c.decodeIfPresent(Int.self, forKey: .maxToolOutputChars) ?? 12_000
        self.showsLivePreview = try c.decodeIfPresent(Bool.self, forKey: .showsLivePreview) ?? true
    }

    var endpointURL: URL? {
        URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var hostDisplay: String {
        if let url = endpointURL, let host = url.host, !host.isEmpty {
            if let port = url.port { return "\(host):\(port)" }
            return host
        }
        // Fallback never exposes query parameters, fragments, or embedded credentials.
        let stripped = urlString
            .split(separator: "?", maxSplits: 1).first
            .flatMap { $0.split(separator: "#", maxSplits: 1).first }
            .map(String.init) ?? ""
        if let at = stripped.lastIndex(of: "@") {
            return String(stripped[stripped.index(after: at)...])
        }
        return stripped
    }
}

struct MCPSettings: Codable, Equatable, Sendable {
    var hasAcceptedPrivacyDisclosure: Bool = false
    var privacyDisclosureAcceptedAt: Date? = nil
    var globalEnabled: Bool = true

    init(
        hasAcceptedPrivacyDisclosure: Bool = false,
        privacyDisclosureAcceptedAt: Date? = nil,
        globalEnabled: Bool = true
    ) {
        self.hasAcceptedPrivacyDisclosure = hasAcceptedPrivacyDisclosure
        self.privacyDisclosureAcceptedAt = privacyDisclosureAcceptedAt
        self.globalEnabled = globalEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.hasAcceptedPrivacyDisclosure = try c.decodeIfPresent(Bool.self, forKey: .hasAcceptedPrivacyDisclosure) ?? false
        self.privacyDisclosureAcceptedAt = try c.decodeIfPresent(Date.self, forKey: .privacyDisclosureAcceptedAt)
        self.globalEnabled = try c.decodeIfPresent(Bool.self, forKey: .globalEnabled) ?? true
    }

    mutating func acceptPrivacyDisclosure() {
        hasAcceptedPrivacyDisclosure = true
        privacyDisclosureAcceptedAt = Date()
    }
}

// MARK: - Pairing QR Payload (vzrmcp / Streamable HTTP MCP)

struct MCPPairingQRPayload: Equatable, Identifiable, Sendable {
    var id: String { urlString }
    let name: String
    let urlString: String
    let token: String
    let transportMode: MCPTransportMode

    var endpointURL: URL? { URL(string: urlString) }

    var isPlainHTTP: Bool {
        endpointURL?.scheme?.lowercased() == "http"
    }

    var hostDisplay: String {
        guard let url = endpointURL, let host = url.host, !host.isEmpty else {
            return urlString
        }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    private static let tokenParameterKeys: [String] = [
        "token",
        "bearer_token",
        "bearertoken",
        "auth_token",
        "authtoken",
        "access_token",
        "accesstoken",
        "api_key",
        "apikey",
        "bearer",
        "secret",
        "key",
        "authorization"
    ]

    private static func extractToken(from json: [String: Any]) -> String {
        let lowered = Dictionary(
            json.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        for key in tokenParameterKeys {
            if let value = lowered[key] as? String {
                let normalized = MCPCredentialStore.normalizedBearerToken(value)
                if !normalized.isEmpty { return normalized }
            }
        }
        if let headers = lowered["headers"] as? [String: Any] {
            for (k, v) in headers where k.caseInsensitiveCompare("Authorization") == .orderedSame {
                if let value = v as? String {
                    let normalized = MCPCredentialStore.normalizedBearerToken(value)
                    if !normalized.isEmpty { return normalized }
                }
            }
        }
        return ""
    }

    private static func extractQueryValue(
        keys: [String],
        queryItems: [URLQueryItem],
        fragmentItems: [URLQueryItem]
    ) -> String? {
        let combined = queryItems + fragmentItems
        for key in keys {
            if let value = combined.first(where: { $0.name.lowercased() == key })?.value {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func fragmentQueryItems(from fragment: String?) -> [URLQueryItem] {
        guard let fragment, !fragment.isEmpty else { return [] }
        var helper = URLComponents()
        helper.percentEncodedQuery = fragment
        return helper.queryItems ?? []
    }

    /// Parses:
    /// 1. `{"type":"vzrmcp_mcp","name":"vzrmcp","url":"http://192.168.1.x:7740/mcp","token":"..."}`
    ///    (also accepts `bearer_token`, `bearerToken`, `auth_token`, `api_key`, etc.)
    /// 2. `vzrmcp://connect?url=<encoded>&token=<encoded>&name=<encoded>`
    /// 3. `vzrmcp://pair?url=<encoded>&token=<encoded>&name=<encoded>`
    /// 4. `mcp://pair?url=<encoded>&token=<encoded>&name=<encoded>`
    ///
    /// Rejects non-`http(s)` schemes, URLs with embedded credentials, and
    /// LocalCoderBridge v1 Mac pairing QRs (`{"v":1,"macHost":...}`).
    static func parse(_ raw: String) -> MCPPairingQRPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["type"] as? String,
                  type == "vzrmcp_mcp",
                  let rawURL = json["url"] as? String,
                  let normalized = normalizeEndpointURL(rawURL) else {
                return nil
            }
            let rawName = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName?.isEmpty == false) ? rawName! : "vzrmcp"
            let token = extractToken(from: json)
            return MCPPairingQRPayload(
                name: name,
                urlString: normalized.absoluteString,
                token: token,
                transportMode: .streamableHTTP
            )
        }

        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           let host = components.host?.lowercased(),
           (scheme == "vzrmcp" && (host == "connect" || host == "pair"))
           || (scheme == "mcp" && host == "pair") {
            let items = components.queryItems ?? []
            let fragItems = fragmentQueryItems(from: components.percentEncodedFragment)
            guard let rawURL = extractQueryValue(keys: ["url", "endpoint"], queryItems: items, fragmentItems: fragItems),
                  let normalized = normalizeEndpointURL(rawURL) else {
                return nil
            }
            let rawName = extractQueryValue(keys: ["name", "label"], queryItems: items, fragmentItems: fragItems)
            let name = (rawName?.isEmpty == false) ? rawName! : "vzrmcp"
            let rawToken = extractQueryValue(keys: tokenParameterKeys, queryItems: items, fragmentItems: fragItems) ?? ""
            let token = MCPCredentialStore.normalizedBearerToken(rawToken)
            return MCPPairingQRPayload(
                name: name,
                urlString: normalized.absoluteString,
                token: token,
                transportMode: .streamableHTTP
            )
        }

        return nil
    }

    /// Flexible parser for manual paste fields: tries strict `parse(_:)` first,
    /// then falls back to accepting a plain `http://` or `https://` endpoint URL.
    static func parseFlexible(_ raw: String) -> MCPPairingQRPayload? {
        if let parsed = parse(raw) {
            return parsed
        }
        guard let normalized = normalizeEndpointURL(raw),
              let host = normalized.host,
              !host.isEmpty else {
            return nil
        }
        return MCPPairingQRPayload(
            name: host,
            urlString: normalized.absoluteString,
            token: "",
            transportMode: .streamableHTTP
        )
    }

    static func normalizeEndpointURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil else {
            return nil
        }
        components.scheme = scheme
        if components.path.isEmpty || components.path == "/" {
            components.path = "/mcp"
        }
        return components.url
    }

    /// Canonical key for matching existing server entries across minor URL formatting
    /// differences (scheme/host case, default ports, or trailing slash).
    static func canonicalEndpointKey(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return trimmed.lowercased()
        }
        components.scheme = scheme
        components.host = host
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/mcp"
        }
        components.fragment = nil
        return components.string ?? trimmed.lowercased()
    }
}
