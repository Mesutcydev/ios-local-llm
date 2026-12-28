import CryptoKit
import Darwin
import Foundation

// MARK: - MCP URL & Redirect Security Policy

public struct MCPURLVerdict: Equatable, Sendable {
    public let isAllowed: Bool
    public let reason: String
    public let isLocalNetwork: Bool
    public let resolvedIPs: [String]

    public init(isAllowed: Bool, reason: String, isLocalNetwork: Bool = false, resolvedIPs: [String] = []) {
        self.isAllowed = isAllowed
        self.reason = reason
        self.isLocalNetwork = isLocalNetwork
        self.resolvedIPs = resolvedIPs
    }
}

public enum MCPURLPolicy {
    private static let metadataHosts: Set<String> = [
        "169.254.169.254",
        "169.254.170.2",
        "169.254.170.23",
        "100.100.100.200",
        "metadata.google.internal",
        "metadata.goog",
        "metadata.aws.internal",
        "fd00:ec2::254",
        "fd00:ec2::23"
    ]

    /// Validates a user-configured MCP server or OAuth URL.
    /// - HTTPS is allowed for both public and local/LAN endpoints.
    /// - Plaintext HTTP is allowed ONLY when `allowInsecureLANHTTP == true` AND
    ///   the host (and every resolved IP) is strictly loopback/local/LAN.
    /// - Cloud metadata endpoints, unspecified addresses (`0.0.0.0/8`, `::`),
    ///   non-standard IPv4 literals, and URLs with embedded credentials are always blocked.
    public static func validate(
        _ url: URL,
        allowInsecureLANHTTP: Bool,
        resolveDNS: Bool = true
    ) async -> MCPURLVerdict {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .init(isAllowed: false, reason: "URL scheme must be https (or opt-in http for LAN).")
        }
        if url.user != nil || url.password != nil {
            return .init(isAllowed: false, reason: "URLs with embedded credentials are not allowed.")
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            return .init(isAllowed: false, reason: "URL is missing a host.")
        }
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else {
            return .init(isAllowed: false, reason: "URL is missing a host.")
        }
        if isNonCanonicalIPv4Literal(host) {
            return .init(isAllowed: false, reason: "Non-standard numeric IPv4 addresses are not allowed.")
        }
        if isMetadataTarget(host: host) || isUnspecifiedIP(host) {
            return .init(isAllowed: false, reason: "Cloud metadata and unspecified addresses are blocked.")
        }

        let hostIsLiteralIP = isIPLiteral(host)
        let hostIsLocalName = host == "localhost" || host.hasSuffix(".local")
        var resolvedIPs: [String] = []

        if hostIsLiteralIP {
            resolvedIPs = [host]
        } else if resolveDNS {
            resolvedIPs = await resolve(host: host, timeoutSeconds: 5)
        }

        for ip in resolvedIPs {
            if isMetadataIP(ip) || isUnspecifiedIP(ip) {
                return .init(isAllowed: false, reason: "Host resolves to a blocked cloud metadata or unspecified IP.", resolvedIPs: resolvedIPs)
            }
        }

        let isLocal: Bool
        if hostIsLiteralIP {
            isLocal = isLocalOrLANIP(host)
        } else if !resolvedIPs.isEmpty {
            isLocal = resolvedIPs.allSatisfy(isLocalOrLANIP)
        } else {
            isLocal = hostIsLocalName
        }

        if scheme == "http" {
            guard allowInsecureLANHTTP else {
                return .init(
                    isAllowed: false,
                    reason: "Plaintext HTTP requires enabling 'Allow plain HTTP on local network' for this server.",
                    isLocalNetwork: isLocal,
                    resolvedIPs: resolvedIPs
                )
            }
            guard isLocal else {
                return .init(
                    isAllowed: false,
                    reason: "Plaintext HTTP is permitted only for local/LAN addresses, never public hosts.",
                    isLocalNetwork: false,
                    resolvedIPs: resolvedIPs
                )
            }
        }

