import SwiftUI
import Charts

// MARK: - AnswerComponentCards
//
// Native SwiftUI renderers for the components a model can place in its
// answer (see Utilities/AnswerComponents.swift). Every card speaks the app's
// design language: KoduTheme tokens only, glass surfaces, the chip
// construction (faint tinted fill + 0.5pt hairline border), semantic
// good/warn/bad reserved for their states, ink for content. Nothing here
// runs, fetches, or lays out by model instruction — a card only shows what
// the parsed component carries.

struct AnswerComponentCardsView: View {
    let components: [AnswerComponent]
    /// A tapped choice, an option's action, or a sent form arrives as the
    /// person's next message, word for word. nil in surfaces without a send
    /// channel — interactive cards then render read-only.
    var onSendFromUser: ((String) -> Void)? = nil
    /// Checklist ticks persist per message + block on this iPhone.
    var checklistStorageKey: (messageID: String, blockIndex: Int)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            ForEach(Array(components.enumerated()), id: \.offset) { index, component in
                AnswerComponentCardView(
                    component: component,
                    onSendFromUser: onSendFromUser,
                    checklistStorageKey: checklistStorageKey.map {
                        AnswerComponentCardView.ChecklistKey(messageID: $0.messageID, blockIndex: $0.blockIndex + index)
                    }
                )
            }
        }
    }
}

// MARK: - One card

struct AnswerComponentCardView: View {
    struct ChecklistKey: Equatable {
        let messageID: String
        let blockIndex: Int
    }

    let component: AnswerComponent
    var onSendFromUser: ((String) -> Void)? = nil
    var checklistStorageKey: ChecklistKey? = nil

    @Environment(\.koduTheme) private var T

    var body: some View {
        card
            .padding(Space.s)
            .background(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(T.surface2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .stroke(T.glassBorder, lineWidth: 0.5)
            )
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var card: some View {
        switch component {
        case .table(let title, let columns, let rows):
            ComponentTable(title: title, columns: columns, rows: rows)
        case .chart(let chart):
            ComponentChart(chart: chart)
        case .facts(let title, let rows):
            ComponentKeyValueList(title: title, rows: rows.map { ($0.label, $0.value) }, glyph: "list.bullet.rectangle")
        case .steps(let title, let items):
            ComponentSteps(title: title, items: items)
        case .stats(let items):
            ComponentStats(items: items)
        case .meter(let label, let value, let note):
            ComponentMeter(label: label, value: value, note: note)
        case .timeline(let title, let items):
            ComponentTimeline(title: title, items: items)
        case .checklist(let title, let items):
            ComponentChecklist(
                title: title, items: items,
                storageKey: checklistStorageKey ?? ChecklistKey(messageID: "adhoc", blockIndex: 0),
                isPersisted: checklistStorageKey != nil
            )
        case .choices(let title, let options):
            ComponentChoices(title: title, options: options, onSend: onSendFromUser)
        case .options(let title, let items):
            ComponentOptions(title: title, items: items, onSend: onSendFromUser)
        case .form(let title, let fields, let submit):
            ComponentForm(title: title, fields: fields, submit: submit, onSend: onSendFromUser)
        case .note(let text, let warning):
            ComponentNote(text: text, warning: warning)
        case .diagram(let diagram):
            AnswerDiagramView(diagram: diagram)
        case .compare(let title, let left, let right):
            ComponentCompare(title: title, left: left, right: right)
        }
    }
}

// MARK: - Table

private struct ComponentTable: View {
    let title: String?
    let columns: [String]
    let rows: [[String]]

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let needsScroll = columns.count > 3
            Group {
                if needsScroll {
                    ScrollView(.horizontal, showsIndicators: false) {
                        tableBody
                            .frame(minWidth: CGFloat(columns.count) * 108, alignment: .leading)
                    }
                } else {
                    tableBody
                }
            }
        }
    }

