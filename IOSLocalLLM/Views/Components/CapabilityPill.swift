import SwiftUI

// MARK: - KCapabilityPill
//
// Small capsule rendered next to a model name on catalog rows.
// Consumes the universal `ModelCapability` semantic colors but
// wraps them in a Liquid Glass surface (translucent fill + hairline
// border) so they read as part of the Kodu visual system rather
// than flat-bright chips.
//
// Usage:
//   KCapabilityPill(.vision)
//   KCapabilityPill(.thinking, size: .compact)

struct KCapabilityPill: View {
    @ObservedObject private var localization = LocalizationService.shared

    enum Size { case standard, compact }

    let capability: ModelCapability
    var size: Size = .standard

    @Environment(\.koduTheme) private var T

    var body: some View {
        HStack(spacing: glyphSpacing) {
            Image(systemName: capability.symbol)
                .font(.system(size: glyphSize, weight: .bold))
            Text(localization.t(capability.label).uppercased(with: localization.resolvedLocale))
                .font(T.mono(textSize, .semibold))
                .tracking(TextScale.capsTracking)
        }
        .foregroundColor(capability.tint)
        .padding(.horizontal, hPad)
        .padding(.vertical, vPad)
        .background(
            Capsule().fill(capability.tint.opacity(T.isDark ? 0.16 : 0.12))
        )
        .overlay(
            Capsule().stroke(capability.tint.opacity(T.isDark ? 0.40 : 0.28),
                             lineWidth: 0.5)
        )
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Size knobs

    private var glyphSize: CGFloat { size == .standard ? 9.5 : 8 }
    private var textSize: CGFloat  { size == .standard ? 9.5 : 8.5 }
    private var glyphSpacing: CGFloat { size == .standard ? 4 : 3 }
    private var hPad: CGFloat      { size == .standard ? 8 : 6 }
    private var vPad: CGFloat      { size == .standard ? 3.5 : 2.5 }
}

// MARK: - KCapabilityPillRow
//
// Wrapping row for a list of capabilities. Sorts them into the visual
// order matching the design: status markers first (recommended → best
// → new), capability markers next, then the gated lock last.

struct KCapabilityPillRow: View {
    let capabilities: [ModelCapability]
    var size: KCapabilityPill.Size = .standard

    var body: some View {
        let sorted = sortForDisplay(capabilities)
        if sorted.isEmpty {
            EmptyView()
        } else {
            KFlowLayout(horizontalSpacing: 6, verticalSpacing: 5) {
                ForEach(sorted, id: \.rawValue) { cap in
                    KCapabilityPill(capability: cap, size: size)
                }
            }
        }
    }

    private func sortForDisplay(_ caps: [ModelCapability]) -> [ModelCapability] {
        let order: [ModelCapability] = [.recommended, .best, .newRelease,
                                        .vision, .thinking, .tools, .coder,
                                        .fast, .multilingual, .gated]
        let seen = Set(caps)
        return order.filter { seen.contains($0) }
    }
}

// MARK: - ModelBrandIcon
//
// Bare vector brand mark for compact surfaces (the top-bar Liquid Glass model
// pill, composer model button, and inline headers). Uses bundled MIT-licensed
// SVGs for recognized model families, SF Symbols for Apple, and a clean
// gradient monogram badge as a fallback.

struct ModelBrandIcon: View {
    static let compactSize: CGFloat = 15

    let vendor: ModelVendor
    var size: CGFloat = Size.glyph

    @Environment(\.koduTheme) private var T

    var body: some View {
        Group {
            if let assetName = vendor.logoAssetName {
                Image(assetName)
                    .renderingMode(vendor.isTemplateLogo ? .template : .original)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(T.ink)
            } else if let symbol = vendor.systemSymbol {
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(T.ink)
            } else {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [vendor.gradient.0, vendor.gradient.1],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(vendor.monogram)
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Interactive Liquid Glass capsule surface for the navigation bar model
/// picker pill. Mirrors iOS 26+ native toolbar glass (`regular.interactive()`)
/// and degrades cleanly to regular material on iOS 18–25 or an elevated
/// hairline-bordered capsule under Reduce Transparency / Increased Contrast.
struct ModelPickerGlassCapsuleModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.koduTheme) private var T

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content
                .background(
                    T.isDark ? T.surface : Color(uiColor: .secondarySystemBackground),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        contrast == .increased ? T.rule2 : T.rule,
                        lineWidth: AppStroke.regular
                    )
                )
        } else if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        Color.primary.opacity(T.isDark ? 0.16 : 0.10),
                        lineWidth: AppStroke.hairline
                    )
                )
                .shadow(color: Color.black.opacity(T.isDark ? 0.24 : 0.08), radius: 8, y: 2)
        }
    }
}

