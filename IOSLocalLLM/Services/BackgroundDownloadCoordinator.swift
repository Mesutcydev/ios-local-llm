import CryptoKit
import Darwin
import Foundation
import Network
import UIKit

// MARK: - BackgroundDownloadCoordinator
// Shared URLSession with background configuration so model downloads continue
// when the app is suspended or terminated. Large files (>= 1 GiB, such as
// 10–42 GB Qwen 4 GGUF shards) download in resumable HTTP Range chunks into a
// crash-safe `.part` file with incremental SHA-256 verification so:
//   • Hugging Face's 60-minute Xet-bridge signed CDN URLs never expire a
//     multi-hour transfer back to byte 0.
//   • Only one chunk (<= 1 GiB) sits in system scratch storage at a time.
//   • Interrupted/paused downloads resume from the exact committed byte offset
//     even hours later or after app termination.
//   • Multi-chunk and multi-shard downloads advance in the background before
//     releasing iOS's `handleEventsForBackgroundURLSession` completion handler.
//   • If `nsurlsessiond` wedges at 0 bytes in foreground (e.g. sideloaded
//     builds), a foreground stall watchdog transparently rescues the transfer
//     on a standard foreground URLSession.

@MainActor
final class BackgroundDownloadCoordinator: NSObject {

    static let shared = BackgroundDownloadCoordinator()

    // MARK: - Configuration constants

    /// Files at or above this size use resumable HTTP Range chunks so each
    /// request gets a fresh 60-minute Hugging Face Xet-bridge signed redirect
    /// and never loses gigabytes of progress on expiry or interruption.
    nonisolated static let largeFileChunkThreshold: Int64 = 1 << 30    // 1 GiB
    nonisolated static let defaultChunkSize: Int64 = 1 << 30           // 1 GiB
    nonisolated static let minChunkSize: Int64 = 256 << 20             // 256 MiB

    /// Synthetic retryable error codes in domain `"HFDownload"`.
    nonisolated static let cdnExpiredCode = -7
    nonisolated static let truncatedTransferCode = -8
    nonisolated static let backgroundStalledCode = -9
    nonisolated static let rangeNotSupportedCode = -10
    nonisolated static let etagChangedCode = -11
    nonisolated static let cdnExpiryExhaustedCode = -12

    /// Maximum CDN signed-URL expiry retries permitted at the same chunk
    /// offset before failing cleanly (reset only when `offset` advances).
    nonisolated static let maxCDNExpiryRetriesPerOffset = 8

    /// Increments `count` for a CDN expiry retry at the current chunk offset
    /// and returns `true` while within `limit`.
    nonisolated static func recordCDNExpiryRetry(
        count: inout Int,
        limit: Int = maxCDNExpiryRetriesPerOffset
    ) -> Bool {
        count += 1
        return count <= limit
    }

    // Public completion handler hook used by AppDelegate when iOS wakes us up
    // to deliver finished background-session events.
    var systemCompletionHandler: (() -> Void)?

    /// Hook invoked when a background transfer finishes while no in-memory
    /// caller is awaiting it (e.g. iOS relaunched the terminated app in the
    /// background). Wired by AppDelegate / ModelDownloadCenter to enqueue the
    /// next pending shard before `systemCompletionHandler` is called.
    var onBackgroundFileCompleted: ((URL) async -> Void)?

