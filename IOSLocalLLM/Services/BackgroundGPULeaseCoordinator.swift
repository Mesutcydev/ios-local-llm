import Foundation
import UIKit
#if os(iOS) && !targetEnvironment(macCatalyst)
import BackgroundTasks
#endif

// MARK: - BackgroundGPUWorkloadKind

/// User-initiated GPU workloads eligible to continue briefly in the background
/// on iOS 26+ via `BGContinuedProcessingTaskRequest` (`.gpu`).
enum BackgroundGPUWorkloadKind: String, Equatable, Sendable {
    case assistantGeneration
    case imageGeneration

    var defaultTitle: String {
        switch self {
        case .assistantGeneration: return "Generating response…"
        case .imageGeneration:     return "Generating…"
        }
    }
}

// MARK: - BackgroundGPULeasePolicy

/// Pure, unit-testable admission rules for background GPU continuation.
/// Fails closed whenever the OS, hardware, signed entitlement, safety state,
/// or parental lock does not permit background GPU work.
enum BackgroundGPULeasePolicy {
    static let identifierSegment = "continued-gpu"

    static func taskIdentifier(bundleID: String?, id: UUID) -> String {
        let trimmed = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.isEmpty ? "com.codelens.CodeLens" : trimmed
        let suffix = String(id.uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
        return "\(prefix).\(identifierSegment).\(suffix)"
    }

    static func canRequestLease(
        isOS26OrNewer: Bool,
        isSimulator: Bool,
        isCatalyst: Bool,
        isEntitled: Bool,
        supportsBackgroundGPU: Bool,
        hasSafetyStop: Bool,
        isParentalLockRestricted: Bool,
        kind: BackgroundGPUWorkloadKind
    ) -> Bool {
        guard isOS26OrNewer, !isSimulator, !isCatalyst else { return false }
        guard isEntitled, supportsBackgroundGPU else { return false }
        guard !hasSafetyStop else { return false }
        // Parental lock re-arms unconditionally on `.background`, so a
        // parentally-restricted image generation session must never continue
        // after backgrounding.
        if kind == .imageGeneration && isParentalLockRestricted {
            return false
        }
        return true
    }
}

// MARK: - BackgroundGPULeaseHandle

/// Scoped handle returned to a generation call site. Call `updateProgress`
/// periodically while running (required by `BGContinuedProcessingTask` so the
/// OS does not expire the task as stalled) and `finish(success:)` when done.
@MainActor
final class BackgroundGPULeaseHandle {
    let id: UUID
    let kind: BackgroundGPUWorkloadKind
    private weak var coordinator: BackgroundGPULeaseCoordinator?
    private var finished = false

    fileprivate init(
        id: UUID,
        kind: BackgroundGPUWorkloadKind,
        coordinator: BackgroundGPULeaseCoordinator?
    ) {
        self.id = id
        self.kind = kind
        self.coordinator = coordinator
    }

    static func inactive(kind: BackgroundGPUWorkloadKind) -> BackgroundGPULeaseHandle {
        BackgroundGPULeaseHandle(id: UUID(), kind: kind, coordinator: nil)
    }

    var isActive: Bool {
        guard !finished, let coordinator else { return false }
        return coordinator.isLeaseActive(id)
    }

    func updateProgress(completed: Int64, total: Int64, subtitle: String? = nil) {
        guard !finished else { return }
        coordinator?.updateProgress(id: id, completed: completed, total: total, subtitle: subtitle)
    }

    func finish(success: Bool) async {
        guard !finished else { return }
        finished = true
        await coordinator?.finishLease(id: id, success: success)
    }
}

// MARK: - BackgroundGPULeaseCoordinator

/// Coordinates iOS 26+ `BGContinuedProcessingTask` (`.gpu`) leases with
/// `MLXGenerationGate` and `LifecycleController`.
///
/// Invariants:
///   1. Fail-closed: if the binary/profile lacks
///      `com.apple.developer.background-tasks.continued-processing.gpu`, or if
///      the device does not report `BGTaskScheduler.supportedResources.contains(.gpu)`,
///      this coordinator never grants a lease and existing background teardown
///      runs unchanged.
///   2. Only user-initiated LLM and diffusion generations request leases — never
///      the Local API server, Mac Bridge, or live camera Lens.
///   3. Expiration, critical thermal/memory pressure, or completion immediately
///      revokes the gate lease and triggers deferred background cleanup if the
///      app is currently in `.background`.
@MainActor
final class BackgroundGPULeaseCoordinator {
    static let shared = BackgroundGPULeaseCoordinator()

    /// Lightweight abstraction over `BGContinuedProcessingTask` so unit tests
    /// can exercise grant, progress, expiration, and completion deterministically.
    protocol TaskAdapter: AnyObject {
        func updateProgress(completed: Int64, total: Int64, title: String, subtitle: String?)
        func complete(success: Bool)
    }