/// Top-bar Liquid Glass model selector pill: `[Brand logo]  [Model name]  ⌄`
struct ModelPickerGlassPill: View {
    let vendor: ModelVendor
    let title: String

    @Environment(\.koduTheme) private var T

    var body: some View {
        HStack(spacing: Space.xs) {
            ModelBrandIcon(vendor: vendor, size: Size.glyph)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(T.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(T.ink2)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
        .frame(minHeight: Size.control)
        .modifier(ModelPickerGlassCapsuleModifier())
        .contentShape(Capsule())
    }
}

// MARK: - KVendorThumb
//
// Rounded-square thumbnail tile that identifies the model family/publisher.
// Renders the bundled brand SVG on a clean adaptive plate for color marks,
// white template/SF marks on the brand gradient, or a monogram fallback.
//
// Sizes:
//   • `.tile` — 28pt, used in compact list cards
//   • `.row`  — 38pt, used in catalog list rows
//   • `.card` — 48pt, used in picker & onboarding cards
//   • `.hero` — 64pt, used in model-detail headers

struct KVendorThumb: View {

    enum Size { case tile, row, card, hero
        var px: CGFloat {
            switch self {
            case .tile: return 28
            case .row:  return 38
            case .card: return 48
            case .hero: return 64
            }
        }
    }

    let vendor: ModelVendor
    var size: Size = .row

    @Environment(\.koduTheme) private var T

    private var usesColorPlate: Bool {
        vendor.logoAssetName != nil && !vendor.isTemplateLogo
    }

    var body: some View {
        ZStack {
            if usesColorPlate {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(T.isDark ? Color.white.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground))
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(vendor.gradient.0.opacity(T.isDark ? 0.14 : 0.08))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [vendor.gradient.0, vendor.gradient.1],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }

            if let assetName = vendor.logoAssetName {
                Image(assetName)
                    .renderingMode(vendor.isTemplateLogo ? .template : .original)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.white)
                    .frame(width: logoSize, height: logoSize)
            } else if let symbol = vendor.systemSymbol {
                Image(systemName: symbol)
                    .font(.system(size: glyphSize, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                Text(vendor.monogram)
                    .font(.system(size: monogramSize,
                                  weight: .heavy,
                                  design: vendor == .ggmlOrg ? .monospaced : .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, Space.xxs)
            }
        }
        .frame(width: size.px, height: size.px)
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(
                    usesColorPlate
                        ? T.rule
                        : Color.white.opacity(T.isDark ? 0.10 : 0.20),
                    lineWidth: AppStroke.hairline
                )
        )
        .accessibilityHidden(true)
    }

    // MARK: - Size knobs

    private var cornerRadius: CGFloat { size.px * 0.24 }
    private var logoSize: CGFloat     { size.px * 0.62 }
    private var glyphSize: CGFloat    { size.px * 0.50 }
    private var monogramSize: CGFloat {
        // IBM/DS and other multi-glyph monograms need a smaller body
        // size to fit, while single letters can fill the tile.
        let multiChar = vendor.monogram.count > 1
        return size.px * (multiChar ? 0.36 : 0.55)
    }
}

// MARK: - Preview (debug only)

#if DEBUG
private struct CapabilityPillPreview: View {
    var body: some View {
        VStack(spacing: Space.m) {
            KCapabilityPillRow(capabilities: [.recommended, .best, .newRelease,
                                              .vision, .thinking, .gated])
            HStack(spacing: Space.s) {
                KVendorThumb(vendor: .qwen, size: .row)
                KVendorThumb(vendor: .deepseek, size: .row)
                KVendorThumb(vendor: .google, size: .row)
                KVendorThumb(vendor: .meta, size: .row)
                KVendorThumb(vendor: .mistral, size: .row)
                KVendorThumb(vendor: .microsoft, size: .row)
                KVendorThumb(vendor: .apple, size: .row)
                KVendorThumb(vendor: .liquid, size: .row)
            }
            HStack(spacing: Space.s) {
                KVendorThumb(vendor: .qwen, size: .card)
                KVendorThumb(vendor: .deepseek, size: .card)
                KVendorThumb(vendor: .google, size: .hero)
            }
        }
        .padding()
        .background(KoduTheme.dark.bg)
        .koduTheme(.dark)
    }
}

#Preview {
    CapabilityPillPreview()
}
#endif
