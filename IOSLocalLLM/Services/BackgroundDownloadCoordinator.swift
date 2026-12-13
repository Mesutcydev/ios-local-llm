import Foundation
import CryptoKit
import Network

// MARK: - BackgroundDownloadCoordinator
// Shared URLSession with background configuration so model downloads continue
// when the app is suspended. Each file download is registered with a UUID
// key and routed back to its async continuation when finished.
//
// Architecture:
//   • One singleton URLSession created with .background(withIdentifier:)
//   • Map: URLSessionDownloadTask.taskIdentifier → continuation + destination
//   • Delegate methods translate progress callbacks back to per-task closures
//
// When iOS relaunches the app for background-session events, AppDelegate
// calls reattach() so the (lazy) session is re-created and its delegate
// receives the queued events; each task's destination is recovered from
// taskDescription since the in-memory Pending map didn't survive.

@MainActor
final class BackgroundDownloadCoordinator: NSObject {

    static let shared = BackgroundDownloadCoordinator()

    // Public completion handler hook used by AppDelegate when iOS wakes us up
    // to deliver finished events. ContentView/App can wire this if needed.
    var systemCompletionHandler: (() -> Void)?

    // MARK: - URLSession

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(
            withIdentifier: "com.codelens.background-downloads"
        )
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        // "Wi-Fi only downloads" setting (Settings → Models). The config is
        // frozen at session creation, so download() ALSO enforces it
        // per-task at enqueue time — this just covers tasks the system
        // restores across relaunches.
        let wifiOnly = AppSettings.shared.wifiOnlyDownloads
        cfg.allowsCellularAccess = !wifiOnly
        cfg.allowsExpensiveNetworkAccess = !wifiOnly
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
    }()

    /// Watches the current network path so enqueue-time checks can tell
    /// whether we're on an expensive (cellular / hotspot) link.
    private let pathMonitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "com.codelens.download-path-monitor"))
        return monitor
    }()

    /// True on a cellular or personal-hotspot link.
    var isOnExpensiveNetwork: Bool { pathMonitor.currentPath.isExpensive }

    /// Re-creates the background URLSession after iOS relaunches the app to
    /// deliver background-session events. The session is `lazy`, so without
    /// touching it here the delegate was never attached on relaunch and the
    /// queued events were silently dropped.
    func reattach() { _ = session }

    // MARK: - Per-task tracking

    private struct Pending {
        let task: URLSessionDownloadTask
        let sourceURL: URL
        let request: URLRequest
        let destination: URL
        let expectedSize: Int64
        let usedResumeData: Bool
        let progress: (Int64, Int64) -> Void
        let continuation: CheckedContinuation<URL, Error>
        let cancellation: DownloadCancellation
    }
    private var pendingByTaskID: [Int: Pending] = [:]
    private var invalidatedTaskIDs: Set<Int> = []
    private var isWiping = false

    // MARK: - Public API

    /// Downloads `url` to `destination` and reports progress. Survives app
    /// backgrounding. Returns the final destination URL.
    func download(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> URL {
        guard !isWiping else { throw CancellationError() }
        // A transfer started before the app was relaunched may still be
        // running in the system's background session. Attach to it instead
        // of downloading the same file a second time.
        let running = await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
        guard !isWiping else { throw CancellationError() }
        // Creating the session above also delivers transfers that finished
        // while the app was not running; one of them may be this file.
        if expectedSize > 0,
           let size = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber,
           size.int64Value == expectedSize {
            return destination
        }
        let adopted = running.compactMap { $0 as? URLSessionDownloadTask }.first { task in
            task.state == .running
                && task.taskDescription == destination.path
                && (task.originalRequest?.url == url
                    || task.originalRequest == nil
                    || task.originalRequest?.url?.host?.lowercased().hasSuffix(".hf.co") == true)
                && pendingByTaskID[task.taskIdentifier] == nil
                && !invalidatedTaskIDs.contains(task.taskIdentifier)
        }
        let cancellation = DownloadCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
            var request = URLRequest(url: url)
            request.timeoutInterval = 60
            // Attach HF token for huggingface.co downloads only — the
            // coordinator is generic but the token must not leak to
            // unrelated hosts (e.g. if the bundle ever fetches a
            // CoreML model from a non-HF mirror). Host check is
            // exact-suffix to also cover cdn-lfs.huggingface.co et al.
            if let host = url.host?.lowercased(),
               host == "huggingface.co" || host.hasSuffix(".huggingface.co") {
                HFTokenStore.authorize(&request)
            }

            // Enforce "Wi-Fi only downloads" per task too — the session
            // config can't change after creation, so a setting flipped
            // mid-session would otherwise be ignored.
            if AppSettings.shared.wifiOnlyDownloads {
                request.allowsCellularAccess = false
                request.allowsExpensiveNetworkAccess = false
                // An adopted task keeps the network permissions it was created
                // with. One created while cellular was allowed — or a resumed
                // task whose `originalRequest` is nil — may carry on over
                // cellular; fail closed and park it as resume data so Wi-Fi
                // continues it. A task already limited to Wi-Fi just waits.
                let adoptedMayUseCellular = adopted.map { task in
                    guard let req = task.originalRequest else { return true }
                    return req.allowsCellularAccess || req.allowsExpensiveNetworkAccess
                } ?? false
                if (adopted == nil || adoptedMayUseCellular), self.pathMonitor.currentPath.isExpensive {
                    adopted?.cancel(byProducingResumeData: { data in
                        if let data { Self.storeResumeData(data, for: url) }
                    })
                    continuation.resume(throwing: NSError(
                        domain: "HFDownload", code: -5,
                        userInfo: [NSLocalizedDescriptionKey:
                            "Wi-Fi only downloads is on and this connection is cellular. Connect to Wi-Fi or turn the setting off in Settings → Models."]
                    ))
                    return
                }
            }

            if let adopted {
                self.pendingByTaskID[adopted.taskIdentifier] = Pending(
                    task: adopted,
                    sourceURL: url,
                    request: request,
                    destination: destination,
                    expectedSize: expectedSize,
                    usedResumeData: false,
                    progress: progress,
                    continuation: continuation,
                    cancellation: cancellation
                )
                cancellation.install(adopted)
                return
            }

            // Resume an interrupted transfer when URLSession handed us valid,
            // unexpired resume data for this URL — otherwise a dropped multi-GB
            // file restarted from byte 0. Even when an HF token is configured,
            // LFS/Xet-bridge downloads redirect to pre-signed CDN URLs that do
            // not need Authorization; if a gated endpoint rejects a resumed
            // task with 401/403, `restartFreshFromFailedResume` retries once
            // with the full authorized request.
            let task: URLSessionDownloadTask
            let usedResumeData: Bool
            if let resumeData = Self.consumeResumeData(for: url) {
                task = self.session.downloadTask(withResumeData: resumeData)
                usedResumeData = true
            } else {
                task = self.session.downloadTask(with: request)
                usedResumeData = false
            }
            // The destination rides on the task itself so it survives an app
            // relaunch — pendingByTaskID is in-memory only, and without this
            // a download finishing after relaunch was deleted as untracked.
            task.taskDescription = destination.path
            self.pendingByTaskID[task.taskIdentifier] = Pending(
                task: task,
                sourceURL: url,
                request: request,
                destination: destination,
                expectedSize: expectedSize,
                usedResumeData: usedResumeData,
                progress: progress,
                continuation: continuation,
                cancellation: cancellation
            )
            task.resume()
            cancellation.install(task)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    // MARK: - Resume data persistence
    //
    // URLSession hands back opaque resume data when a download task fails
    // (didCompleteWithError → NSURLSessionDownloadTaskResumeData). It's
    // persisted to a temp sidecar keyed by a hash of the source URL, and
    // consumed by the next download() for the same URL.

    private nonisolated static func resumeDataSidecar(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("hf-resume-\(name).dat")
    }

    /// Validates URLSession resume data before handing it to
    /// `downloadTask(withResumeData:)`. Rejects empty/corrupt non-plist blobs
    /// (which otherwise fail with `NSCocoaErrorDomain` 259: "The file couldn't
    /// be opened because it isn't in the correct format.") and resume plists
    /// whose signed CDN redirect URL (such as Hugging Face Xet-bridge's
    /// 1-hour `Expires=` parameter) has already expired.
    nonisolated static func isUsableResumeData(_ data: Data, now: Date = Date()) -> Bool {
        guard !data.isEmpty else { return false }
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? [String: Any], !plist.isEmpty else {
            return false
        }
        // Collect candidate URLs from both legacy flat resume plists
        // (`NSURLSessionDownloadURL`) and modern NSKeyedArchiver plists
        // (`$objects` string table).
        var candidateURLs: [String] = []
        if let urlString = plist["NSURLSessionDownloadURL"] as? String {
            candidateURLs.append(urlString)
        }
        if let objects = plist["$objects"] as? [Any] {
            for item in objects {
                if let str = item as? String,
                   (str.hasPrefix("https://") || str.hasPrefix("http://")) {
                    candidateURLs.append(str)
                }
            }
        }
        for urlString in candidateURLs {
            guard let components = URLComponents(string: urlString),
                  let items = components.queryItems else { continue }
            if let expiresRaw = items.first(where: {
                $0.name.caseInsensitiveCompare("Expires") == .orderedSame
            })?.value,
               let expiresEpoch = TimeInterval(expiresRaw),
               expiresEpoch <= now.timeIntervalSince1970 + 30 {
                return false
            }
            if let amzDateRaw = items.first(where: {
                $0.name.caseInsensitiveCompare("X-Amz-Date") == .orderedSame
            })?.value,
               let amzExpiresRaw = items.first(where: {
                   $0.name.caseInsensitiveCompare("X-Amz-Expires") == .orderedSame
               })?.value,
               let amzExpires = TimeInterval(amzExpiresRaw),
               let signedAt = parseAMZDate(amzDateRaw),
               signedAt.timeIntervalSince1970 + amzExpires <= now.timeIntervalSince1970 + 30 {
                return false
            }
        }
        return true
    }

    private nonisolated static func parseAMZDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.date(from: value)
    }

    private nonisolated static func isTransientNetworkError(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        switch ns.code {
        case NSURLErrorTimedOut,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorCannotConnectToHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorResourceUnavailable,
             NSURLErrorCannotFindHost,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorCallIsActive:
            return true
        default:
            return false
        }
    }

    /// Restarts a failed resumed transfer once from the original request so a
    /// corrupt temp file (`NSCocoaErrorDomain` 259) or expired Xet-bridge
    /// signed redirect (`HTTP 403/416`) recovers transparently instead of
    /// surfacing a broken-format failure to the user.
    private func restartFreshFromFailedResume(_ pending: Pending) {
        Self.clearResumeData(for: pending.sourceURL)
        pending.progress(0, pending.expectedSize)
        let freshTask = self.session.downloadTask(with: pending.request)
        freshTask.taskDescription = pending.destination.path
        self.pendingByTaskID[freshTask.taskIdentifier] = Pending(
            task: freshTask,
            sourceURL: pending.sourceURL,
            request: pending.request,
            destination: pending.destination,
            expectedSize: pending.expectedSize,
            usedResumeData: false,
            progress: pending.progress,
            continuation: pending.continuation,
            cancellation: pending.cancellation
        )
        freshTask.resume()
        pending.cancellation.install(freshTask)
    }

    nonisolated static func storeResumeData(_ data: Data, for url: URL?) {
        guard let url else { return }
        guard isUsableResumeData(data) else {
            clearResumeData(for: url)
            return
        }
        try? data.write(to: resumeDataSidecar(for: url), options: [.atomic])
    }

    /// Returns persisted resume data for `url` (deleting the sidecar — it's
    /// single-use either way: consumed by the new task or invalid).
    nonisolated static func consumeResumeData(for url: URL) -> Data? {
        let sidecar = resumeDataSidecar(for: url)
        guard let data = try? Data(contentsOf: sidecar) else { return nil }
        try? FileManager.default.removeItem(at: sidecar)
        return isUsableResumeData(data) ? data : nil
    }

    nonisolated static func clearResumeData(for url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: resumeDataSidecar(for: url))
    }

    /// True when the next `download()` of `url` continues an interrupted
    /// transfer instead of starting at byte 0. Corrupt or expired resume
    /// data is discarded.
    nonisolated static func willResume(_ url: URL) -> Bool {
        let sidecar = resumeDataSidecar(for: url)
        guard let data = try? Data(contentsOf: sidecar) else { return false }
        if isUsableResumeData(data) { return true }
        try? FileManager.default.removeItem(at: sidecar)
        return false
    }

    /// Total bytes held by abandoned URLSession resume sidecars. These are
    /// useful for retrying a failed transfer, but once the user explicitly
    /// chooses storage cleanup they should not remain as invisible cache.
    nonisolated static func staleResumeDataBytes() -> Int64 {
        resumeDataSidecars().reduce(0) { partial, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return partial + Int64(size)
        }
    }

    /// Removes every persisted HF resume sidecar and returns bytes reclaimed.
    /// Active downloads do not have resume sidecars; the files are written only
    /// after URLSession reports an interrupted task.
    @discardableResult
    nonisolated static func clearAllResumeData() -> Int64 {
        let sidecars = resumeDataSidecars()
        let bytes = sidecars.reduce(Int64(0)) { partial, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return partial + Int64(size)
        }
        for url in sidecars { try? FileManager.default.removeItem(at: url) }
        return bytes
    }

    private nonisolated static func resumeDataSidecars() -> [URL] {
        let temporary = FileManager.default.temporaryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: temporary,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter {
            $0.lastPathComponent.hasPrefix("hf-resume-") && $0.pathExtension == "dat"
        }
    }

    /// Cancels every in-flight download.
    func cancelAll() {
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    /// Invalidates destinations before deleting model storage. Late delegate
    /// callbacks cannot restore files or resume data after a reset.
    func cancelAllForWipe() async {
        isWiping = true
        invalidatedTaskIDs.formUnion(pendingByTaskID.keys)
        let pending = pendingByTaskID.values
        pendingByTaskID.removeAll()
        for item in pending { item.continuation.resume(throwing: CancellationError()) }
        let tasks = await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
        for task in tasks {
            invalidatedTaskIDs.insert(task.taskIdentifier)
            task.taskDescription = nil
            task.cancel()
        }
        _ = Self.clearAllResumeData()
    }

    func finishWipe() { isWiping = false }

    /// Stops the transfer writing to `destination` and keeps its partial
    /// bytes: URLSession's resume data is stored, so the next `download()` of
    /// the same URL continues where this one stopped.
    func pause(destination: URL) {
        let path = destination.standardizedFileURL.path
        for pending in pendingByTaskID.values
        where pending.destination.standardizedFileURL.path == path {
            // Suppress a subsequent raw `task.cancel()` from Swift task
            // cancellation so URLSession finishes producing resume data.
            pending.cancellation.suppressRawCancel()
            let url = pending.sourceURL
            pending.task.cancel(byProducingResumeData: { data in
                if let data { Self.storeResumeData(data, for: url) }
            })
        }
    }
}

