import SwiftUI
import UIKit

// MARK: - Workspace design language
//
// The shared visual system for the redesigned Voice and Models screens:
// formal, monochrome, print-like. White background, near-black ink, hairline
// borders, no color accents, no gradients, no card shadows. Dark Mode maps
// every value onto the semantic system equivalents (systemBackground, label,
// secondaryLabel, separator) so both appearances stay native.
//
// This file is the scale source for the Workspace screens — the counterpart
// of AppDesignSystem.swift for the KoduTheme surfaces — taking every spacing,
// radius, size and text ramp from AppDesignSystem tokens.

enum WS {

    // MARK: Palette

    /// Screen background: #F5F5F7 canvas in light (white cards lift on it),
    /// the Kodu-dark page tone (#131313) in dark, and true black in OLED.
    static let bg = bg(oled: false)

    /// Reactive screen background that distinguishes Dark (#131313) from OLED
    /// (#000000) when the user switches between them without a trait change.
    static func bg(oled: Bool) -> Color {
        Color(UIColor { trait in
            let highContrast = trait.accessibilityContrast == .high
            guard trait.userInterfaceStyle == .dark else {
                return highContrast
                    ? UIColor(red: 0.945, green: 0.945, blue: 0.955, alpha: 1)
                    : UIColor(red: 0.961, green: 0.961, blue: 0.969, alpha: 1)
            }
            if oled || highContrast || UserDefaults.standard.string(forKey: "appearance") == "oled" {
                return .black
            }
            return UIColor(red: 0.075, green: 0.075, blue: 0.075, alpha: 1)  // #131313
        })
    }

    /// Card / control fill: white in light, an elevated surface in dark.
    static let surface = Color(UIColor { trait in
        guard trait.userInterfaceStyle == .dark else { return .white }
        return trait.accessibilityContrast == .high
            ? UIColor(white: 0.14, alpha: 1)
            : .secondarySystemGroupedBackground
    })

