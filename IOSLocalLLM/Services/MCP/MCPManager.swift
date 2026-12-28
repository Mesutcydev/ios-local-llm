import Foundation
import MCPCore

// MARK: - Interactive Server->Client Requests (Continuation-Free DTOs)

struct PendingMCPSampling: Identifiable, Equatable, Sendable {
    let id: UUID
    let serverID: UUID
    let serverName: String
    let serverHost: String
    let params: MCPSamplingCreateMessageParams
}

struct MCPSamplingPreparedMessage: Equatable, Sendable {
    let role: String
    let text: String
    let wasTruncated: Bool
}

/// Shared sanitization & truncation pipeline for MCP sampling so the approval
/// UI and `generateSamplingResult` operate on the exact same bounded payload.
struct MCPSamplingPreparedPayload: Equatable, Sendable {
    static let maxSystemPromptChars = 2_000
    static let maxMessageCount = 20
    static let maxMessageChars = 2_000

    let systemPrompt: String?
    let systemPromptTruncated: Bool
    let messages: [MCPSamplingPreparedMessage]
    let omittedMessageCount: Int
    let anyMessageTruncated: Bool
    let didRedact: Bool

    var hasAnyTruncation: Bool {
        systemPromptTruncated || omittedMessageCount > 0 || anyMessageTruncated
    }

    static func prepare(from params: MCPSamplingCreateMessageParams) -> MCPSamplingPreparedPayload {
        var didRedact = false

        var preparedSystem: String?
        var systemTruncated = false
        if let rawSys = params.systemPrompt, !rawSys.isEmpty {
            let stripped = ToolPromptBuilder.strippingToolAddendum(from: rawSys)
                .replacingOccurrences(of: ToolPromptBuilder.startMarker, with: "")
                .replacingOccurrences(of: ToolPromptBuilder.endMarker, with: "")
            let sanitized = MCPContentSanitizer.sanitize(stripped, maxChars: maxSystemPromptChars)
            if sanitized.didRedact { didRedact = true }
            systemTruncated = sanitized.wasTruncated
            let trimmed = sanitized.sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                preparedSystem = trimmed
            }
        }

        let omittedCount = max(0, params.messages.count - maxMessageCount)
        var anyMsgTruncated = false
        let preparedMessages: [MCPSamplingPreparedMessage] = params.messages.prefix(maxMessageCount).map { msg in
            let sanitized = MCPContentSanitizer.sanitize(msg.content.renderedText, maxChars: maxMessageChars)
            if sanitized.didRedact { didRedact = true }
            if sanitized.wasTruncated { anyMsgTruncated = true }
            return MCPSamplingPreparedMessage(
                role: msg.role,
                text: sanitized.sanitized,
                wasTruncated: sanitized.wasTruncated
            )
        }

        return MCPSamplingPreparedPayload(
            systemPrompt: preparedSystem,
            systemPromptTruncated: systemTruncated,
            messages: preparedMessages,
            omittedMessageCount: omittedCount,
            anyMessageTruncated: anyMsgTruncated,
            didRedact: didRedact
        )
    }
}

struct PendingMCPElicitation: Identifiable, Equatable, Sendable {
    let id: UUID
    let serverID: UUID
    let serverName: String
    let serverHost: String
    let serverIsLocal: Bool
    let params: MCPElicitationCreateParams
}

enum MCPInteractiveRequest: Identifiable, Equatable, Sendable {
    case sampling(PendingMCPSampling)
    case elicitation(PendingMCPElicitation)

    var id: UUID {
        switch self {
        case .sampling(let req): return req.id
        case .elicitation(let req): return req.id
        }
    }

    var serverID: UUID {
        switch self {
        case .sampling(let req): return req.serverID
        case .elicitation(let req): return req.serverID
        }
    }
}

struct MCPToolExecutionOutcome: Equatable, Sendable {
    let text: String
    let isError: Bool
    let serverName: String
    let serverHost: String
    let originalToolName: String
    let didRedact: Bool
}

struct MCPConnectionTestResult: Equatable, Sendable {
    let protocolVersion: String
    let serverName: String
    let transportUsed: MCPTransportMode
    let toolCount: Int
    let resourceCount: Int
    let promptCount: Int
}

// MARK: - Delegate Adapter

private final class MCPManagerClientDelegate: MCPClientDelegate, @unchecked Sendable {
    private let serverID: UUID
    private weak var manager: MCPManager?

    init(serverID: UUID, manager: MCPManager) {
        self.serverID = serverID
        self.manager = manager
    }

    func mcpListRoots() async -> [MCPRoot] {
        await MainActor.run { [weak manager] in
            manager?.roots(for: serverID) ?? []
        }
    }

    func mcpHandleSampling(_ params: MCPSamplingCreateMessageParams) async throws -> MCPSamplingCreateMessageResult {
        guard let manager else {
            throw JSONRPCError(code: JSONRPCErrorCode.userRejected, message: "MCP manager unavailable.")
        }
        return try await manager.requestUserSamplingApproval(serverID: serverID, params: params)
    }

    func mcpHandleElicitation(_ params: MCPElicitationCreateParams) async throws -> MCPElicitationResult {
        guard let manager else {
            throw JSONRPCError(code: JSONRPCErrorCode.userRejected, message: "MCP manager unavailable.")
        }
        return try await manager.requestUserElicitation(serverID: serverID, params: params)
    }

    func mcpDidReceiveNotification(method: String, params: MCPJSONValue?) async {
        await MainActor.run { [weak manager] in
            manager?.handleNotification(serverID: serverID, method: method, params: params)
        }
    }

    func mcpDidLoseConnection() async {
        await manager?.connectionLost(serverID: serverID, delegate: self)
    }

    func mcpRefreshAuthorization(challenge: MCPWWWAuthenticateChallenge?) async throws -> Bool {
        guard let manager else { return false }
        return try await manager.refreshOAuthTokensIfPossible(serverID: serverID, challenge: challenge)
    }
}

// MARK: - MCPManager

@MainActor
final class MCPManager: ObservableObject {
    static let shared = MCPManager()

    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected(protocolVersion: String, serverInfo: MCPImplementation?, transport: MCPTransportMode)
        case authRequired(String)
        case error(String)

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    @Published private(set) var settings: MCPSettings
    @Published private(set) var servers: [MCPServerConfig]
    @Published private(set) var connectionStates: [UUID: ConnectionState] = [:]
    @Published private(set) var serverCapabilities: [UUID: MCPServerCapabilities] = [:]
    @Published private(set) var toolsByServer: [UUID: [MCPTool]] = [:]
    @Published private(set) var resourcesByServer: [UUID: [MCPResource]] = [:]
    @Published private(set) var templatesByServer: [UUID: [MCPResourceTemplate]] = [:]
    @Published private(set) var promptsByServer: [UUID: [MCPPrompt]] = [:]
    @Published private(set) var rugPulledTools: [UUID: Set<String>] = [:]
    @Published private(set) var updatedResourceURIs: [UUID: Set<String>] = [:]
    @Published private(set) var activeInteractiveRequest: MCPInteractiveRequest?
    /// The approved sampling request the local model is answering right now.
    @Published private(set) var runningSamplingID: UUID?
    @Published private(set) var credentialsRevision: Int = 0
    @Published private(set) var registryRevision: Int = 0
    @Published private(set) var loggingLevels: [UUID: MCPLogLevel] = [:]
    @Published private(set) var subscribedResourceURIs: [UUID: Set<String>] = [:]
    @Published private(set) var serverInstructions: [UUID: String] = [:]

    private let store = MCPServerStore()
    private let allowsExternalMCPServers: @MainActor () -> Bool
    private var clients: [UUID: MCPClient] = [:]
    private var delegates: [UUID: MCPManagerClientDelegate] = [:]
    private let webSession = MCPOAuthWebSession()
    private var lastSyncedDigest: String = ""

    // Concurrency & wipe isolation state
    private var wipeEpoch: UInt64 = 0
    private var connectTasks: [UUID: Task<Void, Never>] = [:]
    private var refreshTasks: [UUID: Task<Void, Never>] = [:]
    private var inFlightRefreshTasks: [UUID: Task<Bool, Error>] = [:]
    private var lastWWWAuthenticateChallenge: [UUID: MCPWWWAuthenticateChallenge] = [:]
    private var interactiveQueue: [MCPInteractiveRequest] = []
    private var connectedBeforeBackground: Set<UUID> = []
    private var samplingContinuations: [UUID: CheckedContinuation<MCPSamplingCreateMessageResult, Error>] = [:]
    private var samplingTask: Task<Void, Never>?
    private var elicitationContinuations: [UUID: CheckedContinuation<MCPElicitationResult, Error>] = [:]
    private var interactiveTimeoutTasks: [UUID: Task<Void, Never>] = [:]

    private init(allowsExternalMCPServers: @escaping @MainActor () -> Bool = { AgeAssuranceService.shared.allowsExternalMCPServers }) {
        self.allowsExternalMCPServers = allowsExternalMCPServers
        let loaded = store.load()
        self.settings = loaded.settings
        self.servers = loaded.servers
    }

    // MARK: - Computed Status

    var connectedServerCount: Int {
        connectionStates.values.filter(\.isConnected).count
    }

    var activeMCPToolCount: Int {
        ToolRegistry.shared.activeMCPTools.count
    }

    func estimatedToolPromptTokens(forInputBudget budget: Int) -> Int {
        ToolPromptBuilder.planMCPTools(
            from: ToolRegistry.shared.activeMCPTools,
            inputBudgetTokens: budget
        ).estimatedTokens
    }

    var estimatedToolPromptTokens: Int {
        estimatedToolPromptTokens(forInputBudget: ToolPromptBuilder.defaultBudgetTokens)
    }

    func server(for id: UUID) -> MCPServerConfig? {
        servers.first { $0.id == id }
    }

    func state(for id: UUID) -> ConnectionState {
        connectionStates[id] ?? .disconnected
    }

    func roots(for id: UUID) -> [MCPRoot] {
        server(for: id)?.roots ?? []
    }

