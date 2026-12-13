import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - FoundationModelAdapterPolicy

/// Pure, unit-testable availability and package-validation rules for Apple's
/// custom Foundation Model LoRA adapters (`com.apple.developer.foundation-model-adapter`).
///
/// SDK reality (verified against iOS 27.2 `FoundationModels.swiftinterface`):
///   • `SystemLanguageModel.Adapter` is available on iOS 26.0+ and marked
///     `deprecated: 26.4, obsoleted: 27.0`.
///   • On iOS 26.0–26.x with the granted Apple entitlement, apps can load
///     `.fmadapter` packages locally or via Managed Background Assets.
///   • On iOS 27.0+, custom local model specialization moves to `CoreAI`
///     (`CoreAIInferenceService`), so this policy fails closed cleanly with
///     `.obsoletedOnOS27` rather than attempting an obsolete runtime path.
enum FoundationModelAdapterPolicy {

    enum AvailabilityStatus: Equatable, Sendable {
        case ready
        case unsupportedOS
        case obsoletedOnOS27
        case entitlementUnavailable
        case baseModelUnavailable
    }

    enum AdapterError: LocalizedError, Equatable {
        case notProvisioned
        case unsupportedOS
        case obsoletedOnOS27
        case baseModelUnavailable(String)
        case invalidAdapterPackage(String)
        case executionFailed(String)

        var errorDescription: String? {
            switch self {
            case .notProvisioned:
                return "Apple's on-device model is unavailable."
            case .unsupportedOS:
                return "Apple's on-device model requires iOS 26 or later."
            case .obsoletedOnOS27:
                return "Apple's on-device model is unavailable."
            case .baseModelUnavailable(let reason):
                return reason
            case .invalidAdapterPackage(let detail):
                return detail
            case .executionFailed(let detail):
                return detail
            }
        }
    }

    static func evaluateAvailability(
        osMajorVersion: Int,
        isEntitled: Bool,
        isBaseModelAvailable: Bool
    ) -> AvailabilityStatus {
        guard osMajorVersion >= 26 else { return .unsupportedOS }
        if osMajorVersion >= 27 { return .obsoletedOnOS27 }
        guard isEntitled else { return .entitlementUnavailable }
        guard isBaseModelAvailable else { return .baseModelUnavailable }
        return .ready
    }

    /// Validates that a local `.fmadapter` package URL has the expected
    /// extension, is a file URL, and exists on disk before handing it to
    /// `FoundationModels`.
    static func validateLocalPackage(
        at url: URL,
        fileManager: FileManager = .default
    ) -> Result<URL, AdapterError> {
        guard url.isFileURL else {
            return .failure(.invalidAdapterPackage("Adapter location must be a local file URL."))
        }
        guard url.pathExtension.lowercased() == "fmadapter" else {
            return .failure(.invalidAdapterPackage("Adapter packages must use the .fmadapter extension."))
        }
        let standardized = url.standardizedFileURL
        guard fileManager.fileExists(atPath: standardized.path) else {
            return .failure(.invalidAdapterPackage("Adapter package not found at \(standardized.lastPathComponent)."))
        }
        return .success(standardized)
    }
}

// MARK: - AppleFoundationModelAdapterService

/// Fail-closed runtime wrapper for custom Apple Foundation Model adapters.
/// Never touches `SystemLanguageModel.Adapter` unless the running binary and
/// embedded provisioning profile carry `com.apple.developer.foundation-model-adapter`
/// and the OS version is in the supported iOS/macOS 26.x window.
enum AppleFoundationModelAdapterService {

    static var isProvisionedForCurrentBuild: Bool {
        EntitlementsProbe.isFoundationModelAdapterEntitled
    }

    static var currentAvailability: FoundationModelAdapterPolicy.AvailabilityStatus {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return FoundationModelAdapterPolicy.evaluateAvailability(
            osMajorVersion: major,
            isEntitled: isProvisionedForCurrentBuild,
            isBaseModelAvailable: AppleFoundationModel.isAvailable
        )
    }