    /// Primary text and filled controls: #111111 in light, label in dark.
    static let ink = Color(UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return highContrast ? .white : UIColor.label
        }
        return highContrast
            ? .black
            : UIColor(red: 0.0667, green: 0.0667, blue: 0.0667, alpha: 1)
    })

    /// Secondary text: #6E6E73 in light, secondaryLabel in dark.
    static let secondary = Color(UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return highContrast ? UIColor(white: 0.82, alpha: 1) : UIColor.secondaryLabel
        }
        return highContrast
            ? UIColor(red: 0.24, green: 0.24, blue: 0.26, alpha: 1)
            : UIColor(red: 0.4314, green: 0.4314, blue: 0.4510, alpha: 1)
    })

    /// Hairline separators: rgba(0,0,0,0.10) in light, separator in dark.
    static let hairline = Color(UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return highContrast ? UIColor.white.withAlphaComponent(0.36) : UIColor.separator
        }
        return UIColor.black.withAlphaComponent(highContrast ? 0.32 : 0.10)
    })

    /// Card borders: rgba(0,0,0,0.14) in light, separator in dark.
    static let cardBorder = Color(UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return highContrast ? UIColor.white.withAlphaComponent(0.45) : UIColor.separator
        }
        return UIColor.black.withAlphaComponent(highContrast ? 0.40 : 0.14)
    })

    /// Secondary-button border: rgba(0,0,0,0.2) in light.
    static let buttonBorder = Color(UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return UIColor.white.withAlphaComponent(highContrast ? 0.55 : 0.25)
        }
        return UIColor.black.withAlphaComponent(highContrast ? 0.50 : 0.2)
    })

    /// Quaternary fill (slim bars): rgba(118,118,128,0.10), the standard
    /// system fill — works on both light and dark backgrounds.
    static let fill = Color(UIColor { trait in
        UIColor(red: 118.0 / 255.0, green: 118.0 / 255.0,
                blue: 128.0 / 255.0,
                alpha: trait.accessibilityContrast == .high ? 0.22 : 0.10)
    })

    /// Progress-track fill: #EDEDF0 in light, a faint white wash in dark.
    static let track = Color(UIColor { trait in
        let highContrast = trait.accessibilityContrast == .high
        if trait.userInterfaceStyle == .dark {
            return UIColor.white.withAlphaComponent(highContrast ? 0.28 : 0.12)
        }
        return highContrast
            ? UIColor.black.withAlphaComponent(0.22)
            : UIColor(red: 0.9294, green: 0.9294, blue: 0.9412, alpha: 1)
    })

    /// Text and glyphs on a filled-ink control: white in light, black in dark.
    static let onInk = Color(UIColor { trait in
        if trait.userInterfaceStyle == .dark {
            return trait.accessibilityContrast == .high ? .black : .systemBackground
        }
        return .white
    })

    // MARK: Metrics
    //
    // Names for the shared scale in AppDesignSystem.swift (Space, Radius,
    // Size), never values of their own. Each value was snapped to its nearest
    // step on a log scale, as in the 2026-11-18 metrics audit.

    static let screenPadding = Space.screenMargin  // screen edge padding
    static let cardPadding = Space.cardPadding     // inner card padding
    static let cardPaddingV = Space.s              // inner card vertical padding
    static let cardSpacing = Space.cardGap         // between spec cards
    static let blockGap = Space.l                  // status bar → title gap
    static let sectionGap = Space.m                // between major blocks
    static let rowGap = Space.s                    // small intra-block gaps
    static let hairGap = Space.xxs                 // label ↔ value gaps

    static let cardRadius = Radius.control         // spec cards
    static let tileRadius = Radius.card            // home shortcut tiles
    static let tilePadding = Space.m               // home shortcut tile padding
    static let buttonRadius = Radius.control       // buttons and icon buttons
    static let segmentRadius = Radius.control      // segmented control
    static let smallRadius = Radius.inner          // mini buttons, inner segment
    static let trackRadius: CGFloat = 2            // thin progress bars

    static let border = AppStroke.hairline         // hairline border width

    static let barHeight = Size.control            // model status bar (tappable)
    static let iconSize = Size.control             // icon buttons: 44 pt touch target
    static let rowHeight = Size.control            // inset list rows
    static let primaryHeight = Size.control        // primary / secondary buttons
    static let miniButtonHeight = Size.tile        // card trailing buttons

    static let dot: CGFloat = 6              // status dot
    static let segmentWidth: CGFloat = 220   // segmented control width
    static let segmentHeight: CGFloat = 32
    static let trackHeight: CGFloat = 4      // storage track height
    static let chevronSize: CGFloat = 13

    static let talkSize: CGFloat = 220       // talk control bounds
    static let talkCore: CGFloat = 84        // filled ink core

    // MARK: Type
    //
    // Nominal sizes for wsFont. Each renders as the Apple text style of that
    // default size (TextScale.style), so Dynamic Type scales it the way the
    // system scales that style.

    static let largeTitleSize: CGFloat = 34   // .largeTitle, semibold, −1.1
    static let titleKerning: CGFloat = -1.1
    static let rowTextSize: CGFloat = 17
    static let secondaryTextSize: CGFloat = 15
    static let captionTextSize: CGFloat = 13
    static let sectionLabelSize: CGFloat = 11 // uppercase, semibold, +1.1
    static let capsKerning = TextScale.capsTracking
    static let specLabelSize: CGFloat = 11    // .caption2, uppercase spec-grid labels
    static let monoValueSize: CGFloat = 13    // technical values
    static let monoSmallSize: CGFloat = 12    // status-bar spec
    static let buttonLabelSize: CGFloat = 16
    static let iconGlyphSize: CGFloat = 17
    static let shortcutIconSize: CGFloat = 22 // home tile glyphs
    static let rowIconSize: CGFloat = 20      // home server-row glyph
    static let tileGlyphSize: CGFloat = 20    // quick-action tile glyphs
    static let heroTitleSize: CGFloat = 22    // hero card headline
    static let emptyGlyphSize: CGFloat = 28   // empty-state glyph
}

// MARK: - Dynamic Type scaling

/// Scales WS point sizes with the user's preferred content size so layouts
/// reflow instead of clipping. Maps SwiftUI's DynamicTypeSize onto the
/// UIContentSizeCategory scale UIFontMetrics expects.
struct WSFontModifier: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    let mono: Bool
    let tracking: CGFloat

    func body(content: Content) -> some View {
        var font = Font.system(TextScale.style(for: size),
                               design: mono ? .monospaced : .default,
                               weight: weight)
        if mono { font = font.monospacedDigit() }   // tabular technical digits
        return content
            .font(font)
            .tracking(tracking)
    }
}