    private struct Entry {
        let id: UUID
        let kind: BackgroundGPUWorkloadKind
        let title: String
        var subtitle: String
        let onExpire: @MainActor () -> Void
        var adapter: TaskAdapter?
        var isGranted: Bool = false
        var isFinished: Bool = false
    }

    private var entries: [UUID: Entry] = [:]
    private let gate: MLXGenerationGate
    private let onDeferredCleanupNeeded: @MainActor () -> Void

    init(
        gate: MLXGenerationGate = .shared,
        onDeferredCleanupNeeded: @escaping @MainActor () -> Void = {
            LifecycleController.shared.completeDeferredBackgroundCleanupIfNeeded()
        }
    ) {
        self.gate = gate
        self.onDeferredCleanupNeeded = onDeferredCleanupNeeded
    }

    /// The workload kind currently holding a granted background GPU lease, if any.
    var activeKind: BackgroundGPUWorkloadKind? {
        entries.values.first(where: { $0.isGranted && !$0.isFinished })?.kind
    }

    var hasActiveLease: Bool { activeKind != nil }

    func isLeaseActive(_ id: UUID) -> Bool {
        guard let entry = entries[id] else { return false }
        return entry.isGranted && !entry.isFinished
    }

    /// True when the current device, OS, signed binary, and safety state can
    /// request a background GPU continuation lease for `kind`.
    func isEligible(
        for kind: BackgroundGPUWorkloadKind,
        parentalLockRestricted: Bool? = nil
    ) -> Bool {
        #if os(iOS) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
        if #available(iOS 26.0, *) {
            let supportsGPU = BGTaskScheduler.supportedResources.contains(.gpu)
            return BackgroundGPULeasePolicy.canRequestLease(
                isOS26OrNewer: true,
                isSimulator: false,
                isCatalyst: false,
                isEntitled: EntitlementsProbe.isBackgroundGPUEntitled,
                supportsBackgroundGPU: supportsGPU,
                hasSafetyStop: DeviceSafetyMonitor.shared.stopReason != nil,
                isParentalLockRestricted: parentalLockRestricted ?? ImageGenerationParentalControls.shared.isRestricted,
                kind: kind
            )
        }
        return false
        #else
        return false
        #endif
    }

    /// Requests a background GPU continuation lease for a user-initiated
    /// generation. Returns an inactive handle immediately when ineligible so
    /// callers never fail on older iOS versions, Simulator, or Catalyst.
    func beginLease(
        kind: BackgroundGPUWorkloadKind,
        title: String? = nil,
        subtitle: String,
        onExpire: @escaping @MainActor () -> Void
    ) -> BackgroundGPULeaseHandle {
        guard isEligible(for: kind) else {
            return .inactive(kind: kind)
        }

        let id = UUID()
        let resolvedTitle = title ?? kind.defaultTitle
        entries[id] = Entry(
            id: id,
            kind: kind,
            title: resolvedTitle,
            subtitle: subtitle,
            onExpire: onExpire
        )

        #if os(iOS) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
        if #available(iOS 26.0, *) {
            submitSystemRequest(id: id, title: resolvedTitle, subtitle: subtitle)
        }
        #endif