// MARK: - URLSessionDownloadDelegate

extension BackgroundDownloadCoordinator: URLSessionDownloadDelegate {

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let taskID = downloadTask.taskIdentifier
        let fm = FileManager.default

        // CRITICAL: URLSession deletes `location` the moment this delegate
        // method returns. The move MUST happen synchronously here — not
        // dispatched to MainActor — otherwise the temp file vanishes first.
        let response = downloadTask.response as? HTTPURLResponse
        let statusCode = response?.statusCode ?? 0
        let urlPath = downloadTask.originalRequest?.url?.path ?? "<unknown>"

        // The URLSession was constructed with `delegateQueue: .main`, so this
        // method already runs on the main thread. We can use
        // MainActor.assumeIsolated to access MainActor-isolated state safely.
        let pending: Pending? = MainActor.assumeIsolated {
            self.pendingByTaskID.removeValue(forKey: taskID)
        }
        let invalidated = MainActor.assumeIsolated {
            self.isWiping || self.invalidatedTaskIDs.contains(taskID)
        }
        if invalidated {
            try? fm.removeItem(at: location)
            pending?.continuation.resume(throwing: CancellationError())
            return
        }
        // After an app relaunch the in-memory Pending map is gone, but the
        // destination was stored on the task itself (taskDescription) at
        // enqueue time — recover it so the completed bytes are kept instead
        // of deleted. Only delete when even that is absent.
        let destination: URL
        if let p = pending {
            destination = p.destination
        } else if let path = downloadTask.taskDescription, !path.isEmpty {
            destination = URL(fileURLWithPath: path)
        } else {
            try? fm.removeItem(at: location)
            return
        }