extension View {
    /// Workspace text: Dynamic Type scaled, monospaced + tabular digits when
    /// `mono`, with optional letter tracking (points).
    func wsFont(_ size: CGFloat, _ weight: Font.Weight = .regular,
                mono: Bool = false, tracking: CGFloat = 0) -> some View {
        modifier(WSFontModifier(size: size, weight: weight,
                                mono: mono, tracking: tracking))
    }
}

// MARK: - Button style

/// The one press feedback of the app: a dim and a slight scale.
typealias WSPressStyle = KTactileButtonStyle

// MARK: - IconButton

/// 40×40, hairline border, 12pt corners, 17pt SF Symbol. Haptic on tap.
struct WSIconButton: View {
    let systemName: String
    let accessibilityLabel: String
    var accessibilityIdentifier: String = ""
    let action: () -> Void

    var body: some View {
        Button {
            HapticManager.impact(.light)
            action()
        } label: {
            Image(systemName: systemName)
                .wsFont(WS.iconGlyphSize, .medium)
                .tileIcon()
                .foregroundStyle(WS.ink)
                .frame(width: WS.iconSize, height: WS.iconSize)
                .background(WS.surface,
                            in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                                 style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WS.buttonRadius, style: .continuous)
                        .strokeBorder(WS.cardBorder, lineWidth: WS.border))
                .contentShape(RoundedRectangle(cornerRadius: WS.buttonRadius,
                                               style: .continuous))
        }
        .buttonStyle(WSPressStyle())
        .accessibilityLabel(accessibilityLabel)
        .accessibilityShowsLargeContentViewer {
            Label(accessibilityLabel, systemImage: systemName)
        }
        .if(!accessibilityIdentifier.isEmpty) {
            $0.accessibilityIdentifier(accessibilityIdentifier)
        }
    }
}

extension View {
    @ViewBuilder
    func `if`<Content: View>(_ condition: Bool,
                             transform: (Self) -> Content) -> some View {
        if condition { transform(self) } else { self }
    }
}

// MARK: - PrimaryButton / SecondaryButton

/// Filled ink, white semibold label, 46pt high, 12pt corners. Medium haptic.
struct WSPrimaryButton: View {
    let title: String
    var systemImage: String? = nil
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button {
            HapticManager.impact(.medium)
            action()
        } label: {
            HStack(spacing: WS.rowGap) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .wsFont(WS.buttonLabelSize, .semibold)
                }
                Text(title)
                    .wsFont(WS.buttonLabelSize, .semibold)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, Space.xs)
            .foregroundStyle(WS.onInk)
            .frame(maxWidth: .infinity)
            .frame(minHeight: WS.primaryHeight)
            .background(WS.ink,
                        in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                             style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: WS.buttonRadius,
                                           style: .continuous))
        }
        .buttonStyle(WSPressStyle())
    }
}

/// White fill, 0.5pt border at rgba(0,0,0,0.2), ink label, 46pt high.
struct WSSecondaryButton: View {
    let title: String
    var systemImage: String? = nil
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button {
            HapticManager.impact(.light)
            action()
        } label: {
            HStack(spacing: WS.rowGap) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .wsFont(WS.buttonLabelSize, .semibold)
                }
                Text(title)
                    .wsFont(WS.buttonLabelSize, .semibold)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, Space.xs)
            .foregroundStyle(WS.ink)
            .frame(maxWidth: .infinity)
            .frame(minHeight: WS.primaryHeight)
            .background(WS.surface,
                        in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                             style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WS.buttonRadius, style: .continuous)
                    .strokeBorder(WS.buttonBorder, lineWidth: WS.border))
            .contentShape(RoundedRectangle(cornerRadius: WS.buttonRadius,
                                           style: .continuous))
        }
        .buttonStyle(WSPressStyle())
    }
}

// MARK: - MiniButton

