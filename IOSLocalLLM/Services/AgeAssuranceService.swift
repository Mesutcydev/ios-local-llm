import Foundation
import Observation
import SwiftUI
#if canImport(DeclaredAgeRange)
import DeclaredAgeRange
#endif

/// Coordinates Apple's Declared Age Range API (California AB 1043 and similar
/// regional age-assurance laws) using Option A (Local Safe Mode).
///
/// Privacy invariants:
/// - Requests only age-range brackets (13, 16, 18), never exact birthdates.
/// - Keeps status strictly in memory; never logs age brackets or transmits them
///   to any server.
/// - On `.under13`, `.ages13To15`, or `.declinedSharing`, enables Local Safe Mode:
///   offline local chat, OCR, and voice continue working while external web access,
///   external MCP servers, and image generation are paused.
/// - Never loops prompts on `.declinedSharing` or `.notAvailable`, and never
///   asks the user to change or re-enter their age.
/// - A failed check never lifts Local Safe Mode; only an answer from Apple does.
@MainActor @Observable
final class AgeAssuranceService {
    static let shared = AgeAssuranceService()

    static let ageGateThresholds = (13, 16, 18)

    enum AgeBracket: String, Equatable, Sendable {
        case under13
        case ages13To15
        case ages16To17
        case adult18Plus

        static func from(lowerBound: Int?, upperBound: Int?) -> AgeBracket {
            if let lower = lowerBound, lower >= 18 { return .adult18Plus }
            if let lower = lowerBound, lower >= 16 { return .ages16To17 }
            if let lower = lowerBound, lower >= 13 { return .ages13To15 }
            if let upper = upperBound, upper < 13 { return .under13 }
            return .under13
        }
    }

    enum Status: Equatable, Sendable {
        case notChecked
        case notRequired
        case shared(AgeBracket, communicationLimitsActive: Bool)
        case declinedSharing
        case unavailable
    }

    enum CheckOutcome: Equatable, Sendable {
        case notRequired
        case shared(lowerBound: Int?, upperBound: Int?, communicationLimitsActive: Bool)
        case declinedSharing
        case unavailable
    }

    struct RegulatoryEligibility: Equatable, Sendable {
        var needsAgeRange: Bool
        var parentalConsentForChanges: Bool
        var adultNotificationForChanges: Bool
    }

    private(set) var status: Status = .notChecked
    private(set) var isChecking = false
    private(set) var hasAttemptedSessionCheck = false
    private(set) var requiresAgeRange = false
    private(set) var requiresSignificantChangeParentalConsent = false
    private(set) var requiresSignificantChangeAdultNotification = false

    @ObservationIgnored private let isEntitled: () -> Bool
    @ObservationIgnored private let onRestrictionActivated: @MainActor () -> Void
    @ObservationIgnored private let uptime: () -> TimeInterval
    @ObservationIgnored private let baseRetryBackoff: TimeInterval
    @ObservationIgnored private var consecutiveRequestFailures = 0
    @ObservationIgnored private var nextRetryAllowedAt: TimeInterval?

    init(
        isEntitled: @escaping () -> Bool = { EntitlementsProbe.isDeclaredAgeRangeEntitled },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        baseRetryBackoff: TimeInterval = 30,
        onRestrictionActivated: @escaping @MainActor () -> Void = {
            ImageGenerationService.shared.enforceAgeRestriction()
            Task { await WebToolService.shared.cancelAndWait() }
            Task { await MCPManager.shared.enforceAgeRestriction() }
        }
    ) {
        self.isEntitled = isEntitled
        self.uptime = uptime
        self.baseRetryBackoff = max(0, baseRetryBackoff)
        self.onRestrictionActivated = onRestrictionActivated
    }

    // MARK: - Option A Policy

    var isLocalSafeModeActive: Bool {
        switch status {
        case .shared(.under13, _), .shared(.ages13To15, _), .declinedSharing:
            return true
        case .notRequired, .shared(.ages16To17, _), .shared(.adult18Plus, _):
            return false
        case .notChecked, .unavailable:
            // Fail closed in regulated regions until Apple returns a
            // non-restricted age bracket.
            return requiresAgeRange
        }
    }

