import CryptoKit
import Foundation
import Security

// MARK: - WWW-Authenticate Challenge (RFC 6750 / RFC 9728)

public struct MCPWWWAuthenticateChallenge: Equatable, Sendable {
    public let scheme: String
    public let realm: String?
    public let resourceMetadataURL: URL?
    public let scope: String?
    public let error: String?
    public let errorDescription: String?

    public init(
        scheme: String,
        realm: String? = nil,
        resourceMetadataURL: URL? = nil,
        scope: String? = nil,
        error: String? = nil,
        errorDescription: String? = nil
    ) {
        self.scheme = scheme
        self.realm = realm
        self.resourceMetadataURL = resourceMetadataURL
        self.scope = scope
        self.error = error
        self.errorDescription = errorDescription
    }

    public static func parse(_ header: String) -> MCPWWWAuthenticateChallenge? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Split multi-scheme headers (e.g. `Basic realm="x", Bearer resource_metadata="...", scope="read"`)
        // preferring the Bearer challenge per RFC 6750 / RFC 9728.
        let segments = splitChallenges(trimmed)
        let chosen = segments.first(where: { $0.scheme.caseInsensitiveCompare("Bearer") == .orderedSame }) ?? segments.first
        guard let chosen else { return nil }

        let params = parseParameters(chosen.paramsRaw)
        let resourceMetadataURL = params["resource_metadata"].flatMap(URL.init(string:))
        return MCPWWWAuthenticateChallenge(
            scheme: chosen.scheme,
            realm: params["realm"],
            resourceMetadataURL: resourceMetadataURL,
            scope: params["scope"],
            error: params["error"],
            errorDescription: params["error_description"]
        )
    }

    private struct RawChallenge {
        let scheme: String
        let paramsRaw: String
    }

    private static func splitChallenges(_ header: String) -> [RawChallenge] {
        var result: [RawChallenge] = []
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for ch in header {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
            } else if ch == "\"" {
                current.append(ch)
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }

        for rawPart in parts {
            let p = rawPart.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { continue }
            // Check if this segment begins a new auth scheme (first token has no '=').
            if let wsIndex = p.firstIndex(where: { $0 == " " || $0 == "\t" }) {
                let firstToken = String(p[..<wsIndex])
                if !firstToken.contains("=") {
                    let rest = String(p[wsIndex...]).trimmingCharacters(in: .whitespaces)
                    result.append(RawChallenge(scheme: firstToken, paramsRaw: rest))
                    continue
                }
            } else if !p.contains("=") {
                result.append(RawChallenge(scheme: p, paramsRaw: ""))
                continue
            }
            // Otherwise this is a continuation parameter belonging to the previous scheme.
            if let last = result.popLast() {
                let combined = last.paramsRaw.isEmpty ? p : "\(last.paramsRaw), \(p)"
                result.append(RawChallenge(scheme: last.scheme, paramsRaw: combined))
            } else {
                result.append(RawChallenge(scheme: "", paramsRaw: p))
            }
        }
        return result
    }

    private static func parseParameters(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = raw.startIndex

        while index < raw.endIndex {
            while index < raw.endIndex && (raw[index] == " " || raw[index] == "," || raw[index] == "\t") {
                index = raw.index(after: index)
            }
            let keyStart = index
            while index < raw.endIndex && raw[index] != "=" && raw[index] != "," {
                index = raw.index(after: index)
            }
            let key = raw[keyStart..<index].trimmingCharacters(in: .whitespaces).lowercased()
            guard index < raw.endIndex, raw[index] == "=" else {
                while index < raw.endIndex && raw[index] != "," { index = raw.index(after: index) }
                continue
            }
            index = raw.index(after: index)
            while index < raw.endIndex && raw[index] == " " { index = raw.index(after: index) }

            let value: String
            if index < raw.endIndex && raw[index] == "\"" {
                index = raw.index(after: index)
                var chars: [Character] = []
                var escaped = false
                while index < raw.endIndex {
                    let ch = raw[index]
                    index = raw.index(after: index)
                    if escaped {
                        chars.append(ch)
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        break
                    } else {
                        chars.append(ch)
                    }
                }
                value = String(chars)
            } else {
                let valueStart = index
                while index < raw.endIndex && raw[index] != "," {
                    index = raw.index(after: index)
                }
                value = raw[valueStart..<index].trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }
}

// MARK: - OAuth Metadata (RFC 9728 / RFC 8414 / OIDC)

public struct MCPOAuthProtectedResourceMetadata: Codable, Equatable, Sendable {
    public let resource: String
    public let authorizationServers: [String]?
    public let scopesSupported: [String]?
    public let bearerMethodsSupported: [String]?

    private enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
        case scopesSupported = "scopes_supported"
        case bearerMethodsSupported = "bearer_methods_supported"
    }
}