    private var tableBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: Space.s) {
                ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                    Text(column)
                        .font(T.sans(11, .semibold))
                        .textCase(.uppercase)
                        .tracking(TextScale.capsTracking)
                        .foregroundColor(T.ink3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, Space.xxs)
            Rectangle().fill(T.rule).frame(height: 1)
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                HStack(alignment: .top, spacing: Space.s) {
                    ForEach(Array(row.enumerated()), id: \.offset) { columnIndex, cell in
                        Text(cell)
                            .font(T.sans(13, rowIndex.isMultiple(of: 2) ? .regular : .medium))
                            .foregroundColor(columnIndex == 0 ? T.ink : T.ink2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, Space.xxs)
                if rowIndex < rows.count - 1 {
                    Rectangle().fill(T.rule.opacity(0.6)).frame(height: 0.5)
                }
            }
        }
    }
}

// MARK: - Chart (Swift Charts)

private struct ComponentChart: View {
    let chart: AnswerComponent.Chart

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title = chart.title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Chart(Array(chart.points.enumerated()), id: \.offset) { _, point in
                switch chart.kind {
                case .bar:
                    BarMark(
                        x: .value("Point", point.label),
                        y: .value("Value", point.value)
                    )
                    .foregroundStyle(T.accent.gradient)
                case .line:
                    LineMark(
                        x: .value("Point", point.label),
                        y: .value("Value", point.value)
                    )
                    .foregroundStyle(T.accent)
                    .interpolationMethod(.catmullRom)
                    LineMark(
                        x: .value("Point", point.label),
                        y: .value("Value", point.value)
                    )
                    .foregroundStyle(T.accent.opacity(0.22))
                    .interpolationMethod(.catmullRom)
                    .symbol(Circle().strokeBorder(style: StrokeStyle(lineWidth: 1)))
                    .accessibilityHidden(true)   // decorative twin of the line above
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine().foregroundStyle(T.rule.opacity(0.5))
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(Self.figure(v))
                                .font(T.mono(9))
                                .foregroundStyle(T.ink3)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks { value in
                    AxisValueLabel(collisionResolution: .truncate) {
                        if let s = value.as(String.self) {
                            Text(s)
                                .font(T.mono(9))
                                .foregroundStyle(T.ink3)
                        }
                    }
                }
            }
            .frame(height: chart.points.count > 8 ? 200 : 160)
            if let unit = chart.unit, !unit.isEmpty {
                Text(unit)
                    .font(T.sans(10.5))
                    .foregroundColor(T.ink3)
            }
        }
    }

    static func figure(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e12 ? String(Int(value)) : String(value)
    }
}

// MARK: - Facts (label/value rows)

private struct ComponentKeyValueList: View {
    let title: String?
    let rows: [(String, String)]
    let glyph: String

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Image(systemName: glyph)
                            .font(.system(.caption2))
                            .foregroundStyle(T.accent)
                            .accessibilityHidden(true)
                        Text(row.0)
                            .font(T.sans(13, .medium))
                            .foregroundColor(T.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Space.xs)
                        Text(row.1)
                            .font(T.sans(13))
                            .foregroundColor(T.ink2)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, Space.xxs)
                    if index < rows.count - 1 {
                        Rectangle().fill(T.rule.opacity(0.6)).frame(height: 0.5)
                    }
                }
            }
        }
    }
}

// MARK: - Steps

private struct ComponentSteps: View {
    let title: String?
    let items: [String]

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .top, spacing: Space.s) {
                    Text("\(index + 1)")
                        .font(T.mono(11, .semibold))
                        .foregroundColor(T.accent)
                        .frame(width: Size.tile * 0.78, height: Size.tile * 0.78)
                        .background(Circle().fill(T.accentSoft))
                        .accessibilityHidden(true)
                    Text(item)
                        .font(T.sans(13.5))
                        .foregroundColor(T.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, Space.hair)
            }
        }
    }
}

// MARK: - Stats

private struct ComponentStats: View {
    let items: [AnswerComponent.Stat]

    @Environment(\.koduTheme) private var T

