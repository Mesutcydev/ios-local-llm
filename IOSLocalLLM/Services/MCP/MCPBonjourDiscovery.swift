import Foundation
import MCPCore
import Observation

// MARK: - Discovered Hub Models

struct MCPDiscoveredEndpoint: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let url: URL
    let version: String?
    let appName: String?
    let packs: [String]

    var hostPortDisplay: String {
        let host = url.host ?? url.absoluteString
        if let port = url.port { return "\(host):\(port)" }
        return host
    }
}

struct MCPHubDiscoveryMetadata: Equatable, Sendable {
    let name: String
    let version: String
    let authRequired: Bool
    let enabledPacks: [String]
    let toolCount: Int
}

// MARK: - Redirect-Rejecting Delegate

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - Nearby _mcp._tcp Bonjour Discovery

/// Zero-dependency Bonjour browser for `_mcp._tcp.` hubs on the local Wi-Fi network.
///
/// Only started while the Add MCP Server editor is visible (`onAppear` / `onDisappear`)
/// and never at app launch. Requires `_mcp._tcp` in `NSBonjourServices`.
@MainActor
@Observable
final class MCPBonjourDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private(set) var discoveredServers: [MCPDiscoveredEndpoint] = []
    private(set) var isSearching: Bool = false
    private(set) var lastError: String?

    @ObservationIgnored private let browser = NetServiceBrowser()
    @ObservationIgnored private var resolving: [NetService] = []
    @ObservationIgnored private var servicesByKey: [String: MCPDiscoveredEndpoint] = [:]

    override init() {
        super.init()
        browser.delegate = self
    }

    func start(serviceType: String = "_mcp._tcp.") {
        stop()
        lastError = nil
        servicesByKey.removeAll()
        discoveredServers = []
        isSearching = true
        browser.searchForServices(ofType: serviceType, inDomain: "local.")
    }

    func stop() {
        browser.stop()
        for service in resolving {
            service.stop()
            service.delegate = nil
        }
        resolving.removeAll()
        isSearching = false
    }

    private func serviceKey(_ service: NetService) -> String {
        "\(service.name)|\(service.type)|\(service.domain)"
    }

    private func handleFound(_ service: NetService) {
        let key = serviceKey(service)
        guard !resolving.contains(where: { serviceKey($0) == key }) else { return }
        service.delegate = self
        resolving.append(service)
        service.resolve(withTimeout: 8.0)
    }

    private func handleRemoved(_ service: NetService) {
        let key = serviceKey(service)
        servicesByKey.removeValue(forKey: key)
        resolving.removeAll { serviceKey($0) == key }
        publishSorted()
    }

    private func handleResolved(_ service: NetService) {
        guard let hostRaw = service.hostName, service.port > 0 else { return }
        let host = hostRaw.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return }

        let txt = service.txtRecordData().map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        func txtString(_ key: String) -> String? {
            txt[key].flatMap { String(data: $0, encoding: .utf8) }
        }

        let pathRaw = txtString("path") ?? "/mcp"
        let normalizedPath = pathRaw.hasPrefix("/") ? pathRaw : "/\(pathRaw)"
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = service.port
        components.path = normalizedPath
        guard let url = components.url else { return }

        let packs = txtString("packs")?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty } ?? []

        let key = serviceKey(service)
        let endpoint = MCPDiscoveredEndpoint(
            id: key,
            name: service.name,
            url: url,
            version: txtString("version"),
            appName: txtString("app"),
            packs: packs
        )
        servicesByKey[key] = endpoint
        publishSorted()
    }

    private func publishSorted() {
        discoveredServers = servicesByKey.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - Optional /api/v1/discovery Probe

    /// Queries unauthenticated `/api/v1/discovery` metadata from a local MCP hub
    /// after validating the endpoint against `MCPURLPolicy`. Never follows redirects.
    nonisolated static func probeDiscoveryMetadata(
        endpointURL: URL,
        allowInsecureLANHTTP: Bool
    ) async -> MCPHubDiscoveryMetadata? {
        let verdict = await MCPURLPolicy.validate(endpointURL, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard verdict.isAllowed else { return nil }

        guard var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        components.path = "/api/v1/discovery"
        components.query = nil
        components.fragment = nil
        guard let discoveryURL = components.url else { return nil }

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5

        let delegate = NoRedirectSessionDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: discoveryURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let maxDiscoveryBytes = 128 * 1024
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200 else {
                return nil
            }
            if http.expectedContentLength > Int64(maxDiscoveryBytes) {
                return nil
            }
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                data.append(byte)
                if data.count > maxDiscoveryBytes {
                    return nil
                }
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = (name?.isEmpty == false) ? name! : host
            let version = (json["version"] as? String) ?? ""
            let authRequired = (json["auth_required"] as? Bool) ?? (json["authRequired"] as? Bool) ?? false
            let enabledPacks = (json["enabled_packs"] as? [String]) ?? (json["enabledPacks"] as? [String]) ?? []
            let toolCount: Int = {
                if let intVal = json["tool_count"] as? Int { return intVal }
                if let intVal = json["toolCount"] as? Int { return intVal }
                if let numVal = json["tool_count"] as? NSNumber { return numVal.intValue }
                if let numVal = json["toolCount"] as? NSNumber { return numVal.intValue }
                return 0
            }()
            return MCPHubDiscoveryMetadata(
                name: resolvedName,
                version: version,
                authRequired: authRequired,
                enabledPacks: enabledPacks,
                toolCount: max(0, toolCount)
            )
        } catch {
            return nil
        }
    }

    // MARK: - NetServiceBrowserDelegate

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        nonisolated(unsafe) let svc = service
        Task { @MainActor [weak self] in
            self?.handleFound(svc)
        }
    }

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        nonisolated(unsafe) let svc = service
        Task { @MainActor [weak self] in
            self?.handleRemoved(svc)
        }
    }

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        Task { @MainActor [weak self] in
            self?.isSearching = false
            self?.lastError = "Bonjour search failed (\(errorDict))."
        }
    }

    // MARK: - NetServiceDelegate

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        nonisolated(unsafe) let svc = sender
        Task { @MainActor [weak self] in
            self?.handleResolved(svc)
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        nonisolated(unsafe) let svc = sender
        Task { @MainActor [weak self] in
            guard let self else { return }
            let key = self.serviceKey(svc)
            self.resolving.removeAll { self.serviceKey($0) == key }
        }
    }
}
