import Foundation
import MCPCore

struct MCPActivityEntry: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case connect
        case toolsList
        case toolCall
        case resourceRead
        case promptGet
        case sampling
        case elicitation
        case oauth
        case rugPull
        case redacted
        case serverLog
        case error
    }

    let id: UUID
    let timestamp: Date
    let serverID: UUID?
    let serverName: String
    let host: String
    let kind: Kind
    let targetName: String?
    let statusCode: Int?
    let bytesIn: Int?
    let durationMs: Int?
    let note: String?

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        serverID: UUID?,
        serverName: String,
        host: String,
        kind: Kind,
        targetName: String? = nil,
        statusCode: Int? = nil,
        bytesIn: Int? = nil,
        durationMs: Int? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.serverID = serverID
        self.serverName = Self.clamp(serverName, max: 120)
        self.host = Self.clamp(host, max: 120)
        self.kind = kind
        self.targetName = targetName.map { Self.clamp($0, max: 160) }
        self.statusCode = statusCode
        self.bytesIn = bytesIn
        self.durationMs = durationMs
        self.note = note.map { Self.clamp($0, max: 240) }
    }

    private static func clamp(_ raw: String, max limit: Int) -> String {
        let cleaned = raw
            .unicodeScalars
            .map { ($0.value < 0x20 || $0.value == 0x7F) ? " " : String($0) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > limit else { return cleaned }
        return String(cleaned.prefix(limit)) + "…"
    }
}

/// On-device metadata-only audit log for MCP operations.
/// Never stores auth tokens, custom headers, tool arguments, tool output,
/// prompt contents, query strings, raw HTTP error bodies, or resource payloads.
@MainActor
final class MCPActivityLogger: ObservableObject {
    static let shared = MCPActivityLogger()

    @Published private(set) var entries: [MCPActivityEntry] = []

    private let maxEntries = 500
    private let maxFileBytes = 1_000_000
    private var saveTask: Task<Void, Never>?
    private var lastServerLogAt: [UUID: Date] = [:]

    private static var fileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport
            .appendingPathComponent("MCP", isDirectory: true)
            .appendingPathComponent("activity.json")
    }

    private init() {
        load()
    }

    func record(_ entry: MCPActivityEntry) {
        if entry.kind == .serverLog, let serverID = entry.serverID {
            let now = Date()
            if let last = lastServerLogAt[serverID], now.timeIntervalSince(last) < 0.5 {
                return
            }
            lastServerLogAt[serverID] = now
        }
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        scheduleSave()
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        saveNow()
    }

    func clear() {
        saveTask?.cancel()
        saveTask = nil
        lastServerLogAt.removeAll()
        entries = []
        try? FileManager.default.removeItem(at: Self.fileURL)
    }

    /// Strips query, fragment, and embedded credentials from resource URIs before logging.
    static func sanitizeResourceURI(_ raw: String) -> String {
        guard var components = URLComponents(string: raw) else {
            return raw.split(separator: "?", maxSplits: 1).first
                .flatMap { $0.split(separator: "#", maxSplits: 1).first }
                .map(String.init) ?? "resource"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? raw
    }

    /// Converts an error into metadata-only status/category text without raw body snippets
    /// or server-supplied strings that might echo tool arguments or private data.
    static func sanitizedErrorSummary(_ error: Error) -> (statusCode: Int?, summary: String) {
        if let transport = error as? MCPTransportError {
            switch transport {
            case .invalidURL: return (nil, "Invalid or blocked URL")
            case .unauthorized: return (401, "Authorization required")
            case .sessionExpired: return (404, "Session expired")
            case .methodNotAllowed: return (405, "Method not allowed")
            case .notFound: return (404, "Endpoint not found")
            case .httpStatus(let code, _): return (code, "HTTP error \(code)")
            case .unexpectedContentType: return (nil, "Unexpected response content type")
            case .responseTooLarge: return (nil, "Response exceeded size limit")
            case .endpointMissing: return (nil, "SSE endpoint missing")
            case .crossOriginEndpoint: return (nil, "Blocked cross-origin endpoint")
            case .tlsPinMismatch: return (nil, "TLS pin mismatch")
            case .disconnected: return (nil, "Disconnected")
            case .timeout: return (nil, "Request timed out")
            }
        }
        if let rpc = error as? JSONRPCError {
            return (nil, "JSON-RPC error \(rpc.code)")
        }
        if let oauth = error as? MCPOAuthError {
            switch oauth {
            case .discoveryFailed: return (nil, "OAuth discovery failed")
            case .insecureEndpoint: return (nil, "Insecure OAuth endpoint blocked")
            case .dynamicRegistrationUnavailable: return (nil, "Dynamic registration unavailable")
            case .registrationFailed: return (nil, "OAuth registration failed")
            case .invalidAuthorizationURL: return (nil, "Invalid authorization URL")
            case .stateMismatch: return (nil, "OAuth state mismatch")
            case .missingAuthorizationCode: return (nil, "Missing authorization code")
            case .tokenExchangeFailed: return (nil, "OAuth token exchange failed")
            case .refreshUnavailable: return (nil, "OAuth refresh unavailable")
            case .serverError(let code, _): return (nil, "OAuth error \(code)")
            }
        }
        if let clientErr = error as? MCPClientError {
            switch clientErr {
            case .notConnected: return (nil, "Not connected")
            case .unsupportedProtocolVersion: return (nil, "Unsupported protocol version")
            case .invalidResponse: return (nil, "Invalid response")
            case .paginationLimitExceeded: return (nil, "Pagination limit exceeded")
            }
        }
        if let urlErr = error as? URLError {
            return (nil, "Network error (\(urlErr.code.rawValue))")
        }
        if error is CancellationError {
            return (nil, "Cancelled")
        }
        return (nil, "Operation failed")
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.fileURL),
              let decoded = try? JSONDecoder().decode([MCPActivityEntry].self, from: data) else {
            return
        }
        entries = Array(decoded.prefix(maxEntries))
    }

    private func saveNow() {
        var trimmed = Array(entries.prefix(maxEntries))
        let encoder = JSONEncoder()
        var encodedData: Data?

        while !trimmed.isEmpty {
            guard let data = try? encoder.encode(trimmed) else { return }
            if data.count <= maxFileBytes {
                encodedData = data
                break
            }
            if trimmed.count == 1 {
                // Single oversized entry: drop it instead of recursing forever.
                trimmed.removeAll()
                break
            }
            trimmed = Array(trimmed.prefix(trimmed.count / 2))
        }

        if trimmed.count != entries.count {
            entries = trimmed
        }
        let url = Self.fileURL
        guard let data = encodedData else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        var resourceURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? resourceURL.setResourceValues(values)
    }
}