public struct MCPOAuthAuthorizationServerMetadata: Codable, Equatable, Sendable {
    public let issuer: String
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    public let registrationEndpoint: URL?
    public let revocationEndpoint: URL?
    public let scopesSupported: [String]?
    public let responseTypesSupported: [String]?
    public let grantTypesSupported: [String]?
    public let codeChallengeMethodsSupported: [String]?
    public let authorizationResponseIssParameterSupported: Bool?

    private enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case revocationEndpoint = "revocation_endpoint"
        case scopesSupported = "scopes_supported"
        case responseTypesSupported = "response_types_supported"
        case grantTypesSupported = "grant_types_supported"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
        case authorizationResponseIssParameterSupported = "authorization_response_iss_parameter_supported"
    }
}

public struct MCPOAuthDiscoveryResult: Equatable, Sendable {
    public let resourceURI: String
    public let protectedResource: MCPOAuthProtectedResourceMetadata?
    public let authorizationServer: MCPOAuthAuthorizationServerMetadata
    public let recommendedScope: String?
    public let serverIsLocal: Bool

    public init(
        resourceURI: String,
        protectedResource: MCPOAuthProtectedResourceMetadata?,
        authorizationServer: MCPOAuthAuthorizationServerMetadata,
        recommendedScope: String?,
        serverIsLocal: Bool = false
    ) {
        self.resourceURI = resourceURI
        self.protectedResource = protectedResource
        self.authorizationServer = authorizationServer
        self.recommendedScope = recommendedScope
        self.serverIsLocal = serverIsLocal
    }
}

public struct MCPOAuthClientRegistration: Codable, Equatable, Sendable {
    public let clientID: String
    public let clientSecret: String?
    public let redirectURIs: [String]?
    public let issuer: String?

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
        case redirectURIs = "redirect_uris"
        case issuer
    }

    public init(
        clientID: String,
        clientSecret: String? = nil,
        redirectURIs: [String]? = nil,
        issuer: String? = nil
    ) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.redirectURIs = redirectURIs
        self.issuer = issuer
    }
}

// MARK: - PKCE S256 & State

public struct MCPOAuthPKCE: Equatable, Sendable {
    public let codeVerifier: String
    public let codeChallenge: String
    public let state: String

    public init(codeVerifier: String, codeChallenge: String, state: String) {
        self.codeVerifier = codeVerifier
        self.codeChallenge = codeChallenge
        self.state = state
    }

    public static func generate() -> MCPOAuthPKCE {
        let verifier = randomBase64URL(byteCount: 32)
        let challenge = s256Challenge(for: verifier)
        let state = randomBase64URL(byteCount: 24)
        return MCPOAuthPKCE(codeVerifier: verifier, codeChallenge: challenge, state: state)
    }

    public static func s256Challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64URLEncodedString()
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status == errSecSuccess {
            return Data(bytes).base64URLEncodedString()
        }
        let fallback = (UUID().uuidString + UUID().uuidString).data(using: .utf8) ?? Data()
        return Data(SHA256.hash(data: fallback)).base64URLEncodedString()
    }
}

// MARK: - Token Set