    // MARK: - URLSessions

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(
            withIdentifier: "com.codelens.background-downloads"
        )
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.shouldUseExtendedBackgroundIdleMode = true
        // HF Xet-bridge occasionally pauses 30–60s on cold CAS reads before
        // streaming a multi-GB shard; 120s avoids spurious mid-transfer drops.
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 7 * 24 * 60 * 60
        cfg.httpMaximumConnectionsPerHost = 2
        // Keep the long-lived background session cellular-capable because
        // `URLSessionConfiguration` is immutable after creation and URLSession
        // intersects session + request policies. Toggling "Wi-Fi only downloads"
        // OFF in Settings therefore takes effect immediately without relaunch;
        // Wi-Fi-only restrictions are enforced per URLRequest in `buildRequest`
        // and via `pathMonitor` at enqueue time.
        cfg.allowsCellularAccess = true
        cfg.allowsExpensiveNetworkAccess = true
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
    }()

    /// Lazy foreground fallback session used only when the background daemon
    /// stalls at 0 bytes while the app is active in the foreground.
    private lazy var foregroundSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 90
        cfg.timeoutIntervalForResource = 6 * 60 * 60
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
    }()

    private func isForegroundSession(_ urlSession: URLSession) -> Bool {
        urlSession.configuration.identifier == nil
    }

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

    /// Entry point for `AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    /// Arms a safety deadline so iOS's completion handler is always invoked
    /// after pending chunk appends and next-shard enqueues settle.
    func handleBackgroundSessionEvents(completionHandler: @escaping () -> Void) {
        if let previous = systemCompletionHandler {
            previous()
        }
        systemCompletionHandler = completionHandler
        didReceiveFinishBackgroundEvents = false
        armBackgroundWakeDeadline()
        reattach()
    }

    // MARK: - Task descriptors & chunk metadata

    /// Encoded into `URLSessionTask.taskDescription` so a transfer that
    /// completes after app termination still knows its destination, canonical
    /// Hugging Face URL, expected total size, and chunk range.
    struct TaskDescriptor: Codable, Equatable, Sendable {
        let destinationPath: String
        let relativePath: String?
        let sourceURL: String
        let expectedSize: Int64
        let rangeStart: Int64?
        let rangeEnd: Int64?
        let chunkSize: Int64?
        let retriedInBackground: Bool?

        var isChunked: Bool { rangeStart != nil && rangeEnd != nil }

        var sourceURLObject: URL? { URL(string: sourceURL) }

        func encode() -> String {
            guard let data = try? JSONEncoder().encode(self),
                  let text = String(data: data, encoding: .utf8) else {
                return destinationPath
            }
            return text
        }

        static func decode(from taskDescription: String?) -> TaskDescriptor? {
            guard let raw = taskDescription, !raw.isEmpty else { return nil }
            if raw.hasPrefix("{"), let data = raw.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(TaskDescriptor.self, from: data) {
                return parsed
            }
            // Legacy plain-path taskDescription from earlier builds.
            return TaskDescriptor(
                destinationPath: raw,
                relativePath: BackgroundDownloadCoordinator.relativeContainerPath(for: URL(fileURLWithPath: raw)),
                sourceURL: "",
                expectedSize: 0,
                rangeStart: nil,
                rangeEnd: nil,
                chunkSize: nil,
                retriedInBackground: nil
            )
        }

        /// Re-anchors the destination inside the current sandbox container if
        /// an app/TestFlight update relocated the container UUID while a
        /// transfer was running in `nsurlsessiond`.
        func resolvedDestination() -> URL {
            let direct = URL(fileURLWithPath: destinationPath)
            if let rel = relativePath,
               let anchored = BackgroundDownloadCoordinator.anchoredURL(forRelativePath: rel) {
                return anchored
            }
            return direct
        }

        func matches(destination: URL) -> Bool {
            let targetStd = destination.standardizedFileURL.path
            if resolvedDestination().standardizedFileURL.path == targetStd {
                return true
            }
            if URL(fileURLWithPath: destinationPath).standardizedFileURL.path == targetStd {
                return true
            }
            if let rel = relativePath,
               let targetRel = BackgroundDownloadCoordinator.relativeContainerPath(for: destination),
               rel == targetRel {
                return true
            }
            return false
        }
    }

    /// Crash-safe progress record persisted alongside `<destination>.part`.
    /// Written atomically ONLY after `FileHandle.synchronize()` commits the
    /// appended chunk bytes, so a crash mid-append cleanly truncates back to
    /// `committedOffset` on resume.
    struct PartMetadata: Codable, Equatable, Sendable {
        let sourceURL: String
        let expectedSize: Int64
        var committedOffset: Int64
        var etag: String?
        var chunkSize: Int64
        var sha256State: Data?
    }

    private enum SingleTransferOutcome {
        case wholeFile(URL)
        case chunkAppended(committedOffset: Int64, finalizedSHA256: String?)
    }

    private struct TaskKey: Hashable, Sendable {
        let isForeground: Bool
        let taskID: Int
    }

    // MARK: - Per-task tracking

    private struct Pending {
        let key: TaskKey
        let task: URLSessionDownloadTask
        let descriptor: TaskDescriptor
        let sourceURL: URL
        let request: URLRequest
        let destination: URL
        let expectedSize: Int64
        let usedResumeData: Bool
        let didRestartFresh: Bool
        let progress: (Int64, Int64) -> Void
        let continuation: CheckedContinuation<SingleTransferOutcome, Error>
        let cancellation: DownloadCancellation
        var lastBytesReceived: Int64
        var lastProgressAt: Date
        var stalledRestartTriggered: Bool = false
    }

    private var pendingByKey: [TaskKey: Pending] = [:]
    private var invalidatedKeys: Set<TaskKey> = []
    private var resumeHandledKeys: Set<TaskKey> = []
    private var completedPauseResumeDataKeys: Set<TaskKey> = []
    private var deferredPauseContinuations: [TaskKey: (CheckedContinuation<SingleTransferOutcome, Error>, Error)] = [:]
    private var isWiping = false

    /// Streaming SHA-256 digests computed while appending chunked large files,
    /// keyed by standardized destination path and consumed once by
    /// `HFModelDownloadManager` to avoid a redundant 20–40 second flash scan.
    private var computedSHA256ByPath: [String: String] = [:]
    private var appendTasks: [UUID: Task<Void, Never>] = [:]

    // Background wake coordination so iOS doesn't suspend the app mid-append
    // or before the next chunk/shard has been enqueued.
    private var activeBackgroundWorkTokens: Set<UUID> = []
    private var didReceiveFinishBackgroundEvents = false
    private var backgroundSettleTask: Task<Void, Never>?
    private var backgroundWakeDeadlineTask: Task<Void, Never>?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var stallWatchdogTask: Task<Void, Never>?

    // MARK: - Public API

    /// Returns and clears the streaming SHA-256 hex digest computed while
    /// assembling a chunked file at `destination`, if available.
    func consumeComputedSHA256(for destination: URL) -> String? {
        computedSHA256ByPath.removeValue(forKey: destination.standardizedFileURL.path)
    }

    /// True once a URLSession task is actively registered for `destination`.
    /// Used by background-wake handoff so `systemCompletionHandler` waits
    /// until the next shard's task has called `resume()`.
    func hasActiveTask(for destination: URL) -> Bool {
        let target = destination.standardizedFileURL.path
        return pendingByKey.values.contains {
            $0.destination.standardizedFileURL.path == target
        }
    }

    /// Holds the background wake open across a caller's transition between
    /// finished shard N and enqueuing shard N+1.
    func beginBackgroundTransition() -> UUID {
        beginBackgroundWork()
    }

    func endBackgroundTransition(_ token: UUID) {
        endBackgroundWork(token)
    }

    /// Downloads `url` to `destination` and reports progress. Survives app
    /// backgrounding and termination. Large files (`>= 1 GiB`) automatically
    /// transfer in resumable HTTP Range chunks so 1-hour signed CDN URLs never
    /// reset multi-GB downloads back to byte 0.
    func download(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        onTaskRegistered: (@MainActor () -> Void)? = nil,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> URL {
        guard !isWiping else { throw CancellationError() }

        // Already complete on disk?
        if expectedSize > 0, Self.fileMatchesExactSize(at: destination, expectedSize: expectedSize) {
            return destination
        }

        // Large files with a known size use resumable Range chunks.
        if expectedSize >= Self.largeFileChunkThreshold,
           url.scheme?.lowercased() == "https" {
            do {
                return try await downloadChunked(
                    from: url,
                    to: destination,
                    expectedSize: expectedSize,
                    onTaskRegistered: onTaskRegistered,
                    progress: progress
                )
            } catch let error as NSError
                        where error.domain == "HFDownload" && error.code == Self.rangeNotSupportedCode {
                // Server ignored HTTP Range — clean partial state and fall back
                // cleanly to a single-stream transfer.
                Self.cleanupPartialFiles(for: destination, sourceURL: url)
            }
        }

        do {
            let outcome = try await downloadSingleTransfer(
                from: url,
                to: destination,
                expectedSize: expectedSize,
                range: nil,
                chunkSize: nil,
                useForeground: false,
                onTaskRegistered: onTaskRegistered,
                progress: progress
            )
            switch outcome {
            case .wholeFile(let finalURL):
                return finalURL
            case .chunkAppended:
                return destination
            }
        } catch let error as NSError
                    where error.domain == "HFDownload" && error.code == Self.backgroundStalledCode {
            let outcome = try await downloadSingleTransfer(
                from: url,
                to: destination,
                expectedSize: expectedSize,
                range: nil,
                chunkSize: nil,
                useForeground: true,
                onTaskRegistered: onTaskRegistered,
                progress: progress
            )
            switch outcome {
            case .wholeFile(let finalURL):
                return finalURL
            case .chunkAppended:
                return destination
            }
        }
    }

    // MARK: - Resumable chunked download loop

    private func downloadChunked(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        onTaskRegistered: (@MainActor () -> Void)? = nil,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> URL {
        // Ensure background session is awake and inspect any running task that
        // survived an app relaunch before deciding where to resume.
        let runningTasks = await allBackgroundTasks()
        guard !isWiping else { throw CancellationError() }

        if Self.fileMatchesExactSize(at: destination, expectedSize: expectedSize) {
            Self.cleanupPartialFiles(for: destination, sourceURL: nil)
            progress(expectedSize, expectedSize)
            return destination
        }

        let state = Self.preparePartState(
            for: destination,
            sourceURL: url,
            expectedSize: expectedSize
        )
        if state.committedOffset >= expectedSize {
            try Self.finalizeCompletePartFile(
                for: destination,
                expectedSize: expectedSize,
                sha256State: state.sha256State
            ).map { hex in
                self.computedSHA256ByPath[destination.standardizedFileURL.path] = hex
            }
            progress(expectedSize, expectedSize)
            return destination
        }

        // Written before the first byte: deleting the model finds the resume
        // data of an unfinished first chunk through this file.
        if state.committedOffset == 0 { try? Self.writePartMetadata(state, for: destination) }

        progress(state.committedOffset, expectedSize)

        var offset = state.committedOffset
        var chunkSize = max(Self.minChunkSize, min(Self.defaultChunkSize, state.chunkSize))
        let maxAttemptsPerChunk = 6
        let maxEtagRestarts = 3
        var etagRestartCount = 0
        var cdnExpiryCount = 0
        var useForegroundForNextAttempt = false
        var chunkTransitionToken: UUID?
        var notifiedInitialRegistration = false
        defer {
            if let token = chunkTransitionToken {
                endBackgroundWork(token)
            }
        }

        // Adopt an in-flight chunk task matching our current offset if one is
        // already running in `nsurlsessiond` (e.g. enqueued during a background
        // wake while the app was terminated). Cancel any stale chunk tasks for
        // the same destination so they cannot compete for bandwidth.
        var adoptedRangeForFirstPass: ClosedRange<Int64>? = nil
        for raw in runningTasks {
            guard let task = raw as? URLSessionDownloadTask,
                  let desc = TaskDescriptor.decode(from: task.taskDescription),
                  desc.matches(destination: destination) else { continue }
            let key = TaskKey(isForeground: false, taskID: task.taskIdentifier)
            guard pendingByKey[key] == nil, !invalidatedKeys.contains(key) else { continue }
            if task.state == .running,
               let start = desc.rangeStart, let end = desc.rangeEnd,
               start == offset, end >= start, end < expectedSize,
               adoptedRangeForFirstPass == nil {
                adoptedRangeForFirstPass = start...end
            } else {
                task.cancel()
            }
        }

        while offset < expectedSize {
            try Task.checkCancellation()
            guard !isWiping else { throw CancellationError() }

            // Re-check disk before starting the next chunk in case a
            // background completion landed between iterations.
            if Self.fileMatchesExactSize(at: destination, expectedSize: expectedSize) {
                progress(expectedSize, expectedSize)
                return destination
            }

            let rangeEnd: Int64
            if let adopted = adoptedRangeForFirstPass {
                rangeEnd = adopted.upperBound
                adoptedRangeForFirstPass = nil
            } else {
                rangeEnd = min(offset + chunkSize - 1, expectedSize - 1)
            }
            let chunkRange = offset...rangeEnd
            let chunkBase = offset

            var attempt = 0
            while true {
                try Task.checkCancellation()
                guard !isWiping else { throw CancellationError() }
                do {
                    let outcome = try await downloadSingleTransfer(
                        from: url,
                        to: destination,
                        expectedSize: expectedSize,
                        range: chunkRange,
                        chunkSize: chunkSize,
                        useForeground: useForegroundForNextAttempt,
                        onTaskRegistered: {
                            if !notifiedInitialRegistration {
                                notifiedInitialRegistration = true
                                onTaskRegistered?()
                            }
                            if let token = chunkTransitionToken {
                                chunkTransitionToken = nil
                                self.endBackgroundWork(token)
                            }
                        },
                        progress: { receivedInChunk, _ in
                            let clamped = min(chunkBase + max(0, receivedInChunk), expectedSize)
                            progress(clamped, expectedSize)
                        }
                    )
                    // A successful chunk resets foreground fallback so future
                    // chunks still benefit from background URLSession.
                    useForegroundForNextAttempt = false
                    switch outcome {
                    case .wholeFile(let finalURL):
                        progress(expectedSize, expectedSize)
                        return finalURL
                    case .chunkAppended(let committedOffset, let finalizedSHA256):
                        if committedOffset > offset {
                            cdnExpiryCount = 0
                        }
                        offset = committedOffset
                        progress(min(offset, expectedSize), expectedSize)
                        if let finalizedSHA256 {
                            computedSHA256ByPath[destination.standardizedFileURL.path] = finalizedSHA256
                        }
                        if offset < expectedSize, chunkTransitionToken == nil {
                            chunkTransitionToken = beginBackgroundWork()
                        }
                    }
                    break
                } catch {
                    if Task.isCancelled || Self.isUserCancellationError(error) {
                        throw CancellationError()
                    }
                    let ns = error as NSError
                    if ns.domain == "HFDownload", ns.code == Self.rangeNotSupportedCode {
                        throw error
                    }
                    if ns.domain == "HFDownload", ns.code == Self.etagChangedCode {
                        // Upstream file changed mid-download: restart cleanly
                        // from 0, but cap full restarts so a file that keeps
                        // changing upstream fails instead of looping forever.
                        etagRestartCount += 1
                        guard etagRestartCount <= maxEtagRestarts else { throw error }
                        Self.cleanupPartialFiles(for: destination, sourceURL: url)
                        offset = 0
                        cdnExpiryCount = 0
                        progress(0, expectedSize)
                        break
                    }
                    if ns.domain == "HFDownload", ns.code == Self.cdnExpiredCode {
                        // Cap total CDN expiry retries per chunk offset so a
                        // broken/revoked signed URL or device clock skew fails
                        // cleanly instead of looping forever every 500 ms.
                        guard Self.recordCDNExpiryRetry(count: &cdnExpiryCount) else {
                            throw NSError(
                                domain: "HFDownload",
                                code: Self.cdnExpiryExhaustedCode,
                                userInfo: [NSLocalizedDescriptionKey:
                                    "Download link kept expiring after repeated retries. Check your device clock and network, then retry."]
                            )
                        }
                        // Signed CDN URL expired mid-chunk -> shrink chunk size
                        // so even slower links stay comfortably inside 60 min.
                        let smaller = max(Self.minChunkSize, chunkSize / 2)
                        if smaller < chunkSize {
                            chunkSize = smaller
                            Self.updatePersistedChunkSize(smaller, for: destination)
                        }
                    }
                    if ns.domain == "HFDownload", ns.code == Self.backgroundStalledCode {
                        // Background daemon wedged at 0 bytes in foreground ->
                        // rescue this chunk via standard foreground URLSession.
                        useForegroundForNextAttempt = true
                    } else if useForegroundForNextAttempt,
                              UIApplication.shared.applicationState != .active {
                        // Backgrounded mid-foreground-fallback -> hand back to
                        // background URLSession on retry.
                        useForegroundForNextAttempt = false
                    }

                    attempt += 1
                    guard attempt < maxAttemptsPerChunk,
                          Self.isChunkRetryableError(error) else {
                        throw error
                    }

                    // Re-check whether the chunk actually completed before retrying.
                    if Self.fileMatchesExactSize(at: destination, expectedSize: expectedSize) {
                        progress(expectedSize, expectedSize)
                        return destination
                    }
                    let refreshed = Self.preparePartState(
                        for: destination,
                        sourceURL: url,
                        expectedSize: expectedSize
                    )
                    if refreshed.committedOffset > offset {
                        offset = refreshed.committedOffset
                        cdnExpiryCount = 0
                        progress(min(offset, expectedSize), expectedSize)
                        break
                    }

                    let delayNs = Self.chunkRetryDelayNs(attempt: attempt, error: error)
                    try await Task.sleep(nanoseconds: delayNs)
                    // If chunk size shrank after CDN expiry, break out to
                    // recompute a smaller range from the same `offset`.
                    if ns.domain == "HFDownload", ns.code == Self.cdnExpiredCode {
                        break
                    }
                }
            }
        }

        return destination
    }

    // MARK: - Single transfer (whole file or one Range chunk)

    private func downloadSingleTransfer(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        range: ClosedRange<Int64>?,
        chunkSize: Int64?,
        useForeground: Bool,
        onTaskRegistered: (@MainActor () -> Void)? = nil,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> SingleTransferOutcome {
        guard !isWiping else { throw CancellationError() }

        let targetSession = useForeground ? foregroundSession : session
        let isFG = useForeground

        // For background transfers, query existing tasks so a transfer that
        // survived an app relaunch is adopted rather than duplicated.
        let running: [URLSessionTask] = isFG ? [] : await allBackgroundTasks()
        guard !isWiping else { throw CancellationError() }

        // Creating / querying the background session can deliver events that
        // finished while the app wasn't running — re-check disk immediately.
        if let range {
            if expectedSize > 0, Self.fileMatchesExactSize(at: destination, expectedSize: expectedSize) {
                return .wholeFile(destination)
            }
            if let meta = Self.readPartMetadata(for: destination),
               meta.sourceURL == url.absoluteString,
               meta.expectedSize == expectedSize,
               meta.committedOffset >= range.upperBound + 1 {
                return .chunkAppended(committedOffset: meta.committedOffset, finalizedSHA256: nil)
            }
        } else if expectedSize > 0,
                  Self.fileMatchesExactSize(at: destination, expectedSize: expectedSize) {
            return .wholeFile(destination)
        }

        let wifiOnly = AppSettings.shared.wifiOnlyDownloads
        let onExpensive = pathMonitor.currentPath.isExpensive
        let adopted: URLSessionDownloadTask? = running
            .compactMap { $0 as? URLSessionDownloadTask }
            .first { task in
                let key = TaskKey(isForeground: false, taskID: task.taskIdentifier)
                guard task.state == .running,
                      pendingByKey[key] == nil,
                      !invalidatedKeys.contains(key),
                      let desc = TaskDescriptor.decode(from: task.taskDescription),
                      desc.matches(destination: destination) else {
                    return false
                }
                // If the user turned Wi-Fi Only OFF while on cellular, do not
                // adopt a task created with cellular disabled — let it be
                // recreated below with cellular access enabled.
                if !wifiOnly, onExpensive, let origReq = task.originalRequest,
                   (!origReq.allowsCellularAccess || !origReq.allowsExpensiveNetworkAccess) {
                    return false
                }
                if let range {
                    return desc.rangeStart == range.lowerBound && desc.rangeEnd == range.upperBound
                }
                guard !desc.isChunked else { return false }
                return task.originalRequest?.url == url
                    || task.originalRequest == nil
                    || task.originalRequest?.url?.host?.lowercased().hasSuffix(".hf.co") == true
                    || desc.sourceURL == url.absoluteString
            }

        // Cancel duplicate untracked background tasks targeting the same
        // destination (excluding the one we are adopting).
        if !isFG {
            for raw in running {
                guard let task = raw as? URLSessionDownloadTask,
                      task !== adopted else { continue }
                let key = TaskKey(isForeground: false, taskID: task.taskIdentifier)
                guard pendingByKey[key] == nil, !invalidatedKeys.contains(key),
                      let desc = TaskDescriptor.decode(from: task.taskDescription),
                      desc.matches(destination: destination) else { continue }
                task.cancel()
            }
        }

        let descriptor = TaskDescriptor(
            destinationPath: destination.path,
            relativePath: Self.relativeContainerPath(for: destination),
            sourceURL: url.absoluteString,
            expectedSize: expectedSize,
            rangeStart: range?.lowerBound,
            rangeEnd: range?.upperBound,
            chunkSize: chunkSize,
            retriedInBackground: false
        )
        let expectedTransferLength: Int64 = range.map { $0.upperBound - $0.lowerBound + 1 } ?? expectedSize
        let cancellation = DownloadCancellation()

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let currentWifiOnly = AppSettings.shared.wifiOnlyDownloads
                let request = Self.buildRequest(
                    url: url,
                    range: range,
                    wifiOnly: currentWifiOnly
                )

                if currentWifiOnly {
                    let adoptedMayUseCellular = adopted.map { task in
                        guard let req = task.originalRequest else { return true }
                        return req.allowsCellularAccess || req.allowsExpensiveNetworkAccess
                    } ?? false
                    if (adopted == nil || adoptedMayUseCellular),
                       self.pathMonitor.currentPath.isExpensive {
                        let wifiError = NSError(
                            domain: "HFDownload", code: -5,
                            userInfo: [NSLocalizedDescriptionKey:
                                "Wi-Fi only downloads is on and this connection is cellular. Connect to Wi-Fi or turn the setting off in Settings → Models."]
                        )
                        if let adopted {
                            let adoptedKey = TaskKey(isForeground: false, taskID: adopted.taskIdentifier)
                            self.invalidatedKeys.insert(adoptedKey)
                            self.resumeHandledKeys.insert(adoptedKey)
                            let resumeKey = Self.resumeStorageKey(for: url, range: range)
                            let token = Self.resumeGenerationToken(forKey: resumeKey)
                            adopted.cancel(byProducingResumeData: { [weak self] data in
                                Task { @MainActor [weak self] in
                                    if let data {
                                        if self?.isWiping == true {
                                            Self.removeOrphanedTempFile(forResumeData: data)
                                        } else {
                                            Self.storeResumeData(data, forKey: resumeKey, expectedToken: token)
                                        }
                                    }
                                    continuation.resume(throwing: wifiError)
                                }
                            })
                        } else {
                            continuation.resume(throwing: wifiError)
                        }
                        return
                    }
                }

                // Re-check adopted task state right before registering so a
                // task that finished between `getAllTasks` and here never hangs.
                if let adopted, adopted.state == .running {
                    let key = TaskKey(isForeground: false, taskID: adopted.taskIdentifier)
                    let received = max(0, adopted.countOfBytesReceived)
                    self.pendingByKey[key] = Pending(
                        key: key,
                        task: adopted,
                        descriptor: descriptor,
                        sourceURL: url,
                        request: request,
                        destination: destination,
                        expectedSize: expectedSize,
                        // Treat adopted tasks conservatively as potentially
                        // resumed/redirected so an expired Xet-bridge CDN URL
                        // restarts fresh instead of failing with 403.
                        usedResumeData: true,
                        didRestartFresh: false,
                        progress: progress,
                        continuation: continuation,
                        cancellation: cancellation,
                        lastBytesReceived: received,
                        lastProgressAt: Date()
                    )
                    cancellation.install(adopted)
                    if received > 0 {
                        progress(received, expectedTransferLength)
                    }
                    onTaskRegistered?()
                    self.ensureStallWatchdogRunning()
                    return
                }

                let resumeKey = Self.resumeStorageKey(for: url, range: range)
                let task: URLSessionDownloadTask
                let usedResumeData: Bool
                if let resumeData = Self.consumeResumeData(forKey: resumeKey) {
                    task = targetSession.downloadTask(withResumeData: resumeData)
                    usedResumeData = true
                } else {
                    // Bump generation so any late cancel(byProducingResumeData:)
                    // callback from a prior transfer cannot resurrect stale
                    // resume data after this fresh transfer starts.
                    Self.invalidateResumeGeneration(forKey: resumeKey)
                    task = targetSession.downloadTask(with: request)
                    usedResumeData = false
                }
                task.taskDescription = descriptor.encode()
                let key = TaskKey(isForeground: isFG, taskID: task.taskIdentifier)
                self.pendingByKey[key] = Pending(
                    key: key,
                    task: task,
                    descriptor: descriptor,
                    sourceURL: url,
                    request: request,
                    destination: destination,
                    expectedSize: expectedSize,
                    usedResumeData: usedResumeData,
                    didRestartFresh: false,
                    progress: progress,
                    continuation: continuation,
                    cancellation: cancellation,
                    lastBytesReceived: 0,
                    lastProgressAt: Date()
                )
                task.resume()
                cancellation.install(task)
                onTaskRegistered?()
                self.ensureStallWatchdogRunning()
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func allBackgroundTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
    }

    private nonisolated static func buildRequest(
        url: URL,
        range: ClosedRange<Int64>?,
        wifiOnly: Bool
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.setValue("ios-local-llm/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        // Attach HF token for huggingface.co downloads only — never leak to
        // unrelated hosts.
        if let host = url.host?.lowercased(),
           host == "huggingface.co" || host.hasSuffix(".huggingface.co") {
            HFTokenStore.authorize(&request)
        }
        request.allowsCellularAccess = !wifiOnly
        request.allowsExpensiveNetworkAccess = !wifiOnly
        return request
    }

    // MARK: - Foreground stall watchdog

    private func ensureStallWatchdogRunning() {
        guard stallWatchdogTask == nil, !pendingByKey.isEmpty else { return }
        stallWatchdogTask = Task { @MainActor [weak self] in
            while let self, !self.pendingByKey.isEmpty {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { break }
                self.checkForForegroundStalls()
            }
            self?.stallWatchdogTask = nil
        }
    }

    private func checkForForegroundStalls() {
        // Never interfere while backgrounded or offline, or while waiting for
        // Wi-Fi on a cellular connection.
        guard UIApplication.shared.applicationState == .active,
              pathMonitor.currentPath.status == .satisfied else {
            let now = Date()
            for key in pendingByKey.keys {
                pendingByKey[key]?.lastProgressAt = now
            }
            return
        }
        if AppSettings.shared.wifiOnlyDownloads, pathMonitor.currentPath.isExpensive {
            let now = Date()
            for key in pendingByKey.keys {
                pendingByKey[key]?.lastProgressAt = now
            }
            return
        }

        let now = Date()
        for (key, pending) in pendingByKey {
            guard !pending.stalledRestartTriggered else { continue }
            let idle = now.timeIntervalSince(pending.lastProgressAt)

            // 1. Background session produced 0 bytes for 45s in foreground:
            //    `nsurlsessiond` is wedged (common in sideloaded builds).
            //    Cancel and let the chunk loop retry on the foreground session.
            if !key.isForeground, pending.lastBytesReceived == 0, idle >= 45 {
                pendingByKey[key]?.stalledRestartTriggered = true
                if let removed = pendingByKey.removeValue(forKey: key) {
                    invalidatedKeys.insert(key)
                    removed.task.cancel()
                    removed.continuation.resume(throwing: NSError(
                        domain: "HFDownload",
                        code: Self.backgroundStalledCode,
                        userInfo: [NSLocalizedDescriptionKey: "Background download stalled; retrying directly…"]
                    ))
                }
                continue
            }

            // 2. Active task stopped receiving bytes for 120s while foreground
            //    and online: park its resume data and let the retry loop
            //    establish a fresh connection.
            if pending.lastBytesReceived > 0, idle >= 120 {
                pendingByKey[key]?.stalledRestartTriggered = true
                if let removed = pendingByKey.removeValue(forKey: key) {
                    invalidatedKeys.insert(key)
                    resumeHandledKeys.insert(key)
                    let resumeKey = Self.resumeStorageKey(
                        for: removed.sourceURL,
                        range: removed.descriptor.rangeStart.flatMap { start in
                            removed.descriptor.rangeEnd.map { start...$0 }
                        }
                    )
                    let token = Self.resumeGenerationToken(forKey: resumeKey)
                    let continuation = removed.continuation
                    removed.task.cancel(byProducingResumeData: { [weak self] data in
                        Task { @MainActor [weak self] in
                            if let data {
                                if self?.isWiping == true {
                                    Self.removeOrphanedTempFile(forResumeData: data)
                                } else {
                                    Self.storeResumeData(data, forKey: resumeKey, expectedToken: token)
                                }
                            }
                            continuation.resume(throwing: URLError(.timedOut))
                        }
                    })
                }
            }
        }
    }

    // MARK: - Background wake coordination

    private func beginBackgroundWork() -> UUID {
        let token = UUID()
        activeBackgroundWorkTokens.insert(token)
        backgroundSettleTask?.cancel()
        backgroundSettleTask = nil
        if bgTaskID == .invalid {
            bgTaskID = UIApplication.shared.beginBackgroundTask(
                withName: "HFBackgroundDownloadCommit"
            ) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.flushSystemCompletionHandlerNow()
                }
            }
        }
        return token
    }

    private func endBackgroundWork(_ token: UUID) {
        activeBackgroundWorkTokens.remove(token)
        if activeBackgroundWorkTokens.isEmpty {
            if didReceiveFinishBackgroundEvents {
                scheduleBackgroundSettleFlush()
            } else {
                endBackgroundTaskIfNeeded()
            }
        }
    }

    private func scheduleBackgroundSettleFlush() {
        backgroundSettleTask?.cancel()
        backgroundSettleTask = Task { @MainActor [weak self] in
            // Short settle window so an awaited caller resuming from a
            // finished chunk/shard can enqueue its next URLSessionTask before
            // iOS suspends the process.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.activeBackgroundWorkTokens.isEmpty {
                self.flushSystemCompletionHandlerNow()
            }
        }
    }

    private func armBackgroundWakeDeadline() {
        backgroundWakeDeadlineTask?.cancel()
        backgroundWakeDeadlineTask = Task { @MainActor [weak self] in
            // Always release iOS's handler well inside the ~30s wake budget.
            try? await Task.sleep(nanoseconds: 22_000_000_000)
            guard !Task.isCancelled else { return }
            self?.flushSystemCompletionHandlerNow()
        }
    }

    private func flushSystemCompletionHandlerNow() {
        backgroundSettleTask?.cancel()
        backgroundSettleTask = nil
        backgroundWakeDeadlineTask?.cancel()
        backgroundWakeDeadlineTask = nil
        didReceiveFinishBackgroundEvents = false
        let handler = systemCompletionHandler
        systemCompletionHandler = nil
        endBackgroundTaskIfNeeded()
        handler?()
    }

    private func endBackgroundTaskIfNeeded() {
        guard bgTaskID != .invalid else { return }
        let id = bgTaskID
        bgTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Chunked `.part` storage helpers

    nonisolated static func partURL(for destination: URL) -> URL {
        URL(fileURLWithPath: destination.path + ".part")
    }

    nonisolated static func partMetaURL(for destination: URL) -> URL {
        URL(fileURLWithPath: destination.path + ".part.meta")
    }

    private nonisolated static func chunkStagingURL(
        for destination: URL,
        rangeStart: Int64,
        rangeEnd: Int64
    ) -> URL {
        URL(fileURLWithPath: destination.path + ".chunk.\(rangeStart)-\(rangeEnd).tmp")
    }

    nonisolated static func readPartMetadata(for destination: URL) -> PartMetadata? {
        guard let data = try? Data(contentsOf: partMetaURL(for: destination)),
              let meta = try? JSONDecoder().decode(PartMetadata.self, from: data) else {
            return nil
        }
        return meta
    }

    private nonisolated static func writePartMetadata(_ meta: PartMetadata, for destination: URL) throws {
        let data = try JSONEncoder().encode(meta)
        try data.write(to: partMetaURL(for: destination), options: [.atomic])
    }

    private nonisolated static func updatePersistedChunkSize(_ chunkSize: Int64, for destination: URL) {
        guard var meta = readPartMetadata(for: destination) else { return }
        meta.chunkSize = chunkSize
        try? writePartMetadata(meta, for: destination)
    }

    /// Validated partial bytes already committed to `<destination>.part` on
    /// disk. Used by `HFModelDownloadManager` for accurate resume progress and
    /// disk-space preflight without double-counting already-downloaded shards.
    nonisolated static func partialBytesOnDisk(
        for destination: URL,
        expectedSize: Int64,
        sourceURL: URL? = nil
    ) -> Int64 {
        guard expectedSize > 0,
              let meta = readPartMetadata(for: destination),
              meta.expectedSize == expectedSize else { return 0 }
        if let sourceURL, meta.sourceURL != sourceURL.absoluteString {
            return 0
        }
        let part = partURL(for: destination)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: part.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            return 0
        }
        return max(0, min(size, min(meta.committedOffset, expectedSize)))
    }

    /// Loads and reconciles `.part` + `.part.meta` for a transfer, truncating
    /// any uncommitted trailing bytes from a prior crash mid-append.
    nonisolated static func preparePartState(
        for destination: URL,
        sourceURL: URL,
        expectedSize: Int64
    ) -> PartMetadata {
        let fm = FileManager.default
        let part = partURL(for: destination)
        let metaURL = partMetaURL(for: destination)

        let saved = readPartMetadata(for: destination).flatMap {
            $0.sourceURL == sourceURL.absoluteString && $0.expectedSize == expectedSize ? $0 : nil
        }
        guard let existing = saved,
              fm.fileExists(atPath: part.path),
              let attrs = try? fm.attributesOfItem(atPath: part.path),
              let actualSize = (attrs[.size] as? NSNumber)?.int64Value,
              actualSize >= 0 else {
            try? fm.removeItem(at: part)
            try? fm.removeItem(at: metaURL)
            return PartMetadata(
                sourceURL: sourceURL.absoluteString,
                expectedSize: expectedSize,
                committedOffset: 0,
                etag: nil,
                // The size of the first chunk is part of its resume-data key.
                chunkSize: saved?.chunkSize ?? defaultChunkSize,
                sha256State: nil
            )
        }

        let safeOffset = max(0, min(actualSize, min(existing.committedOffset, expectedSize)))
        var updated = existing
        if actualSize > safeOffset {
            if let handle = try? FileHandle(forUpdating: part) {
                try? handle.truncate(atOffset: UInt64(safeOffset))
                try? handle.synchronize()
                try? handle.close()
            }
        }
        if safeOffset != existing.committedOffset {
            updated.committedOffset = safeOffset
            // Cannot trust the persisted hash context if `.part` shrank below
            // `committedOffset`.
            updated.sha256State = nil
            try? writePartMetadata(updated, for: destination)
        }
        return updated
    }

    /// Removes `.part`, `.part.meta`, stray `.tmp` / `.chunk.*.tmp` files, and
    /// any persisted resume sidecar for `destination`.
    nonisolated static func cleanupPartialFiles(for destination: URL, sourceURL: URL? = nil) {
        let fm = FileManager.default
        if let meta = readPartMetadata(for: destination),
           let metaURL = URL(string: meta.sourceURL),
           meta.committedOffset < meta.expectedSize {
            let chunkLen = max(minChunkSize, min(defaultChunkSize, meta.chunkSize))
            let end = min(meta.committedOffset + chunkLen - 1, meta.expectedSize - 1)
            clearResumeData(forKey: resumeStorageKey(for: metaURL, range: meta.committedOffset...end))
            clearResumeData(for: metaURL)
        }
        try? fm.removeItem(at: partURL(for: destination))
        try? fm.removeItem(at: partMetaURL(for: destination))
        try? fm.removeItem(at: URL(fileURLWithPath: destination.path + ".tmp"))
        let parent = destination.deletingLastPathComponent()
        let chunkPrefix = destination.lastPathComponent + ".chunk."
        if let entries = try? fm.contentsOfDirectory(atPath: parent.path) {
            for entry in entries where entry.hasPrefix(chunkPrefix) && entry.hasSuffix(".tmp") {
                try? fm.removeItem(at: parent.appendingPathComponent(entry))
            }
        }
        if let sourceURL {
            clearResumeData(for: sourceURL)
        }
    }

    /// Appends a verified downloaded chunk at `stagingURL` into `<destination>.part`
    /// at exact offset `rangeStart`, updating the incremental SHA-256 context
    /// in flight and atomically committing `.part.meta` (or promoting `.part`
    /// to `destination` on the final chunk).
    nonisolated static func appendChunk(
        stagingURL: URL,
        destination: URL,
        sourceURL: URL,
        expectedSize: Int64,
        rangeStart: Int64,
        rangeEnd: Int64,
        chunkSize: Int64,
        responseETag: String?
    ) throws -> (committedOffset: Int64, finalizedSHA256: String?) {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: stagingURL) }

        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let existingMeta = readPartMetadata(for: destination)
        if rangeStart > 0 {
            guard let existingMeta,
                  existingMeta.sourceURL == sourceURL.absoluteString,
                  existingMeta.expectedSize == expectedSize,
                  existingMeta.committedOffset == rangeStart else {
                throw NSError(
                    domain: "HFDownload",
                    code: truncatedTransferCode,
                    userInfo: [NSLocalizedDescriptionKey: "Partial download state changed; retrying chunk."]
                )
            }
            if let prevETag = existingMeta.etag, !prevETag.isEmpty,
               let newETag = responseETag, !newETag.isEmpty,
               prevETag != newETag {
                throw NSError(
                    domain: "HFDownload",
                    code: etagChangedCode,
                    userInfo: [NSLocalizedDescriptionKey: "Remote file changed while downloading; restarting."]
                )
            }
        }

        var hasher: IncrementalSHA256?
        if rangeStart == 0 {
            hasher = IncrementalSHA256()
        } else if let state = existingMeta?.sha256State {
            hasher = IncrementalSHA256(serialized: state)
        }

        let part = partURL(for: destination)
        if rangeStart == 0 || !fm.fileExists(atPath: part.path) {
            if fm.fileExists(atPath: part.path) {
                try? fm.removeItem(at: part)
            }
            guard fm.createFile(atPath: part.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            FileManager.excludeFromBackup(part)
        }

        let readHandle = try FileHandle(forReadingFrom: stagingURL)
        defer { try? readHandle.close() }
        _ = fcntl(readHandle.fileDescriptor, F_NOCACHE, 1)

        let writeHandle = try FileHandle(forUpdating: part)
        defer { try? writeHandle.close() }
        _ = fcntl(writeHandle.fileDescriptor, F_NOCACHE, 1)

        try writeHandle.truncate(atOffset: UInt64(rangeStart))
        try writeHandle.seek(toOffset: UInt64(rangeStart))

        var bytesAppended: Int64 = 0
        while try autoreleasepool(invoking: { () throws -> Bool in
            try Task.checkCancellation()
            guard let chunk = try readHandle.read(upToCount: 4 << 20), !chunk.isEmpty else {
                return false
            }
            try writeHandle.write(contentsOf: chunk)
            hasher?.update(chunk)
            bytesAppended += Int64(chunk.count)
            return true
        }) {}

        let expectedChunkLength = rangeEnd - rangeStart + 1
        guard bytesAppended == expectedChunkLength else {
            throw NSError(
                domain: "HFDownload",
                code: truncatedTransferCode,
                userInfo: [NSLocalizedDescriptionKey: "Downloaded chunk was truncated (\(bytesAppended)/\(expectedChunkLength) bytes)."]
            )
        }

        try writeHandle.synchronize()
        try writeHandle.close()

        let newOffset = rangeEnd + 1
        let effectiveETag = (responseETag?.isEmpty == false) ? responseETag : existingMeta?.etag

        if newOffset == expectedSize {
            let finalHex = try finalizeCompletePartFile(
                for: destination,
                expectedSize: expectedSize,
                sha256State: hasher?.serialized
            )
            return (committedOffset: newOffset, finalizedSHA256: finalHex)
        }

        let updatedMeta = PartMetadata(
            sourceURL: sourceURL.absoluteString,
            expectedSize: expectedSize,
            committedOffset: newOffset,
            etag: effectiveETag,
            chunkSize: chunkSize,
            sha256State: hasher?.serialized
        )
        try writePartMetadata(updatedMeta, for: destination)
        return (committedOffset: newOffset, finalizedSHA256: nil)
    }

    private nonisolated static func finalizeCompletePartFile(
        for destination: URL,
        expectedSize: Int64,
        sha256State: Data?
    ) throws -> String? {
        let fm = FileManager.default
        let part = partURL(for: destination)
        let attrs = try fm.attributesOfItem(atPath: part.path)
        let partSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        guard partSize == expectedSize else {
            throw NSError(
                domain: "HFDownload",
                code: truncatedTransferCode,
                userInfo: [NSLocalizedDescriptionKey: "Assembled file size mismatch (\(partSize)/\(expectedSize) bytes)."]
            )
        }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: part, to: destination)
        try? fm.removeItem(at: partMetaURL(for: destination))
        FileManager.excludeFromBackup(destination)
        return sha256State.flatMap(IncrementalSHA256.init(serialized:))?.finalizedHex()
    }

    /// Parses an HTTP `Content-Range: bytes <start>-<end>/<total>` header.
    nonisolated static func parseContentRange(_ header: String?) -> (start: Int64, end: Int64, total: Int64)? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let slashParts = spec.split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2, let total = Int64(slashParts[1]), total > 0 else { return nil }
        let rangeParts = slashParts[0].split(separator: "-", maxSplits: 1)
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0]),
              let end = Int64(rangeParts[1]),
              start >= 0, end >= start, end < total else {
            return nil
        }
        return (start, end, total)
    }

    /// True when `responseURL` points to a redirected CDN host (such as
    /// Hugging Face's `us.aws.cdn.hf.co` / `xethub.hf.co` / S3 / CloudFront)
    /// rather than the original `huggingface.co` origin. A 400/401/403/412/416
    /// from such a host indicates an expired signed URL or stale range, never
    /// a gated-repository Hugging Face token error.
    nonisolated static func isSignedCDNRedirect(responseURL: URL?, sourceURL: URL) -> Bool {
        guard let responseURL,
              let respHost = responseURL.host?.lowercased(),
              let srcHost = sourceURL.host?.lowercased(),
              respHost != srcHost else {
            return false
        }
        if respHost.hasSuffix(".hf.co")
            || respHost.hasSuffix(".huggingface.co")
            || respHost.hasSuffix(".amazonaws.com")
            || respHost.hasSuffix(".cloudfront.net") {
            return true
        }
        if let items = URLComponents(url: responseURL, resolvingAgainstBaseURL: false)?.queryItems {
            let names = Set(items.map { $0.name.lowercased() })
            if names.contains("expires") || names.contains("x-amz-expires") || names.contains("signature") {
                return true
            }
        }
        return false
    }

    private nonisolated static func fileMatchesExactSize(at url: URL, expectedSize: Int64) -> Bool {
        guard expectedSize > 0,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            return false
        }
        return size == expectedSize
    }

    private nonisolated static func relativeContainerPath(for url: URL) -> String? {
        let std = url.standardizedFileURL.path
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.standardizedFileURL.path,
           std.hasPrefix(docs + "/") {
            return "Documents/" + String(std.dropFirst(docs.count + 1))
        }
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.standardizedFileURL.path,
           std.hasPrefix(appSupport + "/") {
            return "Library/Application Support/" + String(std.dropFirst(appSupport.count + 1))
        }
        return nil
    }

    private nonisolated static func anchoredURL(forRelativePath relative: String) -> URL? {
        let fm = FileManager.default
        if relative.hasPrefix("Documents/"),
           let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            return docs.appendingPathComponent(String(relative.dropFirst("Documents/".count)))
        }
        if relative.hasPrefix("Library/Application Support/"),
           let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent(String(relative.dropFirst("Library/Application Support/".count)))
        }
        return nil
    }

    // MARK: - Resume data persistence
    //
    // URLSession hands back opaque resume data when a download task fails
    // (didCompleteWithError → NSURLSessionDownloadTaskResumeData). It's
    // persisted to a temp sidecar keyed by a hash of the source URL (and range
    // for chunked downloads), and consumed by the next download() for that key.

    private nonisolated static func resumeStorageKey(for url: URL, range: ClosedRange<Int64>?) -> String {
        guard let range else { return url.absoluteString }
        return "\(url.absoluteString)#range=\(range.lowerBound)-\(range.upperBound)"
    }

    private nonisolated static func resumeDataSidecar(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("hf-resume-\(name).dat")
    }

    private nonisolated static func resumeDataSidecar(for url: URL) -> URL {
        resumeDataSidecar(forKey: url.absoluteString)
    }

    /// Extracts the `CFNetworkDownload_*.tmp` filename referenced inside a
    /// URLSession resume plist so discarding expired/corrupt resume data also
    /// deletes the multi-GB scratch file instead of leaking disk space.
    nonisolated static func extractTempFileName(fromResumeData data: Data) -> String? {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil
              ) as? [String: Any] else {
            return nil
        }
        var candidates: [String] = []
        if let name = plist["NSURLSessionResumeInfoTempFileName"] as? String {
            candidates.append(name)
        }
        if let path = plist["NSURLSessionResumeInfoLocalPath"] as? String {
            candidates.append(URL(fileURLWithPath: path).lastPathComponent)
        }
        if let objects = plist["$objects"] as? [Any] {
            for item in objects {
                if let str = item as? String {
                    let leaf = URL(fileURLWithPath: str).lastPathComponent
                    if leaf.hasPrefix("CFNetworkDownload_") && leaf.hasSuffix(".tmp") {
                        candidates.append(leaf)
                    }
                }
            }
        }
        for name in candidates {
            guard name.hasPrefix("CFNetworkDownload_"),
                  name.hasSuffix(".tmp"),
                  !name.contains("/"),
                  !name.contains("..") else { continue }
            return name
        }
        return nil
    }

    private nonisolated static func removeOrphanedTempFile(forResumeData data: Data) {
        guard let name = extractTempFileName(fromResumeData: data) else { return }
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: tempFile)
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

    nonisolated static func isTransientNetworkError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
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
                 NSURLErrorCallIsActive,
                 NSURLErrorSecureConnectionFailed,
                 NSURLErrorCannotLoadFromNetwork,
                 NSURLErrorBackgroundSessionWasDisconnected,
                 NSURLErrorBackgroundSessionInUseByAnotherProcess:
                return true
            default:
                return false
            }
        }
        if ns.domain == NSPOSIXErrorDomain {
            switch Int32(ns.code) {
            case ECONNRESET, ETIMEDOUT, EPIPE, ENETDOWN, ENETUNREACH, ECONNABORTED:
                return true
            default:
                return false
            }
        }
        return false
    }

    private nonisolated static func isChunkRetryableError(_ error: Error) -> Bool {
        if isTransientNetworkError(error) { return true }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotDecodeRawData,
                 NSURLErrorCannotDecodeContentData,
                 NSURLErrorDownloadDecodingFailedMidStream,
                 NSURLErrorDownloadDecodingFailedToComplete:
                return true
            default:
                return false
            }
        }
        if ns.domain == NSCocoaErrorDomain {
            return ns.code == NSFileReadCorruptFileError
                || ns.code == NSPropertyListReadCorruptError
        }
        if ns.domain == "HFDownload" {
            return ns.code == 429
                || (500...599).contains(ns.code)
                || ns.code == cdnExpiredCode
                || ns.code == truncatedTransferCode
                || ns.code == backgroundStalledCode
        }
        return false
    }

    private nonisolated static func isUserCancellationError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private nonisolated static func chunkRetryDelayNs(attempt: Int, error: Error) -> UInt64 {
        let capSeconds: Double = 60
        let ns = error as NSError
        if ns.domain == "HFDownload",
           ns.code == backgroundStalledCode || ns.code == cdnExpiredCode {
            return 500_000_000
        }
        if let retryAfter = ns.userInfo["Retry-After"] as? String,
           let seconds = Double(retryAfter), seconds > 0 {
            return UInt64(min(seconds, capSeconds) * 1_000_000_000)
        }
        let base = 2.0 * pow(2.0, Double(attempt - 1)) // 2s, 4s, 8s, 16s, 32s
        let jittered = base * Double.random(in: 0.75...1.25)
        return UInt64(min(jittered, capSeconds) * 1_000_000_000)
    }

    /// Restarts a failed resumed or CDN-expired transfer once from the original
    /// Hugging Face resolve request so a corrupt temp file (`NSCocoaErrorDomain`
    /// 259) or expired Xet-bridge signed redirect (`HTTP 403/416`) recovers
    /// transparently instead of failing the model download.
    private func restartFreshFromFailedResume(_ pending: Pending) {
        let range = pending.descriptor.rangeStart.flatMap { start in
            pending.descriptor.rangeEnd.map { start...$0 }
        }
        let resumeKey = Self.resumeStorageKey(for: pending.sourceURL, range: range)
        Self.clearResumeData(forKey: resumeKey)
        let expectedLen = range.map { $0.upperBound - $0.lowerBound + 1 } ?? pending.expectedSize
        pending.progress(0, expectedLen)

        let targetSession = pending.key.isForeground ? foregroundSession : session
        let freshTask = targetSession.downloadTask(with: pending.request)
        freshTask.taskDescription = pending.descriptor.encode()
        let newKey = TaskKey(isForeground: pending.key.isForeground, taskID: freshTask.taskIdentifier)
        self.pendingByKey[newKey] = Pending(
            key: newKey,
            task: freshTask,
            descriptor: pending.descriptor,
            sourceURL: pending.sourceURL,
            request: pending.request,
            destination: pending.destination,
            expectedSize: pending.expectedSize,
            usedResumeData: false,
            didRestartFresh: true,
            progress: pending.progress,
            continuation: pending.continuation,
            cancellation: pending.cancellation,
            lastBytesReceived: 0,
            lastProgressAt: Date()
        )
        freshTask.resume()
        pending.cancellation.install(freshTask)
        ensureStallWatchdogRunning()
    }

    /// Enqueues the next chunk of a large file when the previous chunk
    /// completed while the app was terminated and woken in the background.
    private func enqueueNextBackgroundChunk(
        destination: URL,
        sourceURL: URL,
        expectedSize: Int64,
        nextOffset: Int64,
        chunkSize: Int64
    ) {
        guard !isWiping, nextOffset < expectedSize else { return }
        let clampedChunk = max(Self.minChunkSize, min(Self.defaultChunkSize, chunkSize))
        let nextEnd = min(nextOffset + clampedChunk - 1, expectedSize - 1)
        let range = nextOffset...nextEnd
        let request = Self.buildRequest(
            url: sourceURL,
            range: range,
            wifiOnly: AppSettings.shared.wifiOnlyDownloads
        )
        let descriptor = TaskDescriptor(
            destinationPath: destination.path,
            relativePath: Self.relativeContainerPath(for: destination),
            sourceURL: sourceURL.absoluteString,
            expectedSize: expectedSize,
            rangeStart: nextOffset,
            rangeEnd: nextEnd,
            chunkSize: clampedChunk,
            retriedInBackground: false
        )
        let task = session.downloadTask(with: request)
        task.taskDescription = descriptor.encode()
        task.resume()
    }

    struct ResumeGenerationToken: Equatable, Sendable {
        let globalEpoch: UInt64
        let keyGeneration: UInt64
    }

    private final class ResumeStorageCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var generations: [String: UInt64] = [:]
        private var globalEpoch: UInt64 = 0

        func token(forKey key: String) -> ResumeGenerationToken {
            lock.lock()
            defer { lock.unlock() }
            return ResumeGenerationToken(globalEpoch: globalEpoch, keyGeneration: generations[key] ?? 0)
        }

        func invalidate(key: String) {
            lock.lock()
            defer { lock.unlock() }
            generations[key] = (generations[key] ?? 0) &+ 1
        }

        /// Atomically checks `expectedToken` (when provided) and writes `data`
        /// to `sidecar`. Returns `false` if the token was invalidated before
        /// the write could commit.
        func storeIfValid(
            _ data: Data,
            to sidecar: URL,
            forKey key: String,
            expectedToken: ResumeGenerationToken?
        ) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if let expectedToken,
               (expectedToken.globalEpoch != globalEpoch
                || expectedToken.keyGeneration != (generations[key] ?? 0)) {
                return false
            }
            try? data.write(to: sidecar, options: [.atomic])
            return true
        }

        /// Atomically invalidates `key`, reads existing sidecar data (if any),
        /// and deletes the sidecar file.
        func invalidateAndTake(sidecar: URL, forKey key: String) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            generations[key] = (generations[key] ?? 0) &+ 1
            let data = try? Data(contentsOf: sidecar)
            try? FileManager.default.removeItem(at: sidecar)
            return data
        }

        /// Atomically invalidates all keys and removes every sidecar in `sidecars`,
        /// returning `(sidecarBytes, tempFileNames)` for post-lock temp cleanup.
        func invalidateAllAndRemove(sidecars: [URL]) -> (sidecarBytes: Int64, tempFileNames: [String]) {
            lock.lock()
            defer { lock.unlock() }
            globalEpoch &+= 1
            var sidecarBytes: Int64 = 0
            var tempNames: [String] = []
            var seenTemps = Set<String>()
            for url in sidecars {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                sidecarBytes += Int64(size)
                if let data = try? Data(contentsOf: url),
                   let tempName = BackgroundDownloadCoordinator.extractTempFileName(fromResumeData: data),
                   seenTemps.insert(tempName).inserted {
                    tempNames.append(tempName)
                }
                try? FileManager.default.removeItem(at: url)
            }
            return (sidecarBytes, tempNames)
        }
    }

    private nonisolated static let resumeStorage = ResumeStorageCoordinator()

    nonisolated static func resumeGenerationToken(for url: URL) -> ResumeGenerationToken {
        resumeStorage.token(forKey: url.absoluteString)
    }

    private nonisolated static func resumeGenerationToken(forKey key: String) -> ResumeGenerationToken {
        resumeStorage.token(forKey: key)
    }

    private nonisolated static func invalidateResumeGeneration(forKey key: String) {
        resumeStorage.invalidate(key: key)
    }

    nonisolated static func storeResumeData(
        _ data: Data,
        for url: URL?,
        expectedToken: ResumeGenerationToken? = nil
    ) {
        guard let url else { return }
        storeResumeData(data, forKey: url.absoluteString, expectedToken: expectedToken)
    }

    private nonisolated static func storeResumeData(
        _ data: Data,
        forKey key: String,
        expectedToken: ResumeGenerationToken? = nil
    ) {
        guard isUsableResumeData(data) else {
            removeOrphanedTempFile(forResumeData: data)
            if expectedToken == nil {
                clearResumeData(forKey: key)
            }
            return
        }
        let stored = resumeStorage.storeIfValid(
            data,
            to: resumeDataSidecar(forKey: key),
            forKey: key,
            expectedToken: expectedToken
        )
        if !stored {
            removeOrphanedTempFile(forResumeData: data)
        }
    }

    /// Returns persisted resume data for `url` (deleting the sidecar — it's
    /// single-use either way: consumed by the new task or invalid).
    nonisolated static func consumeResumeData(for url: URL) -> Data? {
        consumeResumeData(forKey: url.absoluteString)
    }

    private nonisolated static func consumeResumeData(forKey key: String) -> Data? {
        guard let data = resumeStorage.invalidateAndTake(
            sidecar: resumeDataSidecar(forKey: key),
            forKey: key
        ) else { return nil }
        guard isUsableResumeData(data) else {
            removeOrphanedTempFile(forResumeData: data)
            return nil
        }
        return data
    }

    nonisolated static func clearResumeData(for url: URL?) {
        guard let url else { return }
        clearResumeData(forKey: url.absoluteString)
    }

    private nonisolated static func clearResumeData(forKey key: String) {
        if let data = resumeStorage.invalidateAndTake(
            sidecar: resumeDataSidecar(forKey: key),
            forKey: key
        ) {
            removeOrphanedTempFile(forResumeData: data)
        }
    }

    /// True when the next `download()` of `url` continues an interrupted
    /// transfer instead of starting at byte 0. Corrupt or expired resume
    /// data (and its orphaned temp file) is discarded.
    nonisolated static func willResume(_ url: URL) -> Bool {
        let sidecar = resumeDataSidecar(for: url)
        guard let data = try? Data(contentsOf: sidecar) else { return false }
        if isUsableResumeData(data) { return true }
        removeOrphanedTempFile(forResumeData: data)
        try? FileManager.default.removeItem(at: sidecar)
        return false
    }

    /// Total bytes held by abandoned URLSession resume sidecars and the
    /// `CFNetworkDownload_*.tmp` scratch files they reference (matching what
    /// `clearAllResumeData()` removes).
    nonisolated static func staleResumeDataBytes() -> Int64 {
        var countedTempFiles = Set<String>()
        return resumeDataSidecars().reduce(0) { partial, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            var subtotal = Int64(size)
            if let data = try? Data(contentsOf: url),
               let tempName = extractTempFileName(fromResumeData: data),
               countedTempFiles.insert(tempName).inserted {
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(tempName)
                let tempSize = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                subtotal += Int64(tempSize)
            }
            return partial + subtotal
        }
    }

    /// Removes every persisted HF resume sidecar (and any orphaned
    /// `CFNetworkDownload_*.tmp` file it references) and returns bytes freed.
    @discardableResult
    nonisolated static func clearAllResumeData() -> Int64 {
        let (sidecarBytes, tempNames) = resumeStorage.invalidateAllAndRemove(
            sidecars: resumeDataSidecars()
        )
        var bytes = sidecarBytes
        for tempName in tempNames {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(tempName)
            let tempSize = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if (try? FileManager.default.removeItem(at: tempURL)) != nil {
                bytes += Int64(tempSize)
            }
        }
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
        foregroundSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    /// Invalidates destinations before deleting model storage. Late delegate
    /// callbacks cannot restore files or resume data after a reset.
    func cancelAllForWipe() async {
        isWiping = true
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        invalidatedKeys.formUnion(pendingByKey.keys)
        let pending = pendingByKey.values
        pendingByKey.removeAll()
        let deferred = deferredPauseContinuations.values
        deferredPauseContinuations.removeAll()
        resumeHandledKeys.removeAll()
        completedPauseResumeDataKeys.removeAll()
        computedSHA256ByPath.removeAll()
        for item in pending { item.continuation.resume(throwing: CancellationError()) }
        for (continuation, _) in deferred { continuation.resume(throwing: CancellationError()) }
        let bgTasks = await allBackgroundTasks()
        for task in bgTasks {
            invalidatedKeys.insert(TaskKey(isForeground: false, taskID: task.taskIdentifier))
            task.taskDescription = nil
            task.cancel()
        }
        let fgTasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            foregroundSession.getAllTasks { continuation.resume(returning: $0) }
        }
        for task in fgTasks {
            invalidatedKeys.insert(TaskKey(isForeground: true, taskID: task.taskIdentifier))
            task.taskDescription = nil
            task.cancel()
        }
        // An append still running would create the deleted folder again.
        for task in appendTasks.values {
            task.cancel()
            await task.value
        }
        _ = Self.clearAllResumeData()
    }

    func finishWipe() { isWiping = false }

    /// Stops the transfer writing to `destination` and keeps its partial
    /// bytes: committed `.part` chunks stay on disk, and URLSession's resume
    /// data for the active chunk/file is stored so `start()` continues where
    /// this one stopped.
    func pause(destination: URL) {
        let path = destination.standardizedFileURL.path
        for pending in pendingByKey.values
        where pending.destination.standardizedFileURL.path == path {
            // Suppress a subsequent raw `task.cancel()` from Swift task
            // cancellation so URLSession finishes producing resume data.
            pending.cancellation.suppressRawCancel()
            let taskKey = pending.key
            guard resumeHandledKeys.insert(taskKey).inserted else { continue }
            let range = pending.descriptor.rangeStart.flatMap { start in
                pending.descriptor.rangeEnd.map { start...$0 }
            }
            let resumeKey = Self.resumeStorageKey(for: pending.sourceURL, range: range)
            let token = Self.resumeGenerationToken(forKey: resumeKey)
            pending.task.cancel(byProducingResumeData: { [weak self] data in
                Task { @MainActor [weak self] in
                    if let data {
                        if self?.isWiping == true {
                            Self.removeOrphanedTempFile(forResumeData: data)
                        } else {
                            Self.storeResumeData(data, forKey: resumeKey, expectedToken: token)
                        }
                    }
                    guard let self else { return }
                    if let (continuation, error) = self.deferredPauseContinuations.removeValue(forKey: taskKey) {
                        continuation.resume(throwing: error)
                    } else if self.resumeHandledKeys.contains(taskKey) {
                        self.completedPauseResumeDataKeys.insert(taskKey)
                    }
                }
            })
        }
    }
}

