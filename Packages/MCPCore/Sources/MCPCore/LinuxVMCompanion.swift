import Foundation

// MARK: - Linux VM companion (vzrmcp `/api/v1/vm*`)
//
// vzrmcp exposes a persistent Linux sandbox through the MCP tools `vm_*` and
// `browser_*`, and a small REST companion that reports the machine's state and
// serves the browser's screen. MCP itself has no cheap "latest frame" call
// (its resource returns a full PNG every time), so a live preview reads the
// companion instead: resized JPEG frames with ETag/304.

/// The `vm_*` / `browser_*` tool family.
public enum LinuxVMTool {
    /// What a tool acts on, so a preview can show the matching surface.
    public enum Surface: Equatable, Sendable { case machine, terminal, screen }

    private static let surfaces: [String: Surface] = [
        "vm_status": .machine, "vm_start": .machine, "vm_stop": .machine, "vm_task": .machine,
        "vm_exec": .terminal, "vm_read_file": .terminal, "vm_write_file": .terminal, "vm_list_files": .terminal,
        "browser_open": .screen, "browser_read": .screen, "browser_click": .screen, "browser_type": .screen,
        "browser_scroll": .screen, "browser_eval": .screen, "browser_back": .screen, "browser_reload": .screen,
    ]

    public static func surface(for toolName: String) -> Surface? { surfaces[toolName] }

    /// `browser_click` alone is not enough: other MCP servers (Playwright, for
    /// one) use the same names. A server hosts the VM when it also offers
    /// `vm_status`.
    public static func serverHostsVM(toolNames: some Sequence<String>) -> Bool {
        toolNames.contains("vm_status")
    }
}

/// `GET /api/v1/vm`.
public struct LinuxVMStatus: Equatable, Sendable {
    public enum State: String, Sendable {
        case notCreated = "not_created"
        case buildingImage = "building_image"
        case starting, running, stopped, error
        case unknown
    }

    public struct Command: Equatable, Sendable, Identifiable {
        public let id: String
        public let command: String
        public let output: String
        public let exitCode: Int?
        public let durationMs: Int
        public let ok: Bool
    }

    public let state: State
    public let detail: String
    public let cpus: Int
    public let memoryMB: Int
    public let pageURL: String
    public let pageTitle: String
    public let screenAvailable: Bool
    /// Changes whenever a browser action changed the page.
    public let screenRevision: Int
    /// Oldest first.
    public let history: [Command]

    public static let maxMemoryMB = 1_048_576
    public static let maxHistoryEntries = 100

    public var isBusy: Bool { state == .buildingImage || state == .starting }
    public var hasScreen: Bool { state == .running && screenAvailable }

