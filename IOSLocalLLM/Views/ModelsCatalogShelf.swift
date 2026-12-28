import SwiftUI

/// Newest models as cards that scroll sideways, above the catalog lists.
struct ModelsShelf<Item: Identifiable, Card: View>: View {
    let title: String
    let items: [Item]
    @ViewBuilder let card: (Item) -> Card

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: WS.cardSpacing) {
            WSSectionLabel(title)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: Space.s) {
                    ForEach(items) { item in
                        card(item)
                            .containerRelativeFrame(.horizontal) { width, _ in min(width * 0.76, 320) }
                            .frame(maxHeight: .infinity)
                            .scrollTransition(.interactive, axis: .horizontal) { [reduceMotion] content, phase in
                                content
                                    .scaleEffect(reduceMotion || phase.isIdentity ? 1 : 0.95)
                                    .opacity(reduceMotion || phase.isIdentity ? 1 : 0.7)
                            }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .accessibilityIdentifier("models.new")
        }
    }
}

/// One card on the shelf: who made it, what it's good at, and when it came out.
/// The whole card opens the details; the trailing control is its own target.
struct ModelShelfCard<Trailing: View>: View {
    let name: String
    let traits: String
    let footer: String
    let vendor: ModelVendor
    let identifier: String
    let action: () -> Void
    @ViewBuilder let trailing: Trailing

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                KVendorThumb(vendor: vendor, size: .card)
                    .padding(.bottom, Space.xs)
                Text(name)
                    .font(.headline)
                    .foregroundStyle(WS.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if !traits.isEmpty {
                    Text(traits)
                        .font(.subheadline)
                        .foregroundStyle(WS.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: Space.xs)
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(WS.secondary)
                    .multilineTextAlignment(.leading)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(WS.surface, in: RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous)
                    .strokeBorder(WS.cardBorder, lineWidth: WS.border))
            .contentShape(RoundedRectangle(cornerRadius: WS.cardRadius, style: .continuous))
        }
        .buttonStyle(WSPressStyle())
        .accessibilityLabel([name, traits, footer].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier(identifier)
        .overlay(alignment: .topTrailing) {
            trailing.padding(Space.m)
        }
    }
}

/// A row that unfolds the rows after it: "3 more versions", "Earlier models".
struct ModelsDisclosureRow: View {
    let title: String
    var leadingInset: CGFloat = 0
    let isExpanded: Bool
    var showsDFlash2Badge: Bool = false
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                Text(title)
                    .font(.subheadline)
                if showsDFlash2Badge {
                    KDFlash2Pill()
                }
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
            }
            .foregroundStyle(WS.secondary)
            .padding(.leading, leadingInset)
            .padding(.horizontal, Space.m)
            .frame(minHeight: Size.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(WSPressStyle())
        .accessibilityValue(LocalizationService.shared.t(isExpanded ? "Expanded" : "Collapsed"))
        .accessibilityIdentifier(identifier)
    }
}

/// A menu that shows the current choice, for the catalog's filter and sort.
struct ModelsChoiceMenu<Value: Hashable>: View {
    let label: String
    let symbol: String
    let identifier: String
    @Binding var selection: Value
    let options: [(value: Value, title: String, symbol: String)]

    var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.value) { option in
                    Label(option.title, systemImage: option.symbol).tag(option.value)
                }
            }
        } label: {
            HStack(spacing: Space.xs) {
                Image(systemName: symbol)
                    .accessibilityHidden(true)
                Text(options.first { $0.value == selection }?.title ?? "")
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(WS.ink)
            .padding(.horizontal, Space.m)
            .frame(minHeight: Size.control)
            .background(WS.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(WS.cardBorder, lineWidth: WS.border))
            .contentShape(Capsule())
        }
        .accessibilityLabel(label)
        .accessibilityValue(options.first { $0.value == selection }?.title ?? "")
        .accessibilityIdentifier(identifier)
    }
}