        return BackgroundGPULeaseHandle(id: id, kind: kind, coordinator: self)
    }

    /// Immediately revokes all active leases (for example on critical thermal
    /// or memory pressure) and cancels their workloads.
    func revokeAllForSafety(reason: String) async {
        let activeIDs = entries.values
            .filter { !$0.isFinished }
            .map(\.id)
        guard !activeIDs.isEmpty else { return }
        Diagnostics.shared.breadcrumb("bg-gpu revoke all · reason=\(reason)", category: "lifecycle")
        for id in activeIDs {
            await expireLease(id: id, reason: reason)
        }
    }

    // MARK: - Internal lifecycle hooks

    fileprivate func updateProgress(id: UUID, completed: Int64, total: Int64, subtitle: String?) {
        guard var entry = entries[id], !entry.isFinished else { return }
        if let subtitle { entry.subtitle = subtitle }
        entries[id] = entry
        guard entry.isGranted, let adapter = entry.adapter else { return }
        adapter.updateProgress(
            completed: max(0, completed),
            total: max(1, total),
            title: entry.title,
            subtitle: entry.subtitle
        )
    }

    fileprivate func finishLease(id: UUID, success: Bool) async {
        guard var entry = entries[id], !entry.isFinished else { return }
        entry.isFinished = true
        let wasGranted = entry.isGranted
        let adapter = entry.adapter
        entry.isGranted = false
        entry.adapter = nil
        entries.removeValue(forKey: id)

        if wasGranted {
            await gate.releaseBackgroundGPULease(id, drainIfBackgrounded: true)
            adapter?.complete(success: success)
            Diagnostics.shared.breadcrumb(
                "bg-gpu lease finished · kind=\(entry.kind.rawValue) · success=\(success)",
                category: "lifecycle"
            )
            onDeferredCleanupNeeded()
        } else {
            adapter?.complete(success: success)
        }
    }

    /// Invoked when the system (or a test harness) grants the submitted task.
    func activateLease(id: UUID, adapter: TaskAdapter) async {
        guard var entry = entries[id], !entry.isFinished else {
            // Generation finished before the scheduler launched the task.
            adapter.complete(success: true)
            return
        }
        entry.adapter = adapter
        entry.isGranted = true
        entries[id] = entry
        adapter.updateProgress(completed: 0, total: 100, title: entry.title, subtitle: entry.subtitle)
        await gate.acquireBackgroundGPULease(id)
        Diagnostics.shared.breadcrumb(
            "bg-gpu lease granted · kind=\(entry.kind.rawValue)",
            category: "lifecycle"
        )
    }

    /// Invoked when the OS expiration handler fires (or safety revokes the lease).
    func expireLease(id: UUID, reason: String = "system_expiration") async {
        guard var entry = entries[id], !entry.isFinished else { return }
        entry.isFinished = true
        let wasGranted = entry.isGranted
        let adapter = entry.adapter
        let onExpire = entry.onExpire
        entry.isGranted = false
        entry.adapter = nil
        entries.removeValue(forKey: id)

        Diagnostics.shared.breadcrumb(
            "bg-gpu lease expired · kind=\(entry.kind.rawValue) · reason=\(reason)",
            category: "lifecycle"
        )
        // Stop the leased work first (synchronous cancel flag), then drop the
        // permit: the gate checks the permit only when a body starts, so an
        // in-flight body keeps submitting Metal work until it sees the flag.
        onExpire()
        if wasGranted {
            await gate.releaseBackgroundGPULease(id, drainIfBackgrounded: true)
        }
        adapter?.complete(success: false)
        onDeferredCleanupNeeded()
    }

    // MARK: - Test helper

    /// Registers a synthetic lease without calling `BGTaskScheduler`, allowing
    /// deterministic unit tests on Simulator.
    func beginSyntheticLeaseForTesting(
        kind: BackgroundGPUWorkloadKind,
        title: String? = nil,
        subtitle: String = "Testing",
        adapter: TaskAdapter,
        onExpire: @escaping @MainActor () -> Void
    ) async -> BackgroundGPULeaseHandle {
        let id = UUID()
        let resolvedTitle = title ?? kind.defaultTitle
        entries[id] = Entry(
            id: id,
            kind: kind,
            title: resolvedTitle,
            subtitle: subtitle,
            onExpire: onExpire
        )
        await activateLease(id: id, adapter: adapter)
        return BackgroundGPULeaseHandle(id: id, kind: kind, coordinator: self)
    }

    // MARK: - iOS 26+ BGContinuedProcessingTask plumbing

    #if os(iOS) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
    @available(iOS 26.0, *)
    private final class SystemTaskAdapter: TaskAdapter {
        private let task: BGContinuedProcessingTask
        private var completed = false

        init(task: BGContinuedProcessingTask) {
            self.task = task
        }

        func updateProgress(completed: Int64, total: Int64, title: String, subtitle: String?) {
            guard !self.completed else { return }
            task.progress.totalUnitCount = max(1, total)
            task.progress.completedUnitCount = min(max(0, completed), task.progress.totalUnitCount)
            if let subtitle {
                task.updateTitle(title, subtitle: subtitle)
            }
        }

        func complete(success: Bool) {
            guard !completed else { return }
            completed = true
            task.setTaskCompleted(success: success)
        }
    }

    @available(iOS 26.0, *)
    private func submitSystemRequest(id: UUID, title: String, subtitle: String) {
        let taskID = BackgroundGPULeasePolicy.taskIdentifier(
            bundleID: Bundle.main.bundleIdentifier,
            id: id
        )
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskID,
            using: nil
        ) { [weak self] task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let adapter = SystemTaskAdapter(task: continued)
            continued.expirationHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.expireLease(id: id, reason: "os_expiration")
                }
            }
            Task { @MainActor [weak self] in
                await self?.activateLease(id: id, adapter: adapter)
            }
        }
        guard registered else {
            Diagnostics.shared.breadcrumb("bg-gpu register rejected · \(taskID)", category: "lifecycle")
            entries.removeValue(forKey: id)
            return
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: taskID,
            title: title,
            subtitle: subtitle
        )
        request.requiredResources = .gpu
        request.strategy = .fail

        if #available(iOS 27.0, *) {
            Task { [weak self] in
                do {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } catch {
                    await MainActor.run { [weak self] in
                        self?.entries.removeValue(forKey: id)
                        Diagnostics.shared.breadcrumb(
                            "bg-gpu submit declined · \(error.localizedDescription)",
                            category: "lifecycle"
                        )
                    }
                }
            }
        } else {
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                entries.removeValue(forKey: id)
                Diagnostics.shared.breadcrumb(
                    "bg-gpu submit declined · \(error.localizedDescription)",
                    category: "lifecycle"
                )
            }
        }
    }
    #endif
}