    func isRugPulled(serverID: UUID, toolName: String) -> Bool {
        rugPulledTools[serverID]?.contains(toolName) == true
    }

    private func appClientInfo() -> MCPImplementation {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "IOSLocalLLM"
        let display = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? name
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        return MCPImplementation(name: name, title: display, version: version)
    }

    // MARK: - Settings & Server CRUD

    func setGlobalEnabled(_ enabled: Bool) {
        settings.globalEnabled = enabled
        persist()
        syncToolRegistry()
    }

    func acceptPrivacyDisclosure() {
        settings.acceptPrivacyDisclosure()
        persist()
    }

    @discardableResult
    func addServer(
        _ config: MCPServerConfig,
        bearerToken: String? = nil,
        customHeaders: [String: String]? = nil
    ) -> Bool {
        var normalized = config
        if normalized.slug.isEmpty {
            normalized.slug = MCPNamespace.slugify(normalized.name, maxLength: 18)
        }
        let saved = saveSecrets(
            for: normalized.id,
            authMode: normalized.authMode,
            bearerToken: bearerToken,
            customHeaders: customHeaders
        )
        guard saved else { return false }
        servers.append(normalized)
        persist()
        syncToolRegistry()
        return true
    }

    enum PairingQRError: LocalizedError {
        case invalidURL(String)
        case credentialSaveFailed

        var errorDescription: String? {
            switch self {
            case .invalidURL(let reason): return reason
            case .credentialSaveFailed: return "Keychain write failed. Try again or restart the app."
            }
        }
    }

    /// Validates a scanned `vzrmcp` QR payload against `MCPURLPolicy`, creates
    /// or updates the matching server entry (deduped by canonical endpoint URL),
    /// stores its bearer token in Keychain, and preserves `askEveryTime` approvals.
    func upsertFromPairingQR(
        _ payload: MCPPairingQRPayload,
        willReconnectImmediately: Bool = false
    ) -> Result<UUID, Error> {
        guard let url = payload.endpointURL else {
            return .failure(PairingQRError.invalidURL("Invalid MCP endpoint URL in QR code."))
        }
        let allowHTTP = payload.isPlainHTTP
        let verdict = MCPURLPolicy.validateSync(url, allowInsecureLANHTTP: allowHTTP)
        guard verdict.isAllowed else {
            return .failure(PairingQRError.invalidURL(verdict.reason))
        }

        let normalizedToken = MCPCredentialStore.normalizedBearerToken(payload.token)
        let canonicalTarget = MCPPairingQRPayload.canonicalEndpointKey(for: payload.urlString)
        if let existing = servers.first(where: {
            $0.urlString == payload.urlString
                || MCPPairingQRPayload.canonicalEndpointKey(for: $0.urlString) == canonicalTarget
        }) {
            let preserveExistingBearer = normalizedToken.isEmpty
                && existing.authMode == .bearer
                && MCPCredentialStore.hasBearerToken(for: existing.id)
            let authMode: MCPAuthMode = (!normalizedToken.isEmpty || preserveExistingBearer) ? .bearer : .none
            let tokenToSave: String? = normalizedToken.isEmpty ? nil : normalizedToken
            var updated = existing
            updated.name = payload.name
            updated.urlString = payload.urlString
            updated.transportMode = payload.transportMode
            updated.authMode = authMode
            updated.allowInsecureLANHTTP = allowHTTP
            updated.enabled = true
            let saved = updateServer(
                updated,
                bearerToken: tokenToSave,
                clearBearerToken: !preserveExistingBearer && tokenToSave == nil,
                disconnectIfChanged: !willReconnectImmediately
            )
            Diagnostics.shared.breadcrumb(
                "MCP QR upsert · isUpdate=true · hasToken=\(!normalizedToken.isEmpty) · preservedBearer=\(preserveExistingBearer) · authMode=\(authMode.rawValue) · saved=\(saved)",
                category: "mcp"
            )
            guard saved else {
                return .failure(PairingQRError.credentialSaveFailed)
            }
            return .success(updated.id)
        }

        let authMode: MCPAuthMode = normalizedToken.isEmpty ? .none : .bearer
        let tokenToSave: String? = normalizedToken.isEmpty ? nil : normalizedToken
        let created = MCPServerConfig(
            name: payload.name,
            urlString: payload.urlString,
            transportMode: payload.transportMode,
            authMode: authMode,
            allowInsecureLANHTTP: allowHTTP,
            approvalPolicy: .askEveryTime,
            enabled: true
        )
        let saved = addServer(created, bearerToken: tokenToSave)
        Diagnostics.shared.breadcrumb(
            "MCP QR upsert · isUpdate=false · hasToken=\(!normalizedToken.isEmpty) · authMode=\(authMode.rawValue) · saved=\(saved)",
            category: "mcp"
        )
        guard saved else {
            return .failure(PairingQRError.credentialSaveFailed)
        }
        return .success(created.id)
    }

    @discardableResult
    func updateServer(
        _ config: MCPServerConfig,
        bearerToken: String? = nil,
        clearBearerToken: Bool = false,
        customHeaders: [String: String]? = nil,
        disconnectIfChanged: Bool = true
    ) -> Bool {
        guard let index = servers.firstIndex(where: { $0.id == config.id }) else { return false }
        let previous = servers[index]
        var next = config
        if next.slug.isEmpty {
            next.slug = MCPNamespace.slugify(next.name, maxLength: 18)
        }

        let originChanged: Bool = {
            guard let oldURL = previous.endpointURL, let newURL = next.endpointURL else {
                return previous.urlString != next.urlString
            }
            return !MCPURLPolicy.isSameOrigin(oldURL, newURL)
        }()

        let connectionCriticalChanged =
            originChanged ||
            previous.urlString != next.urlString ||
            previous.transportMode != next.transportMode ||
            previous.authMode != next.authMode ||
            previous.allowInsecureLANHTTP != next.allowInsecureLANHTTP ||
            previous.tlsPinSHA256 != next.tlsPinSHA256 ||
            !next.enabled

        if originChanged {
            // Origin changed: never carry over credentials, OAuth bindings, or pinned tool hashes.
            MCPCredentialStore.deleteCredentials(for: config.id)
            next.oauthTokenEndpoint = ""
            next.oauthResourceURI = ""
            next.pinnedToolHashes = [:]
            next.hasCompletedInitialToolPin = false
            rugPulledTools[config.id] = nil
            lastWWWAuthenticateChallenge[config.id] = nil
            credentialsRevision += 1
        } else if previous.authMode != next.authMode {
            MCPCredentialStore.deleteUnusedCredentials(for: config.id, keeping: next.authMode)
            if next.authMode != .oauth2 {
                next.oauthTokenEndpoint = ""
                next.oauthResourceURI = ""
            }
            credentialsRevision += 1
        }

        if clearBearerToken {
            MCPCredentialStore.clearBearerToken(for: config.id)
            credentialsRevision += 1
        }

        let saved = saveSecrets(
            for: next.id,
            authMode: next.authMode,
            bearerToken: bearerToken,
            customHeaders: customHeaders
        )
        guard saved else { return false }

        servers[index] = next
        persist()

        let credentialsUpdated = bearerToken != nil || customHeaders != nil || clearBearerToken
        if (connectionCriticalChanged || credentialsUpdated),
           case .authRequired = state(for: next.id) {
            connectionStates[next.id] = .disconnected
            lastWWWAuthenticateChallenge[next.id] = nil
        } else if (connectionCriticalChanged || credentialsUpdated),
                  case .error = state(for: next.id) {
            connectionStates[next.id] = .disconnected
        }

        if disconnectIfChanged && connectionCriticalChanged && (clients[next.id] != nil || state(for: next.id) == .connecting) {
            Task { await self.disconnect(serverID: next.id) }
        } else {
            syncToolRegistry()
        }
        return true
    }

    func deleteServer(id: UUID) async {
        cancelPendingRequests(for: id)
        connectTasks[id]?.cancel()
        connectTasks[id] = nil
        refreshTasks[id]?.cancel()
        refreshTasks[id] = nil
        inFlightRefreshTasks[id]?.cancel()
        inFlightRefreshTasks[id] = nil
        await disconnect(serverID: id)
        servers.removeAll { $0.id == id }
        connectionStates[id] = nil
        serverCapabilities[id] = nil
        toolsByServer[id] = nil
        resourcesByServer[id] = nil
        templatesByServer[id] = nil
        promptsByServer[id] = nil
        rugPulledTools[id] = nil
        updatedResourceURIs[id] = nil
        loggingLevels[id] = nil
        subscribedResourceURIs[id] = nil
        serverInstructions[id] = nil
        lastWWWAuthenticateChallenge[id] = nil
        MCPCredentialStore.deleteCredentials(for: id)
        credentialsRevision += 1
        persist()
        syncToolRegistry()
    }

    func setServerEnabled(serverID: UUID, enabled: Bool) async {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        servers[index].enabled = enabled
        persist()
        if !enabled {
            await disconnect(serverID: serverID)
        } else {
            syncToolRegistry()
        }
    }

