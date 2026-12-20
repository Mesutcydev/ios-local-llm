import Foundation

// MARK: - MCP Client Delegate

public protocol MCPClientDelegate: AnyObject, Sendable {
    func mcpListRoots() async -> [MCPRoot]
    func mcpHandleSampling(_ params: MCPSamplingCreateMessageParams) async throws -> MCPSamplingCreateMessageResult
    func mcpHandleElicitation(_ params: MCPElicitationCreateParams) async throws -> MCPElicitationResult
    func mcpDidReceiveNotification(method: String, params: MCPJSONValue?) async
    func mcpRefreshAuthorization(challenge: MCPWWWAuthenticateChallenge?) async throws -> Bool
}

public extension MCPClientDelegate {
    func mcpListRoots() async -> [MCPRoot] { [] }
    func mcpHandleSampling(_ params: MCPSamplingCreateMessageParams) async throws -> MCPSamplingCreateMessageResult {
        throw JSONRPCError(code: JSONRPCErrorCode.userRejected, message: "Sampling is not enabled.")
    }
    func mcpHandleElicitation(_ params: MCPElicitationCreateParams) async throws -> MCPElicitationResult {
        throw JSONRPCError(code: JSONRPCErrorCode.userRejected, message: "Elicitation is not enabled.")
    }
    func mcpDidReceiveNotification(method: String, params: MCPJSONValue?) async {}
    func mcpRefreshAuthorization(challenge: MCPWWWAuthenticateChallenge?) async throws -> Bool { false }
}

public enum MCPClientError: Error, LocalizedError, Equatable, Sendable {
    case notConnected
    case unsupportedProtocolVersion(String)
    case invalidResponse(String)
    case paginationLimitExceeded

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "MCP client is not connected."
        case .unsupportedProtocolVersion(let version):
            return "Server negotiated unsupported MCP protocol version '\(version)'."
        case .invalidResponse(let detail):
            return "Invalid MCP response: \(detail)"
        case .paginationLimitExceeded:
            return "MCP server returned too many pages."
        }
    }
}

public struct MCPClientConfiguration: Sendable {
    public let endpointURL: URL
    public let transportMode: MCPTransportMode
    public let allowInsecureLANHTTP: Bool
    public let pinnedFingerprint: String?
    public let clientInfo: MCPImplementation
    public let capabilities: MCPClientCapabilities
    public let requestTimeout: TimeInterval
    public let maxPages: Int
    public let maxPaginatedItems: Int

    public init(
        endpointURL: URL,
        transportMode: MCPTransportMode = .auto,
        allowInsecureLANHTTP: Bool = false,
        pinnedFingerprint: String? = nil,
        clientInfo: MCPImplementation = MCPImplementation(name: "MCPCoreClient", title: "MCP Client", version: "1.0.0"),
        capabilities: MCPClientCapabilities = MCPClientCapabilities(),
        requestTimeout: TimeInterval = 60,
        maxPages: Int = 20,
        maxPaginatedItems: Int = 1_000
    ) {
        self.endpointURL = endpointURL
        self.transportMode = transportMode
        self.allowInsecureLANHTTP = allowInsecureLANHTTP
        self.pinnedFingerprint = pinnedFingerprint
        self.clientInfo = clientInfo
        self.capabilities = capabilities
        self.requestTimeout = requestTimeout
        self.maxPages = maxPages
        self.maxPaginatedItems = maxPaginatedItems
    }
}

// MARK: - MCP Client Actor

