# Apple-Managed Entitlements (Foundation Model Adapter & CarPlay Voice)

Both capabilities below require explicit Apple Developer approval before they
can be included in a signed provisioning profile. Until granted, standard
builds stay on `IOSLocalLLM/IOSLocalLLM.entitlements` (Release) and
`IOSLocalLLM/IOSLocalLLM-Debug.entitlements` (Debug), and all runtime code
fails closed via `EntitlementsProbe`.

---

## 1. Foundation Model Adapter (`com.apple.developer.foundation-model-adapter`)

- **Portal request form:** <https://developer.apple.com/contact/request/foundation-models-framework-adapter-entitlement>
- **Implementation:** `IOSLocalLLM/Services/AppleFoundationModelAdapterService.swift`
- **Runtime gate:** `EntitlementsProbe.isFoundationModelAdapterEntitled`

### SDK 27.2 Compatibility Note

In the iOS 27.2 SDK (`FoundationModels.swiftinterface`),
`SystemLanguageModel.Adapter` is marked `@available(iOS 26.0, *)` and
`@available(iOS, deprecated: 26.4, obsoleted: 27.0)`.
`AppleFoundationModelAdapterService` therefore enables `.fmadapter` loading on
**iOS/macOS 26.0–26.x** and returns `.obsoletedOnOS27` on **iOS 27+**, where
custom local model packs run through `CoreAIInferenceService` (`CoreAI`) or
local MLX/GGUF models.

### Ready-to-Submit Request Justification

- **App / Bundle ID:** OnDevice LLM (`com.codelens.CodeLens`)
- **App Store link:** <https://apps.apple.com/app/ondevice-local-ai-studio/id6770114399>
- **Use case:**
  > OnDevice LLM is a local-first AI workbench for iPhone and Mac that already
  > integrates Apple's Foundation Models framework for zero-download on-device
  > answers and headless Shortcuts (`QuickAskIOSLocalLLMIntent`). We are
  > requesting the Foundation Models Framework Adapter entitlement to ship
  > compact, domain-specialized LoRA adapters (such as concise coding and
  > structured tool-calling adapters) via Managed Background Assets on iOS 26,
  > avoiding multi-gigabyte standalone model downloads while keeping all
  > inference 100% on-device.

---

## 2. CarPlay Voice-Based Conversation (`com.apple.developer.carplay-voice-based-conversation`)

- **Portal request form:** <https://developer.apple.com/contact/request/carplay/> (select **Voice-Based Conversational App**)
- **Implementation:** `IOSLocalLLM/Services/Voice/CarPlayVoiceSceneDelegate.swift`
- **Runtime gate:** `EntitlementsProbe.isCarPlayVoiceConversationEntitled`

### Ready-to-Submit Request Justification

- **App / Bundle ID:** OnDevice LLM (`com.codelens.CodeLens`)
- **CarPlay Category:** Voice-Based Conversational App
- **Use case:**
  > OnDevice LLM provides a complete offline hands-free voice conversation
  > mode (Silero VAD, on-device Whisper transcription, local LLM inference, and
  > neural/system TTS) with short spoken-style responses (`VoiceConversationService`).
  > We are requesting the CarPlay Voice-Based Conversational App entitlement to
  > present `CPVoiceControlTemplate` with five clear voice states (Ready,
  > Listening, Thinking, Speaking, Paused) and a Start/Stop control so drivers
  > can interact with their private on-device assistant eyes-free while driving,
  > even without cellular coverage.

---

## Activation After Apple Approves

1. Enable the approved capability(ies) on `com.codelens.CodeLens` in the Apple
   Developer Portal under **Additional Capabilities**.
2. Copy the approved key(s) from
   `IOSLocalLLM/IOSLocalLLM-ManagedCapabilities.entitlements` into
   `IOSLocalLLM/IOSLocalLLM.entitlements` and
   `IOSLocalLLM/IOSLocalLLM-Debug.entitlements`.
3. For CarPlay Voice, also add the CarPlay scene configuration under
   `UIApplicationSceneManifest` in `project.yml`:

   ```yaml
   UIApplicationSceneManifest:
     UIApplicationSupportsMultipleScenes: true
     UISceneConfigurations:
       CPTemplateApplicationSceneSessionRoleApplication:
         - UISceneClassName: CPTemplateApplicationScene
           UISceneConfigurationName: CarPlayVoice
           UISceneDelegateClassName: $(PRODUCT_MODULE_NAME).CarPlayVoiceSceneDelegate
   ```

4. Regenerate with `xcodegen generate && pod install` and verify with
   `python3 scripts/validate_app_store.py` and a signed device archive.