        return .init(isAllowed: true, reason: "ok", isLocalNetwork: isLocal, resolvedIPs: resolvedIPs)
    }

    /// Validates a target URL against network safety rules and prevents a public
    /// server (`serverIsLocal == false`) from directing requests to local/LAN targets.
    public static func validate(
        _ url: URL,
        allowInsecureLANHTTP: Bool,
        serverIsLocal: Bool,
        resolveDNS: Bool = true
    ) async -> MCPURLVerdict {
        let base = await validate(url, allowInsecureLANHTTP: allowInsecureLANHTTP, resolveDNS: resolveDNS)
        guard base.isAllowed else { return base }
        if !serverIsLocal && base.isLocalNetwork {
            return .init(
                isAllowed: false,
                reason: "A public MCP server cannot direct requests to a local network address.",
                isLocalNetwork: true,
                resolvedIPs: base.resolvedIPs
            )
        }
        return base
    }

    /// Validates a URL supplied by an MCP server for URL-mode elicitation.
    /// Blocks non-http(s), embedded credentials, metadata/unspecified IPs,
    /// public plaintext HTTP, and local/LAN URLs initiated by public servers.
    public static func validateBrowserURL(
        _ url: URL,
        allowInsecureLANHTTP: Bool,
        serverIsLocal: Bool,
        resolveDNS: Bool = true
    ) async -> MCPURLVerdict {
        let base = await validate(url, allowInsecureLANHTTP: allowInsecureLANHTTP, resolveDNS: resolveDNS)
        guard base.isAllowed else { return base }
        if !serverIsLocal && base.isLocalNetwork {
            return .init(
                isAllowed: false,
                reason: "A public MCP server cannot direct you to a local network URL.",
                isLocalNetwork: true,
                resolvedIPs: base.resolvedIPs
            )
        }
        return base
    }

    /// Synchronous validation for UI validation and literal-host checks.
    public static func validateSync(_ url: URL, allowInsecureLANHTTP: Bool) -> MCPURLVerdict {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .init(isAllowed: false, reason: "Unsupported URL scheme.")
        }
        if url.user != nil || url.password != nil {
            return .init(isAllowed: false, reason: "URLs with embedded credentials are not allowed.")
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            return .init(isAllowed: false, reason: "URL is missing a host.")
        }
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else {
            return .init(isAllowed: false, reason: "URL is missing a host.")
        }
        if isNonCanonicalIPv4Literal(host) {
            return .init(isAllowed: false, reason: "Non-standard numeric IPv4 addresses are not allowed.")
        }
        if isMetadataTarget(host: host) || isUnspecifiedIP(host) {
            return .init(isAllowed: false, reason: "Cloud metadata and unspecified addresses are blocked.")
        }
        let isLocal: Bool
        if isIPLiteral(host) {
            isLocal = isLocalOrLANIP(host)
        } else {
            isLocal = host == "localhost" || host.hasSuffix(".local")
        }
        if scheme == "http" && (!allowInsecureLANHTTP || !isLocal) {
            return .init(
                isAllowed: false,
                reason: isLocal
                    ? "Plaintext HTTP requires enabling 'Allow plain HTTP on local network' for this server."
                    : "Plaintext HTTP is permitted only for local/LAN addresses, never public hosts.",
                isLocalNetwork: isLocal
            )
        }
        return .init(isAllowed: true, reason: "ok", isLocalNetwork: isLocal)
    }

    public static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard let schemeA = a.scheme?.lowercased(),
              let schemeB = b.scheme?.lowercased(),
              schemeA == schemeB,
              let hostA = a.host.map(normalizeHost),
              let hostB = b.host.map(normalizeHost),
              !hostA.isEmpty,
              hostA == hostB else {
            return false
        }
        let portA = a.port ?? (schemeA == "https" ? 443 : 80)
        let portB = b.port ?? (schemeB == "https" ? 443 : 80)
        return portA == portB
    }

    public static func isMetadataTarget(host: String) -> Bool {
        let lower = normalizeHost(host)
        if metadataHosts.contains(lower) { return true }
        return isMetadataIP(lower)
    }

    public static func isMetadataIP(_ ip: String) -> Bool {
        let normalized = stripZone(normalizeHost(ip))
        if metadataHosts.contains(normalized) {
            return true
        }
        if normalized.contains(":") {
            guard let bytes = ipv6Bytes(normalized) else { return false }
            if let embedded = embeddedIPv4(from: bytes), isMetadataIPv4Bytes(embedded) {
                return true
            }
            // AWS IPv6 IMDS fd00:ec2::254 and EKS fd00:ec2::23
            if bytes[0] == 0xfd, bytes[1] == 0x00, bytes[2] == 0x0e, bytes[3] == 0xc2,
               bytes[4...13].allSatisfy({ $0 == 0 }) {
                if (bytes[14] == 0x02 && bytes[15] == 0x54) || (bytes[14] == 0x00 && bytes[15] == 0x23) {
                    return true
                }
            }
            return false
        }
        if let v4 = ipv4Bytes(normalized) {
            return isMetadataIPv4Bytes(v4)
        }
        return false
    }

    public static func isUnspecifiedIP(_ ip: String) -> Bool {
        let normalized = stripZone(normalizeHost(ip))
        if normalized.contains(":") {
            guard let bytes = ipv6Bytes(normalized) else { return false }
            if bytes.allSatisfy({ $0 == 0 }) { return true }
            if let embedded = embeddedIPv4(from: bytes), embedded[0] == 0 { return true }
            return false
        }
        if let v4 = ipv4Bytes(normalized) {
            return v4[0] == 0
        }
        return false
    }

    /// True for loopback, RFC 1918 private IPv4, link-local IPv4/IPv6 (excluding metadata), and IPv6 ULA.
    public static func isLocalOrLANIP(_ ip: String) -> Bool {
        let normalized = stripZone(normalizeHost(ip))
        guard !isMetadataIP(normalized), !isUnspecifiedIP(normalized) else { return false }
        if normalized.contains(":") {
            guard let bytes = ipv6Bytes(normalized) else { return false }
            // ::1 loopback
            if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes[15] == 1 { return true }
            // fc00::/7 ULA
            if bytes[0] & 0xfe == 0xfc { return true }
            // fe80::/10 link-local
            if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { return true }
            // Embedded IPv4 (::ffff:a.b.c.d, ::ffff:0:a.b.c.d, NAT64 64:ff9b::a.b.c.d)
            if let embedded = embeddedIPv4(from: bytes) {
                return isLocalOrLANIPv4Bytes(embedded)
            }
            return false
        }
        guard let v4 = ipv4Bytes(normalized) else { return false }
        return isLocalOrLANIPv4Bytes(v4)
    }

    private static func isMetadataIPv4Bytes(_ parts: [UInt8]) -> Bool {
        guard parts.count == 4 else { return false }
        let (a, b, c, d) = (parts[0], parts[1], parts[2], parts[3])
        if a == 169 && b == 254 && c == 169 && d == 254 { return true } // AWS/GCP/Azure IMDS
        if a == 169 && b == 254 && c == 170 && (d == 2 || d == 23) { return true } // ECS / EKS
        if a == 100 && b == 100 && c == 100 && d == 200 { return true } // Alibaba Cloud
        return false
    }

    private static func isLocalOrLANIPv4Bytes(_ parts: [UInt8]) -> Bool {
        guard parts.count == 4, !isMetadataIPv4Bytes(parts) else { return false }
        let a = parts[0], b = parts[1]
        if a == 127 { return true }                          // 127.0.0.0/8 loopback
        if a == 10 { return true }                           // 10.0.0.0/8 RFC 1918
        if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 RFC 1918
        if a == 192 && b == 168 { return true }              // 192.168.0.0/16 RFC 1918
        if a == 169 && b == 254 { return true }              // 169.254.0.0/16 link-local (metadata already excluded)
        return false
    }

    public static func isIPLiteral(_ host: String) -> Bool {
        let normalized = stripZone(normalizeHost(host))
        var v4 = in_addr()
        if inet_pton(AF_INET, normalized, &v4) == 1 { return true }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, normalized, &v6) == 1 { return true }
        return false
    }

    /// Detects integer (`2852039166`), hex (`0xa9fea9fe`), octal (`0251.0376.0251.0376`),
    /// or shorthand (`169.254.43518`) IPv4 literals accepted by `inet_aton` / Darwin resolver.
    private static func isNonCanonicalIPv4Literal(_ host: String) -> Bool {
        guard !host.isEmpty, !host.contains(":") else { return false }
        var strict = in_addr()
        if inet_pton(AF_INET, host, &strict) == 1 {
            return false // Canonical dotted-quad decimal
        }
        var lax = in_addr()
        return inet_aton(host, &lax) == 1
    }

    private static func normalizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    private static func stripZone(_ ip: String) -> String {
        guard let idx = ip.firstIndex(of: "%") else { return ip }
        return String(ip[..<idx])
    }

    private static func ipv4Bytes(_ ip: String) -> [UInt8]? {
        let fields = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4,
              fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            return nil
        }
        let parts = fields.compactMap { UInt8($0) }
        return parts.count == 4 ? parts : nil
    }

    private static func ipv6Bytes(_ ip: String) -> [UInt8]? {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, ip, &addr) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: addr) { Array($0) }
        return bytes.count == 16 ? bytes : nil
    }

    private static func embeddedIPv4(from bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count == 16 else { return nil }
        // ::ffff:a.b.c.d
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return Array(bytes[12...15])
        }
        // ::ffff:0:a.b.c.d (IPv4-translated RFC 2765)
        if bytes[0..<8].allSatisfy({ $0 == 0 }), bytes[8] == 0xff, bytes[9] == 0xff, bytes[10] == 0, bytes[11] == 0 {
            return Array(bytes[12...15])
        }
        // 64:ff9b::a.b.c.d (NAT64 RFC 6052)
        if bytes[0] == 0x00, bytes[1] == 0x64, bytes[2] == 0xff, bytes[3] == 0x9b,
           bytes[4..<12].allSatisfy({ $0 == 0 }) {
            return Array(bytes[12...15])
        }
        return nil
    }

    public static func isValidTLSPin(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.hasPrefix("sha256:"), normalized.utf8.count == 71 else { return false }
        return normalized.dropFirst(7).utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private final class OneShotFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        func claim() -> Bool {
            lock.withLock {
                if resumed { return false }
                resumed = true
                return true
            }
        }
    }

    private static func resolve(host: String, timeoutSeconds: TimeInterval) async -> [String] {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
                let flag = OneShotFlag()
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                    if flag.claim() {
                        continuation.resume(returning: [])
                    }
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    var hints = addrinfo()
                    hints.ai_family = AF_UNSPEC
                    hints.ai_socktype = SOCK_STREAM
                    var info: UnsafeMutablePointer<addrinfo>?
                    let status = getaddrinfo(host, nil, &hints, &info)
                    guard status == 0, let head = info else {
                        if flag.claim() { continuation.resume(returning: []) }
                        return
                    }
                    defer { freeaddrinfo(head) }
                    var ips: [String] = []
                    var current: UnsafeMutablePointer<addrinfo>? = head
                    while let node = current?.pointee {
                        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(
                            node.ai_addr,
                            node.ai_addrlen,
                            &buffer,
                            socklen_t(buffer.count),
                            nil,
                            0,
                            NI_NUMERICHOST
                        ) == 0 {
                            let ip = String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
                            if !ip.isEmpty { ips.append(ip) }
                        }
                        current = node.ai_next
                    }
                    if flag.claim() { continuation.resume(returning: ips) }
                }
            }
        } onCancel: {
            // Timeout guard guarantees the continuation resumes promptly.
        }
    }
}

