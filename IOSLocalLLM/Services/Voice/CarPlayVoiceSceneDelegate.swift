import Combine
import Foundation
import UIKit

#if CARPLAY_VOICE_ENTITLED && os(iOS) && !targetEnvironment(macCatalyst) && canImport(CarPlay)
import CarPlay
#endif

// MARK: - CarPlayVoiceStateID

/// The 5 `CPVoiceControlTemplate` states supported by CarPlay (CarPlay enforces
/// a strict maximum of 5 states per `CPVoiceControlTemplate`).
enum CarPlayVoiceStateID: String, CaseIterable, Equatable, Sendable {
    case idle
    case listening
    case thinking
    case speaking
    case paused

    /// Localized title variant (all keys already catalogued in all 15 languages).
    var localizedKey: String {
        switch self {
        case .idle:      return "Ready"
        case .listening: return "Listening"
        case .thinking:  return "Thinking"
        case .speaking:  return "Speaking"
        case .paused:    return "Paused"
        }
    }

    var systemSymbolName: String {
        switch self {
        case .idle:      return "waveform"
        case .listening: return "mic.fill"
        case .thinking:  return "ellipsis.circle"
        case .speaking:  return "speaker.wave.2.fill"
        case .paused:    return "pause.circle"
        }
    }

    var repeatsAnimation: Bool {
        switch self {
        case .listening, .thinking, .speaking: return true
        case .idle, .paused:                   return false
        }
    }
}

// MARK: - CarPlayVoicePolicy

/// Pure, unit-testable mapping and entitlement rules for the CarPlay
/// Voice-Based Conversation App capability
/// (`com.apple.developer.carplay-voice-based-conversation`).
enum CarPlayVoicePolicy {
    /// CarPlay's documented hard cap for `CPVoiceControlTemplate.voiceControlStates`.
    static let maxVoiceControlStates = 5

    static func canActivateCarPlay(
        isEntitled: Bool,
        isIOS: Bool,
        isCatalyst: Bool
    ) -> Bool {
        isEntitled && isIOS && !isCatalyst
    }

    /// Maps `VoiceConversationService.Phase` to one of the 5 CarPlay voice states.
    static func stateID(for phase: VoiceConversationService.Phase) -> CarPlayVoiceStateID {
        switch phase {
        case .idle:      return .idle
        case .listening: return .listening
        case .thinking:  return .thinking
        case .speaking:  return .speaking
        case .paused:    return .paused
        case .failed:    return .paused
        }
    }

    /// True when the primary CarPlay action button should stop an active session
    /// rather than start/resume one.
    static func primaryActionShouldStop(for state: CarPlayVoiceStateID) -> Bool {
        switch state {
        case .listening, .thinking, .speaking: return true
        case .idle, .paused:                   return false
        }
    }
}

// MARK: - CarPlayVoiceSceneDelegate

#if CARPLAY_VOICE_ENTITLED && os(iOS) && !targetEnvironment(macCatalyst) && canImport(CarPlay)
/// CarPlay Voice-Based Conversational App scene delegate.
///
/// Activation prerequisites (see `Docs/APPLE_MANAGED_ENTITLEMENTS.md`):
///   1. Apple approves `com.apple.developer.carplay-voice-based-conversation`.
///   2. Enable the entitlement in your signed entitlements file.
///   3. Register `CPTemplateApplicationSceneSessionRoleApplication` pointing
///      to `$(PRODUCT_MODULE_NAME).CarPlayVoiceSceneDelegate` in `project.yml`.
///
/// Fails closed if connected without the entitlement in the signed binary and
/// embedded provisioning profile.
@MainActor
final class CarPlayVoiceSceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {

    private var interfaceController: CPInterfaceController?
    private var voiceTemplate: CPVoiceControlTemplate?
    private var phaseCancellable: AnyCancellable?
    private var lastAppliedStateID: CarPlayVoiceStateID?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        guard CarPlayVoicePolicy.canActivateCarPlay(
            isEntitled: EntitlementsProbe.isCarPlayVoiceConversationEntitled,
            isIOS: true,
            isCatalyst: false
        ) else {
            Diagnostics.shared.breadcrumb("carplay voice connect refused · missing entitlement", category: "voice")
            return
        }

        self.interfaceController = interfaceController
        let template = makeVoiceControlTemplate()
        self.voiceTemplate = template

        interfaceController.setRootTemplate(template, animated: false) { [weak self] success, error in
            if let error {
                Diagnostics.shared.error("carplay root template failed · \(error.localizedDescription)", category: "voice")
                return
            }
            guard success else { return }
            Task { @MainActor [weak self] in
                self?.bindVoiceService()
                _ = await VoiceConversationService.shared.start()
            }
        }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        phaseCancellable?.cancel()
        phaseCancellable = nil
        lastAppliedStateID = nil
        voiceTemplate = nil
        self.interfaceController = nil
        VoiceConversationService.shared.stop()
        Diagnostics.shared.breadcrumb("carplay voice scene disconnected", category: "voice")
    }

    // MARK: - Template construction & phase binding

    private func makeVoiceControlTemplate() -> CPVoiceControlTemplate {
        let states: [CPVoiceControlState] = CarPlayVoiceStateID.allCases.map { stateID in
            let image = UIImage(systemName: stateID.systemSymbolName)
            let state = CPVoiceControlState(
                identifier: stateID.rawValue,
                titleVariants: [stateID.localizedKey],
                image: image,
                repeats: stateID.repeatsAnimation
            )
            if #available(iOS 26.4, *) {
                let isRunning = CarPlayVoicePolicy.primaryActionShouldStop(for: stateID)
                let symbol = isRunning ? "stop.fill" : "mic.fill"
                if let buttonImage = UIImage(systemName: symbol) {
                    let toggleButton = CPButton(image: buttonImage) { _ in
                        Task { @MainActor in
                            if isRunning {
                                VoiceConversationService.shared.stop()
                            } else {
                                _ = await VoiceConversationService.shared.start()
                            }
                        }
                    }
                    state.actionButtons = [toggleButton]
                }
            }
            return state
        }
        return CPVoiceControlTemplate(voiceControlStates: states)
    }

    private func bindVoiceService() {
        phaseCancellable?.cancel()
        let initial = CarPlayVoicePolicy.stateID(for: VoiceConversationService.shared.phase)
        applyState(initial)
        phaseCancellable = VoiceConversationService.shared.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                self?.applyState(CarPlayVoicePolicy.stateID(for: phase))
            }
    }

    private func applyState(_ stateID: CarPlayVoiceStateID) {
        // CPVoiceControlTemplate rate-limits rapid state updates; skip no-ops.
        guard lastAppliedStateID != stateID else { return }
        lastAppliedStateID = stateID
        voiceTemplate?.activateVoiceControlState(withIdentifier: stateID.rawValue)
    }
}
#endif
