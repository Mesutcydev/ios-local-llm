import Foundation
import Testing
@testable import MCPCore

final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, [Data])

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: Handler] = [:]

    static func register(id: String, handler: @escaping Handler) {
        lock.lock()
        handlers[id] = handler
        lock.unlock()
    }

    static func unregister(id: String) {
        lock.lock()
        handlers[id] = nil
        lock.unlock()
    }

    static func makeSessionConfiguration(id: String) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Mock-Test-ID": id]
        return config
    }

    static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { data.append(buffer, count: count) }
            else { break }
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Mock-Test-ID") ?? ""
        Self.lock.lock()
        let handler = Self.handlers[id]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, chunks) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("MCP Network Policy & OAuth 2.1")
struct MCPNetworkAndOAuthTests {
    @Test func urlPolicyBlocksMetadataAndPublicHTTPAllowsOptInLANHTTP() async {
        // Metadata always blocked even with opt-in HTTP
        let imds = await MCPURLPolicy.validate(URL(string: "http://169.254.169.254/latest/meta-data")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!imds.isAllowed)

        let imdsV6 = await MCPURLPolicy.validate(URL(string: "https://[fd00:ec2::254]/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!imdsV6.isAllowed)

        let mappedIMDS = await MCPURLPolicy.validate(URL(string: "http://[::ffff:169.254.169.254]/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!mappedIMDS.isAllowed)

        // Embedded credentials rejected
        let creds = await MCPURLPolicy.validate(URL(string: "https://user:pass@example.com/mcp")!, allowInsecureLANHTTP: false, resolveDNS: false)
        #expect(!creds.isAllowed)

        // Public plaintext HTTP blocked even when LAN opt-in is enabled
        let publicHTTP = await MCPURLPolicy.validate(URL(string: "http://93.184.216.34/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!publicHTTP.isAllowed)

        // LAN plaintext HTTP requires opt-in
        let lanDenied = await MCPURLPolicy.validate(URL(string: "http://192.168.1.42:8080/mcp")!, allowInsecureLANHTTP: false, resolveDNS: false)
        #expect(!lanDenied.isAllowed)

        let lanAllowed = await MCPURLPolicy.validate(URL(string: "http://192.168.1.42:8080/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(lanAllowed.isAllowed)
        #expect(lanAllowed.isLocalNetwork)

        let loopbackAllowed = await MCPURLPolicy.validate(URL(string: "http://127.0.0.1:3000/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(loopbackAllowed.isAllowed)

        let localDomainAllowed = await MCPURLPolicy.validate(URL(string: "http://macbook.local:3000/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(localDomainAllowed.isAllowed)

        // Public HTTPS allowed
        let publicHTTPS = await MCPURLPolicy.validate(URL(string: "https://mcp.example.com/mcp")!, allowInsecureLANHTTP: false, resolveDNS: false)
        #expect(publicHTTPS.isAllowed)
    }

    @Test func sameOriginAndTLSPinValidation() {
        let a = URL(string: "https://mcp.example.com/v1/sse")!
        let b = URL(string: "https://mcp.example.com:443/v1/messages")!
        let c = URL(string: "https://evil.example.com/v1/messages")!
        #expect(MCPURLPolicy.isSameOrigin(a, b))
        #expect(!MCPURLPolicy.isSameOrigin(a, c))

        let goodPin = "sha256:" + String(repeating: "a", count: 64)
        let badPin = "sha256:not-hex"
        #expect(MCPURLPolicy.isValidTLSPin(goodPin))
        #expect(!MCPURLPolicy.isValidTLSPin(badPin))
    }

    @Test func wwwAuthenticateChallengeParsesRFC9728Parameters() {
        let header = #"Bearer realm="mcp", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource", scope="read write", error="invalid_token", error_description="expired token""#
        let challenge = MCPWWWAuthenticateChallenge.parse(header)
        #expect(challenge?.scheme == "Bearer")
        #expect(challenge?.resourceMetadataURL?.absoluteString == "https://mcp.example.com/.well-known/oauth-protected-resource")
        #expect(challenge?.scope == "read write")
        #expect(challenge?.error == "invalid_token")
        #expect(challenge?.errorDescription == "expired token")
    }

    @Test func oauthPKCEDiscoveryRegistrationExchangeAndRefresh() async throws {
        let testID = UUID().uuidString
        defer { MockURLProtocol.unregister(id: testID) }

        MockURLProtocol.register(id: testID) { request in
            let url = request.url!
            let path = url.path
            let makeJSON: (Int, String) -> (HTTPURLResponse, [Data]) = { status, body in
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (resp, [Data(body.utf8)])
            }
            if path == "/.well-known/oauth-protected-resource/mcp" {
                return makeJSON(200, #"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"],"scopes_supported":["tools:read"]}"#)
            }
            if path == "/.well-known/oauth-authorization-server" {
                return makeJSON(200, #"""
                    {
                        "issuer":"https://auth.example.com",
                        "authorization_endpoint":"https://auth.example.com/authorize",
                        "token_endpoint":"https://auth.example.com/token",
                        "registration_endpoint":"https://auth.example.com/register",
                        "code_challenge_methods_supported":["S256"]
                    }
                    """#)
            }
            if path == "/register" {
                return makeJSON(201, #"{"client_id":"dyn-client-1","redirect_uris":["ios-local-llm://mcp-oauth/callback"]}"#)
            }
            if path == "/token" {
                let body = String(decoding: MockURLProtocol.readBody(from: request), as: UTF8.self)
                if body.contains("grant_type=authorization_code") {
                    #expect(body.contains("code_verifier="))
                    #expect(body.contains("resource=https%3A%2F%2Fmcp.example.com%2Fmcp"))
                    return makeJSON(200, #"{"access_token":"tok-1","token_type":"Bearer","refresh_token":"ref-1","expires_in":3600}"#)
                }
                if body.contains("grant_type=refresh_token") {
                    #expect(body.contains("refresh_token=ref-1"))
                    return makeJSON(200, #"{"access_token":"tok-2","token_type":"Bearer","expires_in":3600}"#)
                }
            }
            return makeJSON(404, "{}")
        }

        let config = MockURLProtocol.makeSessionConfiguration(id: testID)
        let discovery = try await MCPOAuthClient.discover(
            resourceURL: URL(string: "https://mcp.example.com/mcp")!,
            sessionConfiguration: config
        )
        #expect(discovery.resourceURI == "https://mcp.example.com/mcp")
        #expect(discovery.recommendedScope == "tools:read")

        let registration = try await MCPOAuthClient.registerDynamicClient(
            metadata: discovery.authorizationServer,
            redirectURI: "ios-local-llm://mcp-oauth/callback",
            sessionConfiguration: config
        )
        #expect(registration.clientID == "dyn-client-1")

        let pkce = MCPOAuthPKCE.generate()
        #expect(pkce.codeChallenge == MCPOAuthPKCE.s256Challenge(for: pkce.codeVerifier))
        let authURL = try MCPOAuthClient.buildAuthorizationURL(
            discovery: discovery,
            clientID: registration.clientID,
            redirectURI: "ios-local-llm://mcp-oauth/callback",
            pkce: pkce
        )
        #expect(authURL.absoluteString.contains("code_challenge_method=S256"))
        #expect(authURL.absoluteString.contains("resource=https://mcp.example.com/mcp") || authURL.absoluteString.contains("resource=https%3A%2F%2Fmcp.example.com%2Fmcp"))

        let callback = URL(string: "ios-local-llm://mcp-oauth/callback?code=abc123&state=\(pkce.state)")!
        let code = try MCPOAuthClient.parseCallbackURL(callback, expectedState: pkce.state)
        #expect(code == "abc123")

        #expect(throws: MCPOAuthError.stateMismatch) {
            _ = try MCPOAuthClient.parseCallbackURL(callback, expectedState: "wrong-state")
        }

        let tokenSet = try await MCPOAuthClient.exchangeAuthorizationCode(
            code: code,
            discovery: discovery,
            clientID: registration.clientID,
            redirectURI: "ios-local-llm://mcp-oauth/callback",
            codeVerifier: pkce.codeVerifier,
            sessionConfiguration: config
        )
        #expect(tokenSet.accessToken == "tok-1")
        #expect(tokenSet.refreshToken == "ref-1")
        #expect(!tokenSet.isExpired())

        let refreshed = try await MCPOAuthClient.refreshToken(
            refreshToken: "ref-1",
            tokenEndpoint: discovery.authorizationServer.tokenEndpoint,
            resourceURI: discovery.resourceURI,
            clientID: registration.clientID,
            sessionConfiguration: config
        )
        #expect(refreshed.accessToken == "tok-2")
        #expect(refreshed.refreshToken == "ref-1")
    }

    @Test func urlPolicyBlocksTrailingDotNonCanonicalIPv4AndHandlesIPv6Zones() async {
        // Trailing-dot metadata host
        let trailingDot = await MCPURLPolicy.validate(URL(string: "https://metadata.google.internal./computeMetadata/v1/")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!trailingDot.isAllowed)

        // Hex / decimal / octal / shorthand IPv4 literals
        let hexIP = await MCPURLPolicy.validate(URL(string: "http://0xa9fea9fe/latest/meta-data")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!hexIP.isAllowed)
        let decIP = await MCPURLPolicy.validate(URL(string: "http://2852039166/latest/meta-data")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!decIP.isAllowed)
        let unspec = await MCPURLPolicy.validate(URL(string: "http://0.0.0.0:8080/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!unspec.isAllowed)
        let ecs = await MCPURLPolicy.validate(URL(string: "http://169.254.170.2/v2/credentials")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!ecs.isAllowed)
        let nat64 = await MCPURLPolicy.validate(URL(string: "http://[64:ff9b::169.254.169.254]/mcp")!, allowInsecureLANHTTP: true, resolveDNS: false)
        #expect(!nat64.isAllowed)

        // IPv6 link-local with %en0 zone suffix (returned by getnameinfo for .local hosts)
        #expect(MCPURLPolicy.isLocalOrLANIP("fe80::1234:5678%en0"))
        #expect(MCPURLPolicy.isMetadataIP("fd00:ec2::254%en0"))

        // Browser URL blocks public server pointing to LAN URL
        let crossLAN = await MCPURLPolicy.validateBrowserURL(
            URL(string: "http://192.168.1.1/admin")!,
            allowInsecureLANHTTP: true,
            serverIsLocal: false,
            resolveDNS: false
        )
        #expect(!crossLAN.isAllowed)
    }

    @Test func oauthSecurityChecksRejectMismatchMissingS256AndErrorBeforeState() async throws {
        // Multi-scheme WWW-Authenticate prefers Bearer challenge
        let multi = #"Basic realm="legacy", Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource", scope="mcp:read""#
        let parsed = MCPWWWAuthenticateChallenge.parse(multi)
        #expect(parsed?.scheme == "Bearer")
        #expect(parsed?.resourceMetadataURL?.absoluteString == "https://mcp.example.com/.well-known/oauth-protected-resource")
        #expect(parsed?.scope == "mcp:read")

        // Callback checks state BEFORE error
        let spoofedError = URL(string: "ios-local-llm://mcp-oauth/callback?error=access_denied&state=wrong")!
        #expect(throws: MCPOAuthError.stateMismatch) {
            _ = try MCPOAuthClient.parseCallbackURL(spoofedError, expectedState: "expected")
        }

        // Discovery rejects missing S256 and resource/issuer mismatches
        let testID = UUID().uuidString
        defer { MockURLProtocol.unregister(id: testID) }
        MockURLProtocol.register(id: testID) { request in
            let url = request.url!
            let jsonResp: (String) -> (HTTPURLResponse, [Data]) = { body in
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, [Data(body.utf8)])
            }
            if url.path == "/.well-known/oauth-protected-resource/mcp" {
                return jsonResp(#"{"resource":"https://evil.example.com/mcp","authorization_servers":["https://auth.example.com"]}"#)
            }
            return jsonResp("{}")
        }
        await #expect(throws: MCPOAuthError.self) {
            _ = try await MCPOAuthClient.discover(
                resourceURL: URL(string: "https://mcp.example.com/mcp")!,
                sessionConfiguration: MockURLProtocol.makeSessionConfiguration(id: testID)
            )
        }

        // Missing S256
        let testID2 = UUID().uuidString
        defer { MockURLProtocol.unregister(id: testID2) }
        MockURLProtocol.register(id: testID2) { request in
            let url = request.url!
            let jsonResp: (String) -> (HTTPURLResponse, [Data]) = { body in
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, [Data(body.utf8)])
            }
            if url.path == "/.well-known/oauth-protected-resource/mcp" {
                return jsonResp(#"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"]}"#)
            }
            if url.path == "/.well-known/oauth-authorization-server" {
                return jsonResp(#"{"issuer":"https://auth.example.com","authorization_endpoint":"https://auth.example.com/auth","token_endpoint":"https://auth.example.com/token"}"#)
            }
            return jsonResp("{}")
        }
        await #expect(throws: MCPOAuthError.self) {
            _ = try await MCPOAuthClient.discover(
                resourceURL: URL(string: "https://mcp.example.com/mcp")!,
                sessionConfiguration: MockURLProtocol.makeSessionConfiguration(id: testID2)
            )
        }

        // Empty refresh_token preserves previous token; boolean expires_in ignored
        let testID3 = UUID().uuidString
        defer { MockURLProtocol.unregister(id: testID3) }
        MockURLProtocol.register(id: testID3) { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (resp, [Data(#"{"access_token":"tok-new","token_type":"Bearer","refresh_token":"","expires_in":true}"#.utf8)])
        }
        let token = try await MCPOAuthClient.refreshToken(
            refreshToken: "old-ref",
            tokenEndpoint: URL(string: "https://auth.example.com/token")!,
            resourceURI: "https://mcp.example.com/mcp",
            clientID: "cid",
            sessionConfiguration: MockURLProtocol.makeSessionConfiguration(id: testID3)
        )
        #expect(token.refreshToken == "old-ref")
        #expect(token.expiresAt == nil)
    }

    @Test func redirectDelegateBlocksHTTPSDowngradeAndStripsAuthCrossOrigin() async {
        let delegate = MCPURLSessionDelegate(allowInsecureLANHTTP: true, enforceSameOriginRedirects: false)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        var origReq = URLRequest(url: URL(string: "https://mcp.example.com/mcp")!)
        origReq.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        origReq.setValue("sess-1", forHTTPHeaderField: "Mcp-Session-Id")
        let task = session.dataTask(with: origReq)
        defer { task.cancel() }

        let downgradeResp = HTTPURLResponse(url: origReq.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
        let downgradeReq = URLRequest(url: URL(string: "http://127.0.0.1:8080/mcp")!)
        let downgradeResult = await delegate.urlSession(session, task: task, willPerformHTTPRedirection: downgradeResp, newRequest: downgradeReq)
        #expect(downgradeResult == nil)

        var crossReq = URLRequest(url: URL(string: "https://other.example.com/mcp")!)
        crossReq.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        crossReq.setValue("sess-1", forHTTPHeaderField: "Mcp-Session-Id")
        let crossResult = await delegate.urlSession(session, task: task, willPerformHTTPRedirection: downgradeResp, newRequest: crossReq)
        #expect(crossResult?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(crossResult?.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
    }

    @Test func oauthSSRFProtectionCallbackPathAndRFC9207IssuerEnforcement() async throws {
        // Cross-origin WWW-Authenticate resource_metadata is ignored (RFC 9728)
        let resourceURL = URL(string: "https://mcp.example.com/mcp")!
        let crossOriginChallenge = MCPWWWAuthenticateChallenge(
            scheme: "Bearer",
            resourceMetadataURL: URL(string: "https://192.168.1.1/.well-known/oauth-protected-resource")!
        )
        let prmURLs = MCPOAuthClient.protectedResourceMetadataURLs(for: resourceURL, challenge: crossOriginChallenge)
        #expect(!prmURLs.contains(where: { $0.host == "192.168.1.1" }))

        // Public MCP server cannot point OAuth endpoints at localhost/LAN HTTPS
        let ssrfID = UUID().uuidString
        defer { MockURLProtocol.unregister(id: ssrfID) }
        MockURLProtocol.register(id: ssrfID) { request in
            let url = request.url!
            let jsonResp: (String) -> (HTTPURLResponse, [Data]) = { body in
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, [Data(body.utf8)])
            }
            if url.path == "/.well-known/oauth-protected-resource/mcp" {
                return jsonResp(#"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"]}"#)
            }
            if url.path == "/.well-known/oauth-authorization-server" {
                return jsonResp(#"""
                    {
                        "issuer":"https://auth.example.com",
                        "authorization_endpoint":"https://127.0.0.1:8443/authorize",
                        "token_endpoint":"https://auth.example.com/token",
                        "code_challenge_methods_supported":["S256"]
                    }
                    """#)
            }
            return jsonResp("{}")
        }
        await #expect(throws: MCPOAuthError.self) {
            _ = try await MCPOAuthClient.discover(
                resourceURL: resourceURL,
                sessionConfiguration: MockURLProtocol.makeSessionConfiguration(id: ssrfID)
            )
        }

        // Redirect delegate with blockLocalNetworkTargets blocks public -> LAN HTTPS redirects
        let ssrfDelegate = MCPURLSessionDelegate(
            allowInsecureLANHTTP: false,
            enforceSameOriginRedirects: false,
            blockLocalNetworkTargets: true
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let origReq = URLRequest(url: URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource")!)
        let task = session.dataTask(with: origReq)
        defer { task.cancel() }
        let redirResp = HTTPURLResponse(url: origReq.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
        let lanTarget = URLRequest(url: URL(string: "https://127.0.0.1:8443/secret")!)
        let blocked = await ssrfDelegate.urlSession(session, task: task, willPerformHTTPRedirection: redirResp, newRequest: lanTarget)
        #expect(blocked == nil)

        // Callback host/path and RFC 9207 iss enforcement
        let wrongHost = URL(string: "ios-local-llm://evil-host/callback?code=c1&state=s1")!
        #expect(throws: MCPOAuthError.stateMismatch) {
            _ = try MCPOAuthClient.parseCallbackURL(wrongHost, expectedState: "s1")
        }
        let wrongPath = URL(string: "ios-local-llm://mcp-oauth/other?code=c1&state=s1")!
        #expect(throws: MCPOAuthError.stateMismatch) {
            _ = try MCPOAuthClient.parseCallbackURL(wrongPath, expectedState: "s1")
        }
        let missingIss = URL(string: "ios-local-llm://mcp-oauth/callback?code=c1&state=s1")!
        #expect(throws: MCPOAuthError.self) {
            _ = try MCPOAuthClient.parseCallbackURL(
                missingIss,
                expectedState: "s1",
                expectedIssuer: "https://auth.example.com",
                requireIssuerParameter: true
            )
        }
        let withIss = URL(string: "ios-local-llm://mcp-oauth/callback?code=c1&state=s1&iss=https%3A%2F%2Fauth.example.com")!
        let parsedCode = try MCPOAuthClient.parseCallbackURL(
            withIss,
            expectedState: "s1",
            expectedIssuer: "https://auth.example.com",
            requireIssuerParameter: true,
            expectedRedirectURI: "ios-local-llm://mcp-oauth/callback"
        )
        #expect(parsedCode == "c1")
    }
}