public struct MCPOAuthTokenSet: Codable, Equatable, Sendable {
    public let accessToken: String
    public let tokenType: String
    public let refreshToken: String?
    public let expiresAt: Date?
    public let scope: String?

    public init(
        accessToken: String,
        tokenType: String = "Bearer",
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        scope: String? = nil
    ) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
    }

    public func isExpired(leeway: TimeInterval = 60, now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now.addingTimeInterval(leeway) >= expiresAt
    }

    public var authorizationHeaderValue: String {
        "Bearer \(accessToken)"
    }
}

// MARK: - OAuth Errors

public enum MCPOAuthError: Error, LocalizedError, Equatable, Sendable {
    case discoveryFailed(String)
    case insecureEndpoint(String)
    case dynamicRegistrationUnavailable
    case registrationFailed(String)
    case invalidAuthorizationURL
    case stateMismatch
    case missingAuthorizationCode
    case tokenExchangeFailed(String)
    case refreshUnavailable
    case serverError(code: String, description: String?)

    public var errorDescription: String? {
        switch self {
        case .discoveryFailed(let detail): return "OAuth discovery failed: \(detail)"
        case .insecureEndpoint(let detail): return detail
        case .dynamicRegistrationUnavailable:
            return "The authorization server does not support dynamic client registration. Enter a Client ID in server settings."
        case .registrationFailed(let detail): return "OAuth client registration failed: \(detail)"
        case .invalidAuthorizationURL: return "Could not construct a valid OAuth authorization URL."
        case .stateMismatch: return "OAuth state mismatch; authorization aborted for security."
        case .missingAuthorizationCode: return "OAuth callback did not contain an authorization code."
        case .tokenExchangeFailed(let detail): return "OAuth token exchange failed: \(detail)"
        case .refreshUnavailable: return "No refresh token is available; please sign in again."
        case .serverError(let code, let description):
            return description.map { "OAuth error (\(code)): \($0)" } ?? "OAuth error: \(code)"
        }
    }
}

// MARK: - OAuth 2.1 Client

public enum MCPOAuthClient {
    public static func canonicalResourceURI(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        if components.path == "/" {
            components.path = ""
        }
        return components.string ?? url.absoluteString
    }

