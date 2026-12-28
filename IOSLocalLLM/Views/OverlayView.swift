import SwiftUI

// MARK: - OverlayView
// Draws YOLO bounding boxes, confidence labels, and tap targets
// over the live camera feed. Coordinates are normalized (0–1).

struct OverlayView: View {
    let detections: [Detection]
    let frameSize: CGSize
    let onTap: (Detection) -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(detections) { detection in
                    DetectionBoxView(
                        detection: detection,
                        containerSize: geo.size,
                        frameSize: frameSize,
                        onTap: onTap
                    )
                }
            }
        }
    }
}

// MARK: - DetectionBoxView

struct DetectionBoxView: View {
    let detection: Detection
    let containerSize: CGSize
    var frameSize: CGSize = .zero
    let onTap: (Detection) -> Void

    @State private var isPressed = false
    @Environment(\.koduTheme) private var T

    private var rect: CGRect {
        // Vision boxes: origin bottom-left, y-flipped for SwiftUI.
        // Match AVCaptureVideoPreviewLayer's `.resizeAspectFill` projection so
        // boxes align with the cropped preview instead of stretching 1:1.
        let box = detection.boundingBox
        let renderedSize: CGSize
        if frameSize.width > 0, frameSize.height > 0,
           containerSize.width > 0, containerSize.height > 0 {
            let scale = max(
                containerSize.width / frameSize.width,
                containerSize.height / frameSize.height
            )
            renderedSize = CGSize(
                width: frameSize.width * scale,
                height: frameSize.height * scale
            )
        } else {
            renderedSize = containerSize
        }
        let offsetX = (containerSize.width - renderedSize.width) / 2
        let offsetY = (containerSize.height - renderedSize.height) / 2
        return CGRect(
            x: offsetX + box.minX * renderedSize.width,
            y: offsetY + (1 - box.maxY) * renderedSize.height,
            width: box.width * renderedSize.width,
            height: box.height * renderedSize.height
        )
    }

    private var boxColor: Color {
        detection.confidence >= 0.75 ? T.accent : T.warn
    }

    private var chipOffsetY: CGFloat {
        // Keep the label chip inside the viewport when the box touches the top edge.
        rect.minY < 28 ? Space.xxs : -22
    }

    private var chipOffsetX: CGFloat {
        rect.minY < 28 ? Space.xxs : 0
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Bounding box — clean 1px stroke, subtle accent fill
            RoundedRectangle(cornerRadius: 4)
                .stroke(boxColor, lineWidth: isPressed ? 2 : 1.5)
                .frame(width: rect.width, height: rect.height)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(boxColor.opacity(isPressed ? 0.12 : 0.05))
                )

            // Label chip — flat rectangle in the surface color
            HStack(spacing: Space.xxs) {
                Text(detection.label.lowercased())
                    .font(T.mono(10, .semibold))
                Text(String(format: "%.0f%%", detection.confidence * 100))
                    .font(T.mono(10))
                    .foregroundColor(T.ink3)
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.15), value: detection.confidence)
            }
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(
                RoundedRectangle(cornerRadius: 3).fill(T.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3).stroke(boxColor, lineWidth: 1)
            )
            .foregroundColor(boxColor)
            .offset(x: chipOffsetX, y: chipOffsetY)
        }
        .position(x: rect.midX, y: rect.midY)
        .onTapGesture {
            withAnimation(.easeIn(duration: 0.1)) { isPressed = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                withAnimation(.easeOut(duration: 0.1)) { isPressed = false }
                onTap(detection)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: detection.confidence)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(detection.label), \(Int((detection.confidence * 100).rounded())) percent confidence")
        .accessibilityHint("Analyzes this detected region")
        .accessibilityAddTraits(.isButton)
    }
}