// MARK: - URLSession Security Delegate (TLS Pinning + DNS-Checked Redirect Guard)

public final class MCPURLSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let pinnedFingerprint: String?
    private let pinnedOrigin: URL?
    private let allowInsecureLANHTTP: Bool
    private let enforceSameOriginRedirects: Bool
    private let blockLocalNetworkTargets: Bool
    private var _pinFailed = false

    public var pinFailed: Bool {
        lock.withLock { _pinFailed }
    }

    public init(
        pinnedFingerprint: String? = nil,
        pinnedOrigin: URL? = nil,
        allowInsecureLANHTTP: Bool = false,
        enforceSameOriginRedirects: Bool = true,
        blockLocalNetworkTargets: Bool = false
    ) {
        let trimmed = pinnedFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.pinnedFingerprint = (trimmed?.isEmpty == false) ? trimmed : nil
        self.pinnedOrigin = pinnedOrigin
        self.allowInsecureLANHTTP = allowInsecureLANHTTP
        self.enforceSameOriginRedirects = enforceSameOriginRedirects
        self.blockLocalNetworkTargets = blockLocalNetworkTargets
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let expected = pinnedFingerprint else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if let pinnedOrigin {
            let spaceHost = challenge.protectionSpace.host.lowercased()
            let spacePort = challenge.protectionSpace.port
            var comps = URLComponents()
            comps.scheme = challenge.protectionSpace.`protocol`?.lowercased() ?? "https"
            comps.host = spaceHost
            comps.port = spacePort > 0 ? spacePort : nil
            if let spaceURL = comps.url, !MCPURLPolicy.isSameOrigin(pinnedOrigin, spaceURL) {
                completionHandler(.performDefaultHandling, nil)
                return
            }
        }
        guard MCPURLPolicy.isValidTLSPin(expected) else {
            setPinFailed()
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
        guard let leaf = chain?.first else {
            setPinFailed()
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let certData = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: certData)
        let computed = "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
        if constantTimeEqual(computed, expected) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            setPinFailed()
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let targetURL = request.url else {
            return nil
        }
        let originalURL = task.originalRequest?.url ?? response.url
        if let origScheme = originalURL?.scheme?.lowercased(),
           origScheme == "https",
           targetURL.scheme?.lowercased() == "http" {
            return nil // Never allow HTTPS -> HTTP downgrade redirect
        }
        let verdict = await MCPURLPolicy.validate(targetURL, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard verdict.isAllowed else {
            return nil
        }
        if blockLocalNetworkTargets && verdict.isLocalNetwork {
            return nil
        }
        if let originalURL, !MCPURLPolicy.isSameOrigin(originalURL, targetURL) {
            if enforceSameOriginRedirects {
                return nil
            }
            var sanitized = request
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Mcp-Session-Id")
            return sanitized
        }
        // URLSession may drop Authorization on same-origin redirects (e.g. /mcp -> /mcp/).
        // Re-apply it only when the redirect stays strictly on the same origin.
        var redirected = request
        if redirected.value(forHTTPHeaderField: "Authorization") == nil,
           let auth = task.originalRequest?.value(forHTTPHeaderField: "Authorization") {
            redirected.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        return redirected
    }

    private func setPinFailed() {
        lock.withLock { _pinFailed = true }
    }

    private func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(SHA256.hash(data: Data(lhs.utf8)))
        let b = Array(SHA256.hash(data: Data(rhs.utf8)))
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}
