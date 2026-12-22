import Foundation
import UIKit
import SwiftUI

// MARK: - LifecycleController
//
// Single authority for reacting to scene-phase transitions.
//
// Design invariants:
//  1. The SwiftUI `.onChange(of: scenePhase)` callback MUST return immediately.
//     It only signals this actor's `handle(phase:)`, never does real work.
//  2. Repeated `.inactive` events are idempotent — an epoch counter invalidates
//     stale transition work.
//  3. `.inactive` is treated as transient (Control Center, alert dialogs, app
//     switcher preview). Models are NOT unloaded; only camera-feed submission
//     is paused.
//  4. `.background` does bounded cleanup: cancel inference cooperatively, stop
//     camera, persist a small recovery breadcrumb, schedule MLX teardown with
//     an iOS background task. It does NOT block suspension.
//  5. `.active` cancels any obsolete background cleanup and resumes camera only
//     after permissions + runtime state are valid. Models are NOT auto-reloaded.

@MainActor
final class LifecycleController: Sendable {

    static let shared = LifecycleController()

    // MARK: - Epoch system

    /// Incremented on every lifecycle intent. Stale transition tasks check
    /// this after every suspension point and bail if it changed.
    private var lifecycleEpoch: UInt64 = 0

    /// Currently running background-transition task, if any. Cancelled when
    /// a new transition arrives or when `.active` is reached.
    private var backgroundTransitionTask: Task<Void, Never>?

    /// Background task identifier from UIApplication. Nil when no background
    /// task is active.
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid

    /// True when the expiration handler fired — cleanup must bail immediately.
    private var bgTaskExpired = false

    /// True when `.background` deferred heavy-runtime teardown because an
    /// iOS 26+ `BGContinuedProcessingTask` (`.gpu`) lease was active. Cleared
    /// on `.active` or once `completeDeferredBackgroundCleanupIfNeeded()` runs.
    private var deferredBackgroundCleanupPending = false

    // MARK: - Lifecycle entry points

    /// Called from SwiftUI's `.onChange(of: scenePhase)`. Returns immediately;
    /// all work is dispatched asynchronously.
    func handle(phase: ScenePhase) {
        // Bump the epoch so any in-flight transition work sees it's stale.
        lifecycleEpoch &+= 1
        let epoch = lifecycleEpoch

        switch phase {
        case .active:
            Task { await onActive(epoch: epoch) }
        case .inactive:
            Task { await onInactive(epoch: epoch) }
        case .background:
            ImageGenerationParentalControls.shared.lock()
            ImageGenerationService.shared.clearForParentalLock()
            Task { await onBackground(epoch: epoch) }
        @unknown default:
            break
        }
    }

    // MARK: - .inactive

    /// Transient — do NOT unload models. Pause camera, stop accepting new
    /// Lens requests. Debounce destructive cleanup because Control Center,
    /// alerts, and system overlays all trigger `.inactive`.
    private func onInactive(epoch: UInt64) async {
        guard epoch == lifecycleEpoch else { return }
        Diagnostics.shared.breadcrumb("scene inactive · epoch=\(epoch)", category: "lifecycle")

        // Camera pauses itself via its own didEnterBackground notification
        // observer. The capture session stays alive during .inactive (Control
        // Center / alert dialogs don't kill it).

        guard epoch == lifecycleEpoch else { return }

        // Stop accepting new Lens requests — any in-flight describe() will
        // complete naturally.
        LensInferenceLoop.shared.suspendNewRequests()

        RecoveryManager.shared.markRunning(
            slot: LensInferenceLoop.shared.activeRepoID != nil ? "lens" : "assistant",
            modelID: CodingAssistantService.shared.activeModelRepoID,
            operation: "inactive"
        )
    }

    // MARK: - .background