/// `Size.tile`-high, `Radius.inner`-corner bordered label button in card headers
/// ("Load", "Loaded", "Get").
struct WSMiniButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button {
            HapticManager.impact(.medium)
            action()
        } label: {
            Text(title)
                .wsFont(WS.captionTextSize, .semibold)
                .foregroundStyle(WS.ink)
                .lineLimit(1)
                .padding(.horizontal, WS.cardPaddingV)
                .frame(minHeight: WS.miniButtonHeight)
                .background(WS.surface,
                            in: RoundedRectangle(cornerRadius: WS.smallRadius,
                                                 style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WS.smallRadius, style: .continuous)
                        .strokeBorder(WS.cardBorder, lineWidth: WS.border))
                .frame(minHeight: WS.iconSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
    }
}

// MARK: - SectionLabel

/// Caption-2 semibold UPPERCASE with caps tracking, secondary color.
struct WSSectionLabel: View {
    @ObservedObject private var loc = LocalizationService.shared
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased(with: loc.resolvedLocale))
            .wsFont(WS.sectionLabelSize, .semibold, tracking: WS.capsKerning)
            .foregroundStyle(WS.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - ModelStatusBar

/// The 44 pt-high bordered bar that opens the model picker. Dot + name + spec
/// + trailing state; the name truncates first, the spec never wraps, and the
/// bar grows with Dynamic Type instead of clipping.
struct WSModelStatusBar: View {
    @ObservedObject private var loc = LocalizationService.shared
    let name: String
    let spec: String
    let state: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: WS.rowGap) {
                Circle()
                    .fill(WS.ink)
                    .frame(width: WS.dot, height: WS.dot)
                    .accessibilityHidden(true)
                Text(name)
                    .wsFont(WS.secondaryTextSize, .semibold)
                    .foregroundStyle(WS.ink)
                    .lineLimit(1)
                Text(spec)
                    .wsFont(WS.monoSmallSize, .regular, mono: true)
                    .foregroundStyle(WS.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(-1)
                Spacer(minLength: WS.hairGap)
                Text(state)
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, WS.cardPadding)
            .frame(minHeight: WS.barHeight)
            .background(WS.surface,
                        in: RoundedRectangle(cornerRadius: WS.buttonRadius,
                                             style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WS.buttonRadius, style: .continuous)
                    .strokeBorder(WS.cardBorder, lineWidth: WS.border))
            .contentShape(RoundedRectangle(cornerRadius: WS.buttonRadius,
                                           style: .continuous))
        }
        .buttonStyle(WSPressStyle())
        .accessibilityLabel(Text("\(name), \(spec), \(state)"))
        .accessibilityHint(Text(loc.t("Opens the model picker")))
    }
}

// MARK: - InsetList

/// One tappable row: title left, secondary value right, chevron.
struct WSInsetRow: Identifiable {
    let title: String
    let value: String
    var identifier: String = ""
    var valueAllowsWrap: Bool = false
    let action: () -> Void
    var id: String { identifier.isEmpty ? title : identifier }
}