    var allowsExternalWebAccess: Bool { !isLocalSafeModeActive }
    var allowsExternalMCPServers: Bool { !isLocalSafeModeActive }
    var allowsImageGeneration: Bool { !isLocalSafeModeActive }

    // MARK: - Display Strings

    var statusSummary: String {
        switch status {
        case .notChecked:
            return requiresAgeRange ? "Age verification pending — Local Safe Mode active" : "Not checked yet"
        case .notRequired:
            return "Not required in your region"
        case .shared(.under13, _):
            return "Local Safe Mode active"
        case .shared(.ages13To15, _):
            return "Local Safe Mode active"
        case .shared(.ages16To17, _):
            return "Age range shared (16–17)"
        case .shared(.adult18Plus, _):
            return "Age range shared (18+)"
        case .declinedSharing:
            return "Age range not shared — Local Safe Mode active"
        case .unavailable:
            return requiresAgeRange ? "Age check unavailable — Local Safe Mode active" : "Age check unavailable on this device"
        }
    }

    var restrictionDetail: String? {
        guard isLocalSafeModeActive else { return nil }
        return "Offline chat, OCR, and voice remain available. External web access, external MCP servers, and image generation are paused in Local Safe Mode."
    }

    // MARK: - Evaluation

    func applyOutcome(_ outcome: CheckOutcome) {
        let wasRestricted = isLocalSafeModeActive
        switch outcome {
        case .notRequired:
            status = .notRequired
        case .shared(let lower, let upper, let communicationLimitsActive):
            status = .shared(
                AgeBracket.from(lowerBound: lower, upperBound: upper),
                communicationLimitsActive: communicationLimitsActive
            )
        case .declinedSharing:
            status = .declinedSharing
        case .unavailable:
            // No answer (offline, service error): keep a restriction that is
            // already in force, or a failed re-check would switch it off.
            if !wasRestricted { status = .unavailable }
        }
        hasAttemptedSessionCheck = true
        if isLocalSafeModeActive && !wasRestricted {
            onRestrictionActivated()
        }
    }

    func markUnsupportedOS() {
        requiresAgeRange = false
        consecutiveRequestFailures = 0
        nextRetryAllowedAt = nil
        status = .notRequired
        hasAttemptedSessionCheck = true
    }

    func evaluate(
        force: Bool = false,
        checkRegulatoryEligibility: () async throws -> RegulatoryEligibility,
        requestAgeRange: () async throws -> CheckOutcome
    ) async {
        if !force {
            guard !hasAttemptedSessionCheck else { return }
            if let nextRetryAllowedAt, uptime() < nextRetryAllowedAt {
                return
            }
        }
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        guard isEntitled() else {
            requiresAgeRange = false
            consecutiveRequestFailures = 0
            nextRetryAllowedAt = nil
            applyOutcome(.unavailable)
            Diagnostics.shared.breadcrumb("age assurance skipped · unentitled", category: "safety")
            return
        }

        let eligibility: RegulatoryEligibility
        do {
            eligibility = try await checkRegulatoryEligibility()
        } catch {
            applyOutcome(.unavailable)
            // This step shows no prompt, so it is safe to try again the next
            // time the app becomes active.
            hasAttemptedSessionCheck = false
            Diagnostics.shared.breadcrumb("age assurance eligibility unavailable", category: "safety")
            return
        }

        do {
            let wasRestricted = isLocalSafeModeActive
            requiresAgeRange = eligibility.needsAgeRange
            requiresSignificantChangeParentalConsent = eligibility.parentalConsentForChanges
            requiresSignificantChangeAdultNotification = eligibility.adultNotificationForChanges
            guard eligibility.needsAgeRange else {
                consecutiveRequestFailures = 0
                nextRetryAllowedAt = nil
                applyOutcome(.notRequired)
                return
            }
            if isLocalSafeModeActive && !wasRestricted {
                onRestrictionActivated()
            }
            let outcome = try await requestAgeRange()
            consecutiveRequestFailures = 0
            nextRetryAllowedAt = nil
            applyOutcome(outcome)
            if case .unavailable = outcome {
                scheduleRequestRetryBackoff()
            }
        } catch {
            applyOutcome(.unavailable)
            scheduleRequestRetryBackoff()
            Diagnostics.shared.breadcrumb("age assurance unavailable", category: "safety")
        }
    }