    var body: some View {
        // Two per row on a phone; one long row never fits.
        let columns = items.count == 3 ? [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())] : [GridItem(.flexible()), GridItem(.flexible())]
        LazyVGrid(columns: columns, alignment: .leading, spacing: Space.xs) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: Space.hair) {
                    Text(item.value)
                        .font(T.display(17, .semibold))
                        .foregroundColor(T.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(item.label)
                        .font(T.sans(11, .medium))
                        .foregroundColor(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let note = item.note, !note.isEmpty {
                        Text(note)
                            .font(T.sans(10))
                            .foregroundColor(T.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(Space.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                        .fill(T.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                        .stroke(T.rule.opacity(0.7), lineWidth: 0.5)
                )
            }
        }
    }
}

// MARK: - Meter

private struct ComponentMeter: View {
    let label: String
    let value: Double
    let note: String?

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(T.sans(13, .medium))
                    .foregroundColor(T.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.xs)
                Text("\(Int((value * 100).rounded()))%")
                    .font(T.mono(12, .semibold))
                    .foregroundColor(T.accent)
            }
            ProgressView(value: value)
                .tint(T.accent)
            if let note, !note.isEmpty {
                Text(note)
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Timeline

private struct ComponentTimeline: View {
    let title: String?
    let items: [AnswerComponent.Moment]

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .top, spacing: Space.s) {
                        VStack(spacing: 0) {
                            Circle()
                                .fill(T.accent)
                                .frame(width: 7, height: 7)
                                .padding(.top, Space.xxs)
                            if index < items.count - 1 {
                                Rectangle()
                                    .fill(T.rule)
                                    .frame(width: 1)
                                    .frame(maxHeight: .infinity)
                            }
                        }
                        .frame(width: 9)
                        VStack(alignment: .leading, spacing: Space.hair) {
                            Text(item.when)
                                .font(T.mono(10, .semibold))
                                .foregroundColor(T.ink3)
                            Text(item.what)
                                .font(T.sans(13.5))
                                .foregroundColor(T.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            if let note = item.note, !note.isEmpty {
                                Text(note)
                                    .font(T.sans(11.5))
                                    .foregroundColor(T.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.bottom, index < items.count - 1 ? Space.s : 0)
                        Spacer(minLength: 0)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Checklist

private struct ComponentChecklist: View {
    let title: String?
    let items: [String]
    let storageKey: AnswerComponentCardView.ChecklistKey
    let isPersisted: Bool

    @Environment(\.koduTheme) private var T
    @State private var checked: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                Button {
                    let next = checked.contains(index) ? checked.subtracting([index]) : checked.union([index])
                    checked = next
                    if isPersisted {
                        AnswerComponent.setChecked(checked, messageID: storageKey.messageID, blockIndex: storageKey.blockIndex)
                    }
                    HapticManager.impact(.light)
                } label: {
                    HStack(alignment: .top, spacing: Space.s) {
                        Image(systemName: checked.contains(index) ? "checkmark.circle.fill" : "circle")
                            .font(.system(.body, weight: .medium))
                            .foregroundStyle(checked.contains(index) ? T.good : T.ink3)
                            .accessibilityHidden(true)
                        Text(item)
                            .font(T.sans(13.5))
                            .foregroundColor(checked.contains(index) ? T.ink3 : T.ink)
                            .strikethrough(checked.contains(index), color: T.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: Size.control)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item)
                .accessibilityAddTraits(checked.contains(index) ? [.isSelected] : [])
            }
        }
        .onAppear {
            if isPersisted {
                checked = AnswerComponent.checkedIndices(
                    messageID: storageKey.messageID,
                    blockIndex: storageKey.blockIndex
                ).intersection(Set(items.indices))
            }
        }
    }
}

// MARK: - Choices (tap → sent as the next message)

private struct ComponentChoices: View {
    let title: String?
    let options: [String]
    let onSend: ((String) -> Void)?

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: Space.xxs) {
                ForEach(options, id: \.self) { option in
                    Button {
                        HapticManager.messageSent()
                        onSend?(option)
                    } label: {
                        HStack(spacing: Space.s) {
                            Text(option)
                                .font(T.sans(13.5, .medium))
                                .foregroundColor(T.ink)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up")
                                .font(.system(.caption2, weight: .semibold))
                                .foregroundStyle(T.ink3)
                        }
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.s)
                        .frame(minHeight: Size.control)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .fill(T.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .stroke(T.rule.opacity(0.8), lineWidth: 0.5)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(onSend == nil)
                    .opacity(onSend == nil ? 0.6 : 1)
                }
            }
        }
    }
}

// MARK: - Options (cards with action buttons)

private struct ComponentOptions: View {
    let title: String?
    let items: [AnswerComponent.Option]
    let onSend: ((String) -> Void)?

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: Space.xs) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(item.title)
                            .font(T.sans(14, .semibold))
                            .foregroundColor(T.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = item.detail, !detail.isEmpty {
                            Text(detail)
                                .font(T.sans(12.5))
                                .foregroundColor(T.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !item.facts.isEmpty {
                            VStack(spacing: Space.hair) {
                                ForEach(Array(item.facts.enumerated()), id: \.offset) { _, fact in
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(fact.label)
                                            .font(T.sans(11.5, .medium))
                                            .foregroundColor(T.ink3)
                                        Spacer(minLength: Space.xs)
                                        Text(fact.value)
                                            .font(T.sans(11.5))
                                            .foregroundColor(T.ink2)
                                    }
                                }
                            }
                        }
                        Button {
                            HapticManager.messageSent()
                            onSend?(item.action ?? item.title)
                        } label: {
                            Text(item.action ?? item.title)
                                .font(T.sans(12.5, .semibold))
                                .foregroundColor(T.ink)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: Size.control)
                                .background(
                                    Capsule().fill(T.accent.opacity(T.isDark ? 0.18 : 0.10))
                                )
                                .overlay(
                                    Capsule().stroke(T.accent.opacity(0.25), lineWidth: 0.5)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(onSend == nil)
                        .opacity(onSend == nil ? 0.6 : 1)
                    }
                    .padding(Space.s)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .fill(T.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .stroke(T.rule.opacity(0.8), lineWidth: 0.5)
                    )
                }
            }
        }
    }
}