    /// Bounded cleanup. Must not block the suspension. Uses an iOS background
    /// task with an expiration handler so the OS can kill us cleanly if
    /// cleanup takes too long.
    private func onBackground(epoch: UInt64) async {
        guard epoch == lifecycleEpoch else { return }
        Diagnostics.shared.breadcrumb("scene background · epoch=\(epoch)", category: "lifecycle")

        // Clear the crash marker before the first suspension point. iOS may
        // suspend or terminate a backgrounded process while an awaited
        // service shutdown is still pending; leaving the foreground marker
        // armed until after that await misclassifies an ordinary background
        // termination as a jetsam/watchdog crash on the next launch.
        CrashReporter.shared.markCleanShutdown()

        await LocalAPIManager.shared.stop()
        await BridgeManager.shared.stop()

        // The foreground can return while the stop() await suspends; if it
        // did, do not keep tearing down the now-foreground session.
        guard epoch == lifecycleEpoch else { return }

        // Cancel any previous background transition.
        backgroundTransitionTask?.cancel()

        // Mark running state BEFORE starting cleanup.
        // If we get killed mid-cleanup, next launch sees unclean exit.
        RecoveryManager.shared.markRunning(
            slot: LensInferenceLoop.shared.activeRepoID != nil ? "lens" : "assistant",
            modelID: CodingAssistantService.shared.activeModelRepoID,
            operation: "background_transition"
        )

        // Block new inference IMMEDIATELY — must not start generation in background.
        LensInferenceLoop.shared.suspendNewRequests()
        // Camera handles its own lifecycle via didEnterBackground notification.

        // If an iOS 26+ Background GPU continuation lease is actively granted
        // for a user-initiated generation, let ONLY that leased workload finish
        // while still shutting down network servers, Lens, and unrelated work.
        // Teardown runs as soon as the lease finishes or expires.
        if let leasedKind = BackgroundGPULeaseCoordinator.shared.activeKind {
            deferredBackgroundCleanupPending = true
            Diagnostics.shared.breadcrumb(
                "scene background · deferring teardown for active bg-gpu lease (\(leasedKind.rawValue))",
                category: "lifecycle"
            )
            FastVLMService.shared.stopGeneration()
            MLXVisionService.shared.cancelCurrentInference()
            LlamaCppVLMService.shared.cancelCurrentInference()
            VoiceConversationService.shared.suspend()
            // The gate's GPU permit is process-wide while a lease is held, so
            // Lens work already queued behind it would still pass the gate's
            // background check. Cancel it here; only the leased kind may run.
            LensInferenceLoop.shared.cancelCurrentInference()
            switch leasedKind {
            case .assistantGeneration:
                ImageGenerationService.shared.cancel()
            case .imageGeneration:
                CodingAssistantService.shared.noteLifecycleInterruption()
                CodingAssistantService.shared.stopGeneration()
                Metal4LFM3Coordinator.shared.stopGeneration()
            }
            RecoveryManager.shared.markCleanShutdown(phase: "background_gpu_lease")
            RecoveryManager.shared.flush()
            ConversationStore.shared.flush()
            return
        }

        deferredBackgroundCleanupPending = false

        // Remember an explicitly-started cold model load before cancellation
        // changes its state, so returning to the foreground can resume it.
        CodingAssistantService.shared.noteLifecycleInterruption()

        // Cancel active generation cooperatively. This sets the cancel flag
        // so the next token-iteration sees it and unwinds.
        VoiceConversationService.shared.suspend()
        CodingAssistantService.shared.stopGeneration()
        Metal4LFM3Coordinator.shared.stopGeneration()
        FastVLMService.shared.stopGeneration()
        ImageGenerationService.shared.cancel()
        MLXVisionService.shared.cancelCurrentInference()
        LlamaCppVLMService.shared.cancelCurrentInference()

        guard epoch == lifecycleEpoch else { return }

        // Save the minimal recovery record synchronously (small, atomic write).
        RecoveryManager.shared.markCleanShutdown(phase: "background")
        RecoveryManager.shared.flush()

        // Persist the conversation store. scheduleSave() is async; flush()
        // writes immediately but is small JSON.
        ConversationStore.shared.flush()

        // Begin a background task for MLX teardown. If the system needs the
        // CPU/GPU back, the expiration handler fires and we bail.
        bgTaskExpired = false
        bgTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "LifecycleCleanup"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.bgTaskExpired = true
                self?.backgroundTransitionTask?.cancel()
                Diagnostics.shared.breadcrumb("background task expired", category: "lifecycle")
            }
        }

        backgroundTransitionTask = Task {
            defer { endBackgroundTaskIfNeeded() }
            // Disconnect MCP sessions concurrently with local GPU teardown (bounded)
            // so unreachable servers never delay stopGeneration(), flush(), or Metal unload.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    await MCPManager.shared.disconnectAllForBackground()
                }
                group.addTask { @MainActor in
                    await self.performBackgroundCleanup(epoch: epoch)
                }
            }
        }
    }

    private func performBackgroundCleanup(epoch: UInt64) async {
        Diagnostics.shared.breadcrumb("background cleanup begin · epoch=\(epoch)", category: "lifecycle")

        // 1. Cancel any in-flight MLX / GGUF / Metal 4 inference cooperatively.
        //    stopGeneration() was called above; now wait for the task to unwind.
        await CodingAssistantService.shared.cancelAndDrainInference()
        await Metal4LFM3Coordinator.shared.cancelAndDrainInference()

        guard epoch == lifecycleEpoch else { return }
        guard !bgTaskExpired else {
            Diagnostics.shared.breadcrumb("background cleanup aborted · expiration", category: "lifecycle")
            return
        }

        // 2. Unload heavy MLX/GGUF/Metal 4/Voice runtimes. Single-heavy-runtime policy enforced
        //    by CodingAssistantService.unload() and LensInferenceLoop.unload().
        await CodingAssistantService.shared.unloadAndWaitForCleanup()
        await Metal4LFM3Coordinator.shared.unloadAndWaitForCleanup()
        await LensInferenceLoop.shared.unloadAndWaitForCleanup()
        await FastVLMService.shared.unloadAndWaitForCleanup()
        await LlamaCppVLMService.shared.unloadAndWaitForCleanup()
        VoiceService.shared.stop()
        WhisperRuntime.shared.unload()

        guard epoch == lifecycleEpoch else { return }
        guard !bgTaskExpired else {
            Diagnostics.shared.breadcrumb("background cleanup aborted · expiration during unload", category: "lifecycle")
            return
        }

        // 3. Clear MLX GPU caches after all runtimes are released.
        await MLXGenerationGate.shared.clearCacheWhenIdle()

        Diagnostics.shared.breadcrumb("background cleanup complete · epoch=\(epoch)", category: "lifecycle")
    }

    // MARK: - .active

    private func onActive(epoch: UInt64) async {
        guard epoch == lifecycleEpoch else { return }
        Diagnostics.shared.breadcrumb("scene active · epoch=\(epoch)", category: "lifecycle")
        if AppSettings.shared.localAPIEnabled {
            await LocalAPIManager.shared.start()
        }
        // A paired Mac must be able to reconnect after an app relaunch without
        // requiring the user to open the Mac settings sheet first. The pairing
        // credentials already authorize the client; starting the LAN listener
        // here only restores the previously established local connection.
        if !BridgePairingStore.shared.clients().isEmpty,
           BridgeManager.shared.serverState == .stopped {
            await BridgeManager.shared.start()
        }

        // Cancel any background cleanup that's still running — we're back.
        deferredBackgroundCleanupPending = false
        backgroundTransitionTask?.cancel()
        endBackgroundTaskIfNeeded()

        // Re-arm the unclean-exit marker. A kill while active leaves it set.
        CrashReporter.shared.markRunning()
        RecoveryManager.shared.markRunning(
            slot: "foreground",
            modelID: CodingAssistantService.shared.activeModelRepoID,
            operation: "active"
        )

        // Resume Lens request acceptance.
        LensInferenceLoop.shared.resumeNewRequests()

        // Camera handles its own lifecycle via willEnterForeground notification.
        // Do not normally auto-load a large model. The sole exception is an
        // explicit cold load that this lifecycle controller interrupted when
        // the app backgrounded; resume that same selection without reporting
        // a false model failure.
        await CodingAssistantService.shared.resumeInterruptedLoadIfNeeded()
        Diagnostics.shared.breadcrumb("scene active complete · epoch=\(epoch)", category: "lifecycle")
    }

    // MARK: - Deferred cleanup after Background GPU lease

    /// Runs the deferred heavy-runtime teardown once a background GPU lease
    /// completes or expires while the app is still in `.background`.
    func completeDeferredBackgroundCleanupIfNeeded() {
        guard deferredBackgroundCleanupPending,
              !BackgroundGPULeaseCoordinator.shared.hasActiveLease,
              UIApplication.shared.applicationState == .background else {
            return
        }
        deferredBackgroundCleanupPending = false
        let epoch = lifecycleEpoch
        Diagnostics.shared.breadcrumb("bg-gpu deferred cleanup start · epoch=\(epoch)", category: "lifecycle")
        ConversationStore.shared.flush()
        RecoveryManager.shared.markCleanShutdown(phase: "background")
        RecoveryManager.shared.flush()

        backgroundTransitionTask?.cancel()
        bgTaskExpired = false
        bgTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "LifecycleDeferredCleanup"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.bgTaskExpired = true
                self?.backgroundTransitionTask?.cancel()
                Diagnostics.shared.breadcrumb("deferred background cleanup task expired", category: "lifecycle")
            }
        }

        backgroundTransitionTask = Task {
            defer { endBackgroundTaskIfNeeded() }
            await performBackgroundCleanup(epoch: epoch)
        }
    }

    // MARK: - Background task management

    private func endBackgroundTaskIfNeeded() {
        guard bgTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTaskID)
        bgTaskID = .invalid
        bgTaskExpired = false
    }
}