        // Validate HTTP status — URLSession "succeeds" even on 4xx/5xx,
        // writing the error body to the temp file as if it were the asset.
        if let response, !(200...299).contains(statusCode) {
            try? fm.removeItem(at: location)
            // A resumed task hitting 400/401/403/404/412/416 usually means its
            // signed CDN redirect (e.g. Hugging Face Xet-bridge 1-hour URL)
            // expired, auth headers were dropped on resume, or range/ETag went
            // stale. Restart once from the original Hugging Face resolve URL
            // before surfacing an error.
            if let pending, pending.usedResumeData,
               [400, 401, 403, 404, 412, 416].contains(statusCode) {
                MainActor.assumeIsolated {
                    self.restartFreshFromFailedResume(pending)
                }
                return
            }
            let reason: String
            switch statusCode {
            case 404: reason = "File not found (404): \(urlPath)"
            case 401: reason = "Login required (401): \(urlPath)"
            case 403: reason = "Access denied (403): \(urlPath)"
            case 429: reason = "Rate limited (429). Try again in a minute."
            default:  reason = "HTTP \(statusCode) for \(urlPath)"
            }
            var userInfo: [String: Any] = [NSLocalizedDescriptionKey: reason]
            // Thread the server's pacing hint through to the retry helper
            // so 429/503 backoff can honor it.
            if let retryAfter = response.value(forHTTPHeaderField: "Retry-After") {
                userInfo["Retry-After"] = retryAfter
            }
            pending?.continuation.resume(
                throwing: NSError(domain: "HFDownload", code: statusCode,
                                  userInfo: userInfo)
            )
            return
        }

