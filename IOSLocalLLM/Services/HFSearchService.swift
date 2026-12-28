import Foundation
import Combine

// MARK: - HFSearchService
// Queries the public Hugging Face Hub search API for models.
//
// Endpoint: https://huggingface.co/api/models?search=<q>&filter=<f>&limit=N&full=true
// No authentication required for public models.
//
// We restrict by default to MLX / Core ML / GGUF–compatible repos that have
// some chance of running on-device. This is a heuristic filter, not a guarantee.

@MainActor
final class HFSearchService: ObservableObject {

    enum SearchErrorKind: Equatable {
        case none
        case generic
        case rateLimited(retryAfterSeconds: Int?)
        case authRequired
    }

    // MARK: - Published state

    @Published private(set) var results: [HFModelSummary] = []
    @Published private(set) var isSearching = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastErrorKind: SearchErrorKind = .none
    @Published private(set) var lastQuery: String = ""

    private var activeSearchID = UUID()
    private let fetch: (URLRequest) async throws -> (Data, URLResponse)

    init(fetch: @escaping (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }) {
        self.fetch = fetch
    }

    // MARK: - Filter options

    enum Filter: String, CaseIterable, Identifiable {
        case all       = "All"
        case mlx       = "MLX"
        case coreml    = "Core ML"
        case textGen   = "Text Generation"
        case vlm       = "Vision–Language"
        case tts       = "Text-to-Speech"
        case asr       = "Speech-to-Text"

        var id: String { rawValue }

        /// HF library/tag filter applied to the search.
        /// Multiple filters can be passed as repeated &filter=… parameters.
        var hfFilters: [String] {
            switch self {
            case .all:     return []
            case .mlx:     return ["mlx"]
            case .coreml:  return ["coreml"]
            case .textGen: return ["text-generation"]
            case .vlm:     return ["image-text-to-text"]
            case .tts:     return ["text-to-speech"]
            case .asr:     return ["automatic-speech-recognition"]
            }
        }
    }

    // MARK: - Search

    /// Turns a pasted model link into the `owner/repo` the search API expects.
    /// Anything else is only trimmed.
    nonisolated static func normalizedQuery(_ raw: String) -> String {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = query.contains("://") ? query : "https://" + query
        guard let url = URL(string: link),
              let host = url.host?.lowercased(),
              ["huggingface.co", "www.huggingface.co", "hf.co"].contains(host) else { return query }
        let parts = url.pathComponents.filter { $0 != "/" }
        // Two-part paths that aren't models, such as /datasets/name.
        let sections = ["datasets", "spaces", "collections", "docs", "papers", "blog", "api", "learn"]
        guard parts.count >= 2, !sections.contains(parts[0].lowercased()) else { return query }
        let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        return "\(parts[0])/\(repo)"
    }

    func search(query: String, filter: Filter = .all, limit: Int = 30) async {
        let searchID = UUID()
        activeSearchID = searchID
        let trimmed = Self.normalizedQuery(query)
        lastError = nil
        lastErrorKind = .none
        lastQuery = trimmed
        // Allow filter-only browsing (empty query) when the caller has picked
        // a non-.all filter — that's how the download manager's "browse visual
        // models" / "browse audio models" landing pages populate without
        // forcing the user to type a keyword first.
        if trimmed.isEmpty && filter.hfFilters.isEmpty {
            results = []
            isSearching = false
            return
        }

        isSearching = true
        defer {
            if activeSearchID == searchID { isSearching = false }
        }

        do {
            var components = URLComponents(string: "https://huggingface.co/api/models")!
            var items: [URLQueryItem] = [
                URLQueryItem(name: "limit",  value: String(limit)),
                URLQueryItem(name: "sort",   value: "downloads"),
                URLQueryItem(name: "direction", value: "-1"),
                URLQueryItem(name: "full",   value: "true"),
            ]
            if !trimmed.isEmpty {
                items.append(URLQueryItem(name: "search", value: trimmed))
            }
            for f in filter.hfFilters {
                items.append(URLQueryItem(name: "filter", value: f))
            }
            components.queryItems = items
            guard let url = components.url else { throw URLError(.badURL) }

            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            // Attach HF token when present + enabled — lets the user
            // discover gated repos they have access to.
            HFTokenStore.authorize(&request)
            let (data, response) = try await fetch(request)
            guard activeSearchID == searchID else { return }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            if http.statusCode == 429 {
                let retryAfter = Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                lastErrorKind = .rateLimited(retryAfterSeconds: retryAfter)
                if let retryAfter {
                    let wait = Self.formatRetryAfter(retryAfter)
                    lastError = LocalizationService.shared.t("Rate-limited. Retry after \(wait).")
                } else {
                    lastError = LocalizationService.shared.t("Hugging Face HTTP \(http.statusCode)")
                }
                results = []
                return
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                lastErrorKind = .authRequired
                let sentToken = request.value(forHTTPHeaderField: "Authorization") != nil
                lastError = sentToken
                    ? LocalizationService.shared.t("Check your Hugging Face token and accept the model's terms on its repository page.")
                    : LocalizationService.shared.t("Hugging Face returned 401/403. Add an access token for gated repos.")
                results = []
                return
            }
            guard http.statusCode == 200 else {
                lastErrorKind = .generic
                lastError = LocalizationService.shared.t("Hugging Face HTTP \(http.statusCode)")
                results = []
                return
            }

            let raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
            results = raw.map(HFModelSummary.init(json:))

        } catch {
            guard activeSearchID == searchID else { return }
            // Typing another query or closing search is not a network failure.
            guard !Task.isCancelled, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else { return }
            lastErrorKind = .generic
            lastError = error.localizedDescription
            results = []
        }
    }