    public init?(data: Data) {
        struct Payload: Decodable {
            struct Entry: Decodable {
                let at: Double?
                let command: String?
                let output: String?
                let exit_code: Double?
                let duration_ms: Double?
                let ok: Bool?
            }
            struct Machine: Decodable {
                let state: String?
                let detail: String?
                let cpus: Double?
                let memory_mb: Double?
                let browser_url: String?
                let browser_title: String?
                let screen_available: Bool?
                let screen_rev: Double?
                let history: [Entry]?
            }
            let machine: Machine
        }
        guard let machine = (try? JSONDecoder().decode(Payload.self, from: data))?.machine else { return nil }
        // Int(Double) traps outside Int's range, and the numbers are the server's.
        func int(_ value: Double?) -> Int { value.flatMap { Int(exactly: $0.rounded()) } ?? 0 }

        state = State(rawValue: machine.state ?? "") ?? .unknown
        detail = machine.detail ?? ""
        cpus = min(max(int(machine.cpus), 0), 1_024)
        memoryMB = min(max(int(machine.memory_mb), 0), Self.maxMemoryMB)
        let url = (machine.browser_url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        pageURL = url == "about:blank" ? "" : url
        pageTitle = (machine.browser_title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        screenAvailable = machine.screen_available ?? false
        screenRevision = int(machine.screen_rev)
        let parsedHistory: [Command] = (machine.history ?? []).enumerated().compactMap { index, entry in
            guard let command = entry.command, !command.isEmpty else { return nil }
            return Command(
                id: "\(entry.at ?? Double(index))|\(command)",
                command: command,
                output: entry.output ?? "",
                exitCode: entry.exit_code.map { int($0) },
                durationMs: int(entry.duration_ms),
                ok: entry.ok ?? false
            )
        }
        history = parsedHistory.count > Self.maxHistoryEntries
            ? Array(parsedHistory.suffix(Self.maxHistoryEntries))
            : parsedHistory
    }
}

/// Talks to the companion on the MCP server's own origin with the server's own
/// credentials, TLS pin and redirect rules. Nothing is cached or written to disk.
public final class LinuxVMCompanionClient: Sendable {
    public enum Failure: Error, Equatable {
        /// The server has no VM companion (404).
        case unsupported
        /// The server refused these credentials for the VM (401/403).
        case denied
        case blocked(String)
        case badResponse
    }

    public enum Frame: Equatable, Sendable {
        case image(Data, etag: String)
        case notModified
        /// The browser has not drawn anything yet.
        case none
    }

    public struct ControlGrant: Equatable, Sendable {
        public let token: String
        public let expiresAt: Date
    }

    public enum Input: Equatable, Sendable {
        /// Position in thousandths of the page's visible width and height.
        case tap(x: Double, y: Double)
        case scroll(dy: Int)
        case type(String)
        case key(String)
        case back, reload
    }

    private static let maxFrameBytes = 8 * 1024 * 1024
    private static let maxStatusBytes = 1024 * 1024
    public static let maxControlLifetimeSeconds: TimeInterval = 120

    private let base: URL
    private let allowInsecureLANHTTP: Bool
    private let securityDelegate: MCPURLSessionDelegate
    private let session: URLSession
    private let authHeaderProvider: MCPAuthHeaderProvider

    public init(
        endpointURL: URL,
        allowInsecureLANHTTP: Bool,
        pinnedFingerprint: String?,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        authHeaderProvider: @escaping MCPAuthHeaderProvider
    ) {
        base = Self.companionBase(for: endpointURL)
        self.allowInsecureLANHTTP = allowInsecureLANHTTP
        self.authHeaderProvider = authHeaderProvider
        sessionConfiguration.urlCache = nil
        sessionConfiguration.httpCookieStorage = nil
        let delegate = MCPURLSessionDelegate(
            pinnedFingerprint: pinnedFingerprint,
            pinnedOrigin: endpointURL,
            allowInsecureLANHTTP: allowInsecureLANHTTP
        )
        self.securityDelegate = delegate
        session = URLSession(
            configuration: sessionConfiguration,
            delegate: delegate,
            delegateQueue: nil
        )
    }

    deinit { session.invalidateAndCancel() }

    /// `https://host:7740/mcp?x=1` → `https://host:7740/api/v1/vm`. Scheme, host
    /// and port never change, so credentials stay on the origin they belong to.
    static func companionBase(for endpoint: URL) -> URL {
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/mcp") { path.removeLast(4) }
        parts.path = path + "/api/v1/vm"
        parts.query = nil
        parts.fragment = nil
        return parts.url ?? endpoint
    }

    /// Call once before polling: applies the same address policy as the MCP transport.
    public func validate() async throws {
        let verdict = await MCPURLPolicy.validate(base, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard verdict.isAllowed else { throw Failure.blocked(verdict.reason) }
    }

    public func status() async throws -> LinuxVMStatus {
        let (data, _) = try await send(URLRequest(url: base), limit: Self.maxStatusBytes)
        guard let status = LinuxVMStatus(data: data) else { throw Failure.badResponse }
        return status
    }

    public func frame(width: Int, etag: String?) async throws -> Frame {
        let url = base.appendingPathComponent("screen").appending(queryItems: [
            URLQueryItem(name: "w", value: String(width)),
            URLQueryItem(name: "format", value: "jpeg"),
        ])
        var request = URLRequest(url: url)
        if let etag, !etag.isEmpty { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        do {
            let (data, http) = try await send(request, limit: Self.maxFrameBytes, accept: "image/jpeg")
            if http.statusCode == 304 { return .notModified }
            guard MCPHTTPHelpers.contentTypeBase(in: http) == "image/jpeg" else {
                throw Failure.badResponse
            }
            return .image(data, etag: http.value(forHTTPHeaderField: "ETag") ?? "")
        } catch Failure.unsupported {
            return .none
        }
    }

    /// Asks for the short-lived token that lets a person's own taps reach the
    /// VM's browser. Call only after they confirmed.
    public func requestControl(now: Date = Date()) async throws -> ControlGrant {
        struct Payload: Decodable { let token: String?; let expires_in: Double? }
        let data = try await post("control", body: [:])
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let token = payload.token, !token.isEmpty else { throw Failure.denied }
        let lifetime = min(max(payload.expires_in ?? Self.maxControlLifetimeSeconds, 1), Self.maxControlLifetimeSeconds)
        return ControlGrant(token: token, expiresAt: now.addingTimeInterval(lifetime))
    }

    public func send(_ input: Input, token: String) async throws {
        var body: [String: MCPJSONValue] = ["token": .string(token)]
        switch input {
        case .tap(let x, let y):
            body["action"] = .string("tap")
            body["x"] = .double(min(max(x, 0), 1000))
            body["y"] = .double(min(max(y, 0), 1000))
        case .scroll(let dy):
            body["action"] = .string("scroll")
            body["dy"] = .int(Int64(min(max(dy, -4000), 4000)))
        case .type(let text):
            body["action"] = .string("type")
            body["text"] = .string(String(text.prefix(2000)))
        case .key(let key):
            body["action"] = .string("key")
            body["key"] = .string(key)
        case .back: body["action"] = .string("back")
        case .reload: body["action"] = .string("reload")
        }
        struct Reply: Decodable { let error: String? }
        let data = try await post("input", body: body)
        // An expired token comes back as 200 with an error message.
        if let error = (try? JSONDecoder().decode(Reply.self, from: data))?.error,
           error.localizedCaseInsensitiveContains("token") {
            throw Failure.denied
        }
    }

    // MARK: Transport

    private func post(_ path: String, body: [String: MCPJSONValue]) async throws -> Data {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(MCPJSONValue.object(body))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, limit: Self.maxStatusBytes).0
    }

    private func send(
        _ request: URLRequest, limit: Int, accept: String = "application/json"
    ) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        MCPHeaderValidation.applyCustomHeaders(try await authHeaderProvider(), to: &request)
        request.setValue(accept, forHTTPHeaderField: "Accept")

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if securityDelegate.pinFailed {
                throw MCPTransportError.tlsPinMismatch
            }
            throw error
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.badResponse }
        switch http.statusCode {
        case 200..<300: break
        case 304: return (Data(), http)
        case 401, 403: throw Failure.denied
        case 404: throw Failure.unsupported
        default: throw Failure.badResponse
        }
        let data = try await MCPHTTPHelpers.readBody(
            from: bytes, expectedContentLength: http.expectedContentLength, limitBytes: limit
        )
        return (data, http)
    }
}