    /// Discovers Protected Resource Metadata (RFC 9728) and Authorization Server Metadata (RFC 8414 / OIDC).
    public static func discover(
        resourceURL: URL,
        challenge: MCPWWWAuthenticateChallenge? = nil,
        allowInsecureLANHTTP: Bool = false,
        pinnedFingerprint: String? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> MCPOAuthDiscoveryResult {
        let resourceVerdict = await MCPURLPolicy.validate(resourceURL, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard resourceVerdict.isAllowed else {
            throw MCPOAuthError.insecureEndpoint(resourceVerdict.reason)
        }
        let serverIsLocal = resourceVerdict.isLocalNetwork

        let delegate = MCPURLSessionDelegate(
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: resourceURL,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            enforceSameOriginRedirects: false,
            blockLocalNetworkTargets: !serverIsLocal
        )
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let prmCandidates = protectedResourceMetadataURLs(for: resourceURL, challenge: challenge)
        var protectedMetadata: MCPOAuthProtectedResourceMetadata?
        for candidate in prmCandidates {
            let verdict = await MCPURLPolicy.validate(
                candidate,
                allowInsecureLANHTTP: allowInsecureLANHTTP,
                serverIsLocal: serverIsLocal
            )
            guard verdict.isAllowed else { continue }
            do {
                let fetched: MCPOAuthProtectedResourceMetadata = try await fetchJSON(from: candidate, session: session, delegate: delegate)
                guard isValidProtectedResource(fetched.resource, for: resourceURL) else {
                    throw MCPOAuthError.discoveryFailed("Protected resource metadata 'resource' does not match server URL.")
                }
                protectedMetadata = fetched
                break
            } catch MCPTransportError.tlsPinMismatch {
                throw MCPTransportError.tlsPinMismatch
            } catch let oauthErr as MCPOAuthError {
                if case .discoveryFailed(let msg) = oauthErr, msg.contains("'resource'") {
                    throw oauthErr
                }
                continue
            } catch {
                if delegate.pinFailed { throw MCPTransportError.tlsPinMismatch }
                continue
            }
        }

        let authServerBaseURLs: [URL]
        if let listed = protectedMetadata?.authorizationServers, !listed.isEmpty {
            authServerBaseURLs = listed.compactMap(URL.init(string:))
        } else if let origin = originURL(for: resourceURL) {
            authServerBaseURLs = [origin]
        } else {
            throw MCPOAuthError.discoveryFailed("Could not determine authorization server origin.")
        }

        var authMetadata: MCPOAuthAuthorizationServerMetadata?
        for issuerURL in authServerBaseURLs {
            let issuerVerdict = await MCPURLPolicy.validate(
                issuerURL,
                allowInsecureLANHTTP: allowInsecureLANHTTP,
                serverIsLocal: serverIsLocal
            )
            guard issuerVerdict.isAllowed else { continue }
            for candidate in authorizationServerMetadataURLs(for: issuerURL) {
                let verdict = await MCPURLPolicy.validate(
                    candidate,
                    allowInsecureLANHTTP: allowInsecureLANHTTP,
                    serverIsLocal: serverIsLocal
                )
                guard verdict.isAllowed else { continue }
                do {
                    let fetched: MCPOAuthAuthorizationServerMetadata = try await fetchJSON(from: candidate, session: session, delegate: delegate)
                    guard issuersMatch(fetched.issuer, expected: issuerURL) else {
                        throw MCPOAuthError.discoveryFailed("Authorization server 'issuer' mismatch.")
                    }
                    authMetadata = fetched
                    break
                } catch MCPTransportError.tlsPinMismatch {
                    throw MCPTransportError.tlsPinMismatch
                } catch let oauthErr as MCPOAuthError {
                    if case .discoveryFailed(let msg) = oauthErr, msg.contains("'issuer'") {
                        throw oauthErr
                    }
                    continue
                } catch {
                    if delegate.pinFailed { throw MCPTransportError.tlsPinMismatch }
                    continue
                }
            }
            if authMetadata != nil { break }
        }

        guard let authMetadata else {
            throw MCPOAuthError.discoveryFailed("No authorization server metadata document found.")
        }
        guard authMetadata.codeChallengeMethodsSupported?.contains("S256") == true else {
            throw MCPOAuthError.discoveryFailed("Authorization server does not advertise mandatory PKCE S256 support.")
        }

        let authCheck = await MCPURLPolicy.validateBrowserURL(
            authMetadata.authorizationEndpoint,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            serverIsLocal: serverIsLocal
        )
        guard authCheck.isAllowed else { throw MCPOAuthError.insecureEndpoint(authCheck.reason) }
        let tokenCheck = await MCPURLPolicy.validate(
            authMetadata.tokenEndpoint,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            serverIsLocal: serverIsLocal
        )
        guard tokenCheck.isAllowed else { throw MCPOAuthError.insecureEndpoint(tokenCheck.reason) }
        if let regEndpoint = authMetadata.registrationEndpoint {
            let regCheck = await MCPURLPolicy.validate(
                regEndpoint,
                allowInsecureLANHTTP: allowInsecureLANHTTP,
                serverIsLocal: serverIsLocal
            )
            guard regCheck.isAllowed else { throw MCPOAuthError.insecureEndpoint(regCheck.reason) }
        }

        let resourceURI = protectedMetadata?.resource ?? canonicalResourceURI(for: resourceURL)
        let recommendedScope = challenge?.scope
            ?? protectedMetadata?.scopesSupported?.joined(separator: " ")
        return MCPOAuthDiscoveryResult(
            resourceURI: resourceURI,
            protectedResource: protectedMetadata,
            authorizationServer: authMetadata,
            recommendedScope: recommendedScope,
            serverIsLocal: serverIsLocal
        )
    }

    /// Performs RFC 7591 Dynamic Client Registration when the authorization server advertises `registration_endpoint`.
    public static func registerDynamicClient(
        metadata: MCPOAuthAuthorizationServerMetadata,
        clientName: String = "MCP Client",
        redirectURI: String,
        allowInsecureLANHTTP: Bool = false,
        serverIsLocal: Bool? = nil,
        pinnedFingerprint: String? = nil,
        pinnedOrigin: URL? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> MCPOAuthClientRegistration {
        guard let endpoint = metadata.registrationEndpoint else {
            throw MCPOAuthError.dynamicRegistrationUnavailable
        }
        let effectiveServerIsLocal: Bool
        if let serverIsLocal {
            effectiveServerIsLocal = serverIsLocal
        } else if let pinnedOrigin {
            effectiveServerIsLocal = await MCPURLPolicy.validate(
                pinnedOrigin,
                allowInsecureLANHTTP: allowInsecureLANHTTP
            ).isLocalNetwork
        } else {
            effectiveServerIsLocal = allowInsecureLANHTTP
        }
        let verdict = await MCPURLPolicy.validate(
            endpoint,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            serverIsLocal: effectiveServerIsLocal
        )
        guard verdict.isAllowed else {
            throw MCPOAuthError.insecureEndpoint(verdict.reason)
        }

        let delegate = MCPURLSessionDelegate(
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: pinnedOrigin,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            enforceSameOriginRedirects: true,
            blockLocalNetworkTargets: !effectiveServerIsLocal
        )
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: [String: Any] = [
            "client_name": clientName,
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if delegate.pinFailed { throw MCPTransportError.tlsPinMismatch }
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw MCPOAuthError.registrationFailed("Non-HTTP response.")
        }
        let data = try await MCPHTTPHelpers.readBody(from: bytes, expectedContentLength: http.expectedContentLength, limitBytes: 1024 * 1024)
        guard (200...299).contains(http.statusCode) else {
            let detail = String(decoding: data.prefix(200), as: UTF8.self)
            throw MCPOAuthError.registrationFailed("HTTP \(http.statusCode): \(detail)")
        }
        do {
            let reg = try JSONDecoder().decode(MCPOAuthClientRegistration.self, from: data)
            guard !reg.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPOAuthError.registrationFailed("Server returned an empty client_id.")
            }
            return MCPOAuthClientRegistration(
                clientID: reg.clientID,
                clientSecret: reg.clientSecret,
                redirectURIs: reg.redirectURIs,
                issuer: metadata.issuer
            )
        } catch let oauthErr as MCPOAuthError {
            throw oauthErr
        } catch {
            throw MCPOAuthError.registrationFailed(error.localizedDescription)
        }
    }

    public static func buildAuthorizationURL(
        discovery: MCPOAuthDiscoveryResult,
        clientID: String,
        redirectURI: String,
        pkce: MCPOAuthPKCE,
        scope: String? = nil,
        allowInsecureLANHTTP: Bool = false
    ) throws -> URL {
        let authEndpoint = discovery.authorizationServer.authorizationEndpoint
        let syncVerdict = MCPURLPolicy.validateSync(authEndpoint, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard syncVerdict.isAllowed else {
            throw MCPOAuthError.insecureEndpoint(syncVerdict.reason)
        }
        if !discovery.serverIsLocal && syncVerdict.isLocalNetwork {
            throw MCPOAuthError.insecureEndpoint("A public MCP server cannot direct OAuth authorization to a local network address.")
        }
        guard var components = URLComponents(url: authEndpoint, resolvingAgainstBaseURL: false) else {
            throw MCPOAuthError.invalidAuthorizationURL
        }
        var items: [URLQueryItem] = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "code_challenge", value: pkce.codeChallenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: pkce.state),
            .init(name: "resource", value: discovery.resourceURI)
        ]
        let effectiveScope = (scope?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? scope!.trimmingCharacters(in: .whitespacesAndNewlines)
            : discovery.recommendedScope
        if let effectiveScope, !effectiveScope.isEmpty {
            items.append(.init(name: "scope", value: effectiveScope))
        }
        components.queryItems = (components.queryItems ?? []) + items
        if let encodedQuery = components.percentEncodedQuery {
            components.percentEncodedQuery = encodedQuery.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else {
            throw MCPOAuthError.invalidAuthorizationURL
        }
        return url
    }

    public static func parseCallbackURL(
        _ callbackURL: URL,
        expectedState: String,
        expectedIssuer: String? = nil,
        requireIssuerParameter: Bool = false,
        expectedRedirectURI: String? = nil
    ) throws -> String {
        guard !expectedState.isEmpty else {
            throw MCPOAuthError.stateMismatch
        }
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw MCPOAuthError.missingAuthorizationCode
        }
        // Validate callback host/path (and scheme when expectedRedirectURI is provided).
        let normalizedCallbackPath = normalizeCallbackPath(components.path)
        let callbackHost = components.host?.lowercased() ?? ""
        if let expectedRedirectURI, let expectedURL = URL(string: expectedRedirectURI),
           let expectedComps = URLComponents(url: expectedURL, resolvingAgainstBaseURL: false) {
            let expectedScheme = expectedComps.scheme?.lowercased() ?? ""
            let expectedHost = expectedComps.host?.lowercased() ?? ""
            let expectedPath = normalizeCallbackPath(expectedComps.path)
            guard (components.scheme?.lowercased() ?? "") == expectedScheme,
                  callbackHost == expectedHost,
                  normalizedCallbackPath == expectedPath else {
                throw MCPOAuthError.stateMismatch
            }
        } else {
            guard callbackHost == "mcp-oauth", normalizedCallbackPath == "/callback" else {
                throw MCPOAuthError.stateMismatch
            }
        }

        let params = Dictionary(
            (components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        // Verify CSRF state FIRST before inspecting error or code parameters.
        guard let receivedState = params["state"], constantTimeEqual(receivedState, expectedState) else {
            throw MCPOAuthError.stateMismatch
        }
        if let expectedIssuer {
            if let receivedIss = params["iss"], !receivedIss.isEmpty {
                guard normalizeIssuerString(receivedIss) == normalizeIssuerString(expectedIssuer) else {
                    throw MCPOAuthError.discoveryFailed("Authorization callback 'iss' does not match expected issuer.")
                }
            } else if requireIssuerParameter {
                throw MCPOAuthError.discoveryFailed("Authorization callback missing required 'iss' parameter.")
            }
        }
        if let error = params["error"] {
            throw MCPOAuthError.serverError(code: error, description: params["error_description"])
        }
        guard let code = params["code"], !code.isEmpty else {
            throw MCPOAuthError.missingAuthorizationCode
        }
        return code
    }

    public static func exchangeAuthorizationCode(
        code: String,
        discovery: MCPOAuthDiscoveryResult,
        clientID: String,
        clientSecret: String? = nil,
        redirectURI: String,
        codeVerifier: String,
        allowInsecureLANHTTP: Bool = false,
        pinnedFingerprint: String? = nil,
        pinnedOrigin: URL? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> MCPOAuthTokenSet {
        var form: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientID,
            "code_verifier": codeVerifier,
            "resource": discovery.resourceURI
        ]
        if let clientSecret, !clientSecret.isEmpty {
            form["client_secret"] = clientSecret
        }
        return try await postTokenRequest(
            endpoint: discovery.authorizationServer.tokenEndpoint,
            form: form,
            existingRefreshToken: nil,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            serverIsLocal: discovery.serverIsLocal,
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: pinnedOrigin,
            sessionConfiguration: sessionConfiguration
        )
    }

    public static func refreshToken(
        refreshToken: String,
        tokenEndpoint: URL,
        resourceURI: String,
        clientID: String,
        clientSecret: String? = nil,
        scope: String? = nil,
        allowInsecureLANHTTP: Bool = false,
        serverIsLocal: Bool? = nil,
        pinnedFingerprint: String? = nil,
        pinnedOrigin: URL? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> MCPOAuthTokenSet {
        var form: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
            "resource": resourceURI
        ]
        if let clientSecret, !clientSecret.isEmpty {
            form["client_secret"] = clientSecret
        }
        if let scope, !scope.isEmpty {
            form["scope"] = scope
        }
        let effectiveServerIsLocal: Bool
        if let serverIsLocal {
            effectiveServerIsLocal = serverIsLocal
        } else if let originURL = pinnedOrigin ?? URL(string: resourceURI) {
            effectiveServerIsLocal = await MCPURLPolicy.validate(
                originURL,
                allowInsecureLANHTTP: allowInsecureLANHTTP
            ).isLocalNetwork
        } else {
            effectiveServerIsLocal = false
        }
        return try await postTokenRequest(
            endpoint: tokenEndpoint,
            form: form,
            existingRefreshToken: refreshToken,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            serverIsLocal: effectiveServerIsLocal,
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: pinnedOrigin,
            sessionConfiguration: sessionConfiguration
        )
    }

    // MARK: - Helpers

    static func protectedResourceMetadataURLs(
        for resourceURL: URL,
        challenge: MCPWWWAuthenticateChallenge?
    ) -> [URL] {
        var urls: [URL] = []
        // RFC 9728: restrict WWW-Authenticate resource_metadata to same origin as resourceURL.
        if let hinted = challenge?.resourceMetadataURL,
           MCPURLPolicy.isSameOrigin(hinted, resourceURL) {
            urls.append(hinted)
        }
        if let origin = originURL(for: resourceURL) {
            let comps = URLComponents(url: resourceURL, resolvingAgainstBaseURL: false)
            let path = comps?.percentEncodedPath ?? resourceURL.path
            if !path.isEmpty && path != "/" {
                let normalizedPath = path.hasPrefix("/") ? path : "/" + path
                if let pathScoped = URL(string: origin.absoluteString + "/.well-known/oauth-protected-resource" + normalizedPath) {
                    urls.append(pathScoped)
                }
            }
            if let root = URL(string: origin.absoluteString + "/.well-known/oauth-protected-resource") {
                urls.append(root)
            }
        }
        return urls
    }

    static func authorizationServerMetadataURLs(for issuerURL: URL) -> [URL] {
        guard let origin = originURL(for: issuerURL) else { return [] }
        let comps = URLComponents(url: issuerURL, resolvingAgainstBaseURL: false)
        let rawPath = comps?.percentEncodedPath ?? issuerURL.path
        let path = rawPath == "/" ? "" : rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var candidates: [String] = []
        if path.isEmpty {
            candidates.append("\(origin.absoluteString)/.well-known/oauth-authorization-server")
            candidates.append("\(origin.absoluteString)/.well-known/openid-configuration")
        } else {
            candidates.append("\(origin.absoluteString)/.well-known/oauth-authorization-server/\(path)")
            candidates.append("\(origin.absoluteString)/.well-known/openid-configuration/\(path)")
            candidates.append("\(origin.absoluteString)/\(path)/.well-known/openid-configuration")
        }
        return candidates.compactMap(URL.init(string:))
    }

    private static func isValidProtectedResource(_ advertised: String, for serverURL: URL) -> Bool {
        guard let advertisedURL = URL(string: advertised) else { return false }
        guard MCPURLPolicy.isSameOrigin(advertisedURL, serverURL) else { return false }
        let canonicalAdvertised = canonicalResourceURI(for: advertisedURL)
        let canonicalServer = canonicalResourceURI(for: serverURL)
        if canonicalAdvertised == canonicalServer { return true }
        // RFC 9728 allows parent-path resource URIs on the exact same origin.
        return canonicalServer.hasPrefix(canonicalAdvertised + "/")
    }

    private static func normalizeCallbackPath(_ raw: String) -> String {
        var path = raw
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private static func normalizeIssuerString(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func issuersMatch(_ advertised: String, expected: URL) -> Bool {
        guard let advertisedURL = URL(string: advertised) else { return false }
        return canonicalResourceURI(for: advertisedURL) == canonicalResourceURI(for: expected)
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(SHA256.hash(data: Data(lhs.utf8)))
        let b = Array(SHA256.hash(data: Data(rhs.utf8)))
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    private static func originURL(for url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func fetchJSON<T: Decodable>(
        from url: URL,
        session: URLSession,
        delegate: MCPURLSessionDelegate
    ) async throws -> T {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if delegate.pinFailed { throw MCPTransportError.tlsPinMismatch }
            throw error
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw MCPOAuthError.discoveryFailed("HTTP error fetching metadata.")
        }
        let data = try await MCPHTTPHelpers.readBody(from: bytes, expectedContentLength: http.expectedContentLength, limitBytes: 1024 * 1024)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func postTokenRequest(
        endpoint: URL,
        form: [String: String],
        existingRefreshToken: String?,
        allowInsecureLANHTTP: Bool,
        serverIsLocal: Bool,
        pinnedFingerprint: String?,
        pinnedOrigin: URL?,
        sessionConfiguration: URLSessionConfiguration
    ) async throws -> MCPOAuthTokenSet {
        let verdict = await MCPURLPolicy.validate(
            endpoint,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            serverIsLocal: serverIsLocal
        )
        guard verdict.isAllowed else {
            throw MCPOAuthError.insecureEndpoint(verdict.reason)
        }
        let delegate = MCPURLSessionDelegate(
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: pinnedOrigin,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            enforceSameOriginRedirects: true,
            blockLocalNetworkTargets: !serverIsLocal
        )
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = formEncodedData(form)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if delegate.pinFailed { throw MCPTransportError.tlsPinMismatch }
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw MCPOAuthError.tokenExchangeFailed("Non-HTTP response.")
        }
        let data = try await MCPHTTPHelpers.readBody(from: bytes, expectedContentLength: http.expectedContentLength, limitBytes: 1024 * 1024)
        guard (200...299).contains(http.statusCode) else {
            if let errObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errCode = errObj["error"] as? String, !errCode.isEmpty {
                throw MCPOAuthError.serverError(code: errCode, description: errObj["error_description"] as? String)
            }
            let detail = String(decoding: data.prefix(200), as: UTF8.self)
            throw MCPOAuthError.tokenExchangeFailed("HTTP \(http.statusCode): \(detail)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              !accessToken.isEmpty else {
            throw MCPOAuthError.tokenExchangeFailed("Response missing access_token.")
        }
        let tokenType = (json["token_type"] as? String) ?? "Bearer"
        guard tokenType.caseInsensitiveCompare("Bearer") == .orderedSame else {
            throw MCPOAuthError.tokenExchangeFailed("Unsupported OAuth token_type '\(tokenType)'.")
        }
        let rawRefresh = json["refresh_token"] as? String
        let refresh = (rawRefresh?.isEmpty == false) ? rawRefresh : existingRefreshToken
        let expiresIn: Double?
        if let num = json["expires_in"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            let value = num.doubleValue
            expiresIn = (value.isFinite && value >= 0) ? value : nil
        } else {
            expiresIn = nil
        }
        let expiresAt = expiresIn.map { Date().addingTimeInterval($0) }
        let scope = json["scope"] as? String
        return MCPOAuthTokenSet(
            accessToken: accessToken,
            tokenType: tokenType,
            refreshToken: refresh,
            expiresAt: expiresAt,
            scope: scope
        )
    }

    private static func formEncodedData(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = fields.keys.sorted().compactMap { key -> String? in
            guard let value = fields[key],
                  let k = key.addingPercentEncoding(withAllowedCharacters: allowed),
                  let v = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
                return nil
            }
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