// MARK: - URLSessionDownloadDelegate

extension BackgroundDownloadCoordinator: URLSessionDownloadDelegate {

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let isFG = session.configuration.identifier == nil
        let key = TaskKey(isForeground: isFG, taskID: downloadTask.taskIdentifier)
        let fm = FileManager.default

        // CRITICAL: URLSession deletes `location` the moment this delegate
        // method returns. The move MUST happen synchronously here — not
        // dispatched to MainActor — otherwise the temp file vanishes first.
        let response = downloadTask.response as? HTTPURLResponse
        let statusCode = response?.statusCode ?? 0
        let urlPath = downloadTask.originalRequest?.url?.path ?? "<unknown>"

        // Both URLSessions use `delegateQueue: .main`, so this method already
        // runs on the main thread.
        let pending: Pending? = MainActor.assumeIsolated {
            self.resumeHandledKeys.remove(key)
            self.completedPauseResumeDataKeys.remove(key)
            return self.pendingByKey.removeValue(forKey: key)
        }
        let invalidated = MainActor.assumeIsolated {
            self.isWiping || self.invalidatedKeys.contains(key)
        }
        if invalidated {
            try? fm.removeItem(at: location)
            pending?.continuation.resume(throwing: CancellationError())
            return
        }

        // Recover TaskDescriptor from in-memory `pending` or from
        // `taskDescription` (which survives app termination).
        guard let descriptor = pending?.descriptor
                ?? TaskDescriptor.decode(from: downloadTask.taskDescription) else {
            try? fm.removeItem(at: location)
            return
        }
        let destination = pending?.destination ?? descriptor.resolvedDestination()
        let sourceURL = pending?.sourceURL
            ?? descriptor.sourceURLObject
            ?? downloadTask.originalRequest?.url
            ?? downloadTask.currentRequest?.url
        let isCDN = sourceURL.map {
            Self.isSignedCDNRedirect(responseURL: response?.url, sourceURL: $0)
        } ?? false

