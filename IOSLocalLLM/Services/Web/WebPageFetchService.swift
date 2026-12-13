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

        let guardDelegate = WebRedirectGuard(validator: validator, recordsRemoteAddresses: true)
        self.delegate = guardDelegate
        self.session = URLSession(configuration: cfg, delegate: guardDelegate, delegateQueue: nil)
    }

    /// Fetches and extracts `url`. Direct-URL fetches skip robots.txt (per spec).
    public func fetch(_ url: URL, isDirectUserURL: Bool = false) async throws -> WebFetchedPage {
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

        let (bytes, response) = try await session.bytes(for: req)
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
        if let ip = await delegate.awaitRemoteAddresses(for: bytes.task)
            .first(where: URLSafetyValidator.isPrivateOrReserved) {
            throw WebToolError.blockedByURLValidator(reason: "connected to private/reserved IP \(ip)")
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
    private enum MetricsSlot {
        case collected([String])
        case waiting(CheckedContinuation<[String], Never>)
        case completedEmpty
        case discarded
    }

    private let validator: URLSafetyValidator
    private let lock = NSLock()
    private var metricsByTask: [Int: MetricsSlot] = [:]
    /// Only the page fetcher reads these; search sessions would just pile them up.
    private let recordsRemoteAddresses: Bool

    init(validator: URLSafetyValidator, recordsRemoteAddresses: Bool = false) {
        self.validator = validator
        self.recordsRemoteAddresses = recordsRemoteAddresses
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard recordsRemoteAddresses else { return }
        // A proxy's own address may be private; only the origin hop counts.
        let ips = metrics.transactionMetrics
            .filter { !$0.isProxyConnection }
            .compactMap { $0.remoteAddress?.split(separator: "%").first.map(String.init) }
        let waiter: CheckedContinuation<[String], Never>? = lock.withLock {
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
                metricsByTask[taskID] = .collected(ips)
                return nil
            }
        }
        waiter?.resume(returning: ips)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard recordsRemoteAddresses else { return }
        let waiter: CheckedContinuation<[String], Never>? = lock.withLock {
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
        waiter?.resume(returning: [])
    }

    /// Awaits the remote addresses `task` actually connected to, synchronizing
    /// with `didFinishCollecting` so fast streams never race ahead of metrics.
    func awaitRemoteAddresses(for task: URLSessionTask) async -> [String] {
        guard recordsRemoteAddresses else { return [] }
        let taskID = task.taskIdentifier
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: [String]? = lock.withLock {
                    switch metricsByTask.removeValue(forKey: taskID) {
                    case .collected(let ips):
                        return ips
                    case .completedEmpty, .discarded:
                        return []
                    case .waiting(let old):
                        old.resume(returning: [])
                        metricsByTask[taskID] = .waiting(continuation)
                        return nil
                    case .none:
                        if task.state == .completed || task.state == .canceling {
                            // Task already finished without metrics callback.
                            return []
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
            let waiter: CheckedContinuation<[String], Never>? = lock.withLock {
                if case .waiting(let cont) = metricsByTask[taskID] {
                    metricsByTask[taskID] = .discarded
                    return cont
                }
                return nil
            }
            waiter?.resume(returning: [])
        }
    }

    /// Releases any stored or future metrics for `task` on early-exit paths so
    /// failed or cancelled fetches cannot leak entries.
    func discardRemoteAddresses(for task: URLSessionTask) {
        guard recordsRemoteAddresses else { return }
        let taskID = task.taskIdentifier
        let waiter: CheckedContinuation<[String], Never>? = lock.withLock {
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
        waiter?.resume(returning: [])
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
        Task {
            completionHandler(await validatedRedirectRequest(request, originalHost: originalHost))
        }
    }

    func validatedRedirectRequest(_ request: URLRequest, originalHost: String? = nil) async -> URLRequest? {
        guard let url = request.url else { return nil }
        let verdict = await validator.validateStable(url)
        guard verdict.isSafe else { return nil }
        // Strip API-key / auth headers on cross-host redirects so search
        // provider credentials cannot leak to redirected third-party hosts.
        if let originalHost, url.host?.lowercased() != originalHost {
            var sanitized = request
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "X-Subscription-Token")
            sanitized.setValue(nil, forHTTPHeaderField: "x-api-key")
            return sanitized
        }
        return request
    }
}
