import Foundation
import Metal

// MARK: - Metal4AcceleratorCapability
//
// Clean-room capability detector and fallback router for optional Metal 4
// Neural Accelerator backends (such as an LFM3 accelerated backend).
//
// Hardware & OS contract:
//  • Metal 4 tensor / neural accelerator kernels (`mpp::tensor_ops`) require
//    `MTLGPUFamily.apple10` or newer (A19/A20 and M5/M6 silicon) AND iOS 27.0+
//    (or macOS 27.0+ on Mac Catalyst).
//  • The main app target deploys back to iOS 18.0 (`project.yml`), so any
//    future Metal 4 `.metal` kernels MUST be compiled in an isolated iOS 27.0+
//    metallib / build target (or runtime-compiled on iOS 27.0+) rather than
//    linked into the iOS 18.0 default metallib.
//  • On every older device, older OS, simulator, or whenever no licensed
//    Metal 4 provider is registered, routing automatically selects `llama.cpp`.

enum Metal4AcceleratorCapability {

    /// Minimum OS version required to execute Metal 4 Neural Accelerator kernels.
    static let minimumMajorOSVersion = 27
    static let minimumMinorOSVersion = 0

    /// Point-in-time hardware and runtime capability snapshot.
    /// Pure value type so unit tests can cover every platform/silicon matrix
    /// deterministically without requiring physical A19/M5 hardware.
    struct Snapshot: Equatable, Sendable {
        let deviceName: String?
        let supportsApple10GPU: Bool
        let osMajorVersion: Int
        let osMinorVersion: Int
        let isSimulator: Bool
        let isMacCatalyst: Bool
        let hasCompiledMetal4Library: Bool

        var meetsOSVersionRequirement: Bool {
            if osMajorVersion != Metal4AcceleratorCapability.minimumMajorOSVersion {
                return osMajorVersion > Metal4AcceleratorCapability.minimumMajorOSVersion
            }
            return osMinorVersion >= Metal4AcceleratorCapability.minimumMinorOSVersion
        }

        /// True when hardware, OS, and compiled Metal 4 library are all present
        /// for Metal 4 Neural Accelerator execution.
        var supportsMetal4NeuralAccelerators: Bool {
            !isSimulator
                && supportsApple10GPU
                && meetsOSVersionRequirement
                && hasCompiledMetal4Library
        }
    }

    /// Probes the current device using public Metal and Foundation APIs only.
    static func probe(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        hasCompiledMetal4Library: Bool = false
    ) -> Snapshot {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let supportsApple10 = supportsApple10Family(device: device)

        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif

        #if targetEnvironment(macCatalyst)
        let catalyst = true
        #else
        let catalyst = false
        #endif

        return Snapshot(
            deviceName: device?.name,
            supportsApple10GPU: supportsApple10,
            osMajorVersion: osVersion.majorVersion,
            osMinorVersion: osVersion.minorVersion,
            isSimulator: simulator,
            isMacCatalyst: catalyst,
            hasCompiledMetal4Library: hasCompiledMetal4Library
        )
    }

    /// Safely checks `MTLGPUFamily.apple10` across iOS 18+ / macOS 13+
    /// deployment targets without assuming the SDK enum value is handled
    /// identically on older OS runtimes.
    static func supportsApple10Family(device: MTLDevice?) -> Bool {
        guard let device else { return false }
        if #available(iOS 26.0, macOS 26.0, macCatalyst 26.0, *) {
            // `MTLGPUFamily.apple10` (rawValue 1010) was introduced for A19/M5
            // Neural Accelerator GPUs.
            if let apple10 = MTLGPUFamily(rawValue: 1010) {
                return device.supportsFamily(apple10)
            }
        }
        return false
    }
}

// MARK: - LFM3BackendRoutingPolicy

/// Explicit backend selection result for LFM3 / GGUF chat requests.
enum LFM3BackendRoute: Equatable, Sendable {
    case metal4Accelerated(providerID: String)
    case llamaCppFallback(reason: FallbackReason)

    enum FallbackReason: Equatable, Sendable {
        case disabledByPolicy
        case simulatorUnsupported
        case unsupportedOSVersion(major: Int, minor: Int)
        case unsupportedGPUFamily(deviceName: String?)
        case missingMetal4Library
        case noRegisteredProvider
        case unsupportedModelArchitecture(String?)
        case unsupportedQuantization(String?)
        case unsafeDeviceState(String)
        case weightPackingFailed(String)
        case backendLoadFailed(String)

