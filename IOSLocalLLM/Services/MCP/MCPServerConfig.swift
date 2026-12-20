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
    var customHeaderNames: [String]
    var oauthClientID: String
    var oauthScopes: String
    var oauthTokenEndpoint: String
    var oauthResourceURI: String
    var roots: [MCPRoot]
    var maxToolOutputChars: Int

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
        customHeaderNames: [String] = [],
        oauthClientID: String = "",
        oauthScopes: String = "",
        oauthTokenEndpoint: String = "",
        oauthResourceURI: String = "",
        roots: [MCPRoot] = [],
        maxToolOutputChars: Int = 12_000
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
        self.customHeaderNames = customHeaderNames
        self.oauthClientID = oauthClientID
        self.oauthScopes = oauthScopes
        self.oauthTokenEndpoint = oauthTokenEndpoint
        self.oauthResourceURI = oauthResourceURI
        self.roots = roots
        self.maxToolOutputChars = maxToolOutputChars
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
        self.pinnedToolHashes = try c.decodeIfPresent([String: String].self, forKey: .pinnedToolHashes) ?? [:]
        self.customHeaderNames = try c.decodeIfPresent([String].self, forKey: .customHeaderNames) ?? []
        self.oauthClientID = try c.decodeIfPresent(String.self, forKey: .oauthClientID) ?? ""
        self.oauthScopes = try c.decodeIfPresent(String.self, forKey: .oauthScopes) ?? ""
        self.oauthTokenEndpoint = try c.decodeIfPresent(String.self, forKey: .oauthTokenEndpoint) ?? ""
        self.oauthResourceURI = try c.decodeIfPresent(String.self, forKey: .oauthResourceURI) ?? ""
        self.roots = try c.decodeIfPresent([MCPRoot].self, forKey: .roots) ?? []
        self.maxToolOutputChars = try c.decodeIfPresent(Int.self, forKey: .maxToolOutputChars) ?? 12_000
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
