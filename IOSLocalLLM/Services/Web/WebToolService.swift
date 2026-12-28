import Foundation
import Network

// MARK: - WebToolService
// The public entry point for the Web Tool. Orchestrates:
//   decide → permission → search → fetch (parallel, capped) →
//   extract → sanitize → rerank → compress → return WebContextPackage
//
// Never calls the local LLM. Never sends chat history off-device.
// Naming rule: this file says "Web Tool", never "the model browses".

@MainActor
public final class WebToolService: ObservableObject {

    public static let shared = WebToolService()

    @Published public private(set) var phase: Phase = .idle

    public enum Phase: Equatable {
        case idle
        case awaitingPermission
        case searching
        case fetching(done: Int, total: Int)
        case ready(WebContextPackage)
        case failed(String)

        public static func == (lhs: Phase, rhs: Phase) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle),
                 (.awaitingPermission, .awaitingPermission),
                 (.searching, .searching): return true
            case (.fetching(let a, let b), .fetching(let c, let d)):
                return a == c && b == d
            case (.ready(let a), .ready(let b)):
                return a.approxTokenCount == b.approxTokenCount
                    && a.citations.count == b.citations.count
            case (.failed(let a), .failed(let b)): return a == b
            default: return false
            }
        }
    }

    // Settings persisted as JSON in UserDefaults (key keeps it scoped).
    private let settingsKey = "codelens.webtool.settings.v1"
    private let persistSettings: Bool
    private let pageCollector: (@MainActor (QueryOrURL) async throws -> [WebFetchedPage])?
    private var pendingWork: [UUID: Task<Result<WebContextPackage, WebToolError>, Never>] = [:]
    private var activeRunID: UUID?
    @Published public var settings: WebToolSettings = WebToolSettings() {
        didSet { if persistSettings { saveSettings() } }
    }

    private let decision = WebToolDecisionEngine()
    private let validator = URLSafetyValidator()
    private let extractor = WebContentExtractor()
    private let sanitizer = WebContentSanitizer()
    private let limiter = WebRateLimiter()
    private lazy var search = WebSearchService(validator: validator)
    private lazy var fetcher = WebPageFetchService(validator: validator,
                                                    limiter: limiter,
                                                    extractor: extractor)
    private let reranker = WebPassageReranker()
    private let allowsExternalWebAccess: @MainActor () -> Bool

    init(persistSettings: Bool = true,
         allowsExternalWebAccess: @escaping @MainActor () -> Bool = { AgeAssuranceService.shared.allowsExternalWebAccess },
         pageCollector: (@MainActor (QueryOrURL) async throws -> [WebFetchedPage])? = nil) {
        self.persistSettings = persistSettings
        self.allowsExternalWebAccess = allowsExternalWebAccess
        self.pageCollector = pageCollector
        if persistSettings { loadSettings() }
    }

    // MARK: - Public API

    /// Returns the routing decision for `message`. The caller (chat view)
    /// handles the permission sheet UI; we only return what's needed.
    public func decide(for message: String) -> WebToolDecision {
        guard allowsExternalWebAccess() else {
            return .noWebNeeded(reason: "Web Access is unavailable in Local Safe Mode.")
        }
        return decision.decide(message: message, settings: settings)
    }

    /// Executes the Web Tool against `payload` and returns a `WebContextPackage`
    /// the prompt builder can stitch into the system prompt. Caller is
    /// responsible for permission gating BEFORE calling this.
    public func runWebTool(for payload: QueryOrURL, originalMessage: String) async -> Result<WebContextPackage, WebToolError> {
        guard allowsExternalWebAccess() else {
            phase = .idle
            return .failure(.webAccessDisabled)
        }
        guard settings.mode != .off, settings.hasAcceptedPrivacyDisclosure else {
            phase = .awaitingPermission
            return .failure(.permissionDenied)
        }
        cancel()
        let id = UUID()
        activeRunID = id
        let work = Task { await performWebTool(for: payload, originalMessage: originalMessage) }
        pendingWork[id] = work
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        pendingWork.removeValue(forKey: id)
        guard activeRunID == id else { return .failure(.cancelled) }
        activeRunID = nil
        if case .failure(.cancelled) = result { phase = .idle }
        return result
    }

    private func performWebTool(for payload: QueryOrURL, originalMessage: String) async -> Result<WebContextPackage, WebToolError> {
        do {
            await limiter.resetRequestBudget()
            try Task.checkCancellation()
            phase = .searching
            let pages = try await collectPages(payload: payload)
            try Task.checkCancellation()
            guard !pages.isEmpty else {
                phase = .failed("No usable web sources.")
                return .failure(.noResults)
            }
            // 4. Sanitize each page's extracted text AND metadata fields.
            var sanitized: [WebFetchedPage] = []
            sanitized.reserveCapacity(pages.count)
            for page in pages {
                guard WebSearchService.isValidWebURL(page.finalURL) else { continue }
                let result = sanitizer.sanitize(page.extractedText)
                let titleOutcome = sanitizer.sanitize(page.title)
                let siteOutcome = sanitizer.sanitize(page.siteName)
                let langOutcome = page.language.map { sanitizer.sanitize($0) }
                let didRedact = result.didRedact
                    || titleOutcome.didRedact
                    || siteOutcome.didRedact
                    || (langOutcome?.didRedact == true)
                if didRedact {
                    let entry = WebActivityLogEntry(
                        kind: .injectionFlagged, provider: nil,
                        queryOrURL: page.finalURL.absoluteString,
                        statusCode: page.statusCode, bytesIn: nil,
                        durationMs: nil, fromCache: false,
                        note: "prompt-injection patterns redacted"
                    )
                    WebActivityLogger.shared.record(entry)
                }
                let safeTitle = WebContextCompressor.sanitizeMetadataField(titleOutcome.sanitized, maxLength: 200)
                let safeSite = WebContextCompressor.sanitizeMetadataField(siteOutcome.sanitized, maxLength: 100)
                let safeLang = langOutcome.map {
                    WebContextCompressor.sanitizeMetadataField($0.sanitized, maxLength: 32)
                }.flatMap { $0.isEmpty ? nil : $0 }
                sanitized.append(WebFetchedPage(
                    url: page.url, finalURL: page.finalURL,
                    title: safeTitle, siteName: safeSite,
                    fetchedAt: page.fetchedAt, statusCode: page.statusCode,
                    extractedText: result.sanitized,
                    excerpt: String(result.sanitized.prefix(280)),
                    wordCount: result.sanitized.split(whereSeparator: { $0.isWhitespace }).count,
                    contentType: page.contentType, language: safeLang,
                    error: page.error
                ))
            }
            guard !sanitized.isEmpty else {
                phase = .failed("No usable web sources.")
                return .failure(.noResults)
            }

            // 5. Rerank passages by the original user message.
            let passages = reranker.rerank(query: originalMessage, pages: sanitized)

            // 6. Compress to token budget.
            let budget = WebContextBudget(
                totalWebContextTokens: settings.totalWebContextTokens,
                maxTokensPerSource: settings.maxTokensPerSource
            )
            let compressor = WebContextCompressor(budget: budget)
            let pkg = compressor.compress(pages: sanitized, passages: passages)
            phase = .ready(pkg)
            return .success(pkg)
        } catch let err as WebToolError {
            guard !Task.isCancelled else { return .failure(.cancelled) }
            phase = .failed(err.localizedDescription)
            WebActivityLogger.shared.record(.init(
                kind: .error, provider: settings.provider,
                queryOrURL: Self.describe(payload), statusCode: nil,
                bytesIn: nil, durationMs: nil, fromCache: false,
                note: err.localizedDescription
            ))
            return .failure(err)
        } catch {
            guard !Task.isCancelled else { return .failure(.cancelled) }
            phase = .failed(error.localizedDescription)
            return .failure(.parsingFailed(reason: error.localizedDescription))
        }
    }

    public func cancel() {
        for work in pendingWork.values { work.cancel() }
        activeRunID = nil
        phase = .idle
    }

    public func cancelAndWait() async {
        let work = Array(pendingWork.values)
        cancel()
        for task in work { _ = await task.value }
    }

    // MARK: - Pipeline (search + fetch)

    private func collectPages(payload: QueryOrURL) async throws -> [WebFetchedPage] {
        if let pageCollector { return try await pageCollector(payload) }
        if !settings.allowOnCellular, await WebNetworkPathCheck.isCellularOnly() {
            throw WebToolError.cellularBlocked
        }
        switch payload {
        case .url(let url):
            phase = .fetching(done: 0, total: 1)
            let started = Date()
            let page = try await fetcher.fetch(url, isDirectUserURL: true, allowOnCellular: settings.allowOnCellular)
            try Task.checkCancellation()
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            WebActivityLogger.shared.record(.init(
                kind: .fetch, provider: nil, queryOrURL: url.absoluteString,
                statusCode: page.statusCode, bytesIn: page.extractedText.count,
                durationMs: elapsed, fromCache: false, note: nil
            ))
            phase = .fetching(done: 1, total: 1)
            return [page]

        case .query(let q):
            let trimmedQuery = q.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedQuery.isEmpty else { throw WebToolError.noResults }
            phase = .searching
            let started = Date()
            let results = try await search.search(query: trimmedQuery, settings: settings)
            try Task.checkCancellation()
            WebActivityLogger.shared.record(.init(
                kind: .search, provider: settings.provider, queryOrURL: trimmedQuery,
                statusCode: 200, bytesIn: nil,
                durationMs: Int(Date().timeIntervalSince(started) * 1000),
                fromCache: false, note: "\(results.count) results"
            ))
            if results.isEmpty { throw WebToolError.noResults }

            let topResults = Array(results.prefix(settings.maxPagesToFetch))
            phase = .fetching(done: 0, total: topResults.count)

            var pages: [WebFetchedPage] = []
            for (i, r) in topResults.enumerated() {
                try Task.checkCancellation()
                guard WebSearchService.isValidWebURL(r.url) else {
                    WebActivityLogger.shared.record(.init(
                        kind: .error, provider: nil,
                        queryOrURL: r.url.absoluteString, statusCode: nil,
                        bytesIn: nil, durationMs: nil,
                        fromCache: false, note: "Rejected non-http(s) search result URL"
                    ))
                    phase = .fetching(done: i + 1, total: topResults.count)
                    continue
                }
                // Tavily / Exa give us raw content — skip the fetch.
                if let raw = r.rawContent, !raw.isEmpty {
                    let p = WebFetchedPage(
                        url: r.url, finalURL: r.url,
                        title: r.title, siteName: r.url.host ?? "",
                        fetchedAt: Date(), statusCode: 200,
                        extractedText: raw, excerpt: String(raw.prefix(280)),
                        wordCount: raw.split(whereSeparator: { $0.isWhitespace }).count,
                        contentType: "text/plain", language: nil, error: nil
                    )
                    pages.append(p)
                } else {
                    do {
                        let fetchStart = Date()
                        let p = try await fetcher.fetch(r.url, isDirectUserURL: false, allowOnCellular: settings.allowOnCellular)
                        try Task.checkCancellation()
                        WebActivityLogger.shared.record(.init(
                            kind: .fetch, provider: nil,
                            queryOrURL: r.url.absoluteString,
                            statusCode: p.statusCode,
                            bytesIn: p.extractedText.count,
                            durationMs: Int(Date().timeIntervalSince(fetchStart) * 1000),
                            fromCache: false, note: nil
                        ))
                        pages.append(p)
                    } catch WebToolError.cellularBlocked {
                        throw WebToolError.cellularBlocked
                    } catch let err as WebToolError {
                        try Task.checkCancellation()
                        WebActivityLogger.shared.record(.init(
                            kind: .error, provider: nil,
                            queryOrURL: r.url.absoluteString, statusCode: nil,
                            bytesIn: nil, durationMs: nil,
                            fromCache: false, note: err.localizedDescription
                        ))
                    }
                }
                phase = .fetching(done: i + 1, total: topResults.count)
            }
            return pages
        }
    }

    // MARK: - Settings persistence

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let decoded = try? JSONDecoder().decode(WebToolSettings.self, from: data) else {
            return
        }
        settings = decoded
    }
    private func saveSettings() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: settingsKey)
    }

    // MARK: - Helpers

    private static func describe(_ payload: QueryOrURL) -> String {
        switch payload {
        case .query(let q): return q
        case .url(let u): return u.absoluteString
        }
    }
}

/// One-shot NWPathMonitor check used to fail fast with `WebToolError.cellularBlocked`
/// when `WebToolSettings.allowOnCellular` is false and the device only has cellular.
enum WebNetworkPathCheck {
    static func isCellularOnly() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "com.codelens.webtool.pathcheck")
            let lock = NSLock()
            var finished = false
            func finish(_ value: Bool) {
                lock.lock()
                let shouldResume = !finished
                finished = true
                lock.unlock()
                if shouldResume {
                    monitor.cancel()
                    continuation.resume(returning: value)
                }
            }
            monitor.pathUpdateHandler = { path in
                let cellularOnly = path.status == .satisfied
                    && path.usesInterfaceType(.cellular)
                    && !path.usesInterfaceType(.wifi)
                    && !path.usesInterfaceType(.wiredEthernet)
                finish(cellularOnly)
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.25) {
                finish(false)
            }
        }
    }
}
