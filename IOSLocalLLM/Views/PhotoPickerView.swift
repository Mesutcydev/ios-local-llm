import SwiftUI
import PhotosUI
import Vision
import CoreImage

// MARK: - PhotoPickerView
// PHPickerViewController wrapper that returns both the picked image
// and any OCR'd text. Callers decide what to do — typically render the
// image in a chat bubble for the user's eye and include the OCR text
// in the prompt for the LLM. Image-as-code (the prior code-block
// behaviour) is what `text` carries; the image itself comes back so
// the chat UI can show the actual photo.

struct PickedPhoto {
    let image: UIImage
    let ocrText: String
}

struct PhotoPickerView: UIViewControllerRepresentable {
    let onResult: (PickedPhoto) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current

        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onResult: onResult) }

    // MARK: - Coordinator

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onResult: (PickedPhoto) -> Void

        init(onResult: @escaping (PickedPhoto) -> Void) {
            self.onResult = onResult
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let result = results.first else { return }

            // Capture the callback directly rather than `[weak self]` so
            // dismissing the picker never drops async photo load or OCR.
            let deliverResult = onResult
            result.itemProvider.loadDataRepresentation(forTypeIdentifier: "public.image") { data, error in
                guard let data else {
                    let detail = error?.localizedDescription
                    Task { @MainActor in
                        ToastCenter.shared.error("Couldn't import photo", detail: detail)
                    }
                    return
                }
                // Downsample off-main with EXIF orientation applied to avoid
                // 48 MP memory spikes and sideways OCR.
                guard let image = AnalysisService.downsampledImage(from: data),
                      let cgImage = image.cgImage else {
                    Task { @MainActor in
                        ToastCenter.shared.error("Couldn't decode photo")
                    }
                    return
                }
                Self.runOCR(on: cgImage, with: image, onResult: deliverResult)
            }
        }

        private static func runOCR(
            on cgImage: CGImage,
            with image: UIImage,
            onResult: @escaping (PickedPhoto) -> Void
        ) {
            var ocrText = ""
            var ocrError: Error?
            let request = VNRecognizeTextRequest { req, error in
                if let error {
                    ocrError = error
                    return
                }
                let observations = req.results as? [VNRecognizedTextObservation] ?? []
                let sorted = observations.sorted {
                    if abs($0.boundingBox.minY - $1.boundingBox.minY) > 0.01 {
                        return $0.boundingBox.minY > $1.boundingBox.minY
                    }
                    return $0.boundingBox.minX < $1.boundingBox.minX
                }
                ocrText = sorted.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                if let ocrError {
                    Task { @MainActor in
                        ToastCenter.shared.error("Text recognition failed", detail: ocrError.localizedDescription)
                        onResult(PickedPhoto(image: image, ocrText: ""))
                    }
                    return
                }
                let finalText = ocrText
                Task { @MainActor in
                    onResult(PickedPhoto(image: image, ocrText: finalText))
                }
            } catch {
                Task { @MainActor in
                    ToastCenter.shared.error("Text recognition failed", detail: error.localizedDescription)
                    onResult(PickedPhoto(image: image, ocrText: ""))
                }
            }
        }
    }
}