        // Perform the move SYNCHRONOUSLY. If we fail, copy as a fallback.
        do {
            let parent = destination.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }
            do {
                try fm.moveItem(at: location, to: destination)
            } catch {
                // Cross-volume or sandbox issue — fall back to copy. Copy
                // into a .tmp sidecar then rename so a mid-copy crash can't
                // leave a half-written file at the final path.
                let tmp = URL(fileURLWithPath: destination.path + ".tmp")
                try? fm.removeItem(at: tmp)
                try fm.copyItem(at: location, to: tmp)
                try fm.moveItem(at: tmp, to: destination)
                try? fm.removeItem(at: location)
            }
            // Weights are re-downloadable — keep them out of iCloud backups.
            FileManager.excludeFromBackup(destination)
            // The transfer finished — any stale resume data for this URL is
            // now useless.
            Self.clearResumeData(for: pending?.sourceURL
                                       ?? downloadTask.originalRequest?.url
                                       ?? downloadTask.currentRequest?.url)
            pending?.continuation.resume(returning: destination)
        } catch {
            try? fm.removeItem(at: location)
            pending?.continuation.resume(throwing: error)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self,
                  let p = self.pendingByTaskID[taskID] else { return }
            let expected = totalBytesExpectedToWrite > 0
                ? totalBytesExpectedToWrite : p.expectedSize
            p.progress(totalBytesWritten, expected)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }   // success path handled in didFinishDownloadingTo
        let taskID = task.taskIdentifier
        let nsError = error as NSError
        let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled

        // The session uses `delegateQueue: .main`, so this runs on MainActor.
        MainActor.assumeIsolated {
            let invalidated = self.isWiping || self.invalidatedTaskIDs.contains(taskID)
            let pending = self.pendingByTaskID.removeValue(forKey: taskID)
            let resumeKeyURL = pending?.sourceURL
                ?? task.originalRequest?.url
                ?? task.currentRequest?.url

            // If a resumed task failed for any non-cancellation, non-network
            // reason (e.g. NSCocoaErrorDomain 259 "The file couldn't be opened
            // because it isn't in the correct format." or an evicted temp file),
            // discard the broken resume data and transparently retry once from
            // the original URL.
            if !invalidated, !isCancelled, let pending, pending.usedResumeData,
               !Self.isTransientNetworkError(error) {
                self.restartFreshFromFailedResume(pending)
                return
            }

            // Persist valid URLSession resume data so the next attempt for
            // this URL continues where the transfer broke instead of
            // restarting at byte 0.
            if !invalidated, let resumeData = nsError
                .userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                Self.storeResumeData(resumeData, for: resumeKeyURL)
            }
            pending?.continuation.resume(throwing: error)
        }
    }

    // Called when all background events have been delivered after a re-launch.
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak self] in
            self?.systemCompletionHandler?()
            self?.systemCompletionHandler = nil
        }
    }
}


/// Bridges cooperative cancellation to exactly one URLSession task, including
/// cancellation arriving before the task has been registered.
final class DownloadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false
    private var paused = false

    func install(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelled && !paused
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func suppressRawCancel() {
        lock.lock()
        paused = true
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = paused ? nil : task
        lock.unlock()
        current?.cancel()
    }
}
