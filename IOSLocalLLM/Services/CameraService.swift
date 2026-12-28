import AVFoundation
import CoreImage
import UIKit
import Combine
import os         // OSAllocatedUnfairLock

// MARK: - Frame output delegate

protocol CameraServiceDelegate: AnyObject {
    func cameraService(_ service: CameraService, didOutput pixelBuffer: CVPixelBuffer, frameIndex: Int)
}

// MARK: - CameraService

final class CameraService: NSObject, ObservableObject {
    // Published state for UI
    @Published var isRunning = false
    @Published var error: CameraError?

    // Published camera control state
    @Published private(set) var zoomFactor: CGFloat = 1.0
    @Published private(set) var minZoom: CGFloat = 1.0
    @Published private(set) var maxZoom: CGFloat = 5.0
    @Published private(set) var torchOn: Bool = false
    @Published private(set) var torchAvailable: Bool = false
    @Published private(set) var focusIndicator: CGPoint? = nil   // normalized 0–1 device coords
    /// Non-nil while the system has paused the session (thermal pressure,
    /// another app, multitasking). Frames stop, so the last buffer is stale.
    @Published private(set) var interruptionMessage: String?

    private struct WeakDelegateBox {
        weak var value: CameraServiceDelegate?
    }

    private let delegateLock = OSAllocatedUnfairLock<WeakDelegateBox>(initialState: WeakDelegateBox())
    private let pendingStillCaptures = OSAllocatedUnfairLock<[OneShotCapture]>(initialState: [])

    weak var delegate: CameraServiceDelegate? {
        get { delegateLock.withLock { $0.value } }
        set { delegateLock.withLock { $0.value = newValue } }
    }

    // Session + I/O
    let captureSession = AVCaptureSession()
    private var videoOutput = AVCaptureVideoDataOutput()
    /// Accessed on processingQueue only.
    private var videoDevice: AVCaptureDevice?
    /// Attached preview layer + rotation coordinator (accessed on main thread).
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?

    // Frame management
    private let processingQueue = DispatchQueue(label: "com.mesutcydev.ioslocalllm.camera", qos: .userInteractive)
    private var frameIndex: Int = 0
    // Was a plain Bool. Promoted to a lock so the read-then-flip inside
    // captureOutput is one atomic critical section — the serial-queue
    // contract today makes the race window theoretical, but tying
    // correctness to that contract is fragile and the lock costs ~25 ns.
    // Drop-when-busy semantics are unchanged; only the gate plumbing is.
    private let isProcessingFrame = OSAllocatedUnfairLock<Bool>(initialState: false)

    // Lifecycle observers — torn down in deinit
    private var bgObserver: NSObjectProtocol?
    private var fgObserver: NSObjectProtocol?
    private var thermalObserver: NSObjectProtocol?
    private var sessionObservers: [NSObjectProtocol] = []
    /// True if we suspended on background and need to resume on foreground.
    /// Read/written on processingQueue only.
    private var resumeOnForeground = false
    /// Whether the capture session has been configured with input + output.
    /// Read/written on processingQueue only.
    private var isConfigured = false
    /// Whether the Lens wants frames. Read/written on processingQueue only.
    private var wantsRunning = false

    // MARK: - Init / Deinit

    override init() {
        super.init()
        installLifecycleObservers()
    }

    // MARK: - Lifecycle passthrough (driven by LifecycleController)

    /// Called on `.inactive` and `.background`. Pauses frame submission
    /// without clearing `resumeOnForeground` on repeated calls. Idempotent.
    func deactivateForLifecycle() {
        processingQueue.async { [weak self] in
            guard let self else { return }
            if self.wantsRunning || self.captureSession.isRunning {
                self.resumeOnForeground = true
            }
            self.wantsRunning = false
            self.drainPendingStillCaptures(with: nil)
            DispatchQueue.main.async {
                self.interruptionMessage = nil
                self.torchOn = false
            }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            let running = self.captureSession.isRunning
            DispatchQueue.main.async { self.isRunning = running }
        }
    }