/// Bordered card whose rows are ≥46pt with hairlines between them.
struct WSInsetList: View {
    var rows: [WSInsetRow]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    Rectangle()
                        .fill(WS.hairline)
                        .frame(height: WS.border)
                }
                rowButton(row)
            }
        }
        .background(WS.surface,
                    in: RoundedRectangle(cornerRadius: WS.cardRadius,
                                         style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous)
                .strokeBorder(WS.cardBorder, lineWidth: WS.border))
        .clipShape(RoundedRectangle(cornerRadius: WS.cardRadius,
                                    style: .continuous))
    }

    private func rowButton(_ row: WSInsetRow) -> some View {
        let ax = dynamicTypeSize.isAccessibilitySize
        return Button(action: row.action) {
            HStack(spacing: WS.cardPadding) {
                if ax {
                    VStack(alignment: .leading, spacing: WS.hairGap) {
                        Text(row.title)
                            .wsFont(WS.rowTextSize, .regular)
                            .foregroundStyle(WS.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(row.value)
                            .wsFont(WS.secondaryTextSize, .regular)
                            .foregroundStyle(WS.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: WS.hairGap)
                } else {
                    Text(row.title)
                        .wsFont(WS.rowTextSize, .regular)
                        .foregroundStyle(WS.ink)
                        .lineLimit(1)
                    Spacer(minLength: WS.hairGap)
                    Text(row.value)
                        .wsFont(WS.secondaryTextSize, .regular)
                        .foregroundStyle(WS.secondary)
                        .lineLimit(row.valueAllowsWrap ? 2 : 1)
                        .multilineTextAlignment(.trailing)
                }
                Image(systemName: "chevron.forward")
                    .wsFont(WS.chevronSize, .semibold)
                    .foregroundStyle(WS.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, WS.cardPadding)
            .padding(.vertical, ax ? WS.cardPaddingV : 0)
            .frame(minHeight: WS.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(row.title), \(row.value)"))
        .if(!row.identifier.isEmpty) {
            $0.accessibilityIdentifier(row.identifier)
        }
    }
}

// MARK: - Segmented control

/// Two-segment toggle: bordered outer shape, `Radius.control` corners, 44pt
/// tap target; the selected segment fills ink with an on-ink label.
struct WSSegmented: View {
    let options: [String]
    @Binding var selection: Int
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: WS.hairGap) {
            ForEach(options.indices, id: \.self) { index in
                segment(index)
            }
        }
        .padding(WS.hairGap)
        .frame(minWidth: dynamicTypeSize.isAccessibilitySize ? nil : WS.segmentWidth,
               maxWidth: .infinity,
               minHeight: WS.barHeight)
        .background(WS.surface,
                    in: RoundedRectangle(cornerRadius: WS.segmentRadius,
                                         style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WS.segmentRadius, style: .continuous)
                .strokeBorder(WS.cardBorder, lineWidth: WS.border))
        .clipShape(RoundedRectangle(cornerRadius: WS.segmentRadius,
                                    style: .continuous))
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: selection)
        .accessibilityElement(children: .contain)
    }

    private func segment(_ index: Int) -> some View {
        let selected = selection == index
        return Button {
            guard selection != index else { return }
            HapticManager.selection()
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.16)) { selection = index }
        } label: {
            Text(options[index])
                .wsFont(WS.captionTextSize, .semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(selected ? WS.onInk : WS.ink)
                .padding(.horizontal, WS.rowGap)
                .frame(maxWidth: .infinity)
                .frame(minHeight: WS.barHeight - WS.hairGap * 2)
                .background(selected ? WS.ink : .clear,
                            in: RoundedRectangle(cornerRadius: WS.smallRadius,
                                                 style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - Storage bar

/// 4pt track with an ink fill showing used space.
struct WSStorageBar: View {
    /// 0…1 fraction of used storage.
    let fraction: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(WS.track)
                Capsule()
                    .fill(WS.ink)
                    .frame(width: max(0, min(1, fraction)) * proxy.size.width)
            }
        }
        .frame(height: WS.trackHeight)
        .clipShape(Capsule())
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: fraction)
        .accessibilityHidden(true)
    }
}

// MARK: - Spec card

/// One labeled technical value in the card's spec grid.
struct WSSpec: Identifiable {
    let label: String
    let value: String
    var id: String { label }
}

/// Compact high-contrast technical badge shown next to a card's title
/// (e.g. `DFLASH2` for speculative-drafter bundles).
struct WSSpecBadge: Equatable {
    let code: String
    let systemImage: String?
}

/// Bordered card: header (name + subtitle + trailing control) above a
/// hairline and a divided spec grid. Labels are uppercase 10pt; values are
/// 13pt monospaced tabular and never wrap mid-value.
struct WSSpecCard<Trailing: View>: View {
    let name: String
    let subtitle: String
    var vendor: ModelVendor? = nil
    var badge: WSSpecBadge? = nil
    var specs: [WSSpec]
    /// Tapping the header opens the model's detail sheet; the trailing
    /// control stays its own hit target.
    var onTap: (() -> Void)? = nil
    @ViewBuilder var trailing: Trailing

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            header
            if !specs.isEmpty {
                Rectangle().fill(WS.hairline).frame(height: WS.border)
                specGrid
            }
        }
        .background(WS.surface,
                    in: RoundedRectangle(cornerRadius: WS.cardRadius,
                                         style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous)
                .strokeBorder(WS.cardBorder, lineWidth: WS.border))
        .clipShape(RoundedRectangle(cornerRadius: WS.cardRadius,
                                    style: .continuous))
    }

    @ViewBuilder
    private var header: some View {
        HStack(alignment: .center, spacing: WS.rowGap) {
            if let onTap {
                Button(action: onTap) {
                    headerText
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WSPressStyle())
                .accessibilityLabel(Text(verbatim: badge.map { "\(name), \($0.code), \(subtitle)" } ?? "\(name), \(subtitle)"))
            } else {
                headerText
                Spacer(minLength: WS.rowGap)
            }
            trailing
        }
        .padding(.horizontal, WS.cardPadding)
        .padding(.vertical, WS.cardPaddingV)
    }

    @ViewBuilder
    private var headerText: some View {
        HStack(alignment: .center, spacing: WS.rowGap) {
            if let vendor {
                KVendorThumb(vendor: vendor, size: .tile)
            }
            VStack(alignment: .leading, spacing: WS.hairGap) {
                if let badge {
                    if typeSize.isAccessibilitySize {
                        Text(name)
                            .wsFont(WS.rowTextSize, .semibold)
                            .foregroundStyle(WS.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        badgeView(badge)
                    } else {
                        HStack(alignment: .center, spacing: Space.xs) {
                            Text(name)
                                .wsFont(WS.rowTextSize, .semibold)
                                .foregroundStyle(WS.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            badgeView(badge)
                                .layoutPriority(1)
                        }
                    }
                } else {
                    Text(name)
                        .wsFont(WS.rowTextSize, .semibold)
                        .foregroundStyle(WS.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(subtitle)
                    .wsFont(WS.captionTextSize, .regular)
                    .foregroundStyle(WS.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func badgeView(_ badge: WSSpecBadge) -> some View {
        HStack(spacing: Space.hair) {
            if let systemImage = badge.systemImage {
                Image(systemName: systemImage)
                    .wsFont(WS.specLabelSize, .semibold)
            }
            Text(verbatim: badge.code)
                .wsFont(WS.specLabelSize, .semibold, tracking: WS.capsKerning)
        }
        .foregroundStyle(WS.onInk)
        .padding(.horizontal, Space.xs)
        .padding(.vertical, Space.hair)
        .background(WS.ink, in: Capsule())
        .fixedSize()
    }

    /// Four equal columns with hairline dividers; two columns × two rows at
    /// accessibility text sizes so values never clip.
    @ViewBuilder
    private var specGrid: some View {
        if typeSize.isAccessibilitySize {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                      spacing: WS.rowGap) {
                ForEach(specs) { spec in
                    specCell(spec)
                }
            }
            .padding(.horizontal, WS.cardPadding)
            .padding(.vertical, WS.cardPaddingV)
        } else {
            HStack(spacing: 0) {
                ForEach(Array(specs.enumerated()), id: \.element.id) { index, spec in
                    if index > 0 {
                        Rectangle()
                            .fill(WS.hairline)
                            .frame(width: WS.border)
                    }
                    specCell(spec)
                        .padding(.leading, index == 0 ? WS.cardPadding : WS.rowGap)
                        .padding(.trailing, WS.rowGap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, WS.cardPaddingV)
        }
    }

    private func specCell(_ spec: WSSpec) -> some View {
        VStack(alignment: .leading, spacing: WS.hairGap) {
            Text(loc.t(spec.label).uppercased(with: loc.resolvedLocale))
                .wsFont(WS.specLabelSize, .semibold, tracking: WS.capsKerning)
                .foregroundStyle(WS.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(spec.value)
                .wsFont(WS.monoValueSize, .regular, mono: true)
                .foregroundStyle(WS.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Talk control

/// 220×220 concentric-ring talk button: four thin ink outlines around an
/// 84pt filled ink core with a white waveform glyph. Rings breathe softly
/// and scale with the live input level while listening; Reduce Motion
/// freezes them.
struct WSTalkControl: View {
    /// True while the conversation is running.
    var listening: Bool
    /// Per-frame input level 0…1 (read lock-backed, never publishes).
    var level: () -> Float
    let action: () -> Void
    var accessibilityLabelOn: String = "Stop listening"
    var accessibilityLabelOff: String = "Start listening"

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Ring radii and stroke opacities, outer → inner.
    private static let rings: [(radius: CGFloat, opacity: Double)] = [
        (108, 0.08), (92, 0.14), (76, 0.24), (60, 0.40)
    ]

    var body: some View {
        Button(action: action) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                    paused: !listening || reduceMotion)) { ctx in
                canvas(phase: listening && !reduceMotion
                       ? ctx.date.timeIntervalSinceReferenceDate : 0,
                       level: listening && !reduceMotion ? level() : 0)
            }
            .frame(width: WS.talkSize, height: WS.talkSize)
            .contentShape(Circle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityLabel(Text(loc.t(
            listening ? accessibilityLabelOn : accessibilityLabelOff)))
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private func canvas(phase: Double, level: Float) -> some View {
        ZStack {
            ForEach(Array(Self.rings.enumerated()), id: \.offset) { index, ring in
                let scale = ringScale(index: index, phase: phase, level: level)
                Circle()
                    .stroke(WS.ink.opacity(ring.opacity), lineWidth: 1)
                    .frame(width: ring.radius * 2, height: ring.radius * 2)
                    .scaleEffect(scale)
            }
            Circle()
                .fill(WS.ink)
                .frame(width: WS.talkCore, height: WS.talkCore)
                .scaleEffect(1 + Double(level) * 0.05)
            Image(systemName: "waveform")
                .wsFont(WS.iconGlyphSize, .semibold)
                .foregroundStyle(WS.onInk)
        }
    }

    /// Soft outward breathe plus an input-level pulse that tapers toward the
    /// outermost ring so the shape stays anchored.
    private func ringScale(index: Int, phase: Double, level: Float) -> Double {
        let breathe = 0.03 * sin(phase * 1.6 + Double(index) * 1.1)
        let pulse = Double(level) * 0.18 * (1.0 - Double(index) * 0.16)
        return 1 + breathe + pulse
    }
}

// MARK: - Model spec derivation
//
// PARAMS / QUANT / CONTEXT labels for the Workspace cards, derived from the
// same identifiers the fit pipeline already parses (no new metadata sources).

enum WorkspaceModelSpec {

    /// "3B" / "500M" / nil — largest parameter count found in the id.
    static func paramsLabel(forID id: String) -> String? {
        guard let count = OnDeviceCompatibility.paramCount(repoID: id) else { return nil }
        if count >= 1_000_000_000 {
            let billions = Double(count) / 1_000_000_000
            let text = billions == billions.rounded()
                ? String(Int(billions))
                : String(format: "%.1f", billions)
            return "\(text)B"
        }
        return "\(count / 1_000_000)M"
    }

    /// Full quant label: "Q4_K_M", "8-bit", "FP16"… or nil.
    static func quantLabel(forID id: String, subtitle: String = "") -> String? {
        let text = (id + " " + subtitle).uppercased()
        if let range = text.range(of: #"Q\d_[A-Z0-9_]+"#,
                                  options: .regularExpression) {
            return String(text[range])
        }
        if text.contains("4BIT") || text.contains("4-BIT") || text.contains("Q4") { return "4-bit" }
        if text.contains("8BIT") || text.contains("8-BIT") || text.contains("Q8") { return "8-bit" }
        if text.contains("FP8") { return "FP8" }
        if text.contains("FP16") { return "FP16" }
        return nil
    }

    /// Compact status-bar form: "Q4_K_M" → "Q4", "4-bit" → "Q4".
    static func shortQuant(_ quant: String?) -> String? {
        guard let quant else { return nil }
        if quant.hasPrefix("Q"), quant.count > 2,
           let q = quant.dropFirst(1).first, q.isNumber {
            return "Q\(q)"
        }
        if quant == "4-bit" { return "Q4" }
        if quant == "8-bit" { return "Q8" }
        return quant
    }

    /// "8K" / "32K" / "—" from a context-window token count.
    static func contextLabel(_ tokens: Int?) -> String {
        guard let tokens, tokens > 0 else { return "—" }
        if tokens >= 1024 { return "\(tokens / 1024)K" }
        return "\(tokens)"
    }

    /// "PARAMS / QUANT / SIZE / CONTEXT" cells for a downloadable model.
    @MainActor
    static func cells(model: DownloadableModel) -> [WSSpec] {
        [
            WSSpec(label: "PARAMS",
                   value: paramsLabel(forID: model.sourceRepoID.isEmpty
                       ? model.id : model.sourceRepoID) ?? "—"),
            WSSpec(label: "QUANT",
                   value: quantLabel(forID: model.sourceRepoID.isEmpty
                       ? model.id : model.sourceRepoID,
                                     subtitle: [
                                         model.displayName,
                                         model.subtitle,
                                         (model.downloader?.fileAllowlist ?? []).joined(separator: " "),
                                     ].joined(separator: " ")) ?? "—"),
            WSSpec(label: "SIZE", value: model.sizeLabel),
            WSSpec(label: "CONTEXT", value: contextLabel(model.contextWindowTokens)),
        ]
    }
}

// MARK: - Previews

#Preview("Workspace components · Light") {
    VStack(spacing: WS.sectionGap) {
        WSModelStatusBar(name: "Nanbeige 4.3", spec: "3B · Q4", state: "Ready") {}
        HStack(spacing: WS.rowGap) {
            WSIconButton(systemName: "magnifyingglass",
                         accessibilityLabel: "Search") {}
            WSIconButton(systemName: "plus",
                         accessibilityLabel: "Import") {}
        }
        WSSegmented(options: ["Installed", "Catalog"], selection: .constant(0))
        WSSectionLabel("Storage")
        WSStorageBar(fraction: 0.24)
        WSInsetList(rows: [
            WSInsetRow(title: "Voice", value: "Martha · American") {},
            WSInsetRow(title: "Speech engine", value: "Kokoro 82M") {},
            WSInsetRow(title: "Listening", value: "Whisper Base") {},
        ])
        WSSpecCard(name: "Nanbeige 4.3", subtitle: "Chat · in use",
                   specs: [WSSpec(label: "PARAMS", value: "3B"),
                           WSSpec(label: "QUANT", value: "Q4_K_M"),
                           WSSpec(label: "SIZE", value: "2.1 GB"),
                           WSSpec(label: "CONTEXT", value: "8K")],
                   trailing: {
            Text("Loaded")
                .wsFont(WS.captionTextSize, .semibold)
                .foregroundStyle(WS.ink)
                .padding(.horizontal, WS.cardPadding)
                .frame(minHeight: WS.miniButtonHeight)
                .background(WS.surface,
                            in: RoundedRectangle(cornerRadius: WS.smallRadius,
                                                 style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: WS.smallRadius,
                                          style: .continuous)
                    .strokeBorder(WS.cardBorder, lineWidth: WS.border))
        })
        HStack(spacing: WS.rowGap) {
            WSSecondaryButton(title: "Preview", systemImage: "play.fill") {}
            WSPrimaryButton(title: "Start Session") {}
        }
        WSTalkControl(listening: false, level: { 0.3 }, action: {})
    }
    .padding(WS.screenPadding)
    .background(WS.bg)
    .preferredColorScheme(.light)
}

#Preview("Workspace components · Dark") {
    VStack(spacing: WS.sectionGap) {
        WSModelStatusBar(name: "Nanbeige 4.3", spec: "3B · Q4", state: "Loading 62%") {}
        WSSegmented(options: ["Installed", "Catalog"], selection: .constant(1))
        WSSectionLabel("Storage")
        WSStorageBar(fraction: 0.24)
        WSInsetList(rows: [
            WSInsetRow(title: "Voice", value: "Martha · American") {},
            WSInsetRow(title: "Speech engine", value: "Kokoro 82M") {},
        ])
        WSSpecCard(name: "SmolVLM 2", subtitle: "Lens · in use",
                   specs: [WSSpec(label: "PARAMS", value: "500M"),
                           WSSpec(label: "QUANT", value: "Q8_0"),
                           WSSpec(label: "SIZE", value: "0.6 GB"),
                           WSSpec(label: "CONTEXT", value: "4K")],
                   trailing: {
            Text("Load")
                .wsFont(WS.captionTextSize, .semibold)
                .foregroundStyle(WS.ink)
                .padding(.horizontal, WS.cardPadding)
                .frame(minHeight: WS.miniButtonHeight)
                .background(WS.surface,
                            in: RoundedRectangle(cornerRadius: WS.smallRadius,
                                                 style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: WS.smallRadius,
                                          style: .continuous)
                    .strokeBorder(WS.cardBorder, lineWidth: WS.border))
        })
        WSPrimaryButton(title: "Start Session") {}
        WSTalkControl(listening: true, level: { 0.5 }, action: {})
    }
    .padding(WS.screenPadding)
    .background(WS.bg)
    .preferredColorScheme(.dark)
}