    private func scheduleRequestRetryBackoff() {
        // Allow foreground transitions to retry after a transient failure
        // (e.g. offline launch), bounded by exponential backoff so we never
        // prompt-storm on rapid scene activations.
        hasAttemptedSessionCheck = false
        consecutiveRequestFailures += 1
        let multiplier = pow(2.0, Double(min(consecutiveRequestFailures - 1, 4)))
        let delay = min(baseRetryBackoff * multiplier, 300)
        nextRetryAllowedAt = uptime() + delay
    }

    #if canImport(DeclaredAgeRange)
    @available(iOS 26.2, macOS 26.2, *)
    func evaluateWithSystem(force: Bool = false, action: DeclaredAgeRangeAction) async {
        await evaluate(
            force: force,
            checkRegulatoryEligibility: {
                if #available(iOS 26.4, macOS 26.4, *) {
                    let features = try await AgeRangeService.shared.requiredRegulatoryFeatures
                    let eligible = (try? await AgeRangeService.shared.isEligibleForAgeFeatures) ?? false
                    return RegulatoryEligibility(
                        needsAgeRange: features.contains(.declaredAgeRangeRequired) || eligible,
                        parentalConsentForChanges: features.contains(.significantAppChangeRequiresParentalConsent),
                        adultNotificationForChanges: features.contains(.significantAppChangeRequiresAdultNotification)
                    )
                } else {
                    let eligible = try await AgeRangeService.shared.isEligibleForAgeFeatures
                    return RegulatoryEligibility(
                        needsAgeRange: eligible,
                        parentalConsentForChanges: false,
                        adultNotificationForChanges: false
                    )
                }
            },
            requestAgeRange: {
                let response = try await action(
                    ageGates: Self.ageGateThresholds.0,
                    Self.ageGateThresholds.1,
                    Self.ageGateThresholds.2
                )
                switch response {
                case .sharing(let range):
                    return .shared(
                        lowerBound: range.lowerBound,
                        upperBound: range.upperBound,
                        communicationLimitsActive: range.activeParentalControls.contains(.communicationLimits)
                    )
                case .declinedSharing:
                    return .declinedSharing
                @unknown default:
                    return .unavailable
                }
            }
        )
    }
    #endif
}

// MARK: - SwiftUI Launch Gate

#if canImport(DeclaredAgeRange)
@available(iOS 26.2, macOS 26.2, *)
private struct AgeAssuranceGateModifier: ViewModifier {
    let isReady: Bool
    @Environment(\.requestAgeRange) private var requestAgeRange
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task(id: isReady) {
                guard isReady else { return }
                await AgeAssuranceService.shared.evaluateWithSystem(action: requestAgeRange)
            }
            // Does nothing unless the last check failed before asking. Not tied
            // to a `task(id:)`: Apple's sheet can make the scene inactive, and
            // that would cancel the request it belongs to.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, isReady else { return }
                Task { await AgeAssuranceService.shared.evaluateWithSystem(action: requestAgeRange) }
            }
    }
}
#endif

extension View {
    @ViewBuilder
    func ageAssuranceGate(isReady: Bool) -> some View {
        #if canImport(DeclaredAgeRange)
        if #available(iOS 26.2, macOS 26.2, *) {
            modifier(AgeAssuranceGateModifier(isReady: isReady))
        } else {
            task(id: isReady) {
                guard isReady else { return }
                AgeAssuranceService.shared.markUnsupportedOS()
            }
        }
        #else
        task(id: isReady) {
            guard isReady else { return }
            AgeAssuranceService.shared.markUnsupportedOS()
        }
        #endif
    }
}
