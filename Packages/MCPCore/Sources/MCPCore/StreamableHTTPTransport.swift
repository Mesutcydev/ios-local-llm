import Foundation

/// MCP Streamable HTTP Transport (`2025-03-26` / `2025-06-18` / `2025-11-25`).
public actor StreamableHTTPTransport: MCPTransport {
    public let endpointURL: URL
    public let allowInsecureLANHTTP: Bool
    public let messages: AsyncThrowingStream<JSONRPCMessage, Error>

    private let continuation: AsyncThrowingStream<JSONRPCMessage, Error>.Continuation
    private let session: URLSession
    private let securityDelegate: MCPURLSessionDelegate
    private let authHeaderProvider: MCPAuthHeaderProvider
    private let onInboundUnauthorized: (@Sendable (MCPWWWAuthenticateChallenge?) async throws -> Bool)?
    private let requestTimeout: TimeInterval

    private var sessionID: String?
    private var protocolVersion: String?
    private var inboundLastEventID: String?
    private var serverRetryDelayMs: Int?
    private var currentStreamSawEvent = false
    private var inboundTask: Task<Void, Never>?
    private var closed = false
    private var inboundUnsupported = false

    private final class PostSSEResponseTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var ids = Set<JSONRPCID>()
        func record(_ newIDs: [JSONRPCID]) {
            guard !newIDs.isEmpty else { return }
            lock.withLock { ids.formUnion(newIDs) }
        }
        func snapshot() -> Set<JSONRPCID> {
            lock.withLock { ids }
        }
    }

    public init(
        endpointURL: URL,
        allowInsecureLANHTTP: Bool = false,
        pinnedFingerprint: String? = nil,
        requestTimeout: TimeInterval = 60,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        authHeaderProvider: @escaping MCPAuthHeaderProvider = { [:] },
        onInboundUnauthorized: (@Sendable (MCPWWWAuthenticateChallenge?) async throws -> Bool)? = nil
    ) {
        self.endpointURL = endpointURL
        self.allowInsecureLANHTTP = allowInsecureLANHTTP
        self.requestTimeout = requestTimeout
        self.authHeaderProvider = authHeaderProvider
        self.onInboundUnauthorized = onInboundUnauthorized

        let delegate = MCPURLSessionDelegate(
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: endpointURL,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            enforceSameOriginRedirects: true
        )
        self.securityDelegate = delegate
        self.session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)

        let (stream, continuation) = AsyncThrowingStream.makeStream(of: JSONRPCMessage.self)
        self.messages = stream
        self.continuation = continuation
    }

    deinit {
        inboundTask?.cancel()
        continuation.finish()
        session.invalidateAndCancel()
    }

    public func currentSessionID() async -> String? {
        sessionID
    }

    public func start() async throws {
        guard !closed else { throw MCPTransportError.disconnected }
        let verdict = await MCPURLPolicy.validate(endpointURL, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard verdict.isAllowed else {
            throw MCPTransportError.invalidURL(verdict.reason)
        }
    }

    public func updateProtocolVersion(_ version: String) async {
        protocolVersion = version
    }

    public func send(_ payload: Data) async throws {
        guard !closed else { throw MCPTransportError.disconnected }

        let hadSession = sessionID != nil
        let expectedResponseIDs: Set<JSONRPCID>
        if let outgoing = try? JSONRPCMessage.decodePayload(payload) {
            expectedResponseIDs = Set(outgoing.compactMap { msg in
                if case .request(let req) = msg { return req.id }
                return nil
            })
        } else {
            expectedResponseIDs = []
        }
        var request = URLRequest(url: endpointURL, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.httpBody = payload
        let authHeaders = try await authHeaderProvider()
        MCPHeaderValidation.applyCustomHeaders(authHeaders, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let sessionID {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let protocolVersion {
            request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        }

        let asyncBytes: URLSession.AsyncBytes
        let urlResponse: URLResponse
        do {
            (asyncBytes, urlResponse) = try await session.bytes(for: request)
        } catch {
            if securityDelegate.pinFailed {
                throw MCPTransportError.tlsPinMismatch
            }
            throw error
        }

        guard let http = urlResponse as? HTTPURLResponse else {
            throw MCPTransportError.unexpectedContentType("non-HTTP response")
        }
        if let newSessionID = MCPHTTPHelpers.headerValue("Mcp-Session-Id", in: http), !newSessionID.isEmpty {
            sessionID = newSessionID
        }

        switch http.statusCode {
        case 202, 204:
            return
        case 200:
            let contentType = MCPHTTPHelpers.contentTypeBase(in: http)
            if contentType.contains("text/event-stream") {
                let responseTracker = PostSSEResponseTracker()
                try await MCPHTTPHelpers.consumeSSEStream(
                    from: asyncBytes,
                    onMetadata: nil,
                    onEvent: { [weak self] event in
                        guard let self else { return }
                        let deliveredIDs = await self.handlePostSSEEvent(event)
                        responseTracker.record(deliveredIDs)
                    }
                )
                if !expectedResponseIDs.isEmpty {
                    let received = responseTracker.snapshot()
                    if !expectedResponseIDs.isSubset(of: received) {
                        throw MCPTransportError.disconnected
                    }
                }
            } else if contentType.contains("application/json") || contentType.isEmpty {
                let data = try await MCPHTTPHelpers.readBody(
                    from: asyncBytes,
                    expectedContentLength: http.expectedContentLength
                )
                guard !data.isEmpty else { return }
                let decoded = try JSONRPCMessage.decodePayload(data)
                for message in decoded {
                    continuation.yield(message)
                }
            } else {
                throw MCPTransportError.unexpectedContentType(contentType)
            }
        default:
            let body = (try? await MCPHTTPHelpers.readBody(from: asyncBytes, expectedContentLength: http.expectedContentLength, limitBytes: 16 * 1024)) ?? Data()
            let mapped = MCPHTTPHelpers.mapStatusError(
                http,
                body: body,
                hasSession: hadSession
            )
            if case .sessionExpired = mapped {
                sessionID = nil
            }
            throw mapped
        }
    }

    public func startInboundStreamIfSupported() async {
        guard !closed, !inboundUnsupported, inboundTask == nil else { return }
        inboundTask = Task { [weak self] in
            await self?.runInboundSSELoop()
        }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        inboundTask?.cancel()
        inboundTask = nil
        continuation.finish()

        if let activeSessionID = sessionID {
            sessionID = nil
            var deleteReq = URLRequest(url: endpointURL, timeoutInterval: 2)
            deleteReq.httpMethod = "DELETE"
            if let authHeaders = try? await authHeaderProvider() {
                MCPHeaderValidation.applyCustomHeaders(authHeaders, to: &deleteReq)
            }
            deleteReq.setValue(activeSessionID, forHTTPHeaderField: "Mcp-Session-Id")
            if let protocolVersion {
                deleteReq.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
            }
            if let (bytes, _) = try? await session.bytes(for: deleteReq) {
                _ = try? await MCPHTTPHelpers.readBody(from: bytes, limitBytes: 16 * 1024)
            }
        }

        session.invalidateAndCancel()
    }

    // MARK: - Private SSE helpers

    private func updateInboundStreamMetadata(id: String?, retry: Int?) {
        if let id {
            inboundLastEventID = id.isEmpty ? nil : id
        }
        if let retry {
            serverRetryDelayMs = max(500, min(retry, 60_000))
        }
    }

    private func handleInboundSSEEvent(_ event: SSEEvent) {
        if !event.data.isEmpty {
            currentStreamSawEvent = true
        }
        if let id = event.id {
            inboundLastEventID = id.isEmpty ? nil : id
        }
        if let retry = event.retry {
            serverRetryDelayMs = max(500, min(retry, 60_000))
        }
        _ = yieldSSEPayload(event)
    }

    private func handlePostSSEEvent(_ event: SSEEvent) -> [JSONRPCID] {
        // POST SSE streams have independent event IDs and must not overwrite GET Last-Event-ID.
        yieldSSEPayload(event)
    }

    private func yieldSSEPayload(_ event: SSEEvent) -> [JSONRPCID] {
        guard !event.data.isEmpty,
              event.event == "message" || event.event.isEmpty else {
            return []
        }
        let data = Data(event.data.utf8)
        guard let decoded = try? JSONRPCMessage.decodePayload(data) else {
            return []
        }
        var responseIDs: [JSONRPCID] = []
        for message in decoded {
            if case .response(let resp) = message, let id = resp.id {
                responseIDs.append(id)
            }
            continuation.yield(message)
        }
        return responseIDs
    }

    private func runInboundSSELoop() async {
        defer { inboundTask = nil }
        var backoffSeconds: Double = 1.0
        var retriedAuthOn401 = false
        while !closed && !Task.isCancelled && !inboundUnsupported {
            do {
                let hadSession = sessionID != nil
                var request = URLRequest(url: endpointURL, timeoutInterval: 86_400)
                request.httpMethod = "GET"
                let authHeaders = try await authHeaderProvider()
                MCPHeaderValidation.applyCustomHeaders(authHeaders, to: &request)
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                if let sessionID {
                    request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
                }
                if let protocolVersion {
                    request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
                }
                if let inboundLastEventID {
                    request.setValue(inboundLastEventID, forHTTPHeaderField: "Last-Event-ID")
                }

                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else {
                    break
                }
                if http.statusCode == 405 || http.statusCode == 501 {
                    inboundUnsupported = true
                    break
                }
                if http.statusCode == 404 {
                    if hadSession {
                        sessionID = nil
                        continuation.finish(throwing: MCPTransportError.sessionExpired)
                    } else {
                        inboundUnsupported = true
                    }
                    break
                }
                if http.statusCode == 401 {
                    let header = MCPHTTPHelpers.headerValue("WWW-Authenticate", in: http)
                    let challenge = header.flatMap(MCPWWWAuthenticateChallenge.parse)
                    if !retriedAuthOn401,
                       let onInboundUnauthorized,
                       (try? await onInboundUnauthorized(challenge)) == true {
                        retriedAuthOn401 = true
                        continue
                    }
                    break
                }
                guard http.statusCode == 200 else {
                    try await Task.sleep(for: .seconds(backoffSeconds))
                    backoffSeconds = min(backoffSeconds * 2, 30)
                    continue
                }
                retriedAuthOn401 = false
                let contentType = MCPHTTPHelpers.contentTypeBase(in: http)
                guard contentType.contains("text/event-stream") else {
                    inboundUnsupported = true
                    break
                }
                currentStreamSawEvent = false
                try await MCPHTTPHelpers.consumeSSEStream(
                    from: bytes,
                    onMetadata: { [weak self] id, retry in
                        await self?.updateInboundStreamMetadata(id: id, retry: retry)
                    },
                    onEvent: { [weak self] event in
                        guard let self else { return }
                        await self.handleInboundSSEEvent(event)
                    }
                )
                if closed || Task.isCancelled { break }
                if currentStreamSawEvent {
                    backoffSeconds = 1.0
                } else {
                    backoffSeconds = min(backoffSeconds * 2, 30)
                }
                let delaySeconds = max(Double(serverRetryDelayMs ?? 1_000) / 1000.0, backoffSeconds)
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                if closed || Task.isCancelled || securityDelegate.pinFailed {
                    break
                }
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(backoffSeconds * 2, 30)
            }
        }
    }
}