        // Validate HTTP status — URLSession "succeeds" even on 4xx/5xx,
        // writing the error body to the temp file as if it were the asset.
        if let response, !(200...299).contains(statusCode) {
            try? fm.removeItem(at: location)
            let isStaleLinkStatus = [400, 401, 403, 404, 412, 416].contains(statusCode)
            if let pending, isStaleLinkStatus,
               (pending.usedResumeData || isCDN), !pending.didRestartFresh {
                MainActor.assumeIsolated {
                    self.restartFreshFromFailedResume(pending)
                }
                return
            }
            if isCDN && isStaleLinkStatus {
                if let pending {
                    pending.continuation.resume(throwing: NSError(
                        domain: "HFDownload",
                        code: Self.cdnExpiredCode,
                        userInfo: [NSLocalizedDescriptionKey:
                            "Download link expired (HTTP \(statusCode)); refreshing link…"]
                    ))
                } else if !isFG,
                          descriptor.retriedInBackground != true,
                          let sourceURL,
                          let start = descriptor.rangeStart,
                          let end = descriptor.rangeEnd,
                          descriptor.expectedSize > 0 {
                    // Terminated-app background wake hit an expired 1-hour CDN
                    // link: re-enqueue once with a fresh resolve URL (and
                    // halved chunk size) so the download still finishes.
                    MainActor.assumeIsolated {
                        let smaller = max(
                            Self.minChunkSize,
                            (descriptor.chunkSize ?? (end - start + 1)) / 2
                        )
                        Self.updatePersistedChunkSize(smaller, for: destination)
                        let nextEnd = min(start + smaller - 1, descriptor.expectedSize - 1)
                        let freshReq = Self.buildRequest(
                            url: sourceURL,
                            range: start...nextEnd,
                            wifiOnly: AppSettings.shared.wifiOnlyDownloads
                        )
                        let retryDesc = TaskDescriptor(
                            destinationPath: destination.path,
                            relativePath: Self.relativeContainerPath(for: destination),
                            sourceURL: sourceURL.absoluteString,
                            expectedSize: descriptor.expectedSize,
                            rangeStart: start,
                            rangeEnd: nextEnd,
                            chunkSize: smaller,
                            retriedInBackground: true
                        )
                        let retryTask = self.session.downloadTask(with: freshReq)
                        retryTask.taskDescription = retryDesc.encode()
                        retryTask.resume()
                    }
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
            if let retryAfter = response.value(forHTTPHeaderField: "Retry-After") {
                userInfo["Retry-After"] = retryAfter
            }
            pending?.continuation.resume(
                throwing: NSError(domain: "HFDownload", code: statusCode,
                                  userInfo: userInfo)
            )
            return
        }

        let downloadedSize = ((try? fm.attributesOfItem(atPath: location.path))?[.size] as? NSNumber)?.int64Value ?? -1

        // MARK: Chunked Range transfer completion
        if let rangeStart = descriptor.rangeStart,
           let rangeEnd = descriptor.rangeEnd,
           descriptor.expectedSize > 0,
           let sourceURL {
            let chunkResumeKey = Self.resumeStorageKey(for: sourceURL, range: rangeStart...rangeEnd)

            // Server ignored `Range` and returned 200 OK.
            if statusCode == 200 {
                if rangeStart == 0, downloadedSize == descriptor.expectedSize {
                    do {
                        try Self.moveSynchronously(from: location, to: destination)
                        Self.cleanupPartialFiles(for: destination, sourceURL: nil)
                        Self.clearResumeData(forKey: chunkResumeKey)
                        MainActor.assumeIsolated {
                            self.finishWholeFileDelivery(destination: destination, pending: pending)
                        }
                    } catch {
                        try? fm.removeItem(at: location)
                        pending?.continuation.resume(throwing: error)
                    }
                } else {
                    try? fm.removeItem(at: location)
                    Self.clearResumeData(forKey: chunkResumeKey)
                    pending?.continuation.resume(throwing: NSError(
                        domain: "HFDownload",
                        code: Self.rangeNotSupportedCode,
                        userInfo: [NSLocalizedDescriptionKey: "Server ignored HTTP Range request."]
                    ))
                }
                return
            }

            // Validate 206 Partial Content range & exact chunk byte count.
            var effectiveEnd = rangeEnd
            if let contentRange = Self.parseContentRange(response?.value(forHTTPHeaderField: "Content-Range")) {
                guard contentRange.start == rangeStart,
                      contentRange.total == descriptor.expectedSize,
                      contentRange.end <= rangeEnd,
                      downloadedSize == (contentRange.end - contentRange.start + 1) else {
                    try? fm.removeItem(at: location)
                    Self.clearResumeData(forKey: chunkResumeKey)
                    pending?.continuation.resume(throwing: NSError(
                        domain: "HFDownload",
                        code: Self.truncatedTransferCode,
                        userInfo: [NSLocalizedDescriptionKey: "Chunk range or size mismatch; retrying chunk."]
                    ))
                    return
                }
                effectiveEnd = contentRange.end
            } else {
                let expectedChunkLength = rangeEnd - rangeStart + 1
                guard downloadedSize == expectedChunkLength else {
                    try? fm.removeItem(at: location)
                    Self.clearResumeData(forKey: chunkResumeKey)
                    pending?.continuation.resume(throwing: NSError(
                        domain: "HFDownload",
                        code: Self.truncatedTransferCode,
                        userInfo: [NSLocalizedDescriptionKey: "Chunk was truncated (\(downloadedSize)/\(expectedChunkLength) bytes)."]
                    ))
                    return
                }
            }

            // O(1) synchronous rename off URLSession's ephemeral temp path so
            // the 4 MiB streaming append into `.part` can run off MainActor.
            let stagingURL = Self.chunkStagingURL(
                for: destination,
                rangeStart: rangeStart,
                rangeEnd: effectiveEnd
            )
            do {
                try Self.moveSynchronously(from: location, to: stagingURL)
            } catch {
                try? fm.removeItem(at: location)
                pending?.continuation.resume(throwing: error)
                return
            }
            Self.clearResumeData(forKey: chunkResumeKey)

            let responseETag = response?.value(forHTTPHeaderField: "ETag")
            let expectedTotal = descriptor.expectedSize
            let chunkSize = descriptor.chunkSize ?? (rangeEnd - rangeStart + 1)

            MainActor.assumeIsolated {
                let workToken = self.beginBackgroundWork()
                self.appendTasks[workToken] = Task.detached(priority: .userInitiated) {
                    let result: Result<(committedOffset: Int64, finalizedSHA256: String?), Error>
                    do {
                        let committed = try BackgroundDownloadCoordinator.appendChunk(
                            stagingURL: stagingURL,
                            destination: destination,
                            sourceURL: sourceURL,
                            expectedSize: expectedTotal,
                            rangeStart: rangeStart,
                            rangeEnd: effectiveEnd,
                            chunkSize: chunkSize,
                            responseETag: responseETag
                        )
                        result = .success(committed)
                    } catch {
                        result = .failure(error)
                    }

                    await MainActor.run {
                        self.appendTasks[workToken] = nil
                        switch result {
                        case .success(let committed):
                            if let hex = committed.finalizedSHA256 {
                                self.computedSHA256ByPath[destination.standardizedFileURL.path] = hex
                            }
                            if let pending {
                                pending.continuation.resume(returning: .chunkAppended(
                                    committedOffset: committed.committedOffset,
                                    finalizedSHA256: committed.finalizedSHA256
                                ))
                                Task { @MainActor [weak self] in
                                    await Task.yield()
                                    self?.endBackgroundWork(workToken)
                                }
                            } else if !self.isWiping {
                                if committed.committedOffset < expectedTotal {
                                    self.enqueueNextBackgroundChunk(
                                        destination: destination,
                                        sourceURL: sourceURL,
                                        expectedSize: expectedTotal,
                                        nextOffset: committed.committedOffset,
                                        chunkSize: chunkSize
                                    )
                                    self.endBackgroundWork(workToken)
                                } else {
                                    Task { @MainActor in
                                        await self.onBackgroundFileCompleted?(destination)
                                        self.endBackgroundWork(workToken)
                                    }
                                }
                            } else {
                                self.endBackgroundWork(workToken)
                            }
                        case .failure(let error):
                            pending?.continuation.resume(throwing: error)
                            self.endBackgroundWork(workToken)
                        }
                    }
                }
            }
            return
        }

        // MARK: Whole-file transfer completion
        if descriptor.expectedSize > 0, downloadedSize != descriptor.expectedSize {
            try? fm.removeItem(at: location)
            Self.clearResumeData(for: sourceURL)
            pending?.continuation.resume(throwing: NSError(
                domain: "HFDownload",
                code: Self.truncatedTransferCode,
                userInfo: [NSLocalizedDescriptionKey:
                    "Download was truncated (\(downloadedSize)/\(descriptor.expectedSize) bytes)."]
            ))
            return
        }

        do {
            try Self.moveSynchronously(from: location, to: destination)
            FileManager.excludeFromBackup(destination)
            Self.clearResumeData(for: sourceURL)
            MainActor.assumeIsolated {
                self.finishWholeFileDelivery(destination: destination, pending: pending)
            }
        } catch {
            try? fm.removeItem(at: location)
            pending?.continuation.resume(throwing: error)
        }
    }

    private func finishWholeFileDelivery(destination: URL, pending: Pending?) {
        if let pending {
            let workToken = beginBackgroundWork()
            pending.continuation.resume(returning: .wholeFile(destination))
            // Keep the background wake open until the awaiting MainActor loop
            // resumes and acquires its own transition token or enqueues the
            // next shard, instead of dropping it synchronously before wake.
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.endBackgroundWork(workToken)
            }
        } else if !isWiping {
            let workToken = beginBackgroundWork()
            Task { @MainActor in
                await self.onBackgroundFileCompleted?(destination)
                self.endBackgroundWork(workToken)
            }
        }
    }