    /// Called on `.active`. Restarts the camera only if it was running
    /// before deactivation, and re-checks permission if previously denied.
    /// Idempotent.
    func reactivateForLifecycle() {
        recheckPermissionIfNeededOnForeground()
        processingQueue.async { [weak self] in
            guard let self else { return }
            guard self.resumeOnForeground else { return }
            self.resumeOnForeground = false
            self.wantsRunning = true
            guard self.isConfigured else { return }
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
            let running = self.captureSession.isRunning
            DispatchQueue.main.async { self.isRunning = running }
        }
    }

    deinit {
        previewRotationObservation?.invalidate()
        captureRotationObservation?.invalidate()
        if let o = bgObserver { NotificationCenter.default.removeObserver(o) }
        if let o = fgObserver { NotificationCenter.default.removeObserver(o) }
        if let o = thermalObserver { NotificationCenter.default.removeObserver(o) }
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }
        drainPendingStillCaptures(with: nil)
        if captureSession.isRunning { captureSession.stopRunning() }
    }

    /// Auto-suspend the capture session when the app backgrounds so we don't
    /// pin the camera + drain battery while the user is elsewhere. Resume
    /// when they come back.
    private func installLifecycleObservers() {
        bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.deactivateForLifecycle()
        }
        fgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.reactivateForLifecycle()
        }
        // Thermal degradation: halve the frame-rate cap while the device
        // is hot, restore when it cools. Raw ProcessInfo state is fine
        // here — the camera cap is cheap to flip and needs no hysteresis.
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.applyThermalFrameRate()
        }
        installSessionObservers()
    }

    /// A media-services reset (cameracaptured/mediaserverd restarted, e.g.
    /// under the memory spike of a multi-GB model load) stops the session for
    /// good: the preview goes black while capture keeps reusing the last
    /// frame. Restart it, and surface system interruptions instead of
    /// silently freezing.
    private func installSessionObservers() {
        let center = NotificationCenter.default
        sessionObservers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                               object: captureSession, queue: nil) { [weak self] note in
                guard let self else { return }
                let code = (note.userInfo?[AVCaptureSessionErrorKey] as? AVError)?.code
                print("[CameraService] runtime error: \(String(describing: code))")
                // Only a media-services reset is known to recover; retrying
                // other errors could loop on a session that keeps failing.
                guard code == .mediaServicesWereReset else {
                    DispatchQueue.main.async { self.isRunning = false }
                    return
                }
                self.processingQueue.async {
                    guard self.wantsRunning, !self.captureSession.isRunning else { return }
                    self.captureSession.startRunning()
                    let running = self.captureSession.isRunning
                    DispatchQueue.main.async { self.isRunning = running }
                }
            },
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                               object: captureSession, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
                let reason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
                // Backgrounding already stops the session (installLifecycleObservers).
                guard reason != .videoDeviceNotAvailableInBackground else { return }
                self?.interruptionMessage = Self.interruptionMessage(reason)
            },
            center.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                               object: captureSession, queue: .main) { [weak self] _ in
                self?.interruptionMessage = nil
            },
        ]
    }

    static func interruptionMessage(_ reason: AVCaptureSession.InterruptionReason?) -> String {
        switch reason {
        case .videoDeviceNotAvailableDueToSystemPressure:
            return "Camera paused while the device cools down."
        case .videoDeviceInUseByAnotherClient:
            return "Camera is in use by another app."
        case .videoDeviceNotAvailableWithMultipleForegroundApps:
            return "Camera is unavailable while multitasking."
        default:
            return "Camera paused by the system."
        }
    }

    // MARK: - Preview layer & rotation coordination

    /// Registers the live `AVCaptureVideoPreviewLayer` so rotation angles and
    /// tap-to-focus coordinate conversions use Apple's native geometry APIs.
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.previewLayer = layer
            self.processingQueue.async { [weak self] in
                guard let self, let device = self.videoDevice else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.installRotationCoordinatorOnMain(for: device)
                }
            }
        }
    }

    private func installRotationCoordinatorOnMain(for device: AVCaptureDevice) {
        guard let layer = previewLayer else { return }
        previewRotationObservation?.invalidate()
        captureRotationObservation?.invalidate()

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator

        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        applyCaptureRotation(coordinator.videoRotationAngleForHorizonLevelCapture)

        previewRotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.new]
        ) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            DispatchQueue.main.async {
                self?.applyPreviewRotation(angle)
            }
        }

        captureRotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelCapture,
            options: [.new]
        ) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            self?.applyCaptureRotation(angle)
        }
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    private func applyCaptureRotation(_ angle: CGFloat) {
        processingQueue.async { [weak self] in
            guard let self,
                  let connection = self.videoOutput.connection(with: .video),
                  connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }
    }

    // MARK: - Setup

    func configure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.error == .permissionDenied || self.error == .permissionRestricted {
                    self.error = nil
                }
            }
            processingQueue.async { [weak self] in
                self?.setupSessionOnProcessingQueue()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    DispatchQueue.main.async { self.error = nil }
                    self.processingQueue.async { [weak self] in
                        self?.setupSessionOnProcessingQueue()
                    }
                } else {
                    DispatchQueue.main.async { self.error = .permissionDenied }
                }
            }
        case .restricted:
            DispatchQueue.main.async { self.error = .permissionRestricted }
        case .denied:
            DispatchQueue.main.async { self.error = .permissionDenied }
        @unknown default:
            DispatchQueue.main.async { self.error = .permissionDenied }
        }
    }

    private func recheckPermissionIfNeededOnForeground() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.error == .permissionDenied || self.error == .permissionRestricted else { return }
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                self.error = nil
                self.processingQueue.async { [weak self] in
                    guard let self else { return }
                    self.wantsRunning = true
                    self.setupSessionOnProcessingQueue()
                }
            case .restricted:
                self.error = .permissionRestricted
            case .denied:
                self.error = .permissionDenied
            case .notDetermined:
                self.error = nil
                self.configure()
            @unknown default:
                break
            }
        }
    }

    private func startIfWantedOnProcessingQueue() {
        guard isConfigured, wantsRunning else { return }
        if !captureSession.isRunning {
            captureSession.startRunning()
        }
        let running = captureSession.isRunning
        DispatchQueue.main.async { self.isRunning = running }
    }

    private func setupSessionOnProcessingQueue() {
        guard !isConfigured else {
            startIfWantedOnProcessingQueue()
            return
        }

        captureSession.beginConfiguration()
        var succeeded = false
        defer {
            captureSession.commitConfiguration()
            if succeeded {
                isConfigured = true
                startIfWantedOnProcessingQueue()
            }
        }

        // Use the best back camera on iPhone
        videoDevice = bestBackCamera()
        guard let device = videoDevice,
              let input = try? AVCaptureDeviceInput(device: device) else {
            DispatchQueue.main.async { self.error = .deviceUnavailable }
            return
        }

        // 1080p, not 4K. The only consumer of these buffers is a VLM
        // sampling only on user-triggered captures plus short follow-up bursts
        // (the model downsamples to well
        // below 1080p anyway) — running the sensor + ISP at 4K was pure
        // thermal/battery cost with zero caption-quality benefit.
        captureSession.sessionPreset = .hd1920x1080
        // The app is no longer full-screen-only, so Split View / multi-window
        // would otherwise interrupt the camera on every side-by-side layout.
        // The API does not exist on Mac Catalyst, where the camera is shared.
        #if !targetEnvironment(macCatalyst)
        if captureSession.isMultitaskingCameraAccessSupported {
            captureSession.isMultitaskingCameraAccessEnabled = true
        }
        #endif

        guard captureSession.canAddInput(input) else {
            DispatchQueue.main.async { self.error = .configurationFailed }
            return
        }
        captureSession.addInput(input)

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: processingQueue)

        guard captureSession.canAddOutput(videoOutput) else {
            DispatchQueue.main.async { self.error = .configurationFailed }
            return
        }
        captureSession.addOutput(videoOutput)

        // Default to 90° portrait when supported until RotationCoordinator
        // attaches with the live preview layer. The preview is capped below
        // 30 fps to reduce ISP work and heat while keeping framing responsive.
        if let connection = videoOutput.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
            if connection.isVideoStabilizationSupported {
                // ANY stabilisation mode crops the sensor for headroom; on
                // this hardware that crop renders as a visible centred
                // translucent band against the full-bleed preview. With
                // `cinematicExtended` it was severe, with `.standard` it was
                // a faint ghost. `.off` is what finally clears it — and the
                // app doesn't need stabilisation: the only consumer of the
                // pixel buffers is a still-frame VLM, not a video recorder.
                connection.preferredVideoStabilizationMode = .off
            }
        }

        configureFrameRate(for: device, targetFPS: 24)
        succeeded = true

        // Surface camera capabilities for UI and wire RotationCoordinator.
        let minAvailable = Swift.max(1.0, device.minAvailableVideoZoomFactor)
        let maxAvailable = Swift.min(10.0, device.maxAvailableVideoZoomFactor)
        let initialZoom = device.videoZoomFactor
        let hasTorch = device.hasTorch && device.isTorchAvailable
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.error = nil
            self.minZoom = minAvailable
            self.maxZoom = maxAvailable
            self.zoomFactor = initialZoom
            self.torchAvailable = hasTorch
            self.installRotationCoordinatorOnMain(for: device)
        }
    }

    private func bestBackCamera() -> AVCaptureDevice? {
        // Prefer ProRes-capable camera for highest quality
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInWideAngleCamera],
            mediaType: .video,
            position: .back
        )
        if let back = discovery.devices.first { return back }

        #if targetEnvironment(macCatalyst)
        // Macs have no rear camera. Fall back to whatever video device is
        // present (built-in FaceTime camera, Continuity Camera, or an
        // external/USB webcam) so the Lens still works; if none exists the
        // caller surfaces `.deviceUnavailable` and the UI degrades.
        let anyVideo = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        return anyVideo.devices.first ?? AVCaptureDevice.default(for: .video)
        #else
        return nil
        #endif
    }

    private func configureFrameRate(for device: AVCaptureDevice, targetFPS: Int) {
        guard let format = device.formats.last(where: {
            let dims = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return dims.width >= 1920 &&
                   $0.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= Double(targetFPS) })
        }) else { return }

        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            applyFrameDurations(device, format: format, targetFPS: targetFPS)
            device.unlockForConfiguration()
        } catch {
            print("[CameraService] lockForConfiguration failed: \(error)")
        }
    }

    /// Retunes ONLY the frame-duration caps on the already-selected active
    /// format — no `activeFormat` reassignment. The thermal governor uses
    /// this: reselecting and assigning `activeFormat` on every thermal
    /// transition tears down and rebuilds the format, glitching the preview
    /// and dropping frames. The format chosen at setup already spans the
    /// 12–24 fps range, so only the min/max duration needs to move.
    private func setFrameRateCapOnly(for device: AVCaptureDevice, targetFPS: Int) {
        do {
            try device.lockForConfiguration()
            applyFrameDurations(device, format: device.activeFormat, targetFPS: targetFPS)
            device.unlockForConfiguration()
        } catch {
            print("[CameraService] frame-rate retune failed: \(error)")
        }
    }

    /// Sets the min/max frame durations for a target fps cap. Caller holds the
    /// device configuration lock. Cap at `targetFPS` but DON'T pin: min frame
    /// duration is the SHORTEST frame time (highest fps) — setting it to
    /// 1/target caps the rate. Max frame duration is the LONGEST frame time
    /// (lowest fps) — leaving it at the format's supported maximum lets
    /// auto-exposure stretch frames in low light and lets the thermal governor
    /// drop the rate when hot. The previous min == max pin defeated both.
    private func applyFrameDurations(_ device: AVCaptureDevice,
                                     format: AVCaptureDevice.Format,
                                     targetFPS: Int) {
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
        if let longest = format.videoSupportedFrameRateRanges
            .map(\.maxFrameDuration)
            .max(by: { CMTimeCompare($0, $1) < 0 }) {
            device.activeVideoMaxFrameDuration = longest
        } else {
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
        }
    }

    /// Thermal degradation (L2): drop the frame-rate cap to 12 fps when
    /// the device is .serious/.critical, restore 24 fps at .nominal/.fair.
    /// Frame rate only — the session preset and active format are untouched.
    private func applyThermalFrameRate() {
        let thermalState = ProcessInfo.processInfo.thermalState
        processingQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            switch thermalState {
            case .serious, .critical:
                self.setFrameRateCapOnly(for: device, targetFPS: 12)
            default:
                self.setFrameRateCapOnly(for: device, targetFPS: 24)
            }
        }
    }

    // MARK: - Start / Stop

    func start() {
        // Check `isConfigured` and `isRunning` INSIDE the serial queue, not on
        // the caller. A rapid background→foreground (stop() then start()) or
        // first-time permission grant reconciles in dispatch order against the
        // session's true state.
        processingQueue.async { [weak self] in
            guard let self else { return }
            self.wantsRunning = true
            self.startIfWantedOnProcessingQueue()
        }
    }

    func stop() {
        processingQueue.async { [weak self] in
            guard let self else { return }
            self.wantsRunning = false
            self.resumeOnForeground = false
            self.drainPendingStillCaptures(with: nil)
            // A stopped session may never post interruptionEnded; a restart
            // re-posts wasInterrupted if the camera is still unavailable.
            // Stopping the session also turns off the hardware torch.
            DispatchQueue.main.async {
                self.interruptionMessage = nil
                self.torchOn = false
            }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            let running = self.captureSession.isRunning
            DispatchQueue.main.async { self.isRunning = running }
        }
    }

    // MARK: - Camera controls (zoom, focus, torch)

    /// Smoothly ramps the zoom factor. Clamped to [minZoom, maxZoom].
    func setZoom(_ factor: CGFloat, ramped: Bool = false) {
        let clamped = max(minZoom, min(maxZoom, factor))
        processingQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if ramped {
                    device.ramp(toVideoZoomFactor: clamped, withRate: 2.0)
                } else {
                    device.videoZoomFactor = clamped
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async { [weak self] in
                    self?.zoomFactor = clamped
                }
            } catch {
                print("[CameraService] zoom failed: \(error)")
            }
        }
    }

    /// Focuses + meters at a point in the preview's normalized 0–1 coordinate
    /// space (top-left origin). Converts through `AVCaptureVideoPreviewLayer`
    /// so focus points track orientation and aspect-fill cropping accurately.
    func focus(at previewPoint: CGPoint) {
        let clampedPreview = CGPoint(
            x: min(max(previewPoint.x, 0), 1),
            y: min(max(previewPoint.y, 0), 1)
        )
        let devicePoint: CGPoint = {
            if let layer = previewLayer, layer.bounds.width > 0, layer.bounds.height > 0 {
                let layerPoint = CGPoint(
                    x: clampedPreview.x * layer.bounds.width,
                    y: clampedPreview.y * layer.bounds.height
                )
                let converted = layer.captureDevicePointConverted(fromLayerPoint: layerPoint)
                return CGPoint(
                    x: min(max(converted.x, 0), 1),
                    y: min(max(converted.y, 0), 1)
                )
            }
            // Fallback before preview layer finishes layout.
            return CGPoint(x: clampedPreview.y, y: 1.0 - clampedPreview.x)
        }()

        processingQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                }
                if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {
                print("[CameraService] focus failed: \(error)")
                return
            }

            DispatchQueue.main.async { [weak self] in
                self?.focusIndicator = clampedPreview
            }
            // Hide the reticle after 1.2s
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                if self?.focusIndicator == clampedPreview {
                    self?.focusIndicator = nil
                }
            }
        }
    }

    /// Toggles or sets the torch state. No-op when torch is not available.
    func setTorch(on: Bool) {
        processingQueue.async { [weak self] in
            guard let self, let device = self.videoDevice,
                  device.hasTorch, device.isTorchAvailable else { return }
            do {
                try device.lockForConfiguration()
                if on {
                    try device.setTorchModeOn(level: 1.0)
                } else {
                    device.torchMode = .off
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async { [weak self] in
                    self?.torchOn = on
                }
            } catch {
                print("[CameraService] torch failed: \(error)")
            }
        }
    }

    func toggleTorch() { setTorch(on: !torchOn) }

    // MARK: - Capture still for FastVLM

    /// Grabs the next frame from the live 1080p stream via a synchronized
    /// one-shot waiter list (no delegate mutation, race-free with concurrent
    /// callers and live frame delivery).
    func captureHighResFrame() async -> CVPixelBuffer? {
        await withCheckedContinuation { continuation in
            let capture = OneShotCapture(continuation)
            pendingStillCaptures.withLock { $0.append(capture) }

            // Timeout fallback so callers never hang if the session stalls.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if let self {
                    self.pendingStillCaptures.withLock { pending in
                        pending.removeAll { $0 === capture }
                    }
                }
                capture.resume(with: nil)
            }
        }
    }

    private func drainPendingStillCaptures(with pixelBuffer: CVPixelBuffer?) {
        let waiters = pendingStillCaptures.withLock { pending -> [OneShotCapture] in
            guard !pending.isEmpty else { return [] }
            let drained = pending
            pending.removeAll()
            return drained
        }
        for waiter in waiters {
            waiter.resume(with: pixelBuffer)
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension CameraService: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        // Acquire-or-bail. Read-and-flip happen in one critical
        // section so the gate is race-free even if the queue contract
        // changes. If the gate is already taken, drop this frame —
        // matches the session's `alwaysDiscardsLateVideoFrames = true`
        // policy.
        let acquired: Bool = isProcessingFrame.withLock { busy in
            if busy { return false }
            busy = true
            return true
        }
        guard acquired else { return }
        // ORDERING: this defer must remain at the top of the function,
        // never nested inside an `if`. Releasing the gate before the
        // delegate call returns would let a re-entrant frame from the
        // serial queue enter captureOutput while the delegate is still
        // touching pixelBuffer. The early return below (no pixel buffer)
        // is also covered because defer fires on any function exit.
        defer { isProcessingFrame.withLock { $0 = false } }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        frameIndex += 1
        let currentFrame = frameIndex

        // Satisfy any pending one-shot still captures without touching `delegate`.
        drainPendingStillCaptures(with: pixelBuffer)

        // Deliver the frame to the persistent delegate.
        let currentDelegate = delegateLock.withLock { $0.value }
        currentDelegate?.cameraService(self, didOutput: pixelBuffer, frameIndex: currentFrame)
    }
}

// MARK: - OneShotCapture

fileprivate final class OneShotCapture: @unchecked Sendable {
    private let continuation: CheckedContinuation<CVPixelBuffer?, Never>
    private let resumedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    init(_ cont: CheckedContinuation<CVPixelBuffer?, Never>) {
        continuation = cont
    }

    func resume(with pixelBuffer: CVPixelBuffer?) {
        let shouldResume = resumedLock.withLock { resumed -> Bool in
            if resumed { return false }
            resumed = true
            return true
        }
        if shouldResume {
            continuation.resume(returning: pixelBuffer)
        }
    }
}

// MARK: - Errors

enum CameraError: LocalizedError, Equatable {
    case permissionDenied
    case permissionRestricted
    case deviceUnavailable
    case configurationFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Camera access denied. Enable in Settings."
        case .permissionRestricted: return "Camera access is restricted on this device."
        case .deviceUnavailable: return "No camera available on this device."
        case .configurationFailed: return "Failed to configure camera session."
        }
    }
}
