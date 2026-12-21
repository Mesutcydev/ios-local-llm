import SwiftUI

// Lightweight AVFoundation QR scanner. Avoids loading VisionKit's
// DataScannerViewController (Live Text / Vision ML / high-res ISP pipeline)
// inside the same process as a resident multi-GB LLM. On Mac Catalyst the QR
// pairing path is hidden (isAvailable == false) and users pair via the manual
// code field instead; the #else stub below keeps callers compiling.
#if !targetEnvironment(macCatalyst)
import AVFoundation
import UIKit

// MARK: - BridgeQRScannerView

struct BridgeQRScannerView: UIViewControllerRepresentable {

    let onScanned: (String) -> Void
    var onStatusMessage: ((String?) -> Void)? = nil

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onScanned = onScanned
        vc.onStatusMessage = onStatusMessage
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController,
                                context: Context) {
        uiViewController.onScanned = onScanned
        uiViewController.onStatusMessage = onStatusMessage
    }

    static func dismantleUIViewController(_ uiViewController: QRScannerViewController,
                                           coordinator: ()) {
        uiViewController.stopScanning()
        uiViewController.onScanned = nil
        uiViewController.onStatusMessage = nil
        uiViewController.willMove(toParent: nil)
        uiViewController.view.removeFromSuperview()
        uiViewController.removeFromParent()
    }
}

// MARK: - QRScannerViewController

final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?
    var onStatusMessage: ((String?) -> Void)?

    private static let sessionQueueLabel = "com.mesutcydev.ioslocalllm.qrscanner"
    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: QRScannerViewController.sessionQueueLabel, qos: .userInitiated)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    // Accessed strictly on `sessionQueue`.
    private nonisolated(unsafe) var isConfigured = false
    private nonisolated(unsafe) var hasEmitted = false

    deinit {
        let session = captureSession
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        previewLayer = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        updatePreviewOrientation()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startIfAuthorized()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopScanning()
    }

    func stopScanning() {
        let session = captureSession
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func startIfAuthorized() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            onStatusMessage?(nil)
            sessionQueue.async { [weak self] in
                self?.configureAndStartOnSessionQueue()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    DispatchQueue.main.async { [weak self] in
                        self?.onStatusMessage?(nil)
                    }
                    self.sessionQueue.async { [weak self] in
                        self?.configureAndStartOnSessionQueue()
                    }
                } else {
                    self.reportStatusOnMain("Camera access denied. Enable in Settings.")
                }
            }
        case .denied, .restricted:
            reportStatusOnMain("Camera access denied. Enable in Settings.")
        @unknown default:
            reportStatusOnMain("Camera access denied. Enable in Settings.")
        }
    }

    private nonisolated func configureAndStartOnSessionQueue() {
        guard !hasEmitted else { return }
        if !isConfigured {
            captureSession.beginConfiguration()
            if captureSession.canSetSessionPreset(.hd1280x720) {
                captureSession.sessionPreset = .hd1280x720
            } else if captureSession.canSetSessionPreset(.medium) {
                captureSession.sessionPreset = .medium
            }

            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera],
                mediaType: .video,
                position: .back
            )
            let device = discovery.devices.first ?? AVCaptureDevice.default(for: .video)
            guard let device,
                  let input = try? AVCaptureDeviceInput(device: device),
                  captureSession.canAddInput(input) else {
                captureSession.commitConfiguration()
                reportStatusOnMain("Failed to configure camera session.")
                return
            }
            captureSession.addInput(input)

            let metadataOutput = AVCaptureMetadataOutput()
            guard captureSession.canAddOutput(metadataOutput) else {
                captureSession.commitConfiguration()
                reportStatusOnMain("Failed to configure camera session.")
                return
            }
            captureSession.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: sessionQueue)
            guard metadataOutput.availableMetadataObjectTypes.contains(.qr) else {
                captureSession.commitConfiguration()
                reportStatusOnMain("Failed to configure camera session.")
                return
            }
            metadataOutput.metadataObjectTypes = [.qr]
            captureSession.commitConfiguration()
            isConfigured = true
        }

        if !hasEmitted && !captureSession.isRunning {
            captureSession.startRunning()
            DispatchQueue.main.async { [weak self] in
                self?.updatePreviewOrientation()
            }
        }
    }

    private nonisolated func reportStatusOnMain(_ key: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onStatusMessage?(LocalizationService.shared.t(key))
        }
    }

    private func updatePreviewOrientation() {
        guard let connection = previewLayer?.connection else { return }
        let angle: CGFloat
        switch view.window?.windowScene?.interfaceOrientation {
        case .portraitUpsideDown:
            angle = 270
        case .landscapeLeft:
            angle = 180
        case .landscapeRight:
            angle = 0
        default:
            angle = 90
        }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasEmitted else { return }
        guard let object = metadataObjects
            .compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
            .first(where: { $0.type == .qr }),
              let payload = object.stringValue,
              !payload.isEmpty else {
            return
        }
        hasEmitted = true
        if captureSession.isRunning {
            captureSession.stopRunning()
        }
        DispatchQueue.main.async { [weak self] in
            self?.onScanned?(payload)
        }
    }
}

// MARK: - Availability check helper

extension BridgeQRScannerView {
    static var isAvailable: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }
}

#else

// MARK: - Mac Catalyst stub
// No live QR scanning on Mac. `isAvailable` is false so the pairing UI hides
// this path; the view itself never renders but must exist for callers to
// compile.

struct BridgeQRScannerView: View {
    let onScanned: (String) -> Void
    var onStatusMessage: ((String?) -> Void)? = nil
    var body: some View { EmptyView() }
    static var isAvailable: Bool { false }
}

#endif