    private nonisolated static func moveSynchronously(from location: URL, to destination: URL) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try? fm.removeItem(at: destination)
        }
        do {
            try fm.moveItem(at: location, to: destination)
        } catch {
            // Cross-volume or sandbox issue — fall back to copy into a `.tmp`
            // sidecar then rename so a mid-copy crash can't leave a half-written
            // file at the final path.
            let tmp = URL(fileURLWithPath: destination.path + ".tmp")
            try? fm.removeItem(at: tmp)
            try fm.copyItem(at: location, to: tmp)
            try fm.moveItem(at: tmp, to: destination)
            try? fm.removeItem(at: location)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let isFG = session.configuration.identifier == nil
        let key = TaskKey(isForeground: isFG, taskID: downloadTask.taskIdentifier)
        MainActor.assumeIsolated {
            guard var p = self.pendingByKey[key] else { return }
            if totalBytesWritten > p.lastBytesReceived {
                p.lastBytesReceived = totalBytesWritten
                p.lastProgressAt = Date()
                self.pendingByKey[key] = p
            }
            let expected: Int64
            if totalBytesExpectedToWrite > 0 {
                expected = totalBytesExpectedToWrite
            } else if let start = p.descriptor.rangeStart, let end = p.descriptor.rangeEnd {
                expected = end - start + 1
            } else {
                expected = p.expectedSize
            }
            p.progress(totalBytesWritten, expected)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didResumeAtOffset fileOffset: Int64,
                                expectedTotalBytes: Int64) {
        let isFG = session.configuration.identifier == nil
        let key = TaskKey(isForeground: isFG, taskID: downloadTask.taskIdentifier)
        MainActor.assumeIsolated {
            guard var p = self.pendingByKey[key] else { return }
            p.lastBytesReceived = max(p.lastBytesReceived, fileOffset)
            p.lastProgressAt = Date()
            self.pendingByKey[key] = p
            let expected = expectedTotalBytes > 0 ? expectedTotalBytes : p.expectedSize
            p.progress(fileOffset, expected)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        let isFG = session.configuration.identifier == nil
        let key = TaskKey(isForeground: isFG, taskID: task.taskIdentifier)

        MainActor.assumeIsolated {
            let invalidated = self.isWiping || self.invalidatedKeys.remove(key) != nil
            let wasResumeHandled = self.resumeHandledKeys.remove(key) != nil
            let pauseResumeDataReady = self.completedPauseResumeDataKeys.remove(key) != nil
            let pending = self.pendingByKey.removeValue(forKey: key)

            // Guard against the adoption race where `didFinishDownloadingTo`
            // already fired right before `pending` was registered: never leave
            // a continuation dangling when `error == nil`.
            guard let error else {
                guard let pending else { return }
                if pending.expectedSize > 0,
                   Self.fileMatchesExactSize(at: pending.destination, expectedSize: pending.expectedSize) {
                    pending.continuation.resume(returning: .wholeFile(pending.destination))
                } else if let end = pending.descriptor.rangeEnd,
                          let meta = Self.readPartMetadata(for: pending.destination),
                          meta.committedOffset >= end + 1 {
                    pending.continuation.resume(returning: .chunkAppended(
                        committedOffset: meta.committedOffset,
                        finalizedSHA256: nil
                    ))
                } else {
                    pending.continuation.resume(throwing: URLError(.downloadDecodingFailedToComplete))
                }
                return
            }

            let nsError = error as NSError
            let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
            let descriptor = pending?.descriptor ?? TaskDescriptor.decode(from: task.taskDescription)
            let resumeURL = pending?.sourceURL
                ?? descriptor?.sourceURLObject
                ?? task.originalRequest?.url
                ?? task.currentRequest?.url
            let range = descriptor?.rangeStart.flatMap { start in
                descriptor?.rangeEnd.map { start...$0 }
            }
            let resumeKey = resumeURL.map { Self.resumeStorageKey(for: $0, range: range) }
            let isCDN = resumeURL.map {
                Self.isSignedCDNRedirect(responseURL: task.currentRequest?.url, sourceURL: $0)
            } ?? false

            // If a resumed or CDN-redirected task failed for any non-cancel,
            // non-network reason (e.g. NSCocoaErrorDomain 259 or evicted temp
            // file), discard the broken resume data and transparently retry
            // once from the original HF resolve URL.
            if !invalidated, !isCancelled, let pending,
               (pending.usedResumeData || isCDN), !pending.didRestartFresh,
               !Self.isTransientNetworkError(error) {
                self.restartFreshFromFailedResume(pending)
                return
            }

            // Persist valid URLSession resume data so the next attempt for
            // this chunk/file continues where the transfer broke — unless
            // `cancel(byProducingResumeData:)` already owns storing it (avoiding
            // double-writes and ensuring pause finishes writing resume data
            // before resuming the awaiting caller).
            if !invalidated, wasResumeHandled {
                if let pending {
                    if pauseResumeDataReady {
                        pending.continuation.resume(throwing: error)
                    } else {
                        self.deferredPauseContinuations[key] = (pending.continuation, error)
                    }
                }
                return
            }
            if !invalidated, let resumeKey,
               let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                Self.storeResumeData(resumeData, forKey: resumeKey)
            }
            pending?.continuation.resume(throwing: error)
        }
    }

    // Called when all background events have been delivered after a re-launch.
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.didReceiveFinishBackgroundEvents = true
            if self.activeBackgroundWorkTokens.isEmpty {
                self.scheduleBackgroundSettleFlush()
            }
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