        var diagnosticCode: String {
            switch self {
            case .disabledByPolicy:
                return "disabled-by-policy"
            case .simulatorUnsupported:
                return "simulator-unsupported"
            case let .unsupportedOSVersion(major, minor):
                return "os-below-27 (\(major).\(minor))"
            case let .unsupportedGPUFamily(name):
                return "gpu-below-apple10 (\(name ?? "none"))"
            case .missingMetal4Library:
                return "missing-metal4-library"
            case .noRegisteredProvider:
                return "no-registered-provider"
            case let .unsupportedModelArchitecture(arch):
                return "unsupported-arch (\(arch ?? "unknown"))"
            case let .unsupportedQuantization(quant):
                return "unsupported-quant (\(quant ?? "unknown"))"
            case let .unsafeDeviceState(reason):
                return "unsafe-device-state (\(reason))"
            case let .weightPackingFailed(detail):
                return "weight-packing-failed (\(detail))"
            case let .backendLoadFailed(detail):
                return "backend-load-failed (\(detail))"
            }
        }
    }

    var usesMetal4: Bool {
        if case .metal4Accelerated = self { return true }
        return false
    }
}

/// Pure routing policy that guarantees deterministic fallback to `llama.cpp`
/// whenever Metal 4 requirements or provider capabilities are not satisfied.
enum LFM3BackendRoutingPolicy {

    /// Eligible GGUF architectures for the accelerated LFM3 Metal 4 path.
    static let eligibleArchitectures: Set<String> = ["lfm3"]

    /// Eligible primary weight quantizations (symmetric 4-bit Q4_0).
    static let eligibleQuantizations: Set<String> = ["q4_0"]

    /// Evaluates environment-only prerequisites (policy, simulator, OS 27.0+,
    /// Apple10 GPU, provider presence, and compiled Metal 4 library) before
    /// inspecting any GGUF file on disk.
    static func resolveEnvironment(
        capability: Metal4AcceleratorCapability.Snapshot,
        providerID: String?,
        isMetal4Enabled: Bool = true
    ) -> LFM3BackendRoute {
        guard isMetal4Enabled else {
            return .llamaCppFallback(reason: .disabledByPolicy)
        }
        guard !capability.isSimulator else {
            return .llamaCppFallback(reason: .simulatorUnsupported)
        }
        guard capability.meetsOSVersionRequirement else {
            return .llamaCppFallback(
                reason: .unsupportedOSVersion(
                    major: capability.osMajorVersion,
                    minor: capability.osMinorVersion
                )
            )
        }
        guard capability.supportsApple10GPU else {
            return .llamaCppFallback(
                reason: .unsupportedGPUFamily(deviceName: capability.deviceName)
            )
        }
        guard let providerID, !providerID.isEmpty else {
            return .llamaCppFallback(reason: .noRegisteredProvider)
        }
        guard capability.hasCompiledMetal4Library else {
            return .llamaCppFallback(reason: .missingMetal4Library)
        }
        return .metal4Accelerated(providerID: providerID)
    }

    /// Evaluates whether a model load should attempt Metal 4 acceleration or
    /// fall back directly to `llama.cpp`.
    static func resolve(
        capability: Metal4AcceleratorCapability.Snapshot,
        providerID: String?,
        supportedArchitectures: Set<String> = eligibleArchitectures,
        supportedQuantizations: Set<String> = eligibleQuantizations,
        modelArchitecture: String?,
        primaryQuantization: String?,
        isMetal4Enabled: Bool = true
    ) -> LFM3BackendRoute {
        let envRoute = resolveEnvironment(
            capability: capability,
            providerID: providerID,
            isMetal4Enabled: isMetal4Enabled
        )
        guard case let .metal4Accelerated(resolvedProviderID) = envRoute else {
            return envRoute
        }

        let normalizedArch = modelArchitecture?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let allowedArchs = Set(supportedArchitectures.map { $0.lowercased() })
        guard let normalizedArch, allowedArchs.contains(normalizedArch) else {
            return .llamaCppFallback(reason: .unsupportedModelArchitecture(modelArchitecture))
        }

        let normalizedQuant = primaryQuantization?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let allowedQuants = Set(supportedQuantizations.map { $0.lowercased() })
        guard let normalizedQuant, allowedQuants.contains(normalizedQuant) else {
            return .llamaCppFallback(reason: .unsupportedQuantization(primaryQuantization))
        }

        return .metal4Accelerated(providerID: resolvedProviderID)
    }
}