    static func parseRetryAfter(_ header: String?) -> Int? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if let seconds = Int(raw), seconds > 0 {
            return seconds
        }
        if let secondsDouble = Double(raw), secondsDouble > 0 {
            return Int(ceil(secondsDouble))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                let delta = Int(ceil(date.timeIntervalSinceNow))
                return delta > 0 ? delta : nil
            }
        }
        return nil
    }

    private static func formatRetryAfter(_ seconds: Int) -> String {
        if seconds >= 60 {
            let mins = Int(ceil(Double(seconds) / 60.0))
            return "\(mins)m"
        }
        return "\(seconds)s"
    }

    // MARK: - Repo file size estimate (for cards)

    /// Bounded size cache so each scroll-into-view row doesn't fire a fresh
    /// network call while keeping memory bounded under long browsing sessions.
    private static let sizeCache: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 200
        return cache
    }()

    /// Percent-encodes each path segment of `repoID` while preserving `/`.
    static func encodedRepoPath(_ repoID: String) -> String? {
        let parts = repoID.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        var encoded: [String] = []
        encoded.reserveCapacity(parts.count)
        for part in parts {
            let segment = String(part)
            guard !segment.isEmpty, segment != ".", segment != ".." else { return nil }
            guard let escaped = segment.addingPercentEncoding(withAllowedCharacters: allowed) else {
                return nil
            }
            encoded.append(escaped)
        }
        return encoded.joined(separator: "/")
    }

    /// Instance variant that uses this service's injected `fetch` closure.
    func estimatedSize(for repoID: String) async -> Int64? {
        await Self.estimatedSize(for: repoID, fetch: fetch)
    }

    /// Fetches an estimated total file size by listing the repo's file tree.
    /// Returns nil if the call fails or the repo is private.
    ///
    /// Robust against the same gotchas as HFModelDownloadManager:
    ///   • HF tree API uses type "file" (not "blob")
    ///   • Recursive=true to enumerate subdirectories (mlpackages, etc.)
    ///   • LFS sizes nested under "lfs.size"
    ///   • Falls back to /api/models/{repo} siblings if tree returns empty
    // `static` so HFSearchRow doesn't instantiate a throwaway @MainActor
    // ObservableObject per visible row just to read this. Stays @MainActor via
    // the class isolation, so the static `sizeCache` access remains serialized.
    static func estimatedSize(
        for repoID: String,
        fetch: @escaping (URLRequest) async throws -> (Data, URLResponse) = {
            try await URLSession.shared.data(for: $0)
        }
    ) async -> Int64? {
        let cacheKey = repoID as NSString
        // Fast path: bounded process-lifetime cache. Prevents the per-row network
        // storm when the user scrolls through HF search results.
        if let cached = Self.sizeCache.object(forKey: cacheKey) {
            return cached.int64Value
        }

        guard let encodedPath = encodedRepoPath(repoID) else { return nil }
        let urlString = "https://huggingface.co/api/models/\(encodedPath)/tree/main?recursive=true&expand=true"
        guard let url = URL(string: urlString) else { return nil }

        var request = URLRequest(url: url)
        request.setValue("ios-local-llm/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        HFTokenStore.authorize(&request)

        do {
            let (data, response) = try await fetch(request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let raw = try? JSONSerialization.jsonObject(with: data)
            else { return nil }

            // Tolerate both array-of-files and {tree: [...]} shapes
            let arr: [[String: Any]]
            if let a = raw as? [[String: Any]]              { arr = a }
            else if let d = raw as? [String: Any],
                    let t = d["tree"] as? [[String: Any]]   { arr = t }
            else                                            { arr = [] }

            let files = arr.compactMap { item -> HFModelDownloadManager.HFFileMeta? in
                // HF uses "file" / "directory" (not Git's "blob" / "tree")
                if let type_ = item["type"] as? String,
                   type_ == "directory" || type_ == "tree" { return nil }
                guard let path = item["path"] as? String else { return nil }
                let s = extractFileSize(from: item)
                return .init(path: path, name: URL(fileURLWithPath: path).lastPathComponent, size: s)
            }
            // Count what a download fetches: one quantization of a GGUF
            // repo, not the dozen variants it publishes.
            let total = HFModelDownloadManager.selectingOneGGUFVariant(from: files)
                .reduce(Int64(0)) { $0 + $1.size }

            if total > 0 {
                Self.sizeCache.setObject(NSNumber(value: total), forKey: cacheKey)
                return total
            }
            // Fallback: siblings endpoint can have sizes when tree returns 0
            if let sib = await siblingsSize(for: repoID, fetch: fetch) {
                Self.sizeCache.setObject(NSNumber(value: sib), forKey: cacheKey)
                return sib
            }
            return nil
        } catch {
            return nil
        }
    }

    /// Last-resort size estimate via /api/models/{repo} siblings list.
    private static func siblingsSize(
        for repoID: String,
        fetch: @escaping (URLRequest) async throws -> (Data, URLResponse)
    ) async -> Int64? {
        guard let encodedPath = encodedRepoPath(repoID) else { return nil }
        let urlString = "https://huggingface.co/api/models/\(encodedPath)"
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("ios-local-llm/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        HFTokenStore.authorize(&request)
        do {
            let (data, response) = try await fetch(request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let siblings = dict["siblings"] as? [[String: Any]] else { return nil }
            let files = siblings.compactMap { s -> HFModelDownloadManager.HFFileMeta? in
                guard let path = (s["rfilename"] as? String) ?? (s["path"] as? String) else {
                    return nil
                }
                return .init(
                    path: path,
                    name: URL(fileURLWithPath: path).lastPathComponent,
                    size: extractFileSize(from: s)
                )
            }
            let total = HFModelDownloadManager.selectingOneGGUFVariant(from: files)
                .reduce(Int64(0)) { $0 + $1.size }
            return total > 0 ? total : nil
        } catch {
            return nil
        }
    }

    private static func extractFileSize(from item: [String: Any]) -> Int64 {
        if let n = item["size"] as? NSNumber, n.int64Value > 0 { return n.int64Value }
        if let n = item["size"] as? Int, n > 0 { return Int64(n) }
        if let lfs = item["lfs"] as? [String: Any] {
            if let n = lfs["size"] as? NSNumber, n.int64Value > 0 { return n.int64Value }
            if let n = lfs["size"] as? Int, n > 0 { return Int64(n) }
        }
        return 0
    }
}

// MARK: - HFModelSummary

struct HFModelSummary: Identifiable, Hashable {
    let id: String                  // full repo id, e.g. "mlx-community/foo"
    let author: String              // namespace
    let modelName: String           // basename
    let downloads: Int
    let likes: Int
    let lastModified: Date?
    let tags: [String]
    let pipelineTag: String?

    private static let dateFormatterLock = NSLock()
    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoFormatterStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseLastModified(_ timestamp: String) -> Date? {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        return isoFormatterWithFractional.date(from: timestamp)
            ?? isoFormatterStandard.date(from: timestamp)
    }

    init(json: [String: Any]) {
        let repoID = (json["modelId"] as? String)
                   ?? (json["id"]      as? String) ?? "unknown"
        self.id          = repoID
        let parts = repoID.split(separator: "/", maxSplits: 1).map(String.init)
        self.author      = parts.count == 2 ? parts[0] : ""
        self.modelName   = parts.last ?? repoID
        self.downloads   = (json["downloads"] as? Int) ?? 0
        self.likes       = (json["likes"]     as? Int) ?? 0
        self.tags        = (json["tags"]      as? [String]) ?? []
        self.pipelineTag = json["pipeline_tag"] as? String
        if let ts = json["lastModified"] as? String {
            self.lastModified = Self.parseLastModified(ts)
        } else {
            self.lastModified = nil
        }
    }

    // MARK: - Convenience

    var hfURL: URL? { URL(string: "https://huggingface.co/\(id)") }

    var isMLX: Bool    { tags.contains("mlx") }
    var isCoreML: Bool { tags.contains("coreml") }
    var isGGUF: Bool   { tags.contains("gguf") }

    /// True when the repo is plausibly on-device usable on iOS.
    var isLikelyOnDeviceCompatible: Bool {
        isMLX || isCoreML || isGGUF
    }

    /// License tag if present (e.g. "license:apache-2.0").
    var licenseTag: String? {
        tags.first { $0.hasPrefix("license:") }?
            .replacingOccurrences(of: "license:", with: "")
    }

    static func == (lhs: HFModelSummary, rhs: HFModelSummary) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - Number formatting helpers

extension Int {
    var compactCount: String {
        if self >= 1_000_000 {
            return String(format: "%.1fM", Double(self) / 1_000_000)
        } else if self >= 1_000 {
            return String(format: "%.1fk", Double(self) / 1_000)
        }
        return "\(self)"
    }
}