// MARK: - Form (answers return as one message)

private struct ComponentForm: View {
    let title: String?
    let fields: [AnswerComponent.Field]
    let submit: String?
    let onSend: ((String) -> Void)?

    @Environment(\.koduTheme) private var T
    @State private var textValues: [String] = []
    @State private var numberValues: [Double?] = []
    @State private var choiceValues: [String?] = []
    @State private var toggleValues: [Bool] = []
    @State private var dateValues: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(fields.enumerated()), id: \.offset) { index, field in
                fieldRow(index, field)
            }
            Button {
                HapticManager.messageSent()
                onSend?(composedAnswer)
            } label: {
                Text(submitLabel)
                    .font(T.sans(13.5, .semibold))
                    .foregroundColor(T.ink)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: Size.control)
                    .background(
                        Capsule().fill(T.accent.opacity(T.isDark ? 0.18 : 0.10))
                    )
                    .overlay(Capsule().stroke(T.accent.opacity(0.25), lineWidth: 0.5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onSend == nil)
            .opacity(onSend == nil ? 0.6 : 1)
        }
        .onAppear { seed() }
    }

    private var submitLabel: String { submit ?? "Send" }

    private func seed() {
        guard textValues.count != fields.count else { return }
        textValues = fields.map { _ in "" }
        numberValues = fields.map { $0.number }
        choiceValues = fields.map { _ in nil }
        toggleValues = fields.map { _ in false }
        dateValues = fields.map { _ in "" }
    }

    @ViewBuilder
    private func fieldRow(_ index: Int, _ field: AnswerComponent.Field) -> some View {
        VStack(alignment: .leading, spacing: Space.hair) {
            Text(field.label)
                .font(T.sans(12.5, .medium))
                .foregroundColor(T.ink2)
            switch field.kind {
            case .text:
                TextField(field.placeholder ?? "", text: binding(index))
                    .accessibilityLabel(field.label)
                    .font(T.sans(13.5))
                    .foregroundColor(T.ink)
                    .padding(.horizontal, Space.s)
                    .frame(minHeight: Size.control)
                    .background(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).fill(T.surface))
                    .overlay(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).stroke(T.rule.opacity(0.8), lineWidth: 0.5))
            case .number:
                HStack(spacing: Space.xs) {
                    stepperButton("minus", index, -1 * (field.step ?? 1))
                    Text(Self.figure(numberValues.indices.contains(index) ? numberValues[index] ?? field.number ?? 0 : 0))
                        .font(T.mono(13, .semibold))
                        .foregroundColor(T.ink)
                        .frame(maxWidth: .infinity)
                    stepperButton("plus", index, field.step ?? 1)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(field.label)
                .accessibilityValue(Self.figure(numberValues.indices.contains(index) ? numberValues[index] ?? field.number ?? 0 : 0))
                .accessibilityAdjustableAction { direction in
                    let step = field.step ?? 1
                    switch direction {
                    case .increment: adjust(index, step)
                    case .decrement: adjust(index, -step)
                    @unknown default: break
                    }
                }
            case .choice:
                KFlowLayout(horizontalSpacing: Space.xxs, verticalSpacing: Space.xxs) {
                    ForEach(field.options, id: \.self) { option in
                        let isSelected = choiceValues.indices.contains(index) && choiceValues[index] == option
                        Button {
                            if choiceValues.indices.contains(index) {
                                choiceValues[index] = choiceValues[index] == option ? nil : option
                            }
                            HapticManager.impact(.light)
                        } label: {
                            Text(option)
                                .font(T.sans(12, .medium))
                                .foregroundColor(isSelected ? (T.isDark ? Color.black : Color.white) : T.ink)
                                .padding(.horizontal, Space.s)
                                .padding(.vertical, Space.xs)
                                .background(
                                    Capsule().fill(isSelected
                                        ? AnyShapeStyle(T.accent)
                                        : AnyShapeStyle(T.surface))
                                )
                                .overlay(Capsule().stroke(T.rule.opacity(0.8), lineWidth: 0.5))
                                .frame(minHeight: Size.control)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            case .toggle:
                KToggle(isOn: Binding(
                    get: { toggleValues.indices.contains(index) && toggleValues[index] },
                    set: {
                        if toggleValues.indices.contains(index) { toggleValues[index] = $0 }
                    }
                ))
                .accessibilityLabel(field.label)
            case .date:
                DatePicker(field.label, selection: Binding(
                    get: {
                        dateValues.indices.contains(index)
                            ? AnswerDate.parse(dateValues[index]) ?? Date()
                            : Date()
                    },
                    set: {
                        if dateValues.indices.contains(index) {
                            dateValues[index] = AnswerDate.format($0)
                        }
                    }
                ))
                .labelsHidden()
                .datePickerStyle(.compact)
                .environment(\.locale, .current)
            }
        }
    }

    private func binding(_ index: Int) -> Binding<String> {
        Binding(
            get: { textValues.indices.contains(index) ? textValues[index] : "" },
            set: {
                if textValues.indices.contains(index) { textValues[index] = $0 }
            }
        )
    }

    private func adjust(_ index: Int, _ delta: Double) {
        guard numberValues.indices.contains(index) else { return }
        var next = (numberValues[index] ?? 0) + delta
        if let low = fieldBounds(index).min { next = max(low, next) }
        if let high = fieldBounds(index).max { next = min(high, next) }
        numberValues[index] = next
    }

    private func stepperButton(_ glyph: String, _ index: Int, _ delta: Double) -> some View {
        Button {
            adjust(index, delta)
            HapticManager.impact(.light)
        } label: {
            Image(systemName: glyph)
                .font(.system(.caption, weight: .semibold))
                .foregroundColor(T.ink2)
                .frame(width: Size.tile, height: Size.tile)
                .background(Circle().fill(T.surface))
                .overlay(Circle().stroke(T.rule.opacity(0.8), lineWidth: 0.5))
                .frame(width: Size.control, height: Size.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fieldBounds(_ index: Int) -> (min: Double?, max: Double?) {
        guard fields.indices.contains(index) else { return (nil, nil) }
        return (fields[index].minimum, fields[index].maximum)
    }

    /// One "label: answer" line per field, as the model expects. Empty
    /// optional text fields are left out entirely.
    private var composedAnswer: String {
        var lines: [String] = []
        for (index, field) in fields.enumerated() {
            let value: String?
            switch field.kind {
            case .text:
                let raw = textValues.indices.contains(index) ? textValues[index] : ""
                value = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && field.optional ? nil : raw
            case .number:
                value = Self.figure(numberValues.indices.contains(index) ? numberValues[index] ?? field.number ?? 0 : 0)
            case .choice:
                value = choiceValues.indices.contains(index) ? choiceValues[index] : nil
            case .toggle:
                value = (toggleValues.indices.contains(index) && toggleValues[index]) ? "yes" : "no"
            case .date:
                let raw = dateValues.indices.contains(index) ? dateValues[index] : ""
                value = raw.isEmpty ? Self.formattedNow() : raw
            }
            if let value, !value.isEmpty {
                lines.append("\(field.label): \(value)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func formattedNow() -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: Date())
    }

    private static func figure(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e12 ? String(Int(value)) : String(value)
    }
}

/// Minimal date shims shared with the parser — the app's own VezirDate-style
/// helpers, scoped here so a card form never depends on tool plumbing.
private enum AnswerDate {
    private static let lock = NSLock()
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ text: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return formatter.date(from: text)
    }

    static func format(_ date: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

// MARK: - Note

private struct ComponentNote: View {
    let text: String
    let warning: Bool

    @Environment(\.koduTheme) private var T

    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "lightbulb")
                .font(.system(.callout))
                .foregroundStyle(warning ? T.warn : T.accent)
                .accessibilityHidden(true)
            Text(text)
                .font(T.sans(13.5))
                .foregroundColor(T.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                .fill((warning ? T.warn : T.accent).opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                .stroke((warning ? T.warn : T.accent).opacity(0.22), lineWidth: 0.5)
        )
    }
}

// MARK: - Compare

private struct ComponentCompare: View {
    let title: String?
    let left: AnswerComponent.Side
    let right: AnswerComponent.Side

    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: Space.xs) {
                side(left)
                side(right)
            }
        }
    }

    private func side(_ side: AnswerComponent.Side) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(side.label)
                .font(T.sans(13, .semibold))
                .foregroundColor(T.ink)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(side.points.enumerated()), id: \.offset) { _, point in
                HStack(alignment: .top, spacing: Space.xxs) {
                    Circle()
                        .fill(T.accent.opacity(0.55))
                        .frame(width: 4, height: 4)
                        .padding(.top, Space.xs)
                    Text(point)
                        .font(T.sans(12.5))
                        .foregroundColor(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                .fill(T.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                .stroke(T.rule.opacity(0.8), lineWidth: 0.5)
        )
    }
}

// MARK: - Diagram (native Canvas renderer)

struct AnswerDiagramView: View {
    let diagram: AnswerComponent.Diagram

    @Environment(\.koduTheme) private var T

    // Geometry constants. Height scales with Dynamic Type so 2-line node labels
    // never collide at accessibility text sizes.
    @ScaledMetric(relativeTo: .caption2) private var scaledNodeHeight: CGFloat = 42
    private var nodeHeight: CGFloat { min(84, max(42, scaledNodeHeight)) }
    private let gapX: CGFloat = 30
    private let gapY: CGFloat = 38

    private var isHorizontalTree: Bool { diagram.kind == .tree }

    private struct Placed {
        let node: AnswerComponent.Diagram.Node
        let center: CGPoint
        let width: CGFloat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if let title = diagram.title, !title.isEmpty {
                Text(title)
                    .font(T.sans(12, .semibold))
                    .tracking(TextScale.capsTracking)
                    .textCase(.uppercase)
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            diagramCanvas
        }
    }

    private var nodeWidth: CGFloat {
        let longest = diagram.nodes.map(\.label).map(\.count).max() ?? 6
        let scale = nodeHeight / 42
        return min(220, max(76 * scale, (CGFloat(longest) * 6.6 + 24) * scale))
    }

    /// Levels via longest-path from sources; the renderer clamps so a model's
    /// malformed deep chain can't push nodes off-canvas.
    private var levels: [[AnswerComponent.Diagram.Node]] {
        var levelOf: [String: Int] = [:]
        for node in diagram.nodes { levelOf[node.id] = 0 }
        for _ in 0..<6 {
            var changed = false
            for edge in diagram.edges {
                if let from = levelOf[edge.from], (levelOf[edge.to] ?? 0) <= from, edge.to != edge.from {
                    levelOf[edge.to] = from + 1
                    changed = true
                }
            }
            if !changed { break }
        }
        let maximumLevel = min(5, levelOf.values.max() ?? 0)
        var buckets = Array(repeating: [AnswerComponent.Diagram.Node](), count: maximumLevel + 1)
        for node in diagram.nodes {
            let level = min(maximumLevel, levelOf[node.id] ?? 0)
            buckets[level].append(node)
        }
        return buckets
    }

    private var placements: [Placed] {
        let w = nodeWidth
        let h = nodeHeight
        var placed: [Placed] = []
        if isHorizontalTree {
            let colStep = w + gapX
            let rowStep = h + gapY
            let nonEmptyLevels = levels.filter { !$0.isEmpty }
            let tallestCol = nonEmptyLevels.map(\.count).max() ?? 1
            let totalH = CGFloat(tallestCol) * rowStep - gapY
            for (level, bucket) in nonEmptyLevels.enumerated() {
                let colHeight = CGFloat(bucket.count) * rowStep - gapY
                for (index, node) in bucket.enumerated() {
                    let x = CGFloat(level) * colStep + w / 2
                    let y = CGFloat(index) * rowStep + h / 2 + max(0, totalH - colHeight) / 2
                    placed.append(Placed(node: node, center: CGPoint(x: x, y: y), width: w))
                }
            }
        } else {
            let columnWidth = w + gapX
            for (level, bucket) in levels.enumerated() where !bucket.isEmpty {
                let rowWidth = CGFloat(bucket.count) * columnWidth - gapX
                for (index, node) in bucket.enumerated() {
                    let x = CGFloat(index) * columnWidth + w / 2 + (max(0, idealContentWidth - rowWidth) / 2)
                    let y = CGFloat(level) * (h + gapY) + h / 2
                    placed.append(Placed(node: node, center: CGPoint(x: x, y: y), width: w))
                }
            }
        }
        return placed
    }

    private var idealContentWidth: CGFloat {
        if isHorizontalTree {
            let depth = max(1, levels.filter { !$0.isEmpty }.count)
            return max(240, CGFloat(depth) * (nodeWidth + gapX) - gapX)
        }
        let widestRow = (levels.map(\.count).max() ?? 1)
        return max(240, CGFloat(widestRow) * (nodeWidth + gapX) - gapX)
    }

    private var contentHeight: CGFloat {
        if isHorizontalTree {
            let tallest = max(1, levels.map(\.count).max() ?? 1)
            return CGFloat(tallest) * (nodeHeight + gapY) - gapY + Space.s * 2
        }
        return CGFloat(max(1, levels.filter { !$0.isEmpty }.count)) * (nodeHeight + gapY) - gapY + Space.s * 2
    }

    /// Greedy word wrap to at most two lines; overflow becomes an ellipsis on
    /// the second line, so a wordy model can never push a label off its box.
    static func wrapped(_ text: String, width: Int) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines: [String] = []
        var current = ""
        for word in text.split(separator: " ") {
            let candidate = current.isEmpty ? String(word) : current + " " + String(word)
            if candidate.count > width, !current.isEmpty {
                lines.append(current)
                current = String(word)
                if lines.count == 2 { break }
            } else {
                current = candidate
            }
        }
        if lines.count < 2, !current.isEmpty { lines.append(current) }
        if lines.count == 2, lines.joined(separator: " ").count < text.count {
            var second = lines[1]
            if second.count > width - 1 {
                second = String(second.prefix(max(1, width - 2)))
            }
            lines[1] = (second.hasSuffix("…") ? second : String(second.dropLast(min(1, second.count))) + "…")
        }
        return lines
    }

    @ViewBuilder private var diagramCanvas: some View {
        // Wider diagrams scroll sideways instead of shrinking into illegibility.
        ScrollView(.horizontal, showsIndicators: false) {
            Canvas { context, _ in
                let placed = self.placements
                let byID = Dictionary(uniqueKeysWithValues: placed.map { ($0.node.id, $0) })

                // Edges first, boxes on top.
                for edge in diagram.edges {
                    guard let from = byID[edge.from], let to = byID[edge.to] else { continue }
                    let start = from.center
                    let end = to.center
                    var path = Path()
                    path.move(to: start)
                    path.addQuadCurve(
                        to: end,
                        control: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 + (abs(end.y - start.y) > abs(end.x - start.x) ? 0 : 14))
                    )
                    context.stroke(path, with: .color(T.ink3.opacity(0.55)), style: StrokeStyle(lineWidth: 1, lineCap: .round))

                    // Arrowhead: stop just outside the target box boundary along the edge vector.
                    let dx = end.x - start.x, dy = end.y - start.y
                    let length = max(1, sqrt(dx * dx + dy * dy))
                    let unit = CGPoint(x: dx / length, y: dy / length)
                    let halfW = to.width / 2 + 3
                    let halfH = nodeHeight / 2 + 3
                    let tx = abs(unit.x) > 0.001 ? halfW / abs(unit.x) : .greatestFiniteMagnitude
                    let ty = abs(unit.y) > 0.001 ? halfH / abs(unit.y) : .greatestFiniteMagnitude
                    let inset = min(tx, ty)
                    let stop = CGPoint(
                        x: end.x - unit.x * inset,
                        y: end.y - unit.y * inset
                    )
                    var arrow = Path()
                    arrow.move(to: stop)
                    arrow.addLine(to: CGPoint(x: stop.x - unit.x * 7 - unit.y * 4, y: stop.y - unit.y * 7 + unit.x * 4))
                    arrow.addLine(to: CGPoint(x: stop.x - unit.x * 7 + unit.y * 4, y: stop.y - unit.y * 7 - unit.x * 4))
                    arrow.closeSubpath()
                    context.fill(arrow, with: .color(T.ink3.opacity(0.7)))

                    if let label = edge.label, !label.isEmpty {
                        let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
                        let edgeLabel: Text = Text(label)
                            .font(.system(TextScale.style(for: 9), weight: .medium))
                            .foregroundStyle(T.ink3)
                        context.draw(context.resolve(edgeLabel), at: mid)
                    }
                }

                for p in placed {
                    let rect = CGRect(
                        x: p.center.x - p.width / 2,
                        y: p.center.y - nodeHeight / 2,
                        width: p.width,
                        height: nodeHeight
                    )
                    switch p.node.shape {
                    case .decision:
                        var diamond = Path()
                        diamond.move(to: CGPoint(x: rect.midX, y: rect.minY))
                        diamond.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                        diamond.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                        diamond.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
                        diamond.closeSubpath()
                        context.fill(diamond, with: .color(T.accentSoft))
                        context.stroke(diamond, with: .color(T.accent.opacity(0.4)), lineWidth: 1)
                    case .terminal:
                        let capsule = Path(roundedRect: rect, cornerRadius: nodeHeight / 2, style: .continuous)
                        context.fill(capsule, with: .color(T.surface))
                        context.stroke(capsule, with: .color(T.rule), lineWidth: 1)
                    case .box:
                        let box = Path(roundedRect: rect, cornerRadius: Radius.inner, style: .continuous)
                        context.fill(box, with: .color(T.surface))
                        context.stroke(box, with: .color(T.rule), lineWidth: 1)
                    }
                    // Centered, wrapped to at most two lines. Drawn line by
                    // line because `Text.multilineTextAlignment` no longer
                    // returns `Text` on the iOS 27 SDK, so a styled multi-line
                    // `Text` can't go through `GraphicsContext.resolve` —
                    // each typed `Text` line can.
                    let lines = Self.wrapped(p.node.label, width: max(10, Int(p.width - 16) / max(6, Int(6 * nodeHeight / 42))))
                    let lineOffset = nodeHeight * 0.21
                    for (lineIndex, line) in lines.enumerated() {
                        let lineText: Text = Text(line)
                            .font(.system(TextScale.style(for: 11), weight: .medium))
                            .foregroundColor(T.ink)
                        let dy: CGFloat = lines.count > 1 ? (lineIndex == 0 ? -lineOffset : lineOffset) : 0
                        context.draw(context.resolve(lineText), at: CGPoint(x: p.center.x, y: p.center.y + dy))
                    }
                }
            }
            .frame(width: idealContentWidth, height: contentHeight)
            .padding(Space.xxs)
        }
        // Canvas drawings are invisible to VoiceOver; read the graph instead.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        let label = Dictionary(diagram.nodes.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        let links = diagram.edges.compactMap { edge -> String? in
            guard let from = label[edge.from], let to = label[edge.to] else { return nil }
            return LocalizationService.shared.t("\(from) leads to \(to)")
        }
        return (links.isEmpty ? diagram.nodes.map(\.label) : links).joined(separator: "; ")
    }
}
