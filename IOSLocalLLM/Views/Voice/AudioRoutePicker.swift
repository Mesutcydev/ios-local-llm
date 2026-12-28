import AVKit
import SwiftUI

// MARK: - AudioRoutePicker
// System-native AVRoutePickerView wrapper. Does not invent fake devices.

struct AudioRoutePicker: UIViewRepresentable {
    var tintColor: UIColor = .label

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = tintColor
        picker.activeTintColor = tintColor
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tintColor
        uiView.activeTintColor = tintColor
    }
}

/// Compact Voice Mode control: route icon + name + system picker affordance.
struct VoiceRouteControl: View {
    @ObservedObject var sessionManager: VoiceAudioSessionManager
    @Environment(\.koduTheme) private var T

    var body: some View {
        HStack(spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Image(systemName: sessionManager.route.symbolName)
                    .font(.system(.caption2, weight: .semibold))
                    .foregroundStyle(T.ink2)
                    .accessibilityHidden(true)
                Text(sessionManager.route.displayName)
                    .font(T.mono(10.5, .semibold))
                    .foregroundStyle(T.ink2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Audio output: \(sessionManager.route.displayName)")

            AudioRoutePicker(tintColor: UIColor(T.ink2))
                .frame(width: Size.control, height: Size.control)
                .accessibilityLabel("Audio output route")
                .accessibilityHint("Opens system route picker")
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xxs)
        .background(
            Capsule().fill(T.surface)
                .overlay(Capsule().stroke(T.rule, lineWidth: 0.5))
        )
        .accessibilityElement(children: .contain)
        .onAppear { sessionManager.startObserving() }
        .onDisappear { sessionManager.stopObserving() }
    }
}