    /// Runs a one-shot on-device generation using a locally staged `.fmadapter`
    /// package on iOS/macOS 26.x when the managed entitlement is granted.
    static func answer(
        to prompt: String,
        instructions: String? = nil,
        adapterFileURL: URL
    ) async throws -> String {
        try enforceReady()
        let validatedURL: URL
        switch FoundationModelAdapterPolicy.validateLocalPackage(at: adapterFileURL) {
        case .success(let url): validatedURL = url
        case .failure(let error): throw error
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *),
           ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 {
            do {
                let adapter = try SystemLanguageModel.Adapter(fileURL: validatedURL)
                try await adapter.compile()
                let model = SystemLanguageModel(adapter: adapter)
                return try await respond(using: model, prompt: prompt, instructions: instructions)
            } catch let error as FoundationModelAdapterPolicy.AdapterError {
                throw error
            } catch {
                throw FoundationModelAdapterPolicy.AdapterError.executionFailed(error.localizedDescription)
            }
        }
        #endif
        throw FoundationModelAdapterPolicy.AdapterError.unsupportedOS
    }

    /// Runs a one-shot on-device generation using a Background Assets managed
    /// adapter by name on iOS/macOS 26.x when entitled.
    static func answer(
        to prompt: String,
        instructions: String? = nil,
        adapterAssetName: String
    ) async throws -> String {
        try enforceReady()
        let trimmed = adapterAssetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw FoundationModelAdapterPolicy.AdapterError.invalidAdapterPackage("Adapter asset name cannot be empty.")
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *),
           ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 {
            do {
                let adapter = try SystemLanguageModel.Adapter(name: trimmed)
                try await adapter.compile()
                let model = SystemLanguageModel(adapter: adapter)
                return try await respond(using: model, prompt: prompt, instructions: instructions)
            } catch let error as FoundationModelAdapterPolicy.AdapterError {
                throw error
            } catch {
                throw FoundationModelAdapterPolicy.AdapterError.executionFailed(error.localizedDescription)
            }
        }
        #endif
        throw FoundationModelAdapterPolicy.AdapterError.unsupportedOS
    }

    /// Returns Background Assets pack identifiers compatible with the current
    /// device's system Foundation Model, or empty when unavailable/unentitled.
    static func compatibleAdapterIdentifiers(forAssetName name: String) -> [String] {
        guard currentAvailability == .ready else { return [] }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *),
           ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 {
            return SystemLanguageModel.Adapter.compatibleAdapterIdentifiers(name: trimmed)
        }
        #endif
        return []
    }

    /// Cleans up compiled adapters targeting superseded OS model versions.
    static func removeObsoleteAdaptersIfEntitled() {
        guard isProvisionedForCurrentBuild,
              ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 else {
            return
        }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            try? SystemLanguageModel.Adapter.removeObsoleteAdapters()
        }
        #endif
    }

    // MARK: - Helpers

    private static func enforceReady() throws {
        switch currentAvailability {
        case .ready:
            return
        case .unsupportedOS:
            throw FoundationModelAdapterPolicy.AdapterError.unsupportedOS
        case .obsoletedOnOS27:
            throw FoundationModelAdapterPolicy.AdapterError.obsoletedOnOS27
        case .entitlementUnavailable:
            throw FoundationModelAdapterPolicy.AdapterError.notProvisioned
        case .baseModelUnavailable:
            throw FoundationModelAdapterPolicy.AdapterError.baseModelUnavailable(
                AppleFoundationModel.unavailableReason ?? "Apple's on-device model is unavailable."
            )
        }
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    private static func respond(
        using model: SystemLanguageModel,
        prompt: String,
        instructions: String?
    ) async throws -> String {
        guard case .available = model.availability else {
            throw FoundationModelAdapterPolicy.AdapterError.baseModelUnavailable(
                AppleFoundationModel.unavailableReason ?? "Apple's on-device model is unavailable."
            )
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        let response = try await session.respond(to: prompt)
        return response.content
    }
    #endif
}
