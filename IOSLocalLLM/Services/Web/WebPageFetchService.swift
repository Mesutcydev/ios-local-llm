import Foundation
import Network

// MARK: - WebPageFetchService
// Fetches a single public URL safely. Hard ceilings:
//   • 2 MB response body, enforced while bytes arrive
//   • Every redirect hop validated for SSRF
//   • 15 s request timeout / 20 s resource timeout
//   • Accept allowlist: html / text / json / markdown / xhtml
//
// Uses `URLSessionConfiguration.ephemeral` so no cookies persist across runs.

public actor WebPageFetchService {

    private let validator: URLSafetyValidator
    private let limiter: WebRateLimiter
    private let extractor: WebContentExtractor
    private let session: URLSession
    private let delegate: WebRedirectGuard

    public init(validator: URLSafetyValidator, limiter: WebRateLimiter, extractor: WebContentExtractor) {
        self.validator = validator
        self.limiter = limiter
        self.extractor = extractor

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 20
        cfg.httpAdditionalHeaders = [
            "User-Agent": "ios-local-llm/1.0 (Web Tool; +on-device)",
            "Accept": "text/html, text/plain, application/json, text/markdown, application/xhtml+xml"
        ]
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.waitsForConnectivity = false
        cfg.urlCache = nil

        let guardDelegate = WebRedirectGuard(validator: validator, recordsRemoteAddresses: true)
        self.delegate = guardDelegate
        self.session = URLSession(configuration: cfg, delegate: guardDelegate, delegateQueue: nil)
    }

    /// Fetches and extracts `url`. Direct-URL fetches skip robots.txt (per spec).
    public func fetch(_ url: URL, isDirectUserURL: Bool = false, allowOnCellular: Bool = false) async throws -> WebFetchedPage {
        // 1. Rate-limit per host first so any backoff sleep occurs BEFORE DNS
        //    validation, minimizing the DNS-rebinding TOCTOU window.
        let host = url.host ?? ""
        let allowed = await limiter.consumeBudgetAndWait(forHost: host)
        if !allowed { throw WebToolError.rateLimited(retryAfter: nil) }

        // 2. SSRF / scheme / host gate — double-checked immediately before connect.
        let verdict = await validator.validateStable(url)
        if !verdict.isSafe {
            throw WebToolError.blockedByURLValidator(reason: verdict.reason)
        }

        // 3. Issue the request.
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.allowsCellularAccess = allowOnCellular

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch let urlError as URLError {
            if urlError.networkUnavailableReason == .cellular {
                throw WebToolError.cellularBlocked
            }
            if urlError.code == .notConnectedToInternet {
                if !allowOnCellular, await WebNetworkPathCheck.isCellularOnly() {
                    throw WebToolError.cellularBlocked
                }
                throw WebToolError.offline
            }
            if urlError.code == .timedOut {
                throw WebToolError.timeout
            }
            throw urlError
        }
        defer {
            bytes.task.cancel()
            delegate.discardRemoteAddresses(for: bytes.task)
        }

        guard let http = response as? HTTPURLResponse else {
            throw WebToolError.parsingFailed(reason: "non-HTTP response")
        }

        // 4. Status / content-type gating.
        if http.statusCode == 429 {
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap { TimeInterval($0) }
            throw WebToolError.rateLimited(retryAfter: retry)
        }
        if !(200...299).contains(http.statusCode) {
            throw WebToolError.parsingFailed(reason: "status \(http.statusCode)")
        }
        let ctRaw = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let ct = ctRaw.lowercased()
        let allowed_ct = ["text/html", "text/plain", "application/json",
                          "text/markdown", "application/xhtml+xml", "text/xml"]
        if !allowed_ct.contains(where: { ct.hasPrefix($0) }) {
            throw WebToolError.unsupportedContentType(ctRaw.isEmpty ? "unknown" : ctRaw)
        }

        // Bound the decoded response while receiving, including chunked bodies.
        let maximumBytes = 2 * 1024 * 1024
        if response.expectedContentLength > Int64(maximumBytes) {
            throw WebToolError.tooLarge(bytes: Int(clamping: response.expectedContentLength))
        }
        let data = try await Self.collectBounded(bytes, maximumBytes: maximumBytes)

        // DNS can change between validateStable() and URLSession's own lookup
        // at connect (rebinding). Await the metrics callback (synchronizing
        // with URLSession's delegate queue so this never races fail-open) and
        // inspect the address it actually connected to before the body leaves.
        // Fail closed when a non-proxied request lacks remote-address metrics.
        let remoteOutcome = await delegate.awaitRemoteAddresses(for: bytes.task)
        if let ip = remoteOutcome.addresses.first(where: URLSafetyValidator.isPrivateOrReserved) {
            throw WebToolError.blockedByURLValidator(reason: "connected to private/reserved IP \(ip)")
        }
        if !remoteOutcome.metricsVerified {
            throw WebToolError.blockedByURLValidator(reason: "could not verify remote server IP address")
        }

        let finalURL = http.url ?? url
        let finalVerdict = await validator.validateStable(finalURL)
        if !finalVerdict.isSafe {
            throw WebToolError.blockedByURLValidator(reason: "final URL blocked: \(finalVerdict.reason)")
        }

        // 6. Extract.
        let extracted = await extractor.extract(
            data: data, contentType: ct,
            requestURL: url, finalURL: finalURL,
            statusCode: http.statusCode
        )
        return extracted
    }

    static func collectBounded<Bytes: AsyncSequence>(
        _ bytes: Bytes, maximumBytes: Int
    ) async throws -> Data where Bytes.Element == UInt8 {
        try Task.checkCancellation()
        var data = Data()
        data.reserveCapacity(min(max(0, maximumBytes), 64 * 1024))
        for try await byte in bytes {
            if data.count.isMultiple(of: 16_384) { try Task.checkCancellation() }
            guard data.count < maximumBytes else {
                throw WebToolError.tooLarge(bytes: data.count + 1)
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

}

// Adapted from the reference project's streaming fetch and redirect guard.
// Kept shared so search providers receive the same redirect validation.
final class WebRedirectGuard: NSObject, URLSessionTaskDelegate {
    struct RemoteAddressOutcome: Sendable {
        let addresses: [String]
        let allProxied: Bool
        let metricsVerified: Bool

        static let unverified = RemoteAddressOutcome(
            addresses: [],
            allProxied: false,
            metricsVerified: false
        )
    }

    private enum MetricsSlot {
        case collected(RemoteAddressOutcome)
        case waiting(CheckedContinuation<RemoteAddressOutcome, Never>)
        case completedEmpty
        case discarded
    }

    private let validator: URLSafetyValidator
    private let lock = NSLock()
    private var metricsByTask: [Int: MetricsSlot] = [:]
    private let recordsRemoteAddresses: Bool

    init(validator: URLSafetyValidator, recordsRemoteAddresses: Bool = false) {
        self.validator = validator
        self.recordsRemoteAddresses = recordsRemoteAddresses
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard recordsRemoteAddresses else { return }
        // A proxy's own address may be private; only non-proxied origin hops
        // expose the destination IP. Fail closed if any non-proxied transaction
        // omitted `remoteAddress` or if no transactions were recorded at all.
        let transactions = metrics.transactionMetrics
        let nonProxied = transactions.filter { !$0.isProxyConnection }
        let allProxied = !transactions.isEmpty && nonProxied.isEmpty
        let ips = nonProxied.compactMap { $0.remoteAddress?.split(separator: "%").first.map(String.init) }
        let verified = allProxied || (!nonProxied.isEmpty && ips.count == nonProxied.count)
        let outcome = RemoteAddressOutcome(
            addresses: ips,
            allProxied: allProxied,
            metricsVerified: verified
        )
        let waiter: CheckedContinuation<RemoteAddressOutcome, Never>? = lock.withLock {
            let taskID = task.taskIdentifier
            switch metricsByTask[taskID] {
            case .waiting(let cont):
                metricsByTask.removeValue(forKey: taskID)
                return cont
            case .discarded:
                metricsByTask.removeValue(forKey: taskID)
                return nil
            case .collected, .completedEmpty, .none:
                pruneOverflowLocked()
                metricsByTask[taskID] = .collected(outcome)
                return nil
            }
        }
        waiter?.resume(returning: outcome)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard recordsRemoteAddresses else { return }
        let waiter: CheckedContinuation<RemoteAddressOutcome, Never>? = lock.withLock {
            let taskID = task.taskIdentifier
            switch metricsByTask[taskID] {
            case .waiting(let cont):
                metricsByTask.removeValue(forKey: taskID)
                return cont
            case .discarded:
                metricsByTask.removeValue(forKey: taskID)
                return nil
            case .collected:
                return nil
            case .completedEmpty, .none:
                pruneOverflowLocked()
                metricsByTask[taskID] = .completedEmpty
                return nil
            }
        }
        waiter?.resume(returning: .unverified)
    }

    /// Awaits the remote addresses `task` actually connected to, synchronizing
    /// with `didFinishCollecting` so fast streams never race ahead of metrics.
    func awaitRemoteAddresses(for task: URLSessionTask) async -> RemoteAddressOutcome {
        guard recordsRemoteAddresses else { return .unverified }
        let taskID = task.taskIdentifier
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: RemoteAddressOutcome? = lock.withLock {
                    switch metricsByTask.removeValue(forKey: taskID) {
                    case .collected(let outcome):
                        return outcome
                    case .completedEmpty, .discarded:
                        return .unverified
                    case .waiting(let old):
                        old.resume(returning: .unverified)
                        metricsByTask[taskID] = .waiting(continuation)
                        return nil
                    case .none:
                        if task.state == .completed || task.state == .canceling {
                            // Task already finished without metrics callback.
                            return .unverified
                        }
                        metricsByTask[taskID] = .waiting(continuation)
                        return nil
                    }
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            let waiter: CheckedContinuation<RemoteAddressOutcome, Never>? = lock.withLock {
                if case .waiting(let cont) = metricsByTask[taskID] {
                    metricsByTask[taskID] = .discarded
                    return cont
                }
                return nil
            }
            waiter?.resume(returning: .unverified)
        }
    }

    /// Releases any stored or future metrics for `task` on early-exit paths so
    /// failed or cancelled fetches cannot leak entries.
    func discardRemoteAddresses(for task: URLSessionTask) {
        guard recordsRemoteAddresses else { return }
        let taskID = task.taskIdentifier
        let waiter: CheckedContinuation<RemoteAddressOutcome, Never>? = lock.withLock {
            switch metricsByTask[taskID] {
            case .collected, .completedEmpty:
                metricsByTask.removeValue(forKey: taskID)
                return nil
            case .waiting(let cont):
                metricsByTask[taskID] = .discarded
                return cont
            case .discarded:
                return nil
            case .none:
                if task.state != .completed {
                    pruneOverflowLocked()
                    metricsByTask[taskID] = .discarded
                }
                return nil
            }
        }
        waiter?.resume(returning: .unverified)
    }

    private func pruneOverflowLocked() {
        guard metricsByTask.count >= 64 else { return }
        let removable = metricsByTask.keys.sorted().filter { key in
            if case .waiting = metricsByTask[key] { return false }
            return true
        }
        for key in removable.prefix(metricsByTask.count - 32) {
            metricsByTask.removeValue(forKey: key)
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let originalHost = task.originalRequest?.url?.host?.lowercased()
        let originalScheme = (task.originalRequest?.url ?? response.url)?.scheme?.lowercased()
        Task {
            completionHandler(await validatedRedirectRequest(
                request,
                originalHost: originalHost,
                originalScheme: originalScheme
            ))
        }
    }

    func validatedRedirectRequest(
        _ request: URLRequest,
        originalHost: String? = nil,
        originalScheme: String? = nil
    ) async -> URLRequest? {
        guard let url = request.url else { return nil }
        // Reject HTTPS -> HTTP scheme downgrades so encrypted requests cannot
        // be silently downgraded to cleartext on redirect.
        if originalScheme?.lowercased() == "https", url.scheme?.lowercased() != "https" {
            return nil
        }
        let verdict = await validator.validateStable(url)
        guard verdict.isSafe else { return nil }
        // Strip API-key / auth headers on cross-host redirects and reject
        // cross-host redirects carrying a request body so search provider
        // credentials or payloads cannot leak to redirected third-party hosts.
        if let originalHost, url.host?.lowercased() != originalHost.lowercased() {
            if request.httpBody != nil || request.httpBodyStream != nil {
                return nil
            }
            var sanitized = request
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "X-Subscription-Token")
            sanitized.setValue(nil, forHTTPHeaderField: "x-api-key")
            return sanitized
        }
        return request
    }
}
