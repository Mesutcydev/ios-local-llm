import SwiftUI

// MARK: - TipsManager
// Tracks which one-shot tips have been dismissed and which studio surfaces the
// user has visited so progressive guidance stays subtle and gets out of the way
// once learned. Backed by UserDefaults so state survives app launches and can
// be reset from Settings -> Appearance -> Reset onboarding tips.

@MainActor
final class TipsManager: ObservableObject {

    static let shared = TipsManager()

    /// All tip identifiers. Add new ones here as features gain inline tips.
    enum TipID: String, CaseIterable {
        case modeToggle       = "tip.mode_toggle"
        case historyButton    = "tip.history_button"
        case documentScanner  = "tip.document_scanner"
        case longPressHistory = "tip.long_press_history"
        case swipeToDelete    = "tip.swipe_to_delete"
        case dictation        = "tip.dictation"
        case homeChecklist    = "tip.home_checklist"
        case assistantTools   = "tip.assistant_tools"
        case lensModes        = "tip.lens_modes"
        case voiceEngines     = "tip.voice_engines"
        case modelsResidency  = "tip.models_residency"
        case localAPIServer   = "tip.local_api_server"
        case macBridge        = "tip.mac_bridge"
        case imageGeneration  = "tip.image_generation"
    }

    /// Key surfaces tracked for the getting-started checklist.
    enum VisitedSurface: String, CaseIterable {
        case lens      = "surface.lens"
        case voice     = "surface.voice"
        case userGuide = "surface.user_guide"
    }

    private let defaults: UserDefaults
    private let dismissedKey = "dismissedTips"
    private let visitedKey = "visitedGuidanceSurfaces"
    private let checklistCollapsedKey = "homeChecklistCollapsed"

    @Published private(set) var dismissed: Set<String> = []
    @Published private(set) var visited: Set<String> = []
    @Published var isChecklistCollapsed: Bool = false {
        didSet {
            defaults.set(isChecklistCollapsed, forKey: checklistCollapsedKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let arr = defaults.array(forKey: dismissedKey) as? [String] {
            dismissed = Set(arr)
        }
        if let arr = defaults.array(forKey: visitedKey) as? [String] {
            visited = Set(arr)
        }
        isChecklistCollapsed = defaults.bool(forKey: checklistCollapsedKey)
    }

    func isDismissed(_ tip: TipID) -> Bool {
        dismissed.contains(tip.rawValue)
    }

    func dismiss(_ tip: TipID) {
        guard dismissed.insert(tip.rawValue).inserted else { return }
        defaults.set(Array(dismissed).sorted(), forKey: dismissedKey)
    }

    func hasVisited(_ surface: VisitedSurface) -> Bool {
        visited.contains(surface.rawValue)
    }

    func markVisited(_ surface: VisitedSurface) {
        guard visited.insert(surface.rawValue).inserted else { return }
        defaults.set(Array(visited).sorted(), forKey: visitedKey)
    }

    func resetAll() {
        dismissed.removeAll()
        visited.removeAll()
        isChecklistCollapsed = false
        defaults.removeObject(forKey: dismissedKey)
        defaults.removeObject(forKey: visitedKey)
        defaults.removeObject(forKey: checklistCollapsedKey)
    }
}

// MARK: - TipBubble
// Small floating popover that points at a feature. Auto-dismisses on tap.

struct TipBubble: View {
    let tip: TipsManager.TipID
    let title: String
    let message: String
    /// Direction the arrow should point. Default = up (tip sits below the
    /// element it explains).
    var arrow: Edge = .top

    @ObservedObject private var tips = TipsManager.shared
    @Environment(\.koduTheme) private var T

    var body: some View {
        if !tips.isDismissed(tip) {
            VStack(alignment: .leading, spacing: Space.xs) {
                if arrow == .top { arrowShape }

                HStack(alignment: .top, spacing: Space.s) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(.caption2))
                        .foregroundColor(T.warn)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(title)
                            .font(T.mono(11, .semibold))
                            .foregroundColor(T.ink)
                        Text(message)
                            .font(T.sans(11))
                            .foregroundColor(T.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Space.xxs)
                    Button {
                        tips.dismiss(tip)
                        HapticManager.impact(.light)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(.caption2, weight: .semibold))
                            .foregroundColor(T.ink3)
                            .frame(width: Size.control, height: Size.control)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss tip")
                }
                .padding(Space.s)
                .kGlass(cornerRadius: Radius.inner, fallbackFill: T.surface)

                if arrow == .bottom { arrowShape }
            }
            .frame(maxWidth: 240)
            .transition(.scale(scale: 0.85).combined(with: .opacity))
        }
    }

    private var arrowShape: some View {
        Triangle()
            .fill(T.surface)
            .overlay(Triangle().stroke(T.rule, lineWidth: 1))
            .frame(width: 12, height: 6)
            .rotationEffect(.degrees(arrow == .bottom ? 180 : 0))
    }
}

// MARK: - Triangle

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}
