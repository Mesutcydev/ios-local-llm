import SwiftUI

// MARK: - VoiceStatusView
// Shows the load state of each voice engine.
// Embedded in SettingsView's Voice section.

struct VoiceStatusView: View {

    @ObservedObject private var voiceService = VoiceService.shared
    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(spacing: 0) {
            engineRow("apple system voice", state: voiceService.systemState,
                      note: "always available — no download needed")
            Rectangle().fill(T.rule).frame(height: 1)
            engineRow("kittentts (on-device)", state: voiceService.kittenState,
                      note: kittenNote)
            Rectangle().fill(T.rule).frame(height: 1)
            engineRow("kokoro (experimental)", state: voiceService.kokoroState,
                      note: kokoroNote)
            Rectangle().fill(T.rule).frame(height: 1)
            engineRow("paradee (on-device)", state: voiceService.paradeeState,
                      note: paradeeNote)
            Rectangle().fill(T.rule).frame(height: 1)
            engineRow("supertonic (on-device)", state: voiceService.supertonicState,
                      note: supertonicNote)
        }
        .padding(.vertical, Space.xs)
    }

    @ViewBuilder
    private func engineRow(_ label: String, state: VoiceModelState, note: String) -> some View {
        HStack(spacing: Space.s) {
            Text(stateGlyph(state))
                .font(T.mono(10))
                .foregroundColor(stateColor(state))

            VStack(alignment: .leading, spacing: Space.hair) {
                KMono(text: label, size: 12, color: T.ink)
                KMono(text: note, size: 9, color: T.ink3)
            }

            Spacer()

            KMono(text: state.statusLabel.lowercased(), size: 10, color: T.ink3)
        }
        .padding(.vertical, Space.s)
    }

    private var kittenNote: String {
        VoiceModelBundleValidator.isKittenTTSAvailable()
            ? "model found — ready to load"
            : "not installed — download in models or voice library"
    }

    private var kokoroNote: String {
        VoiceModelBundleValidator.isKokoroAvailable()
            ? "model found — ready to load (experimental)"
            : "not installed — download in models or voice library"
    }

    private var paradeeNote: String {
        ParadeeTTSService.isAvailable
            ? "model found — ready to load"
            : "not installed — download in models or voice library"
    }

    private var supertonicNote: String {
        SupertonicTTSService.isAvailable
            ? "model found — ready to load"
            : "not installed — download in models or voice library"
    }

    private func stateGlyph(_ state: VoiceModelState) -> String {
        switch state {
        case .ready:    return "●"
        case .loading:  return "◐"
        case .failed:   return "✕"
        case .unloaded: return "○"
        }
    }
    private func stateColor(_ state: VoiceModelState) -> Color {
        switch state {
        case .ready:    return T.good
        case .loading:  return T.warn
        case .failed:   return T.bad
        case .unloaded: return T.ink3
        }
    }
}
