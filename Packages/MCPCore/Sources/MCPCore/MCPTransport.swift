import Foundation

public enum MCPTransportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case streamableHTTP
    case legacySSE

    public var id: String { rawValue }
}

public enum MCPTransportError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case unauthorized(MCPWWWAuthenticateChallenge?)
    case sessionExpired
    case methodNotAllowed
    case notFound
    case httpStatus(Int, String)
    case unexpectedContentType(String)
    case responseTooLarge(limitBytes: Int)
    case endpointMissing
    case crossOriginEndpoint(String)
    case tlsPinMismatch
    case disconnected
    case timeout

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let reason):
            return reason
        case .unauthorized(let challenge):
            if let description = challenge?.errorDescription, !description.isEmpty {
                return "Authentication required: \(description)"
            }
            return "Authentication required by the MCP server."
        case .sessionExpired:
            return "The MCP session expired."
        case .methodNotAllowed:
            return "HTTP method not allowed by the MCP server."
        case .notFound:
            return "MCP endpoint was not found."
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "MCP server returned HTTP \(code)." : "MCP server returned HTTP \(code): \(detail)"
        case .unexpectedContentType(let value):
            return "Unexpected MCP response content type '\(value)'."
        case .responseTooLarge(let limit):
            return "MCP response exceeded the \(limit)-byte safety limit."
        case .endpointMissing:
            return "Legacy SSE server did not send an endpoint event before timing out."
        case .crossOriginEndpoint(let host):
            return "Rejected cross-origin MCP message endpoint '\(host)'."
        case .tlsPinMismatch:
            return "Server TLS certificate fingerprint does not match the pinned value."
        case .disconnected:
            return "Disconnected from MCP server."
        case .timeout:
            return "MCP request timed out."
        }
    }
}

public typealias MCPAuthHeaderProvider = @Sendable () async throws -> [String: String]

public protocol MCPTransport: Sendable {
    var messages: AsyncThrowingStream<JSONRPCMessage, Error> { get }
    func currentSessionID() async -> String?
    func start() async throws
    func startInboundStreamIfSupported() async
    func updateProtocolVersion(_ version: String) async
    func send(_ payload: Data) async throws
    func close() async
}

/// Public RFC 9110 header validation shared between transports and app settings UI.
public enum MCPHeaderValidation {
    /// Reserved, hop-by-hop, and MCP transport headers that user-supplied custom headers must never override.
    public static let forbiddenCustomHeaderNames: Set<String> = [
        "authorization",
        "host",
        "content-length",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "upgrade",
        "content-type",
        "accept",
        "mcp-session-id",
        "mcp-protocol-version"
    ]

    public static func isValidHeaderName(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= 128 else { return false }
        let lowered = raw.lowercased()
        if forbiddenCustomHeaderNames.contains(lowered) { return false }
        // RFC 9110 tchar
        return raw.utf8.allSatisfy { b in
            (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) ||
            [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126].contains(b)
        }
    }

    public static func isValidHeaderValue(_ raw: String) -> Bool {
        guard raw.utf8.count <= 4096 else { return false }
        return !raw.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v < 0x20 || v == 0x7F
        }
    }

    public static func applyCustomHeaders(_ headers: [String: String], to request: inout URLRequest) {
        for (key, value) in headers {
            let isAuth = key.caseInsensitiveCompare("Authorization") == .orderedSame
            guard (isValidHeaderName(key) || isAuth),
                  isValidHeaderValue(value) else {
                continue
            }
            if !isAuth && forbiddenCustomHeaderNames.contains(key.lowercased()) {
                continue
            }
            request.setValue(value, forHTTPHeaderField: key)
        }
    }
}

/// Shared helper for reading a response body safely with a hard byte ceiling.
enum MCPHTTPHelpers {
    static let maxResponseBytes = 4 * 1024 * 1024

    static func readBody(
        from asyncBytes: URLSession.AsyncBytes,
        expectedContentLength: Int64 = -1,
        limitBytes: Int = maxResponseBytes
    ) async throws -> Data {
        if expectedContentLength > Int64(limitBytes) {
            throw MCPTransportError.responseTooLarge(limitBytes: limitBytes)
        }
        var data = Data()
        for try await byte in asyncBytes {
            try Task.checkCancellation()
            data.append(byte)
            if data.count > limitBytes {
                throw MCPTransportError.responseTooLarge(limitBytes: limitBytes)
            }
        }
        return data
    }

    static func consumeSSEStream(
        from asyncBytes: URLSession.AsyncBytes,
        onMetadata: (@Sendable (_ id: String?, _ retry: Int?) async -> Void)? = nil,
        onEvent: @Sendable (SSEEvent) async -> Void
    ) async throws {
        var parser = SSEParser()
        var chunk = Data()
        chunk.reserveCapacity(4096)
        var lastSeenID: String?
        var lastSeenRetry: Int?

        for try await byte in asyncBytes {
            try Task.checkCancellation()
            chunk.append(byte)
            // Flush on LF/CR immediately so interactive SSE events aren't delayed,
            // and cap chunk size for long lines.
            if byte == 0x0A || byte == 0x0D || chunk.count >= 4096 {
                let events = try parser.feed(chunk)
                chunk.removeAll(keepingCapacity: true)
                if let onMetadata, parser.lastID != lastSeenID || parser.lastRetry != lastSeenRetry {
                    lastSeenID = parser.lastID
                    lastSeenRetry = parser.lastRetry
                    await onMetadata(lastSeenID, lastSeenRetry)
                }
                for event in events {
                    await onEvent(event)
                }
            }
        }
        if !chunk.isEmpty {
            let events = try parser.feed(chunk)
            if let onMetadata, parser.lastID != lastSeenID || parser.lastRetry != lastSeenRetry {
                lastSeenID = parser.lastID
                lastSeenRetry = parser.lastRetry
                await onMetadata(lastSeenID, lastSeenRetry)
            }
            for event in events {
                await onEvent(event)
            }
        }
        _ = try parser.finish()
    }

    static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if let keyString = key as? String, keyString.caseInsensitiveCompare(name) == .orderedSame {
                return value as? String ?? String(describing: value)
            }
        }
        return nil
    }

    static func contentTypeBase(in response: HTTPURLResponse) -> String {
        let raw = headerValue("Content-Type", in: response) ?? ""
        return raw.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    static func mapStatusError(
        _ response: HTTPURLResponse,
        body: Data,
        hasSession: Bool
    ) -> MCPTransportError {
        let snippet = String(decoding: body.prefix(240), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch response.statusCode {
        case 401:
            let header = headerValue("WWW-Authenticate", in: response)
            return .unauthorized(header.flatMap(MCPWWWAuthenticateChallenge.parse))
        case 404:
            if hasSession { return .sessionExpired }
            return .notFound
        case 405:
            return .methodNotAllowed
        default:
            return .httpStatus(response.statusCode, snippet)
        }
    }
}