public actor MCPClient {
    public let configuration: MCPClientConfiguration
    public private(set) var serverInfo: MCPImplementation?
    public private(set) var serverCapabilities: MCPServerCapabilities?
    public private(set) var negotiatedProtocolVersion: String?
    public private(set) var serverInstructions: String?
    public private(set) var activeTransportKind: MCPTransportMode = .streamableHTTP

    private let authHeaderProvider: MCPAuthHeaderProvider
    private let sessionConfiguration: URLSessionConfiguration
    private let customTransportFactory: (@Sendable (MCPTransportMode) -> any MCPTransport)?
    private weak var delegate: (any MCPClientDelegate)?

    private struct PendingRequest {
        let continuation: CheckedContinuation<JSONRPCResponse, Error>
        var sendTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private final class AttemptIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: JSONRPCID
        init(_ initial: JSONRPCID) { self.current = initial }
        func set(_ id: JSONRPCID) { lock.withLock { current = id } }
        func get() -> JSONRPCID { lock.withLock { current } }
    }

    private var transport: (any MCPTransport)?
    private var readerTask: Task<Void, Never>?
    private var nextRequestID: Int64 = 1
    private var pendingRequests: [JSONRPCID: PendingRequest] = [:]
    private var progressHandlers: [MCPProgressToken: @Sendable (MCPProgressNotification) -> Void] = [:]
    private var serverRequestTasks: [JSONRPCID: Task<Void, Never>] = [:]
    private var notificationTasks: [UUID: Task<Void, Never>] = [:]
    private var connectTask: Task<MCPInitializeResult, Error>?
    private var reconnectTask: Task<Void, Error>?
    private var authRefreshTask: Task<Bool, Error>?
    private var isConnected = false

    public init(
        configuration: MCPClientConfiguration,
        delegate: (any MCPClientDelegate)? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        authHeaderProvider: @escaping MCPAuthHeaderProvider = { [:] },
        customTransportFactory: (@Sendable (MCPTransportMode) -> any MCPTransport)? = nil
    ) {
        self.configuration = configuration
        self.delegate = delegate
        self.sessionConfiguration = sessionConfiguration
        self.authHeaderProvider = authHeaderProvider
        self.customTransportFactory = customTransportFactory
    }

    public func setDelegate(_ delegate: (any MCPClientDelegate)?) {
        self.delegate = delegate
    }

    // MARK: - Lifecycle

    @discardableResult
    public func connect() async throws -> MCPInitializeResult {
        if isConnected, let serverInfo, let serverCapabilities, let negotiatedProtocolVersion {
            return MCPInitializeResult(
                protocolVersion: negotiatedProtocolVersion,
                capabilities: serverCapabilities,
                serverInfo: serverInfo,
                instructions: serverInstructions
            )
        }
        if let existing = connectTask {
            return try await existing.value
        }

        let task = Task<MCPInitializeResult, Error> { [self] in
            try await self.performConnect()
        }
        connectTask = task
        defer { connectTask = nil }
        return try await task.value
    }

    private func performConnect() async throws -> MCPInitializeResult {
        let candidates: [MCPTransportMode]
        switch configuration.transportMode {
        case .auto: candidates = [.streamableHTTP, .legacySSE]
        case .streamableHTTP: candidates = [.streamableHTTP]
        case .legacySSE: candidates = [.legacySSE]
        }

        var lastError: Error?
        for (index, mode) in candidates.enumerated() {
            do {
                let result = try await connectUsing(mode: mode)
                return result
            } catch let error as MCPTransportError {
                lastError = error
                let canFallback = (mode == .streamableHTTP && index + 1 < candidates.count)
                if canFallback {
                    switch error {
                    case .methodNotAllowed, .notFound, .unexpectedContentType:
                        await disconnect(clearProgressHandlers: false)
                        continue
                    case .httpStatus(let code, _) where code == 400 || code == 415 || code == 501:
                        await disconnect(clearProgressHandlers: false)
                        continue
                    default:
                        await disconnect()
                        throw error
                    }
                }
                await disconnect()
                throw error
            } catch {
                await disconnect()
                throw error
            }
        }
        throw lastError ?? MCPClientError.notConnected
    }

    public func disconnect() async {
        await disconnect(clearProgressHandlers: true)
    }

    private func disconnect(clearProgressHandlers: Bool) async {
        isConnected = false
        readerTask?.cancel()
        readerTask = nil
        for (_, task) in serverRequestTasks { task.cancel() }
        serverRequestTasks.removeAll()
        for (_, task) in notificationTasks { task.cancel() }
        notificationTasks.removeAll()

        let active = transport
        transport = nil
        failAllPending(with: MCPTransportError.disconnected)
        if clearProgressHandlers {
            progressHandlers.removeAll()
            serverInfo = nil
            serverCapabilities = nil
            negotiatedProtocolVersion = nil
            serverInstructions = nil
        }
        if let active {
            await active.close()
        }
    }

    // MARK: - Standard MCP Methods

    public func ping() async throws {
        let _: MCPJSONValue = try await request(method: "ping", params: nil)
    }

    public func listTools() async throws -> [MCPTool] {
        try await paginate { cursor in
            let params: MCPJSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let result: MCPListToolsResult = try await self.request(method: "tools/list", params: params)
            return (result.tools, result.nextCursor)
        }
    }

    public func callTool(
        name: String,
        arguments: MCPJSONValue = .object([:]),
        onProgress: (@Sendable (MCPProgressNotification) -> Void)? = nil
    ) async throws -> MCPCallToolResult {
        let initialID = allocateID()
        let attemptBox = AttemptIDBox(initialID)
        let activeTokens = NSLockedTokenSet()
        defer {
            for token in activeTokens.drain() {
                progressHandlers[token] = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await self.executeToolCall(
                name: name,
                arguments: arguments,
                attemptID: initialID,
                attemptBox: attemptBox,
                onProgress: onProgress,
                activeTokens: activeTokens,
                allowRetry: true
            )
        } onCancel: {
            let currentID = attemptBox.get()
            Task { [weak self] in
                await self?.sendCancellation(for: currentID, reason: "Cancelled by user")
            }
        }
    }

    private final class NSLockedTokenSet: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [MCPProgressToken] = []
        func add(_ token: MCPProgressToken) { lock.withLock { tokens.append(token) } }
        func drain() -> [MCPProgressToken] {
            lock.withLock {
                defer { tokens.removeAll() }
                return tokens
            }
        }
    }

    private func executeToolCall(
        name: String,
        arguments: MCPJSONValue,
        attemptID: JSONRPCID,
        attemptBox: AttemptIDBox,
        onProgress: (@Sendable (MCPProgressNotification) -> Void)?,
        activeTokens: NSLockedTokenSet,
        allowRetry: Bool
    ) async throws -> MCPCallToolResult {
        attemptBox.set(attemptID)
        let token = onProgress.map { _ in attemptID.asProgressToken }
        let meta: [String: MCPJSONValue]? = token.map { ["progressToken": progressTokenJSON($0)] }
        let params = MCPCallToolParams(name: name, arguments: arguments, meta: meta)
        if let token, let onProgress {
            activeTokens.add(token)
            progressHandlers[token] = onProgress
        }
        guard isConnected || reconnectTask != nil else {
            throw MCPClientError.notConnected
        }
        if let reconnectTask {
            try await reconnectTask.value
        }
        guard isConnected, let activeTransport = transport else {
            throw MCPClientError.notConnected
        }
        do {
            return try await sendRawRequest(
                id: attemptID,
                method: "tools/call",
                params: try MCPJSONValue.encodeValue(params),
                transport: activeTransport
            )
        } catch MCPTransportError.sessionExpired where allowRetry {
            try await coalesceReconnect()
            return try await executeToolCall(
                name: name,
                arguments: arguments,
                attemptID: allocateID(),
                attemptBox: attemptBox,
                onProgress: onProgress,
                activeTokens: activeTokens,
                allowRetry: false
            )
        } catch MCPTransportError.unauthorized(let challenge) where allowRetry {
            if try await coalesceAuthRefresh(challenge: challenge) {
                return try await executeToolCall(
                    name: name,
                    arguments: arguments,
                    attemptID: allocateID(),
                    attemptBox: attemptBox,
                    onProgress: onProgress,
                    activeTokens: activeTokens,
                    allowRetry: false
                )
            }
            throw MCPTransportError.unauthorized(challenge)
        }
    }

    public func listResources() async throws -> [MCPResource] {
        try await paginate { cursor in
            let params: MCPJSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let result: MCPListResourcesResult = try await self.request(method: "resources/list", params: params)
            return (result.resources, result.nextCursor)
        }
    }

    public func listResourceTemplates() async throws -> [MCPResourceTemplate] {
        try await paginate { cursor in
            let params: MCPJSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let result: MCPListResourceTemplatesResult = try await self.request(method: "resources/templates/list", params: params)
            return (result.resourceTemplates, result.nextCursor)
        }
    }

    public func readResource(uri: String) async throws -> MCPReadResourceResult {
        try await request(method: "resources/read", params: .object(["uri": .string(uri)]))
    }

    public func subscribeResource(uri: String) async throws {
        let _: MCPJSONValue = try await request(method: "resources/subscribe", params: .object(["uri": .string(uri)]))
    }

    public func unsubscribeResource(uri: String) async throws {
        let _: MCPJSONValue = try await request(method: "resources/unsubscribe", params: .object(["uri": .string(uri)]))
    }

    public func listPrompts() async throws -> [MCPPrompt] {
        try await paginate { cursor in
            let params: MCPJSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let result: MCPListPromptsResult = try await self.request(method: "prompts/list", params: params)
            return (result.prompts, result.nextCursor)
        }
    }

    public func getPrompt(name: String, arguments: [String: String] = [:]) async throws -> MCPGetPromptResult {
        var payload: [String: MCPJSONValue] = ["name": .string(name)]
        if !arguments.isEmpty {
            payload["arguments"] = .object(arguments.mapValues { .string($0) })
        }
        return try await request(method: "prompts/get", params: .object(payload))
    }

    public func complete(
        ref: MCPCompletionReference,
        argument: MCPCompletionArgument,
        context: MCPCompletionContext? = nil
    ) async throws -> MCPCompletionResult {
        var payload: [String: MCPJSONValue] = [
            "ref": try MCPJSONValue.encodeValue(ref),
            "argument": try MCPJSONValue.encodeValue(argument)
        ]
        if let context, !context.arguments.isEmpty {
            payload["context"] = try MCPJSONValue.encodeValue(context)
        }
        return try await request(method: "completion/complete", params: .object(payload))
    }

    public func setLoggingLevel(_ level: MCPLogLevel) async throws {
        let _: MCPJSONValue = try await request(
            method: "logging/setLevel",
            params: .object(["level": .string(level.rawValue)])
        )
    }

    // MARK: - Internal connection & transport plumbing

    private func connectUsing(mode: MCPTransportMode) async throws -> MCPInitializeResult {
        let newTransport: any MCPTransport
        if let customTransportFactory {
            newTransport = customTransportFactory(mode)
        } else {
            switch mode {
            case .streamableHTTP, .auto:
                newTransport = StreamableHTTPTransport(
                    endpointURL: configuration.endpointURL,
                    allowInsecureLANHTTP: configuration.allowInsecureLANHTTP,
                    pinnedFingerprint: configuration.pinnedFingerprint,
                    requestTimeout: configuration.requestTimeout,
                    sessionConfiguration: sessionConfiguration,
                    authHeaderProvider: authHeaderProvider
                )
            case .legacySSE:
                newTransport = LegacySSETransport(
                    baseURL: configuration.endpointURL,
                    allowInsecureLANHTTP: configuration.allowInsecureLANHTTP,
                    pinnedFingerprint: configuration.pinnedFingerprint,
                    requestTimeout: configuration.requestTimeout,
                    sessionConfiguration: sessionConfiguration,
                    authHeaderProvider: authHeaderProvider
                )
            }
        }

        transport = newTransport
        activeTransportKind = mode
        startReader(for: newTransport)
        try await newTransport.start()

        let initParams = MCPInitializeParams(
            protocolVersion: MCPProtocolVersion.latest,
            capabilities: configuration.capabilities,
            clientInfo: configuration.clientInfo
        )
        let initResult: MCPInitializeResult = try await sendRawRequest(
            id: allocateID(),
            method: "initialize",
            params: try MCPJSONValue.encodeValue(initParams),
            transport: newTransport
        )
        guard MCPProtocolVersion.isSupported(initResult.protocolVersion) else {
            throw MCPClientError.unsupportedProtocolVersion(initResult.protocolVersion)
        }

        await newTransport.updateProtocolVersion(initResult.protocolVersion)
        serverInfo = initResult.serverInfo
        serverCapabilities = initResult.capabilities
        negotiatedProtocolVersion = initResult.protocolVersion
        serverInstructions = initResult.instructions
        isConnected = true

        try await sendNotification(method: "notifications/initialized", params: nil, transport: newTransport)
        await newTransport.startInboundStreamIfSupported()
        return initResult
    }

    private func startReader(for activeTransport: any MCPTransport) {
        readerTask?.cancel()
        readerTask = Task { [weak self] in
            do {
                for try await message in activeTransport.messages {
                    guard let self else { break }
                    await self.handleInbound(message)
                }
                if !Task.isCancelled {
                    await self?.handleTransportEOF(with: MCPTransportError.disconnected)
                }
            } catch {
                if !Task.isCancelled {
                    await self?.handleTransportEOF(with: error)
                }
            }
        }
    }

    private func handleTransportEOF(with error: Error) {
        isConnected = false
        failAllPending(with: error)
    }

    private func allocateID() -> JSONRPCID {
        let current = nextRequestID
        nextRequestID &+= 1
        return .int(current)
    }

    private func paginate<Item: Sendable>(
        _ fetchPage: (String?) async throws -> ([Item], String?)
    ) async throws -> [Item] {
        var collected: [Item] = []
        var cursor: String?
        var seenCursors = Set<String>()

        for _ in 0..<configuration.maxPages {
            let (items, nextCursor) = try await fetchPage(cursor)
            collected.append(contentsOf: items)
            if collected.count >= configuration.maxPaginatedItems {
                return Array(collected.prefix(configuration.maxPaginatedItems))
            }
            guard let nextCursor, !nextCursor.isEmpty else {
                return collected
            }
            if seenCursors.contains(nextCursor) {
                throw MCPClientError.paginationLimitExceeded
            }
            seenCursors.insert(nextCursor)
            cursor = nextCursor
        }
        throw MCPClientError.paginationLimitExceeded
    }

    private func coalesceReconnect() async throws {
        if let existing = reconnectTask {
            try await existing.value
            return
        }
        let task = Task<Void, Error> { [self] in
            await self.disconnect(clearProgressHandlers: false)
            _ = try await self.performConnect()
        }
        reconnectTask = task
        defer { reconnectTask = nil }
        try await task.value
    }

    private func coalesceAuthRefresh(challenge: MCPWWWAuthenticateChallenge?) async throws -> Bool {
        guard let delegate else { return false }
        if let existing = authRefreshTask {
            return try await existing.value
        }
        let task = Task<Bool, Error> {
            try await delegate.mcpRefreshAuthorization(challenge: challenge)
        }
        authRefreshTask = task
        defer { authRefreshTask = nil }
        return try await task.value
    }

    private func request<Result: Decodable>(
        method: String,
        params: MCPJSONValue?
    ) async throws -> Result {
        try await requestWithID(id: allocateID(), method: method, params: params)
    }

    private func requestWithID<Result: Decodable>(
        id: JSONRPCID,
        method: String,
        params: MCPJSONValue?,
        allowRetry: Bool = true
    ) async throws -> Result {
        if let reconnectTask {
            try await reconnectTask.value
        }
        guard isConnected, let activeTransport = transport else {
            throw MCPClientError.notConnected
        }
        do {
            return try await sendRawRequest(id: id, method: method, params: params, transport: activeTransport)
        } catch MCPTransportError.sessionExpired where allowRetry {
            try await coalesceReconnect()
            return try await requestWithID(id: allocateID(), method: method, params: params, allowRetry: false)
        } catch MCPTransportError.unauthorized(let challenge) where allowRetry {
            if try await coalesceAuthRefresh(challenge: challenge) {
                return try await requestWithID(id: allocateID(), method: method, params: params, allowRetry: false)
            }
            throw MCPTransportError.unauthorized(challenge)
        }
    }

    private func sendRawRequest<Result: Decodable>(
        id: JSONRPCID,
        method: String,
        params: MCPJSONValue?,
        transport activeTransport: any MCPTransport
    ) async throws -> Result {
        let requestObject = JSONRPCRequest(id: id, method: method, params: params)
        let data = try JSONRPCMessage.request(requestObject).encode()
        let timeoutSeconds = max(1, configuration.requestTimeout)

        let response: JSONRPCResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let sendTask = Task { [weak self] in
                    do {
                        try await activeTransport.send(data)
                    } catch {
                        if !Task.isCancelled {
                            await self?.failPending(id: id, with: error)
                        }
                    }
                }
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeoutSeconds))
                    if !Task.isCancelled {
                        await self?.failPending(id: id, with: MCPTransportError.timeout)
                    }
                }
                pendingRequests[id] = PendingRequest(
                    continuation: continuation,
                    sendTask: sendTask,
                    timeoutTask: timeoutTask
                )
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(id: id, with: CancellationError())
            }
        }

        if let rpcError = response.error {
            throw rpcError
        }
        let resultValue = response.result ?? .object([:])
        do {
            return try resultValue.decodeValue(Result.self)
        } catch {
            throw MCPClientError.invalidResponse(error.localizedDescription)
        }
    }

    private func sendNotification(
        method: String,
        params: MCPJSONValue?,
        transport activeTransport: any MCPTransport
    ) async throws {
        let notification = JSONRPCNotification(method: method, params: params)
        let data = try JSONRPCMessage.notification(notification).encode()
        try await activeTransport.send(data)
    }

    private func sendCancellation(for id: JSONRPCID, reason: String) async {
        failPending(id: id, with: CancellationError())
        guard let activeTransport = transport else { return }
        let note = MCPCancellableNotification(requestId: id, reason: reason)
        if let params = try? MCPJSONValue.encodeValue(note) {
            try? await sendNotification(method: "notifications/cancelled", params: params, transport: activeTransport)
        }
    }

    private func handleInbound(_ message: JSONRPCMessage) async {
        switch message {
        case .response(let response):
            guard let id = response.id, var pending = pendingRequests.removeValue(forKey: id) else {
                return
            }
            pending.sendTask?.cancel()
            pending.timeoutTask?.cancel()
            pending.sendTask = nil
            pending.timeoutTask = nil
            pending.continuation.resume(returning: response)
        case .notification(let notification):
            handleNotification(notification)
        case .request(let request):
            // Dispatch server-initiated requests off the reader loop so interactive
            // prompts (sampling/elicitation) and re-entrant client calls never deadlock.
            serverRequestTasks[request.id]?.cancel()
            let task = Task<Void, Never> { [weak self] in
                await self?.handleServerRequest(request)
            }
            serverRequestTasks[request.id] = task
        }
    }

    private func handleNotification(_ notification: JSONRPCNotification) {
        if notification.method == "notifications/progress",
           let decoded = try? notification.params?.decodeValue(MCPProgressNotification.self) {
            progressHandlers[decoded.progressToken]?(decoded)
        }
        if notification.method == "notifications/cancelled",
           let decoded = try? notification.params?.decodeValue(MCPCancellableNotification.self) {
            serverRequestTasks[decoded.requestId]?.cancel()
            serverRequestTasks[decoded.requestId] = nil
        }
        guard let delegate else { return }
        let noteID = UUID()
        let task = Task { [weak self, weak delegate] in
            await delegate?.mcpDidReceiveNotification(method: notification.method, params: notification.params)
            await self?.removeNotificationTask(id: noteID)
        }
        notificationTasks[noteID] = task
    }

    private func removeNotificationTask(id: UUID) {
        notificationTasks[id] = nil
    }

    private func handleServerRequest(_ request: JSONRPCRequest) async {
        defer { serverRequestTasks[request.id] = nil }
        guard let activeTransport = transport else { return }
        let response: JSONRPCResponse
        do {
            switch request.method {
            case "ping":
                response = JSONRPCResponse(id: request.id, result: .object([:]))
            case "roots/list":
                let roots = await delegate?.mcpListRoots() ?? []
                let payload = try MCPJSONValue.encodeValue(MCPListRootsResult(roots: roots))
                response = JSONRPCResponse(id: request.id, result: payload)
            case "sampling/createMessage":
                guard let delegate else {
                    throw JSONRPCError(code: JSONRPCErrorCode.methodNotFound, message: "Sampling unavailable.")
                }
                guard let params = try request.params?.decodeValue(MCPSamplingCreateMessageParams.self) else {
                    throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Invalid sampling parameters.")
                }
                let result = try await delegate.mcpHandleSampling(params)
                response = JSONRPCResponse(id: request.id, result: try MCPJSONValue.encodeValue(result))
            case "elicitation/create":
                guard let delegate else {
                    throw JSONRPCError(code: JSONRPCErrorCode.methodNotFound, message: "Elicitation unavailable.")
                }
                guard let params = try request.params?.decodeValue(MCPElicitationCreateParams.self) else {
                    throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Invalid elicitation parameters.")
                }
                let result = try await delegate.mcpHandleElicitation(params)
                response = JSONRPCResponse(id: request.id, result: try MCPJSONValue.encodeValue(result))
            default:
                throw JSONRPCError(code: JSONRPCErrorCode.methodNotFound, message: "Unsupported client method '\(request.method)'.")
            }
        } catch let rpcError as JSONRPCError {
            response = JSONRPCResponse(id: request.id, error: rpcError)
        } catch is DecodingError {
            response = JSONRPCResponse(id: request.id, error: JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Invalid parameters for '\(request.method)'."))
        } catch is CancellationError {
            response = JSONRPCResponse(id: request.id, error: JSONRPCError(code: JSONRPCErrorCode.requestCancelled, message: "Cancelled"))
        } catch {
            response = JSONRPCResponse(id: request.id, error: JSONRPCError(code: JSONRPCErrorCode.userRejected, message: error.localizedDescription))
        }

        if let data = try? JSONRPCMessage.response(response).encode() {
            try? await activeTransport.send(data)
        }
    }

    private func failPending(id: JSONRPCID, with error: Error) {
        if var pending = pendingRequests.removeValue(forKey: id) {
            pending.sendTask?.cancel()
            pending.timeoutTask?.cancel()
            pending.sendTask = nil
            pending.timeoutTask = nil
            pending.continuation.resume(throwing: error)
        }
    }

    private func failAllPending(with error: Error) {
        let entries = pendingRequests.values
        pendingRequests.removeAll()
        for var pending in entries {
            pending.sendTask?.cancel()
            pending.timeoutTask?.cancel()
            pending.sendTask = nil
            pending.timeoutTask = nil
            pending.continuation.resume(throwing: error)
        }
    }

    private func progressTokenJSON(_ token: MCPProgressToken) -> MCPJSONValue {
        switch token {
        case .int(let value): return .int(value)
        case .string(let value): return .string(value)
        }
    }
}
