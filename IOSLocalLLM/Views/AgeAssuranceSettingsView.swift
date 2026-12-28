import SwiftUI
#if canImport(DeclaredAgeRange)
import DeclaredAgeRange
#endif

struct AgeAssuranceSettingsView: View {
    @Environment(\.koduTheme) private var T
    @ObservedObject private var loc = LocalizationService.shared
    @State private var ageAssurance = AgeAssuranceService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Label(loc.t("Age assurance"), systemImage: "person.badge.shield.checkmark")
                .font(.headline)
                .foregroundStyle(T.ink)

            Text(loc.t("In regulated regions on supported iOS versions, OnDevice LLM asks Apple's Declared Age Range service for an age bracket—never an exact birthdate—and keeps it on this device."))
                .font(.footnote)
                .foregroundStyle(T.ink2)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Space.xs) {
                Image(systemName: ageAssurance.isLocalSafeModeActive ? "shield.lefthalf.filled" : "checkmark.circle")
                    .foregroundStyle(ageAssurance.isLocalSafeModeActive ? T.warn : T.good)
                    .accessibilityHidden(true)
                Text(loc.t(ageAssurance.statusSummary))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(T.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("ageAssurance.status")

            if let detail = ageAssurance.restrictionDetail {
                Text(loc.t(detail))
                    .font(.caption)
                    .foregroundStyle(T.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            recheckControl
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.m)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface, fallbackStroke: T.rule)
        .padding(.horizontal, Space.m)
    }

    @ViewBuilder
    private var recheckControl: some View {
        #if canImport(DeclaredAgeRange)
        if #available(iOS 26.2, macOS 26.2, *) {
            AgeAssuranceRecheckButton()
        }
        #endif
    }
}

#if canImport(DeclaredAgeRange)
@available(iOS 26.2, macOS 26.2, *)
private struct AgeAssuranceRecheckButton: View {
    @ObservedObject private var loc = LocalizationService.shared
    @State private var ageAssurance = AgeAssuranceService.shared
    @Environment(\.requestAgeRange) private var requestAgeRange

    var body: some View {
        Button {
            Task {
                await ageAssurance.evaluateWithSystem(force: true, action: requestAgeRange)
            }
        } label: {
            Text(loc.t("Check age range"))
                .font(.subheadline.weight(.semibold))
        }
        .glassButton()
        .disabled(ageAssurance.isChecking)
        .accessibilityIdentifier("ageAssurance.recheck")
    }
}
#endif
