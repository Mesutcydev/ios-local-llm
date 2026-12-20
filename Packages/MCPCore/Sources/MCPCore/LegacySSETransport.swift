import Foundation

/// Legacy MCP HTTP+SSE Transport (`2024-11-05`).
/// Connects to `endpointURL` with `GET Accept: text/event-stream`, waits for
/// `event: endpoint` (same-origin checked), and POSTs JSON-RPC messages there.
public actor LegacySSETransport: MCPTransport {
    public let baseURL: URL
    public let allowInsecureLANHTTP: Bool
    public let messages: AsyncThrowingStream<JSONRPCMessage, Error>

    private let continuation: AsyncThrowingStream<JSONRPCMessage, Error>.Continuation
    private let session: URLSession
    private let securityDelegate: MCPURLSessionDelegate
    private let authHeaderProvider: MCPAuthHeaderProvider
    private let connectTimeout: TimeInterval
    private let requestTimeout: TimeInterval

    private var postEndpointURL: URL?
    private var sseTask: Task<Void, Never>?
    private var endpointWaiters: [UUID: CheckedContinuation<URL, Error>] = [:]
    private var startupError: Error?
    private var closed = false

    public init(
        baseURL: URL,
        allowInsecureLANHTTP: Bool = false,
        pinnedFingerprint: String? = nil,
        connectTimeout: TimeInterval = 15,
        requestTimeout: TimeInterval = 60,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        authHeaderProvider: @escaping MCPAuthHeaderProvider = { [:] }
    ) {
        self.baseURL = baseURL
        self.allowInsecureLANHTTP = allowInsecureLANHTTP
        self.connectTimeout = connectTimeout
        self.requestTimeout = requestTimeout
        self.authHeaderProvider = authHeaderProvider

        let delegate = MCPURLSessionDelegate(
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: baseURL,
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
        sseTask?.cancel()
        continuation.finish()
        session.invalidateAndCancel()
    }

    public func currentSessionID() async -> String? {
        nil
    }

    public func updateProtocolVersion(_ version: String) async {
        // Legacy HTTP+SSE negotiates version solely via JSON-RPC `initialize`.
    }

    public func startInboundStreamIfSupported() async {
        // Inbound stream is already open from `start()`.
    }

    public func start() async throws {
        guard !closed else { throw MCPTransportError.disconnected }
        let verdict = await MCPURLPolicy.validate(baseURL, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard verdict.isAllowed else {
            throw MCPTransportError.invalidURL(verdict.reason)
        }
        guard sseTask == nil else { return }

        sseTask = Task { [weak self] in
            await self?.runSSELoop()
        }

        do {
            _ = try await waitForEndpoint(timeout: connectTimeout)
        } catch {
            await close()
            throw error
        }
    }

    public func send(_ payload: Data) async throws {
        guard !closed else { throw MCPTransportError.disconnected }
        guard let target = postEndpointURL else {
            throw MCPTransportError.endpointMissing
        }
        var request = URLRequest(url: target, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.httpBody = payload
        let authHeaders = try await authHeaderProvider()
        MCPHeaderValidation.applyCustomHeaders(authHeaders, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let asyncBytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (asyncBytes, response) = try await session.bytes(for: request)
        } catch {
            if securityDelegate.pinFailed {
                throw MCPTransportError.tlsPinMismatch
            }
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw MCPTransportError.unexpectedContentType("non-HTTP response")
        }
        switch http.statusCode {
        case 200...204:
            // Some legacy servers also echo a JSON-RPC reply inline.
            if MCPHTTPHelpers.contentTypeBase(in: http).contains("application/json") {
                let data = try await MCPHTTPHelpers.readBody(
                    from: asyncBytes,
                    expectedContentLength: http.expectedContentLength
                )
                if !data.isEmpty, let decoded = try? JSONRPCMessage.decodePayload(data) {
                    for message in decoded {
                        continuation.yield(message)
                    }
                }
            }
        default:
            let body = (try? await MCPHTTPHelpers.readBody(from: asyncBytes, expectedContentLength: http.expectedContentLength, limitBytes: 16 * 1024)) ?? Data()
            throw MCPHTTPHelpers.mapStatusError(http, body: body, hasSession: false)
        }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        sseTask?.cancel()
        sseTask = nil
        failWaiters(with: MCPTransportError.disconnected)
        continuation.finish()
        session.invalidateAndCancel()
    }

    // MARK: - Private SSE Loop

    private func runSSELoop() async {
        do {
            var request = URLRequest(url: baseURL, timeoutInterval: 86_400)
            request.httpMethod = "GET"
            let authHeaders = try await authHeaderProvider()
            MCPHeaderValidation.applyCustomHeaders(authHeaders, to: &request)
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                let err = MCPTransportError.unexpectedContentType("non-HTTP response")
                startupError = err
                failWaiters(with: err)
                continuation.finish(throwing: err)
                return
            }
            guard http.statusCode == 200 else {
                let body = (try? await MCPHTTPHelpers.readBody(from: bytes, expectedContentLength: http.expectedContentLength, limitBytes: 16 * 1024)) ?? Data()
                let err = MCPHTTPHelpers.mapStatusError(http, body: body, hasSession: false)
                startupError = err
                failWaiters(with: err)
                continuation.finish(throwing: err)
                return
            }
            let contentType = MCPHTTPHelpers.contentTypeBase(in: http)
            guard contentType.contains("text/event-stream") else {
                let err = MCPTransportError.unexpectedContentType(contentType)
                startupError = err
                failWaiters(with: err)
                continuation.finish(throwing: err)
                return
            }

            try await MCPHTTPHelpers.consumeSSEStream(from: bytes) { [weak self] event in
                guard let self else { return }
                await self.handleEvent(event)
            }

            if !closed {
                failWaiters(with: MCPTransportError.endpointMissing)
                continuation.finish()
            }
        } catch {
            if closed || Task.isCancelled { return }
            let mapped: Error = securityDelegate.pinFailed ? MCPTransportError.tlsPinMismatch : error
            startupError = mapped
            failWaiters(with: mapped)
            continuation.finish(throwing: mapped)
        }
    }

    private func handleEvent(_ event: SSEEvent) {
        if event.event == "endpoint" {
            let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL else {
                let err = MCPTransportError.invalidURL("Invalid legacy SSE endpoint URI.")
                startupError = err
                failWaiters(with: err)
                sseTask?.cancel()
                return
            }
            guard MCPURLPolicy.isSameOrigin(baseURL, resolved),
                  MCPURLPolicy.validateSync(resolved, allowInsecureLANHTTP: allowInsecureLANHTTP).isAllowed else {
                let err = MCPTransportError.crossOriginEndpoint(resolved.host ?? resolved.absoluteString)
                startupError = err
                failWaiters(with: err)
                sseTask?.cancel()
                return
            }
            postEndpointURL = resolved
            let waiters = endpointWaiters.values
            endpointWaiters.removeAll()
            for waiter in waiters {
                waiter.resume(returning: resolved)
            }
            return
        }

        guard event.event == "message" || event.event.isEmpty, !event.data.isEmpty else {
            return
        }
        guard let decoded = try? JSONRPCMessage.decodePayload(Data(event.data.utf8)) else {
            return
        }
        for message in decoded {
            continuation.yield(message)
        }
    }

    private func waitForEndpoint(timeout: TimeInterval) async throws -> URL {
        if let postEndpointURL { return postEndpointURL }
        if let startupError { throw startupError }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let postEndpointURL {
                    continuation.resume(returning: postEndpointURL)
                    return
                }
                if let startupError {
                    continuation.resume(throwing: startupError)
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                endpointWaiters[waiterID] = continuation
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    await self?.timeoutEndpointWaiter(id: waiterID)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelEndpointWaiter(id: waiterID)
            }
        }
    }

    private func timeoutEndpointWaiter(id: UUID) {
        guard postEndpointURL == nil, let waiter = endpointWaiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: MCPTransportError.endpointMissing)
    }

    private func cancelEndpointWaiter(id: UUID) {
        if let waiter = endpointWaiters.removeValue(forKey: id) {
            waiter.resume(throwing: CancellationError())
        }
    }

    private func failWaiters(with error: Error) {
        let waiters = endpointWaiters.values
        endpointWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }
}