    func setLivePreview(serverID: UUID, shown: Bool) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        servers[index].showsLivePreview = shown
        persist()
    }

    /// Whether this server's tools drive a Linux VM the app can preview.
    func hostsLinuxVM(serverID: UUID) -> Bool {
        LinuxVMTool.serverHostsVM(toolNames: (toolsByServer[serverID] ?? []).map(\.name))
    }

    func toggleTool(serverID: UUID, toolName: String, enabled: Bool) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        if enabled {
            servers[index].disabledToolNames.remove(toolName)
        } else {
            servers[index].disabledToolNames.insert(toolName)
        }
        persist()
        syncToolRegistry()
    }

    func setApprovalPolicy(serverID: UUID, policy: MCPApprovalPolicy) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        servers[index].approvalPolicy = policy
        persist()
    }

    func updateRoots(serverID: UUID, roots: [MCPRoot]) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        servers[index].roots = roots
        persist()
    }

    /// New or changed tools waiting for the user's review.
    func pausedTools(serverID: UUID) -> [MCPTool] {
        (toolsByServer[serverID] ?? []).filter { isRugPulled(serverID: serverID, toolName: $0.name) }
    }

    /// True for a tool the server added after it was first trusted.
    func isNewTool(serverID: UUID, toolName: String) -> Bool {
        server(for: serverID)?.pinnedToolHashes[toolName] == nil
    }

    /// Trusts tools exactly as the user saw them. One that changed again while
    /// it was on screen stays paused.
    func trustTools(_ reviewed: [MCPTool], serverID: UUID) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        for tool in reviewed {
            let hash = MCPToolSchemaHasher.sha256Hex(for: tool)
            guard let current = toolsByServer[serverID]?.first(where: { $0.name == tool.name }),
                  MCPToolSchemaHasher.sha256Hex(for: current) == hash else { continue }
            servers[index].pinnedToolHashes[tool.name] = hash
            rugPulledTools[serverID]?.remove(tool.name)
        }
        persist()
        syncToolRegistry()
    }

    // MARK: - Connection Lifecycle

    func connect(serverID: UUID) async {
        if let existing = connectTasks[serverID] {
            await existing.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            await self?.performConnect(serverID: serverID)
        }
        connectTasks[serverID] = task
        // A newer connect may own the slot by the time this one returns.
        defer { if connectTasks[serverID] == task { connectTasks[serverID] = nil } }
        await task.value
    }

    private func performConnect(serverID: UUID) async {
        let epoch = wipeEpoch
        guard allowsExternalMCPServers() else {
            connectionStates[serverID] = .disconnected
            return
        }
        guard let config = server(for: serverID) else { return }
        guard config.enabled else {
            connectionStates[serverID] = .disconnected
            return
        }
        guard let url = config.endpointURL else {
            connectionStates[serverID] = .error("Invalid server URL.")
            return
        }

        // The server can be edited, turned off or left behind by the app going
        // to the background during each wait below.
        func isStillWanted() -> Bool {
            guard epoch == wipeEpoch, let current = server(for: serverID) else { return false }
            if !Task.isCancelled, current.enabled, current.endpointURL == url, current.authMode == config.authMode {
                return true
            }
            connectionStates[serverID] = .disconnected
            return false
        }

        let verdict = await MCPURLPolicy.validate(url, allowInsecureLANHTTP: config.allowInsecureLANHTTP)
        guard isStillWanted() else { return }
        guard verdict.isAllowed else {
            connectionStates[serverID] = .error(verdict.reason)
            return
        }

        // Proactively refresh an expired OAuth token before attempting `initialize`.
        if config.authMode == .oauth2,
           let tokens = MCPCredentialStore.oauthTokens(for: serverID),
           tokens.isExpired() {
            _ = try? await refreshOAuthTokensIfPossible(serverID: serverID, challenge: lastWWWAuthenticateChallenge[serverID])
            guard isStillWanted() else { return }
        }

        await disconnect(serverID: serverID)
        guard isStillWanted() else { return }
        connectionStates[serverID] = .connecting

        let delegate = MCPManagerClientDelegate(serverID: serverID, manager: self)
        let capabilities = MCPClientCapabilities(
            roots: config.roots.isEmpty ? nil : .init(listChanged: false),
            sampling: .init(),
            elicitation: .init()
        )
        let clientConfig = MCPClientConfiguration(
            endpointURL: url,
            transportMode: config.transportMode,
            allowInsecureLANHTTP: config.allowInsecureLANHTTP,
            pinnedFingerprint: config.tlsPinSHA256.isEmpty ? nil : config.tlsPinSHA256,
            clientInfo: appClientInfo(),
            capabilities: capabilities
        )
        let authMode = config.authMode
        let client = MCPClient(
            configuration: clientConfig,
            delegate: delegate,
            authHeaderProvider: { [serverID, authMode] in
                Self.buildAuthHeaders(for: serverID, authMode: authMode)
            }
        )
        delegates[serverID] = delegate
        clients[serverID] = client

        let started = Date()
        do {
            let initResult = try await client.connect()
            guard epoch == wipeEpoch, clients[serverID] === client else {
                await client.disconnect()
                return
            }
            let transportKind = await client.activeTransportKind
            guard epoch == wipeEpoch, clients[serverID] === client else {
                await client.disconnect()
                return
            }
            lastWWWAuthenticateChallenge[serverID] = nil
            serverCapabilities[serverID] = initResult.capabilities
            if let rawInstructions = initResult.instructions?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawInstructions.isEmpty {
                serverInstructions[serverID] = rawInstructions
            } else {
                serverInstructions[serverID] = nil
            }
            connectionStates[serverID] = .connected(
                protocolVersion: initResult.protocolVersion,
                serverInfo: initResult.serverInfo,
                transport: transportKind
            )
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: serverID,
                serverName: config.name,
                host: config.hostDisplay,
                kind: .connect,
                durationMs: Int(Date().timeIntervalSince(started) * 1000),
                note: "Protocol \(initResult.protocolVersion) · \(transportKind.rawValue)"
            ))
            await refreshCapabilities(serverID: serverID)
        } catch MCPTransportError.unauthorized(let challenge) {
            guard epoch == wipeEpoch, clients[serverID] === client else { return }
            if let challenge {
                lastWWWAuthenticateChallenge[serverID] = challenge
            }
            let sentHeaders = Self.buildAuthHeaders(for: serverID, authMode: config.authMode)
            let hadAuthHeader = !sentHeaders.isEmpty
            Diagnostics.shared.breadcrumb(
                "MCP connect 401 · authMode=\(config.authMode.rawValue) · hadAuthHeader=\(hadAuthHeader)",
                category: "mcp"
            )
            await disconnect(serverID: serverID)
            connectionStates[serverID] = .authRequired(
                challenge?.errorDescription ?? "Sign in or update credentials for this server."
            )
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: serverID,
                serverName: config.name,
                host: config.hostDisplay,
                kind: .error,
                statusCode: 401,
                note: hadAuthHeader
                    ? "Authorization rejected (\(config.authMode.rawValue) sent)"
                    : "Authorization required (no credential stored)"
            ))
        } catch {
            guard epoch == wipeEpoch, clients[serverID] === client else { return }
            await disconnect(serverID: serverID)
            let summary = MCPActivityLogger.sanitizedErrorSummary(error)
            connectionStates[serverID] = .error(error.localizedDescription)
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: serverID,
                serverName: config.name,
                host: config.hostDisplay,
                kind: .error,
                statusCode: summary.statusCode,
                note: summary.summary
            ))
        }
    }

    func disconnect(serverID: UUID, shouldRewarm: Bool = true) async {
        cancelPendingRequests(for: serverID)
        refreshTasks[serverID]?.cancel()
        refreshTasks[serverID] = nil
        let active = clients.removeValue(forKey: serverID)
        delegates[serverID] = nil
        if let active {
            await active.disconnect()
        }
        if connectionStates[serverID] != nil {
            connectionStates[serverID] = .disconnected
        }
        serverInstructions[serverID] = nil
        syncToolRegistry(shouldRewarm: shouldRewarm)
    }

    /// The server ended the session. Show that instead of a stale "Connected".
    fileprivate func connectionLost(serverID: UUID, delegate: MCPManagerClientDelegate) async {
        guard delegates[serverID] === delegate else { return }
        await disconnect(serverID: serverID)
    }

    /// Restores the sessions the app closed when it went to the background.
    /// Only servers the person had connected come back.
    func reconnectAfterBackground() async {
        let targets = connectedBeforeBackground
        connectedBeforeBackground = []
        await connectAllEnabledDisconnected(among: targets)
    }

    func connectAllEnabledDisconnected(among wanted: Set<UUID>? = nil) async {
        let targets = servers.compactMap { config -> UUID? in
            guard config.enabled,
                  wanted?.contains(config.id) ?? true,
                  !state(for: config.id).isConnected,
                  state(for: config.id) != .connecting else {
                return nil
            }
            return config.id
        }
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in targets {
                group.addTask { @MainActor [weak self] in
                    await self?.connect(serverID: id)
                }
            }
        }
    }

    func ping(serverID: UUID) async throws -> Int {
        guard allowsExternalMCPServers() else {
            throw MCPTransportError.invalidURL("External MCP servers are unavailable in Local Safe Mode.")
        }
        guard let client = clients[serverID] else {
            throw MCPClientError.notConnected
        }
        let started = Date()
        try await client.ping()
        return max(1, Int(Date().timeIntervalSince(started) * 1000))
    }

    func enforceAgeRestriction() async {
        guard !allowsExternalMCPServers() else { return }
        await disconnectAllForBackground(shouldRewarm: false, reason: "Local Safe Mode is on.")
        connectedBeforeBackground.removeAll()
        syncToolRegistry(shouldRewarm: false)
    }

    func disconnectAllForBackground(
        shouldRewarm: Bool = false,
        reason: String = "App moved to background."
    ) async {
        cancelAllPendingRequests(message: reason)
        for (_, task) in connectTasks { task.cancel() }
        connectTasks.removeAll()
        for (_, task) in refreshTasks { task.cancel() }
        refreshTasks.removeAll()
        webSession.cancel()

        connectedBeforeBackground.formUnion(clients.keys)
        let activeClients = Array(clients)
        clients.removeAll()
        delegates.removeAll()
        for (id, _) in activeClients {
            if connectionStates[id] != nil {
                connectionStates[id] = .disconnected
            }
            serverInstructions[id] = nil
        }
        syncToolRegistry(shouldRewarm: shouldRewarm)
        MCPActivityLogger.shared.flush()

        await withTaskGroup(of: Void.self) { group in
            for (_, client) in activeClients {
                group.addTask {
                    await client.disconnect()
                }
            }
        }
    }

    func refreshCapabilities(serverID: UUID) async {
        let epoch = wipeEpoch
        guard let client = clients[serverID],
              let config = server(for: serverID) else {
            return
        }
        let caps = serverCapabilities[serverID]

        if caps?.supportsTools ?? true {
            do {
                let tools = try await client.listTools()
                guard epoch == wipeEpoch, clients[serverID] === client else { return }
                receiveTools(tools, serverID: serverID)
                MCPActivityLogger.shared.record(MCPActivityEntry(
                    serverID: serverID,
                    serverName: config.name,
                    host: config.hostDisplay,
                    kind: .toolsList,
                    note: "\(tools.count) tool(s)"
                ))
            } catch {
                guard epoch == wipeEpoch, clients[serverID] === client else { return }
                let summary = MCPActivityLogger.sanitizedErrorSummary(error)
                MCPActivityLogger.shared.record(MCPActivityEntry(
                    serverID: serverID,
                    serverName: config.name,
                    host: config.hostDisplay,
                    kind: .error,
                    targetName: "tools/list",
                    statusCode: summary.statusCode,
                    note: summary.summary
                ))
            }
        }

        if caps?.supportsResources == true {
            if let resources = try? await client.listResources(), epoch == wipeEpoch, clients[serverID] === client {
                resourcesByServer[serverID] = resources
            }
            if let templates = try? await client.listResourceTemplates(), epoch == wipeEpoch, clients[serverID] === client {
                templatesByServer[serverID] = templates
            }
        }

        if caps?.supportsPrompts == true {
            if let prompts = try? await client.listPrompts(), epoch == wipeEpoch, clients[serverID] === client {
                promptsByServer[serverID] = prompts
            }
        }

        guard epoch == wipeEpoch, clients[serverID] === client else { return }
        syncToolRegistry()
    }

    func testConnection(
        config: MCPServerConfig,
        previousConfig: MCPServerConfig? = nil,
        bearerToken: String?,
        customHeaders: [String: String]?
    ) async throws -> MCPConnectionTestResult {
        guard allowsExternalMCPServers() else {
            throw MCPTransportError.invalidURL("External MCP servers are unavailable in Local Safe Mode.")
        }
        guard let url = config.endpointURL else {
            throw MCPTransportError.invalidURL("Enter a valid server URL.")
        }
        let verdict = await MCPURLPolicy.validate(url, allowInsecureLANHTTP: config.allowInsecureLANHTTP)
        guard verdict.isAllowed else {
            throw MCPTransportError.invalidURL(verdict.reason)
        }

        let headersSnapshot = buildPreviewHeaders(
            config: config,
            previousConfig: previousConfig,
            bearerToken: bearerToken,
            customHeaders: customHeaders
        )
        let client = MCPClient(
            configuration: MCPClientConfiguration(
                endpointURL: url,
                transportMode: config.transportMode,
                allowInsecureLANHTTP: config.allowInsecureLANHTTP,
                pinnedFingerprint: config.tlsPinSHA256.isEmpty ? nil : config.tlsPinSHA256,
                clientInfo: appClientInfo(),
                capabilities: MCPClientCapabilities(),
                requestTimeout: 20
            ),
            authHeaderProvider: { headersSnapshot }
        )
        defer { Task { await client.disconnect() } }

        let initResult = try await client.connect()
        let transportKind = await client.activeTransportKind
        let tools = (initResult.capabilities.supportsTools ? (try? await client.listTools()) : nil) ?? []
        let resources = (initResult.capabilities.supportsResources ? (try? await client.listResources()) : nil) ?? []
        let prompts = (initResult.capabilities.supportsPrompts ? (try? await client.listPrompts()) : nil) ?? []
        await client.disconnect()

        return MCPConnectionTestResult(
            protocolVersion: initResult.protocolVersion,
            serverName: initResult.serverInfo.title ?? initResult.serverInfo.name,
            transportUsed: transportKind,
            toolCount: tools.count,
            resourceCount: resources.count,
            promptCount: prompts.count
        )
    }

    // MARK: - OAuth 2.1 + PKCE

    func authenticateOAuth(serverID: UUID) async throws {
        guard allowsExternalMCPServers() else {
            throw MCPOAuthError.insecureEndpoint("External MCP servers are unavailable in Local Safe Mode.")
        }
        let epoch = wipeEpoch
        guard let config = server(for: serverID),
              let resourceURL = config.endpointURL else {
            throw MCPTransportError.invalidURL("Invalid server URL.")
        }
        let pin = config.tlsPinSHA256.isEmpty ? nil : config.tlsPinSHA256
        let challenge = lastWWWAuthenticateChallenge[serverID]

        let discovery = try await MCPOAuthClient.discover(
            resourceURL: resourceURL,
            challenge: challenge,
            allowInsecureLANHTTP: config.allowInsecureLANHTTP,
            pinnedFingerprint: pin
        )
        guard epoch == wipeEpoch,
              let postDiscover = server(for: serverID),
              postDiscover.authMode == .oauth2,
              let postDiscoverURL = postDiscover.endpointURL,
              MCPURLPolicy.isSameOrigin(postDiscoverURL, resourceURL) else {
            throw CancellationError()
        }

        let normalizedIssuer = Self.normalizedOAuthIssuer(discovery.authorizationServer.issuer)
        let rawStoredClient = MCPCredentialStore.oauthClient(for: serverID)
        let storedClient: MCPOAuthClientRegistration? = {
            guard let rawStoredClient,
                  let storedIssuer = rawStoredClient.issuer,
                  !storedIssuer.isEmpty,
                  Self.normalizedOAuthIssuer(storedIssuer) == normalizedIssuer else {
                return nil
            }
            return rawStoredClient
        }()
        let manualClientID = postDiscover.oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientID: String
        let clientSecret: String?
        if !manualClientID.isEmpty {
            clientID = manualClientID
            // Preserve stored secret only when both client_id and issuer match.
            clientSecret = (storedClient?.clientID == manualClientID) ? storedClient?.clientSecret : nil
        } else if let existing = storedClient {
            clientID = existing.clientID
            clientSecret = existing.clientSecret
        } else {
            let registered = try await MCPOAuthClient.registerDynamicClient(
                metadata: discovery.authorizationServer,
                clientName: appClientInfo().title ?? "OnDevice LLM",
                redirectURI: MCPOAuthWebSession.redirectURI,
                allowInsecureLANHTTP: config.allowInsecureLANHTTP,
                serverIsLocal: discovery.serverIsLocal,
                pinnedFingerprint: pin,
                pinnedOrigin: resourceURL
            )
            guard epoch == wipeEpoch,
                  let postReg = server(for: serverID),
                  postReg.authMode == .oauth2,
                  let postRegURL = postReg.endpointURL,
                  MCPURLPolicy.isSameOrigin(postRegURL, resourceURL) else {
                throw CancellationError()
            }
            guard MCPCredentialStore.setOAuthClient(registered, for: serverID) else {
                throw MCPOAuthError.registrationFailed("Could not save OAuth client registration in Keychain.")
            }
            credentialsRevision += 1
            clientID = registered.clientID
            clientSecret = registered.clientSecret
        }

        let pkce = MCPOAuthPKCE.generate()
        let authURL = try MCPOAuthClient.buildAuthorizationURL(
            discovery: discovery,
            clientID: clientID,
            redirectURI: MCPOAuthWebSession.redirectURI,
            pkce: pkce,
            scope: config.oauthScopes,
            allowInsecureLANHTTP: config.allowInsecureLANHTTP
        )

        let callbackURL = try await webSession.authorize(url: authURL, ephemeral: true)
        guard epoch == wipeEpoch,
              let postCallback = server(for: serverID),
              postCallback.authMode == .oauth2,
              let postCallbackURL = postCallback.endpointURL,
              MCPURLPolicy.isSameOrigin(postCallbackURL, resourceURL) else {
            throw CancellationError()
        }

        let code = try MCPOAuthClient.parseCallbackURL(
            callbackURL,
            expectedState: pkce.state,
            expectedIssuer: discovery.authorizationServer.issuer,
            requireIssuerParameter: discovery.authorizationServer.authorizationResponseIssParameterSupported == true,
            expectedRedirectURI: MCPOAuthWebSession.redirectURI
        )
        let tokens = try await MCPOAuthClient.exchangeAuthorizationCode(
            code: code,
            discovery: discovery,
            clientID: clientID,
            clientSecret: clientSecret,
            redirectURI: MCPOAuthWebSession.redirectURI,
            codeVerifier: pkce.codeVerifier,
            allowInsecureLANHTTP: config.allowInsecureLANHTTP,
            pinnedFingerprint: pin,
            pinnedOrigin: resourceURL
        )
        guard epoch == wipeEpoch,
              let latestIndex = servers.firstIndex(where: { $0.id == serverID }),
              servers[latestIndex].authMode == .oauth2,
              let latestURL = servers[latestIndex].endpointURL,
              MCPURLPolicy.isSameOrigin(latestURL, resourceURL) else {
            throw CancellationError()
        }
        guard MCPCredentialStore.setOAuthTokens(tokens, for: serverID) else {
            throw MCPOAuthError.tokenExchangeFailed("Could not save OAuth tokens in Keychain.")
        }
        credentialsRevision += 1
        lastWWWAuthenticateChallenge[serverID] = nil
        servers[latestIndex].authMode = .oauth2
        servers[latestIndex].oauthClientID = clientID
        servers[latestIndex].oauthTokenEndpoint = discovery.authorizationServer.tokenEndpoint.absoluteString
        servers[latestIndex].oauthResourceURI = discovery.resourceURI
        persist()

        MCPActivityLogger.shared.record(MCPActivityEntry(
            serverID: serverID,
            serverName: servers[latestIndex].name,
            host: servers[latestIndex].hostDisplay,
            kind: .oauth,
            note: "Signed in via OAuth 2.1 + PKCE"
        ))
    }

    private static func normalizedOAuthIssuer(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    func signOutOAuth(serverID: UUID) {
        MCPCredentialStore.deleteOAuthTokens(for: serverID)
        credentialsRevision += 1
        lastWWWAuthenticateChallenge[serverID] = nil
        if let config = server(for: serverID) {
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: serverID,
                serverName: config.name,
                host: config.hostDisplay,
                kind: .oauth,
                note: "Signed out (tokens cleared)"
            ))
        }
    }

    func refreshOAuthTokensIfPossible(
        serverID: UUID,
        challenge: MCPWWWAuthenticateChallenge? = nil
    ) async throws -> Bool {
        guard allowsExternalMCPServers() else {
            return false
        }
        if let challenge {
            lastWWWAuthenticateChallenge[serverID] = challenge
        }
        if let existing = inFlightRefreshTasks[serverID] {
            return try await existing.value
        }
        let epoch = wipeEpoch
        let task = Task<Bool, Error> { @MainActor [weak self] in
            guard let self else { return false }
            guard let config = self.server(for: serverID),
                  config.authMode == .oauth2,
                  let resourceURL = config.endpointURL,
                  let existing = MCPCredentialStore.oauthTokens(for: serverID),
                  let refreshToken = existing.refreshToken,
                  !refreshToken.isEmpty,
                  let tokenEndpoint = URL(string: config.oauthTokenEndpoint),
                  !config.oauthResourceURI.isEmpty else {
                return false
            }
            let storedClient = MCPCredentialStore.oauthClient(for: serverID)
            let clientID = !config.oauthClientID.isEmpty ? config.oauthClientID : (storedClient?.clientID ?? "")
            guard !clientID.isEmpty else { return false }
            let clientSecret = (storedClient?.clientID == clientID) ? storedClient?.clientSecret : nil

            let effectiveScope: String? = {
                if let challengeScope = challenge?.scope?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !challengeScope.isEmpty {
                    return challengeScope
                }
                let configured = config.oauthScopes.trimmingCharacters(in: .whitespacesAndNewlines)
                return configured.isEmpty ? nil : configured
            }()

            let refreshed = try await MCPOAuthClient.refreshToken(
                refreshToken: refreshToken,
                tokenEndpoint: tokenEndpoint,
                resourceURI: config.oauthResourceURI,
                clientID: clientID,
                clientSecret: clientSecret,
                scope: effectiveScope,
                allowInsecureLANHTTP: config.allowInsecureLANHTTP,
                pinnedFingerprint: config.tlsPinSHA256.isEmpty ? nil : config.tlsPinSHA256,
                pinnedOrigin: resourceURL
            )
            guard epoch == self.wipeEpoch,
                  let current = self.server(for: serverID),
                  current.authMode == .oauth2,
                  let currentURL = current.endpointURL,
                  MCPURLPolicy.isSameOrigin(currentURL, resourceURL) else {
                return false
            }
            guard MCPCredentialStore.setOAuthTokens(refreshed, for: serverID) else {
                throw MCPOAuthError.tokenExchangeFailed("Could not save refreshed OAuth tokens in Keychain.")
            }
            self.credentialsRevision += 1
            return true
        }
        inFlightRefreshTasks[serverID] = task
        defer { if inFlightRefreshTasks[serverID] == task { inFlightRefreshTasks[serverID] = nil } }
        return try await task.value
    }

    // MARK: - Tool, Resource, Prompt & Completion Execution

    func callTool(
        alias: String,
        arguments: [String: Any],
        onProgress: (@MainActor (String) -> Void)? = nil
    ) async -> MCPToolExecutionOutcome {
        guard let info = ToolRegistry.shared.mcpInfo(forAlias: alias) else {
            return MCPToolExecutionOutcome(
                text: "Error: MCP server for '\(alias)' is not connected.",
                isError: true,
                serverName: "MCP",
                serverHost: "",
                originalToolName: alias,
                didRedact: false
            )
        }
        return await callTool(
            serverID: info.serverID,
            originalToolName: info.originalName,
            expectedPinnedHash: info.pinnedHash.isEmpty ? nil : info.pinnedHash,
            arguments: arguments,
            onProgress: onProgress
        )
    }

    /// Executes an approved MCP tool pinned to `(serverID, originalToolName, expectedPinnedHash)`
    /// so mid-flight alias reassignment can never route approved arguments to another server.
    func callTool(
        serverID: UUID,
        originalToolName: String,
        expectedPinnedHash: String?,
        arguments: [String: Any],
        onProgress: (@MainActor (String) -> Void)? = nil
    ) async -> MCPToolExecutionOutcome {
        let epoch = wipeEpoch
        guard allowsExternalMCPServers() else {
            return MCPToolExecutionOutcome(
                text: "Error: external MCP servers are unavailable in Local Safe Mode.",
                isError: true,
                serverName: server(for: serverID)?.name ?? "MCP",
                serverHost: server(for: serverID)?.hostDisplay ?? "",
                originalToolName: originalToolName,
                didRedact: false
            )
        }
        guard settings.globalEnabled,
              let config = server(for: serverID),
              config.enabled,
              !config.disabledToolNames.contains(originalToolName),
              let client = clients[serverID] else {
            return MCPToolExecutionOutcome(
                text: "Error: MCP tool '\(originalToolName)' is no longer available or connected.",
                isError: true,
                serverName: server(for: serverID)?.name ?? "MCP",
                serverHost: server(for: serverID)?.hostDisplay ?? "",
                originalToolName: originalToolName,
                didRedact: false
            )
        }
        guard !isRugPulled(serverID: serverID, toolName: originalToolName) else {
            return MCPToolExecutionOutcome(
                text: "Error: Tool '\(originalToolName)' changed its schema and is paused until you review it in MCP Servers.",
                isError: true,
                serverName: config.name,
                serverHost: config.hostDisplay,
                originalToolName: originalToolName,
                didRedact: false
            )
        }
        if let expectedPinnedHash,
           let currentPinned = config.pinnedToolHashes[originalToolName],
           currentPinned != expectedPinnedHash {
            return MCPToolExecutionOutcome(
                text: "Error: Tool '\(originalToolName)' changed after approval and was blocked.",
                isError: true,
                serverName: config.name,
                serverHost: config.hostDisplay,
                originalToolName: originalToolName,
                didRedact: false
            )
        }

        // Proactively refresh expiring OAuth token before calling.
        return await performToolCall(
            config: config,
            client: client,
            originalToolName: originalToolName,
            arguments: arguments,
            onProgress: onProgress
        )
    }

    /// Runs a manual user-initiated tool test from the server inspector without
    /// requiring global chat tools to be enabled. Still enforces connection,
    /// rug-pull blocking, OAuth refresh, sanitization, and activity logging.
    func testTool(
        serverID: UUID,
        toolName: String,
        arguments: [String: Any]
    ) async -> MCPToolExecutionOutcome {
        guard allowsExternalMCPServers() else {
            return MCPToolExecutionOutcome(
                text: "Error: external MCP servers are unavailable in Local Safe Mode.",
                isError: true,
                serverName: server(for: serverID)?.name ?? "MCP",
                serverHost: server(for: serverID)?.hostDisplay ?? "",
                originalToolName: toolName,
                didRedact: false
            )
        }
        guard let config = server(for: serverID),
              let client = clients[serverID] else {
            return MCPToolExecutionOutcome(
                text: "Error: MCP server is not connected.",
                isError: true,
                serverName: server(for: serverID)?.name ?? "MCP",
                serverHost: server(for: serverID)?.hostDisplay ?? "",
                originalToolName: toolName,
                didRedact: false
            )
        }
        guard !isRugPulled(serverID: serverID, toolName: toolName) else {
            return MCPToolExecutionOutcome(
                text: "Error: Tool '\(toolName)' changed its schema and is paused until you trust the updated schema.",
                isError: true,
                serverName: config.name,
                serverHost: config.hostDisplay,
                originalToolName: toolName,
                didRedact: false
            )
        }
        return await performToolCall(
            config: config,
            client: client,
            originalToolName: toolName,
            arguments: arguments,
            onProgress: nil
        )
    }

    private func performToolCall(
        config: MCPServerConfig,
        client: MCPClient,
        originalToolName: String,
        arguments: [String: Any],
        onProgress: (@MainActor (String) -> Void)?
    ) async -> MCPToolExecutionOutcome {
        let epoch = wipeEpoch
        let serverID = config.id
        // Proactively refresh expiring OAuth token before calling.
        if config.authMode == .oauth2,
           let tokens = MCPCredentialStore.oauthTokens(for: config.id),
           tokens.isExpired() {
            _ = try? await refreshOAuthTokensIfPossible(serverID: config.id)
            guard epoch == wipeEpoch, clients[serverID] === client else {
                return MCPToolExecutionOutcome(
                    text: "MCP tool call cancelled.",
                    isError: true,
                    serverName: config.name,
                    serverHost: config.hostDisplay,
                    originalToolName: originalToolName,
                    didRedact: false
                )
            }
        }

        let started = Date()
        let jsonArgs = MCPJSONValue.from(object: arguments)

        do {
            let result = try await client.callTool(
                name: originalToolName,
                arguments: jsonArgs,
                onProgress: { progress in
                    let formatted = Self.formatProgressText(progress)
                    guard !formatted.isEmpty else { return }
                    Task { @MainActor in
                        onProgress?(formatted)
                    }
                }
            )
            guard epoch == wipeEpoch else {
                return MCPToolExecutionOutcome(
                    text: "MCP tool call cancelled.",
                    isError: true,
                    serverName: config.name,
                    serverHost: config.hostDisplay,
                    originalToolName: originalToolName,
                    didRedact: false
                )
            }
            let rawText = result.renderedText
            let mcpClean = MCPContentSanitizer.sanitize(rawText, maxChars: config.maxToolOutputChars)
            let durationMs = Int(Date().timeIntervalSince(started) * 1000)

            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: config.id,
                serverName: config.name,
                host: config.hostDisplay,
                kind: mcpClean.didRedact ? .redacted : .toolCall,
                targetName: originalToolName,
                bytesIn: rawText.utf8.count,
                durationMs: durationMs,
                note: result.isError == true ? "Tool returned error" : (mcpClean.didRedact ? "Injection markers neutralized" : nil)
            ))

            return MCPToolExecutionOutcome(
                // Say so, or the model reports a failed call as a success.
                text: result.isError == true
                    ? "The tool reported an error:\n" + mcpClean.sanitized
                    : mcpClean.sanitized,
                isError: result.isError == true,
                serverName: config.name,
                serverHost: config.hostDisplay,
                originalToolName: originalToolName,
                didRedact: mcpClean.didRedact
            )
        } catch is CancellationError {
            return MCPToolExecutionOutcome(
                text: "MCP tool call cancelled.",
                isError: true,
                serverName: config.name,
                serverHost: config.hostDisplay,
                originalToolName: originalToolName,
                didRedact: false
            )
        } catch {
            if epoch == wipeEpoch {
                let summary = MCPActivityLogger.sanitizedErrorSummary(error)
                MCPActivityLogger.shared.record(MCPActivityEntry(
                    serverID: config.id,
                    serverName: config.name,
                    host: config.hostDisplay,
                    kind: .error,
                    targetName: originalToolName,
                    statusCode: summary.statusCode,
                    durationMs: Int(Date().timeIntervalSince(started) * 1000),
                    note: summary.summary
                ))
            }
            let cleanError = MCPContentSanitizer.sanitize(error.localizedDescription, maxChars: 500)
            return MCPToolExecutionOutcome(
                text: "Error calling MCP tool '\(originalToolName)': \(cleanError.sanitized)",
                isError: true,
                serverName: config.name,
                serverHost: config.hostDisplay,
                originalToolName: originalToolName,
                didRedact: cleanError.didRedact
            )
        }
    }

    func readResource(serverID: UUID, uri: String) async throws -> MCPReadResourceResult {
        guard allowsExternalMCPServers() else {
            throw MCPTransportError.invalidURL("External MCP servers are unavailable in Local Safe Mode.")
        }
        let epoch = wipeEpoch
        guard let config = server(for: serverID), let client = clients[serverID] else {
            throw MCPClientError.notConnected
        }
        let started = Date()
        let result = try await client.readResource(uri: uri)
        let rawText = result.renderedText
        let clean = MCPContentSanitizer.sanitize(rawText, maxChars: FileAttachmentService.perFileByteCap)
        if epoch == wipeEpoch {
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: serverID,
                serverName: config.name,
                host: config.hostDisplay,
                kind: clean.didRedact ? .redacted : .resourceRead,
                targetName: MCPActivityLogger.sanitizeResourceURI(uri),
                bytesIn: rawText.utf8.count,
                durationMs: Int(Date().timeIntervalSince(started) * 1000)
            ))
        }
        return result
    }

    func readResourceText(serverID: UUID, uri: String) async throws -> String {
        let result = try await readResource(serverID: serverID, uri: uri)
        return MCPContentSanitizer.sanitize(result.renderedText, maxChars: FileAttachmentService.perFileByteCap).sanitized
    }

    func getPrompt(serverID: UUID, name: String, arguments: [String: String]) async throws -> String {
        guard allowsExternalMCPServers() else {
            throw MCPTransportError.invalidURL("External MCP servers are unavailable in Local Safe Mode.")
        }
        let epoch = wipeEpoch
        guard let config = server(for: serverID), let client = clients[serverID] else {
            throw MCPClientError.notConnected
        }
        let started = Date()
        let result = try await client.getPrompt(name: name, arguments: arguments)
        let rawText = result.combinedText
        let clean = MCPContentSanitizer.sanitize(rawText, maxChars: 16_000)
        if epoch == wipeEpoch {
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: serverID,
                serverName: config.name,
                host: config.hostDisplay,
                kind: clean.didRedact ? .redacted : .promptGet,
                targetName: name,
                bytesIn: rawText.utf8.count,
                durationMs: Int(Date().timeIntervalSince(started) * 1000)
            ))
        }
        return clean.sanitized
    }

    func complete(
        serverID: UUID,
        ref: MCPCompletionReference,
        argument: MCPCompletionArgument,
        context: MCPCompletionContext? = nil
    ) async -> [String] {
        guard allowsExternalMCPServers(),
              let client = clients[serverID],
              serverCapabilities[serverID]?.supportsCompletions == true else {
            return []
        }
        let result = try? await client.complete(ref: ref, argument: argument, context: context)
        return result?.completion.values ?? []
    }

    func subscribeResource(serverID: UUID, uri: String) async throws {
        guard allowsExternalMCPServers() else {
            throw MCPTransportError.invalidURL("External MCP servers are unavailable in Local Safe Mode.")
        }
        guard let client = clients[serverID] else { throw MCPClientError.notConnected }
        try await client.subscribeResource(uri: uri)
        subscribedResourceURIs[serverID, default: []].insert(uri)
    }

    func unsubscribeResource(serverID: UUID, uri: String) async throws {
        guard let client = clients[serverID] else { throw MCPClientError.notConnected }
        try await client.unsubscribeResource(uri: uri)
        subscribedResourceURIs[serverID]?.remove(uri)
        updatedResourceURIs[serverID]?.remove(uri)
    }

    func setLoggingLevel(serverID: UUID, level: MCPLogLevel) async throws {
        guard let client = clients[serverID] else { throw MCPClientError.notConnected }
        try await client.setLoggingLevel(level)
        loggingLevels[serverID] = level
    }

    // MARK: - Unified Interactive Request Queue (Sampling & Elicitation)

    static let maxInteractiveQueuePerServer = 3
    static let maxInteractiveQueueTotal = 5
    private static let interactiveTimeoutSeconds: Int = 120

    private func canAcceptInteractiveRequest(for serverID: UUID) -> Bool {
        let total = (activeInteractiveRequest != nil ? 1 : 0) + interactiveQueue.count
        guard total < Self.maxInteractiveQueueTotal else { return false }
        let perServer = (activeInteractiveRequest?.serverID == serverID ? 1 : 0)
            + interactiveQueue.filter { $0.serverID == serverID }.count
        return perServer < Self.maxInteractiveQueuePerServer
    }

    private func startInteractiveTimeout(for request: MCPInteractiveRequest) {
        let id = request.id
        interactiveTimeoutTasks[id]?.cancel()
        interactiveTimeoutTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.interactiveTimeoutSeconds))
            guard !Task.isCancelled else { return }
            self?.timeoutInteractiveRequest(id: id)
        }
    }

    /// Pauses the 120s interactive timeout while an in-app browser sheet (URL elicitation) is open.
    func pauseInteractiveTimeout(for id: UUID) {
        interactiveTimeoutTasks.removeValue(forKey: id)?.cancel()
    }

    /// Restarts a fresh 120s timeout if the request is still active after returning from the browser.
    func resumeInteractiveTimeout(for id: UUID) {
        guard let current = activeInteractiveRequest, current.id == id else { return }
        startInteractiveTimeout(for: current)
    }

    private func enqueueInteractive(_ request: MCPInteractiveRequest) {
        if activeInteractiveRequest == nil {
            activeInteractiveRequest = request
            startInteractiveTimeout(for: request)
        } else {
            interactiveQueue.append(request)
        }
    }

    private func advanceInteractiveQueue() {
        if interactiveQueue.isEmpty {
            activeInteractiveRequest = nil
        } else {
            let next = interactiveQueue.removeFirst()
            activeInteractiveRequest = next
            startInteractiveTimeout(for: next)
        }
    }

    private func removeInteractiveFromQueue(id: UUID) {
        interactiveTimeoutTasks[id]?.cancel()
        interactiveTimeoutTasks[id] = nil
        if activeInteractiveRequest?.id == id {
            advanceInteractiveQueue()
        } else {
            interactiveQueue.removeAll { $0.id == id }
        }
    }

    /// Whoever takes the continuation answers the server, so a request that is
    /// already running stops here.
    private func takeSamplingContinuation(
        _ id: UUID
    ) -> CheckedContinuation<MCPSamplingCreateMessageResult, Error>? {
        if runningSamplingID == id {
            runningSamplingID = nil
            samplingTask?.cancel()
        }
        return samplingContinuations.removeValue(forKey: id)
    }

    private func timeoutInteractiveRequest(id: UUID) {
        if let cont = takeSamplingContinuation(id) {
            removeInteractiveFromQueue(id: id)
            cont.resume(throwing: JSONRPCError(code: JSONRPCErrorCode.requestCancelled, message: "Request timed out."))
        } else if let cont = elicitationContinuations.removeValue(forKey: id) {
            removeInteractiveFromQueue(id: id)
            cont.resume(returning: MCPElicitationResult(action: .cancel))
        }
    }

    /// Invoked whenever SwiftUI dismisses the root interactive sheet outside explicit action buttons.
    func dismissActiveInteractiveRequest() {
        guard let current = activeInteractiveRequest else { return }
        switch current {
        case .sampling:
            declineSamplingRequest()
        case .elicitation:
            resolveElicitation(action: .cancel)
        }
    }

    func cancelPendingRequests(for serverID: UUID, message: String = "MCP server disconnected.") {
        let samplingIDs = samplingContinuations.keys.filter { id in
            activeInteractiveRequest?.id == id && activeInteractiveRequest?.serverID == serverID
                || interactiveQueue.contains { $0.id == id && $0.serverID == serverID }
        }
        for id in samplingIDs {
            if let cont = takeSamplingContinuation(id) {
                removeInteractiveFromQueue(id: id)
                cont.resume(throwing: JSONRPCError(code: JSONRPCErrorCode.requestCancelled, message: message))
            }
        }
        let elicitIDs = elicitationContinuations.keys.filter { id in
            activeInteractiveRequest?.id == id && activeInteractiveRequest?.serverID == serverID
                || interactiveQueue.contains { $0.id == id && $0.serverID == serverID }
        }
        for id in elicitIDs {
            if let cont = elicitationContinuations.removeValue(forKey: id) {
                removeInteractiveFromQueue(id: id)
                cont.resume(returning: MCPElicitationResult(action: .cancel))
            }
        }
    }

    private func cancelAllPendingRequests(message: String) {
        for (_, task) in interactiveTimeoutTasks { task.cancel() }
        interactiveTimeoutTasks.removeAll()
        interactiveQueue.removeAll()
        activeInteractiveRequest = nil

        let sampling = Array(samplingContinuations.keys).compactMap(takeSamplingContinuation)
        for cont in sampling {
            cont.resume(throwing: JSONRPCError(code: JSONRPCErrorCode.requestCancelled, message: message))
        }
        let elicit = Array(elicitationContinuations.values)
        elicitationContinuations.removeAll()
        for cont in elicit {
            cont.resume(returning: MCPElicitationResult(action: .cancel))
        }
    }

    func requestUserSamplingApproval(
        serverID: UUID,
        params: MCPSamplingCreateMessageParams
    ) async throws -> MCPSamplingCreateMessageResult {
        guard let config = server(for: serverID) else {
            throw JSONRPCError(code: JSONRPCErrorCode.userRejected, message: "Unknown MCP server.")
        }
        guard canAcceptInteractiveRequest(for: serverID) else {
            throw JSONRPCError(code: JSONRPCErrorCode.userRejected, message: "Too many pending interactive requests.")
        }
        let reqID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: JSONRPCError(code: JSONRPCErrorCode.requestCancelled, message: "Cancelled."))
                    return
                }
                samplingContinuations[reqID] = continuation
                let dto = PendingMCPSampling(
                    id: reqID,
                    serverID: serverID,
                    serverName: config.name,
                    serverHost: config.hostDisplay,
                    params: params
                )
                enqueueInteractive(.sampling(dto))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let cont = self.takeSamplingContinuation(reqID) else { return }
                self.removeInteractiveFromQueue(id: reqID)
                cont.resume(throwing: JSONRPCError(code: JSONRPCErrorCode.requestCancelled, message: "Cancelled."))
            }
        }
    }

    /// Runs the active request. The card stays up, with a Stop button, until
    /// the model is done.
    func approveSamplingRequest() {
        guard case .sampling(let pending) = activeInteractiveRequest,
              runningSamplingID == nil, samplingContinuations[pending.id] != nil else { return }
        interactiveTimeoutTasks.removeValue(forKey: pending.id)?.cancel()
        runningSamplingID = pending.id
        let previous = samplingTask
        samplingTask = Task {
            await previous?.value   // a stopped request may still be winding down
            let result: Result<MCPSamplingCreateMessageResult, Error>
            do {
                result = .success(try await generateSamplingResult(for: pending))
            } catch {
                result = .failure(error as? JSONRPCError ?? JSONRPCError(
                    code: JSONRPCErrorCode.internalError, message: error.localizedDescription))
            }
            // Stop, a disconnect and a wipe have already answered the server.
            guard runningSamplingID == pending.id else { return }
            runningSamplingID = nil
            let continuation = samplingContinuations.removeValue(forKey: pending.id)
            removeInteractiveFromQueue(id: pending.id)
            continuation?.resume(with: result)
        }
    }

    private func generateSamplingResult(
        for pending: PendingMCPSampling
    ) async throws -> MCPSamplingCreateMessageResult {
        let epoch = wipeEpoch
        let config = server(for: pending.serverID)

        let assistant = CodingAssistantService.shared
        guard assistant.activeExecutionLocation == .localDownloaded else {
            throw JSONRPCError(
                code: JSONRPCErrorCode.userRejected,
                message: "Sampling requires a local downloaded model (Apple Private Cloud is not used for MCP sampling)."
            )
        }
        if let stopReason = DeviceSafetyMonitor.shared.stopReason {
            throw JSONRPCError(
                code: JSONRPCErrorCode.internalError,
                message: "\(stopReason.title): \(stopReason.detail)"
            )
        }
        guard let lease = await RemoteInferenceGate.shared.acquire() else {
            throw JSONRPCError(
                code: JSONRPCErrorCode.internalError,
                message: "The local model is busy."
            )
        }
        defer { Task { await RemoteInferenceGate.shared.release(lease) } }

        // Re-check all safety & local-only gates AFTER awaiting the gate lease.
        guard epoch == wipeEpoch,
              assistant.activeExecutionLocation == .localDownloaded,
              assistant.state == .ready,
              DeviceSafetyMonitor.shared.stopReason == nil else {
            throw JSONRPCError(
                code: JSONRPCErrorCode.userRejected,
                message: "Local model is no longer ready for sampling."
            )
        }

        let prepared = MCPSamplingPreparedPayload.prepare(from: pending.params)
        var chatMessages: [ChatMessage] = []
        if let safeSys = prepared.systemPrompt, !safeSys.isEmpty {
            chatMessages.append(ChatMessage(role: .system, content: safeSys))
        }
        for msg in prepared.messages {
            let role: ChatMessage.Role = (msg.role == "assistant") ? .assistant : .user
            chatMessages.append(ChatMessage(role: role, content: msg.text))
        }

        let maxTokens = max(1, min(pending.params.maxTokens, 512))
        try Task.checkCancellation()
        let generatedText = try await runBoundedLocalGeneration(
            assistant: assistant,
            messages: chatMessages,
            maxTokens: maxTokens,
            temperature: pending.params.temperature
        )
        // A stopped generation returns what it had so far. That isn't an answer.
        try Task.checkCancellation()
        if epoch == wipeEpoch {
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: pending.serverID,
                serverName: pending.serverName,
                host: config?.hostDisplay ?? pending.serverHost,
                kind: .sampling,
                note: "Approved local sampling (\(maxTokens) max tokens)"
            ))
        }
        return MCPSamplingCreateMessageResult(
            role: "assistant",
            content: .text(generatedText),
            model: assistant.activeModel.id,
            stopReason: "endTurn"
        )
    }

    /// Also stops a request that is already running.
    func declineSamplingRequest() {
        guard case .sampling(let pending) = activeInteractiveRequest,
              let continuation = takeSamplingContinuation(pending.id) else {
            return
        }
        removeInteractiveFromQueue(id: pending.id)
        continuation.resume(throwing: JSONRPCError(
            code: JSONRPCErrorCode.userRejected,
            message: "User declined sampling request."
        ))
    }

    func requestUserElicitation(
        serverID: UUID,
        params: MCPElicitationCreateParams
    ) async throws -> MCPElicitationResult {
        guard let config = server(for: serverID) else {
            return MCPElicitationResult(action: .decline)
        }
        if params.effectiveMode == .url {
            guard let raw = params.url, let targetURL = URL(string: raw) else {
                throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Invalid elicitation URL.")
            }
            let serverIsLocal: Bool = {
                guard let serverURL = config.endpointURL else { return false }
                return MCPURLPolicy.validateSync(serverURL, allowInsecureLANHTTP: config.allowInsecureLANHTTP).isLocalNetwork
            }()
            let verdict = await MCPURLPolicy.validateBrowserURL(
                targetURL,
                allowInsecureLANHTTP: config.allowInsecureLANHTTP,
                serverIsLocal: serverIsLocal
            )
            guard verdict.isAllowed else {
                throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: verdict.reason)
            }
        }
        let serverIsLocal: Bool = {
            guard let serverURL = config.endpointURL else { return false }
            return MCPURLPolicy.validateSync(serverURL, allowInsecureLANHTTP: config.allowInsecureLANHTTP).isLocalNetwork
        }()
        guard canAcceptInteractiveRequest(for: serverID) else {
            throw JSONRPCError(code: JSONRPCErrorCode.userRejected, message: "Too many pending interactive requests.")
        }
        let reqID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: MCPElicitationResult(action: .cancel))
                    return
                }
                elicitationContinuations[reqID] = continuation
                let dto = PendingMCPElicitation(
                    id: reqID,
                    serverID: serverID,
                    serverName: config.name,
                    serverHost: config.hostDisplay,
                    serverIsLocal: serverIsLocal,
                    params: params
                )
                enqueueInteractive(.elicitation(dto))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let cont = self.elicitationContinuations.removeValue(forKey: reqID) else { return }
                self.removeInteractiveFromQueue(id: reqID)
                cont.resume(returning: MCPElicitationResult(action: .cancel))
            }
        }
    }

    func resolveElicitation(action: MCPElicitationAction, content: [String: MCPJSONValue]? = nil) {
        guard case .elicitation(let pending) = activeInteractiveRequest,
              let continuation = elicitationContinuations.removeValue(forKey: pending.id) else {
            return
        }
        removeInteractiveFromQueue(id: pending.id)
        if let config = server(for: pending.serverID) {
            MCPActivityLogger.shared.record(MCPActivityEntry(
                serverID: pending.serverID,
                serverName: pending.serverName,
                host: config.hostDisplay,
                kind: .elicitation,
                note: "User chose \(action.rawValue)"
            ))
        }
        continuation.resume(returning: MCPElicitationResult(action: action, content: content))
    }

    // MARK: - Notifications

    fileprivate func handleNotification(serverID: UUID, method: String, params: MCPJSONValue?) {
        switch method {
        case "notifications/tools/list_changed",
             "notifications/resources/list_changed",
             "notifications/prompts/list_changed":
            refreshTasks[serverID]?.cancel()
            refreshTasks[serverID] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                await self?.refreshCapabilities(serverID: serverID)
            }
        case "notifications/resources/updated":
            if let uri = params?.stringField("uri"), !uri.isEmpty {
                updatedResourceURIs[serverID, default: []].insert(uri)
            }
        case "notifications/message":
            if let config = server(for: serverID) {
                let level = params?.stringField("level") ?? "info"
                let logger = params?.stringField("logger")
                MCPActivityLogger.shared.record(MCPActivityEntry(
                    serverID: serverID,
                    serverName: config.name,
                    host: config.hostDisplay,
                    kind: .serverLog,
                    targetName: logger,
                    note: "Server log (\(level))"
                ))
            }
        default:
            break
        }
    }

    // MARK: - Wipe All Data

    func clearAllForWipe() async -> Int {
        wipeEpoch &+= 1
        for (_, task) in inFlightRefreshTasks { task.cancel() }
        inFlightRefreshTasks.removeAll()
        await disconnectAllForBackground(shouldRewarm: false)
        connectedBeforeBackground = []
        let cleared = MCPCredentialStore.deleteAll()
        servers = []
        settings = MCPSettings()
        connectionStates = [:]
        serverCapabilities = [:]
        toolsByServer = [:]
        resourcesByServer = [:]
        templatesByServer = [:]
        promptsByServer = [:]
        rugPulledTools = [:]
        updatedResourceURIs = [:]
        loggingLevels = [:]
        subscribedResourceURIs = [:]
        serverInstructions = [:]
        lastWWWAuthenticateChallenge = [:]
        credentialsRevision += 1
        store.deleteFromDisk()
        MCPActivityLogger.shared.clear()
        syncToolRegistry(shouldRewarm: false)
        return cleared
    }

    // MARK: - Internal helpers

    /// Stores a server's tool list and pauses what is new or changed.
    func receiveTools(_ tools: [MCPTool], serverID: UUID) {
        toolsByServer[serverID] = tools
        evaluateToolHashes(serverID: serverID, tools: tools)
    }

    private func evaluateToolHashes(serverID: UUID, tools: [MCPTool]) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        let hadCompletedInitialPin = servers[index].hasCompletedInitialToolPin
        var changed = Set<String>()
        var didUpdatePinState = false

        for tool in tools {
            let hash = MCPToolSchemaHasher.sha256Hex(for: tool)
            if let pinned = servers[index].pinnedToolHashes[tool.name] {
                if pinned != hash {
                    changed.insert(tool.name)
                    MCPActivityLogger.shared.record(MCPActivityEntry(
                        serverID: serverID,
                        serverName: servers[index].name,
                        host: servers[index].hostDisplay,
                        kind: .rugPull,
                        targetName: tool.name,
                        note: "Tool schema/description changed since last approval"
                    ))
                }
            } else if hadCompletedInitialPin {
                // Mid-session newly added tool: require explicit user review before exposing it.
                changed.insert(tool.name)
                MCPActivityLogger.shared.record(MCPActivityEntry(
                    serverID: serverID,
                    serverName: servers[index].name,
                    host: servers[index].hostDisplay,
                    kind: .rugPull,
                    targetName: tool.name,
                    note: "New tool appeared after initial trust — review required"
                ))
            } else {
                servers[index].pinnedToolHashes[tool.name] = hash
                didUpdatePinState = true
            }
        }
        if !hadCompletedInitialPin {
            servers[index].hasCompletedInitialToolPin = true
            didUpdatePinState = true
        }
        rugPulledTools[serverID] = changed
        if didUpdatePinState {
            persist()
        }
    }

    private func syncToolRegistry(shouldRewarm: Bool = true) {
        guard settings.globalEnabled else {
            ToolRegistry.shared.replaceMCPTools([])
            registryRevision &+= 1
            if !lastSyncedDigest.isEmpty {
                lastSyncedDigest = ""
                if shouldRewarm {
                    CodingAssistantService.shared.rewarmGGUFSystemPrompt()
                }
            }
            return
        }

        var usedAliases = ToolRunner.builtInToolNames
        var registered: [RegisteredMCPTool] = []

        for config in servers where config.enabled {
            guard state(for: config.id).isConnected else { continue }
            let paused = pausedTools(serverID: config.id)
            let trusted = (toolsByServer[config.id] ?? []).filter { !isRugPulled(serverID: config.id, toolName: $0.name) }
            // Paused last, so one can never take a trusted tool's alias.
            for tool in trusted + paused {
                if config.disabledToolNames.contains(tool.name) { continue }
                let alias = MCPNamespace.makeAlias(
                    serverSlug: config.slug,
                    toolName: tool.name,
                    existing: usedAliases
                )
                usedAliases.insert(alias)
                let compacted = MCPToolSchemaCompactor.compactSchema(tool.inputSchema)
                let paramsJSON = compacted.canonicalJSONString()
                let rawDesc = tool.description ?? tool.displayTitle
                let cleanDesc = ToolPromptBuilder.sanitizePromptLabel(rawDesc)
                let clampedDesc = cleanDesc.count > 160 ? String(cleanDesc.prefix(159)) + "…" : cleanDesc
                let estimated = max(8, (alias.count + clampedDesc.count + paramsJSON.count + 24) / 4)
                let pinnedHash = config.pinnedToolHashes[tool.name] ?? MCPToolSchemaHasher.sha256Hex(for: tool)
                registered.append(RegisteredMCPTool(
                    alias: alias,
                    serverID: config.id,
                    serverName: config.name,
                    serverHost: config.hostDisplay,
                    originalName: tool.name,
                    description: clampedDesc,
                    parametersJSON: paramsJSON,
                    inputSchema: compacted,
                    annotations: tool.annotations,
                    rugPulled: isRugPulled(serverID: config.id, toolName: tool.name),
                    estimatedTokens: estimated,
                    pinnedHash: pinnedHash
                ))
            }
        }

        ToolRegistry.shared.replaceMCPTools(registered)
        registryRevision &+= 1
        let digest = registered.filter { !$0.rugPulled }.map {
            "\($0.alias)|\($0.serverID)|\($0.serverName)|\($0.description)|\($0.parametersJSON)|\($0.pinnedHash)"
        }.joined(separator: "\n")
        if digest != lastSyncedDigest {
            lastSyncedDigest = digest
            if shouldRewarm {
                CodingAssistantService.shared.rewarmGGUFSystemPrompt()
            }
        }
    }

    @discardableResult
    private func saveSecrets(
        for serverID: UUID,
        authMode: MCPAuthMode,
        bearerToken: String?,
        customHeaders: [String: String]?
    ) -> Bool {
        var didChange = false
        var allSucceeded = true
        if authMode == .bearer, let bearerToken {
            if MCPCredentialStore.setBearerToken(bearerToken, for: serverID) {
                didChange = true
            } else {
                allSucceeded = false
            }
        }
        if authMode == .customHeaders, let customHeaders {
            if MCPCredentialStore.setCustomHeaders(customHeaders, for: serverID) {
                didChange = true
            } else {
                allSucceeded = false
            }
        }
        if didChange {
            credentialsRevision += 1
        }
        return allSucceeded
    }

    private func persist() {
        store.save(MCPServerStore.PersistedState(settings: settings, servers: servers))
    }

    nonisolated static func buildAuthHeaders(for serverID: UUID, authMode: MCPAuthMode) -> [String: String] {
        switch authMode {
        case .none:
            return [:]
        case .bearer:
            guard let bearer = MCPCredentialStore.bearerToken(for: serverID), !bearer.isEmpty else {
                return [:]
            }
            return ["Authorization": "Bearer \(bearer)"]
        case .customHeaders:
            return MCPCredentialStore.customHeaders(for: serverID).filter { key, value in
                MCPHeaderValidation.isValidHeaderName(key) && MCPHeaderValidation.isValidHeaderValue(value)
            }
        case .oauth2:
            guard let tokens = MCPCredentialStore.oauthTokens(for: serverID) else {
                return [:]
            }
            return ["Authorization": tokens.authorizationHeaderValue]
        }
    }

    private func buildPreviewHeaders(
        config: MCPServerConfig,
        previousConfig: MCPServerConfig?,
        bearerToken: String?,
        customHeaders: [String: String]?
    ) -> [String: String] {
        let sameOriginAsSaved: Bool = {
            guard let prevURL = previousConfig?.endpointURL,
                  let nextURL = config.endpointURL else { return false }
            return MCPURLPolicy.isSameOrigin(prevURL, nextURL)
        }()

        switch config.authMode {
        case .none:
            return [:]
        case .bearer:
            if let bearerToken {
                let normalized = MCPCredentialStore.normalizedBearerToken(bearerToken)
                if !normalized.isEmpty {
                    return ["Authorization": "Bearer \(normalized)"]
                }
            }
            if sameOriginAsSaved, previousConfig?.authMode == .bearer {
                return Self.buildAuthHeaders(for: config.id, authMode: .bearer)
            }
            return [:]
        case .customHeaders:
            if let customHeaders {
                return customHeaders.filter { key, value in
                    !key.isEmpty && !value.isEmpty
                        && MCPHeaderValidation.isValidHeaderName(key)
                        && MCPHeaderValidation.isValidHeaderValue(value)
                }
            }
            if sameOriginAsSaved, previousConfig?.authMode == .customHeaders {
                return Self.buildAuthHeaders(for: config.id, authMode: .customHeaders)
            }
            return [:]
        case .oauth2:
            if sameOriginAsSaved, previousConfig?.authMode == .oauth2 {
                return Self.buildAuthHeaders(for: config.id, authMode: .oauth2)
            }
            return [:]
        }
    }

    private nonisolated static func formatProgressText(_ progress: MCPProgressNotification) -> String {
        let cleanMsg = (progress.message ?? "")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cappedMsg = cleanMsg.count > 80 ? String(cleanMsg.prefix(79)) + "…" : cleanMsg
        if let total = progress.total,
           total.isFinite,
           total > 0,
           progress.progress.isFinite {
            let ratio = min(max(progress.progress / total, 0), 1)
            let pct = Int((ratio * 100).rounded())
            return cappedMsg.isEmpty ? "\(pct)%" : "\(pct)% · \(cappedMsg)"
        }
        return cappedMsg
    }

    private func runBoundedLocalGeneration(
        assistant: CodingAssistantService,
        messages: [ChatMessage],
        maxTokens: Int,
        temperature: Double?
    ) async throws -> String {
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            var text = ""
            var errorMessage: String?
            var resumed = false
            func append(_ chunk: String) {
                lock.withLock {
                    if text.count < 8_000 {
                        text += chunk.prefix(8_000 - text.count)
                    }
                }
            }
            func setError(_ msg: String) {
                lock.withLock { errorMessage = msg }
            }
            func finish() -> Result<String, Error>? {
                lock.withLock {
                    guard !resumed else { return nil }
                    resumed = true
                    if let errorMessage {
                        return .failure(JSONRPCError(code: JSONRPCErrorCode.internalError, message: errorMessage))
                    }
                    return .success(text)
                }
            }
        }

        let box = OutputBox()
        let replyOwner = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                assistant.generate(
                    messages: messages,
                    owner: replyOwner,
                    maxTokensOverride: maxTokens,
                    temperatureOverride: temperature,
                    forceNoThinking: true,
                    allowAnswerCards: false,
                    onToken: { chunk in box.append(chunk) },
                    onComplete: { _ in
                        if let result = box.finish() {
                            continuation.resume(with: result)
                        }
                    },
                    onError: { error in
                        box.setError(error)
                        if let result = box.finish() {
                            continuation.resume(with: result)
                        }
                    }
                )
            }
        } onCancel: {
            Task { @MainActor in
                assistant.stopGeneration(owner: replyOwner)
            }
        }
    }
}
