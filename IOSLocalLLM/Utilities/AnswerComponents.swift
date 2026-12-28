import Foundation

// MARK: - AnswerComponents
//
// Components a model can place in its answer — the OnDevice LLM equivalent of
// the Vezir reference implementation (Vezir/Core/VezirGenerated.swift), adapted
// to this app's themes and model lineup.
//
// A hosted or local model can show part of an answer as a native card instead
// of describing it: a table, a chart, facts, steps, a meter, a timeline, a
// checklist, choices to tap, a comparison, or a diagram. It writes a fenced
// block tagged `cards` holding one JSON object, or an array of up to three;
// the app reads the block, checks it, and draws it in its own style. Nothing
// in a block is run, fetched, or laid out by the model: a block names a
// component from this list and gives its words and numbers, no more. A block
// that cannot be read falls back to the raw code block, never to garbage.
//
// Unlike Vezir, plain ```json fences are NOT intercepted: this app has a real
// JSON Mode that must keep rendering as code.
//
// This file is deliberately Foundation-only (no SwiftUI) so it can be
// unit-tested without a view host.

enum AnswerComponent: Equatable, Sendable {

    case table(title: String?, columns: [String], rows: [[String]])
    case chart(Chart)
    case facts(title: String?, rows: [Fact])
    case steps(title: String?, items: [String])
    case stats([Stat])
    /// How far along something is, 0 to 1.
    case meter(label: String, value: Double, note: String?)
    case timeline(title: String?, items: [Moment])
    /// Things to tick off. The ticks are the person's own and stay on-device.
    case checklist(title: String?, items: [String])
    /// The person taps one, and it is sent as their next message, word for word.
    case choices(title: String?, options: [String])
    /// A few things to choose between, a card for each, with its own button.
    case options(title: String?, items: [Option])
    /// Several questions at once. The answers go back as one message,
    /// a "label: answer" line for each field.
    case form(title: String?, fields: [Field], submit: String?)
    /// A tip, or a warning.
    case note(text: String, warning: Bool)
    /// A small node-and-edge diagram: flowchart, decision tree, mindmap.
    case diagram(Diagram)
    /// Two-sided comparison (pros/cons, A vs B).
    case compare(title: String?, left: Side, right: Side)

    struct Field: Equatable, Sendable {
        enum Kind: String, Sendable { case text, number, date, choice, toggle }
        let label: String
        let kind: Kind
        var placeholder: String?
        var options: [String] = []
        var number: Double?
        var minimum: Double?
        var maximum: Double?
        var step: Double?
        /// A text field that may be left empty.
        var optional = false
    }

    struct Option: Equatable, Sendable {
        let title: String
        var detail: String?
        var facts: [Fact] = []
        /// What tapping its button says. The title, when there is none.
        var action: String?
    }

    struct Moment: Equatable, Sendable {
        let when: String
        let what: String
        var note: String?
    }

    struct Chart: Equatable, Sendable {
        enum Kind: String, Sendable { case bar, line }
        let kind: Kind
        let title: String?
        let unit: String?
        let points: [Point]
    }

    struct Point: Equatable, Sendable {
        let label: String
        let value: Double
    }

    struct Fact: Equatable, Sendable {
        let label: String
        let value: String
    }

    struct Stat: Equatable, Sendable {
        let label: String
        let value: String
        let note: String?
    }

    struct Diagram: Equatable, Sendable {
        /// flow renders top-down (levels from sources); tree/mindmap render
        /// left-to-right. Aliases fold onto these two at parse time.
        enum Kind: String, Sendable { case flow, tree }
        let kind: Kind
        let title: String?
        let nodes: [Node]
        let edges: [Edge]

        struct Node: Equatable, Sendable {
            enum Shape: String, Equatable, Sendable {
                case box
                case decision   // diamond
                case terminal   // start/end pill
            }
            let id: String
            let label: String
            /// box (default), decision (diamond), start/end (pill).
            let shape: Shape
        }

        struct Edge: Equatable, Sendable {
            let from: String
            let to: String
            let label: String?
        }
    }

    struct Side: Equatable, Sendable {
        let label: String
        let points: [String]
    }

    // MARK: Limits
    //
    // A phone's width and a reader's patience. More than this is cut, not refused.

    static let maximumColumns = 8
    static let maximumRows = 40
    static let maximumPoints = 24
    static let maximumStats = 4
    static let maximumChoices = 5
    static let maximumFields = 6
    static let maximumComparePoints = 6
    static let maximumNodes = 14
    static let maximumEdges = 20
    static let maximumBlock = 8_000
    static let maximumBlocksPerReply = 3

    /// The fence tag. Deliberately not `json`: this app's JSON Mode owns that.
    static let tag = "cards"

    // MARK: Reading a block

    /// The components in a fenced block's body. Empty when it is not one this
    /// app knows — the caller then renders the block as a plain code fence.
    static func parse(_ body: String) -> [AnswerComponent] {
        // Fast reject oversized payloads before scanning/merging repeated keys.
        guard body.utf8.count <= maximumBlock + 2_048 else { return [] }
        // Small models repeat array keys ("nodes":[…] … "nodes":[…]) instead
        // of writing one array; JSONSerialization keeps only the last value,
        // which usually fails the component minimums. Merge the repeats.
        let repaired = Self.mergingRepeatedArrayKeys(in: body)
        guard repaired.utf8.count <= maximumBlock,
              let json = try? JSONSerialization.jsonObject(with: Data(repaired.utf8)) else { return [] }
        let objects = (json as? [[String: Any]]) ?? (json as? [String: Any]).map { [$0] } ?? []
        // One unreadable object spoils the block: half a card is worse than its text.
        let parsed = objects.prefix(maximumBlocksPerReply).map(component)
        return parsed.contains(where: { $0 == nil }) ? [] : parsed.compactMap { $0 }
    }

    /// Merges repeated top-level array keys into one array, in order, so the
    /// small-model habit of writing `…"nodes":[a],"edges":[…],"nodes":[b]…`
    /// yields one complete diagram instead of a truncated one. Only the
    /// component-array vocabulary is touched; other repeated keys keep
    /// JSON's last-wins behavior. A key that occurs once is left in place.
    static func mergingRepeatedArrayKeys(in body: String) -> String {
        let keys: Set<String> = ["nodes", "edges", "points", "items",
                                 "rows", "columns", "fields", "options"]
        var found: [(key: String, content: String, span: Range<String.Index>)] = []
        // Depth-aware scan: only TOP-LEVEL properties are candidates. Nested
        // arrays with the same key (compare's left/right "points", rows of
        // tables) must stay untouched — merging those corrupts the component.
        var depth = 0
        var inString = false
        var escaped = false
        var index = body.startIndex
        while index < body.endIndex {
            let ch = body[index]
            if escaped {
                escaped = false
            } else if inString {
                if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else if ch == "{" || ch == "[" {
                depth += 1
            } else if ch == "}" || ch == "]" {
                depth -= 1
            } else if ch == "\"" && depth == 1 {
                // Read the key string.
                var keyEnd = body.index(after: index)
                var keyEscaped = false
                while keyEnd < body.endIndex {
                    let c = body[keyEnd]
                    if keyEscaped { keyEscaped = false }
                    else if c == "\\" { keyEscaped = true }
                    else if c == "\"" { break }
                    keyEnd = body.index(after: keyEnd)
                }
                guard keyEnd < body.endIndex else { break }
                let key = String(body[body.index(after: index)..<keyEnd])
                var cursor = body.index(after: keyEnd)
                while cursor < body.endIndex, " \n\t\r".contains(body[cursor]) {
                    cursor = body.index(after: cursor)
                }
                guard cursor < body.endIndex, body[cursor] == ":" else {
                    index = body.index(after: index)
                    continue
                }
                cursor = body.index(after: cursor)
                while cursor < body.endIndex, " \n\t\r".contains(body[cursor]) {
                    cursor = body.index(after: cursor)
                }
                guard keys.contains(key), cursor < body.endIndex, body[cursor] == "[" else {
                    index = body.index(after: index)
                    continue
                }
                // Balanced bracket scan, string-literal aware.
                var bracketDepth = 0
                var bracketString = false
                var bracketEscaped = false
                let start = cursor
                while cursor < body.endIndex {
                    let c = body[cursor]
                    if bracketEscaped {
                        bracketEscaped = false
                    } else if c == "\\" && bracketString {
                        bracketEscaped = true
                    } else if c == "\"" {
                        bracketString.toggle()
                    } else if !bracketString {
                        if c == "[" { bracketDepth += 1 }
                        if c == "]" {
                            bracketDepth -= 1
                            if bracketDepth == 0 { break }
                        }
                    }
                    cursor = body.index(after: cursor)
                }
                guard bracketDepth == 0, cursor < body.endIndex else { break }
                let content = String(body[body.index(after: start)..<cursor])
                // Span covers the whole property ("key":[…]) so the rebuild
                // can emit a merged property or drop it cleanly.
                found.append((key: key, content: content,
                              span: index..<body.index(after: cursor)))
                // Depth stays at 1: the scanned "[" and "]" cancel out and
                // were never counted.
                index = body.index(after: cursor)
                continue
            }
            index = body.index(after: index)
        }

        let repeats = Dictionary(grouping: found, by: \.key).filter { $0.value.count > 1 }
        guard !repeats.isEmpty else { return body }

        // Rebuild: copy the verbatim gaps; the FIRST span of a repeated key
        // becomes the merged array; LATER duplicates are dropped together
        // with the comma immediately before them, which keeps every removal
        // separator-balanced regardless of what property follows.
        var result = ""
        var cursor = body.startIndex
        var emitted: Set<String> = []
        for entry in found {
            result += String(body[cursor..<entry.span.lowerBound])
            if repeats[entry.key] == nil {
                result += String(body[entry.span.lowerBound..<entry.span.upperBound])
            } else if !emitted.contains(entry.key) {
                result += "\"" + entry.key + "\":[" + repeats[entry.key]!.map(\.content).joined(separator: ",") + "]"
                emitted.insert(entry.key)
            } else {
                // Later duplicate: swallow the comma (and any whitespace)
                // directly before the span.
                while let last = result.last, " \n\t\r,".contains(last) {
                    if last == "," {
                        result.removeLast()
                        // Keep whitespace that preceded the comma.
                        while let tail = result.last, " \n\t\r".contains(tail) { result.removeLast() }
                        break
                    }
                    result.removeLast()
                }
            }
            cursor = entry.span.upperBound
        }
        result += String(body[cursor...])
        return result
    }

    private static func text(_ value: Any?, limit: Int = 240) -> String? {
        let raw: String
        switch value {
        case let string as String: raw = string
        case let number as NSNumber:
            raw = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "yes" : "no") : number.stringValue
        default: return nil
        }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.prefix(limit))
    }

    private static func number(_ value: Any?) -> Double? {
        let found: Double?
        switch value {
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID(): found = number.doubleValue
        case let string as String: found = Double(string.replacingOccurrences(of: ",", with: "."))
        default: found = nil
        }
        return found.flatMap { $0.isFinite ? $0 : nil }
    }

    /// A pair written as ["label", value] or {"label": …, "value": …}.
    private static func pair(_ value: Any?) -> (label: Any?, value: Any?)? {
        if let list = value as? [Any], list.count >= 2 { return (list[0], list[1]) }
        if let object = value as? [String: Any] { return (object["label"] ?? object["name"], object["value"] ?? object["number"]) }
        return nil
    }

    /// The kind of a component: its "type", or a chart the model left untyped
    /// (it has "kind" and "points"). Aliases fold small-model spellings onto
    /// real components: models write "type":"flow" or "flowchart" for a
    /// diagram and "graph" for a chart.
    private static func typeName(_ object: [String: Any]) -> String? {
        if let type = (object["type"] as? String)?.lowercased() {
            switch type {
            case "flow", "flowchart", "mindmap", "hierarchy", "process",
                 "tree", "orgchart", "org-chart", "workflow":
                return "diagram"
            case "graph", "barchart", "bar-chart", "linechart", "line-chart",
                 "plot", "line-graph", "bar-graph", "histogram":
                return "chart"
            case "spreadsheet", "grid":
                return "table"
            case "fact", "keyvalue", "key-value", "key-values", "pairs":
                return "facts"
            case "step", "howto", "how-to", "instructions", "tutorial", "recipe":
                return "steps"
            case "stat", "metrics", "numbers", "kpi", "kpis":
                return "stats"
            case "progress", "percentage", "percent", "gauge":
                return "meter"
            case "schedule", "events", "chronology":
                return "timeline"
            case "tip", "warning", "callout", "alert", "caution", "hint":
                return "note"
            case "todo", "to-do", "todo-list", "task-list", "tasks":
                return "checklist"
            case "choice", "question", "pick", "quick-replies":
                return "choices"
            case "option", "suggestion", "suggestions":
                return "options"
            case "input", "inputs", "questionnaire", "survey":
                return "form"
            case "comparison", "versus", "vs", "pros-cons", "proscons":
                return "compare"
            default:
                return type
            }
        }
        if object["kind"] != nil && object["points"] != nil { return "chart" }
        if let items = object["items"] as? [[Any]], !items.isEmpty, items.allSatisfy({ $0.count == 2 }) {
            return "facts"
        }
        return nil
    }

    private static func component(_ object: [String: Any]) -> AnswerComponent? {
        let title = text(object["title"], limit: 80)
        switch typeName(object) {
        case "table":
            let columns = (object["columns"] as? [Any] ?? []).prefix(maximumColumns).map { text($0, limit: 40) ?? "" }
            let width = columns.isEmpty ? maximumColumns : columns.count
            let names = (object["columns"] as? [Any] ?? []).map { (text($0) ?? "").lowercased() }
            // A row is a list of cells, or an object keyed by column name.
            let cells = (object["rows"] as? [Any] ?? []).compactMap { row -> [Any]? in
                if let keyed = row as? [String: Any] {
                    let values = Dictionary(keyed.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
                    return names.map { values[$0] ?? "" }
                }
                return row as? [Any]
            }
            let rows = cells.prefix(maximumRows).map { row in
                (0..<min(width, max(row.count, columns.count))).map { $0 < row.count ? text(row[$0], limit: 240) ?? "" : "" }
            }.filter { $0.contains { !$0.isEmpty } }
            guard !rows.isEmpty, (rows.map(\.count).max() ?? 0) >= 2 else { return nil }
            return .table(title: title, columns: columns, rows: rows)
        case "chart":
            let points = (object["points"] as? [Any] ?? []).prefix(maximumPoints).compactMap { item -> Point? in
                guard let pair = pair(item), let label = text(pair.label, limit: 24), let value = number(pair.value) else { return nil }
                return Point(label: label, value: value)
            }
            let kind = Chart.Kind(rawValue: (object["kind"] as? String ?? "").lowercased()) ?? .bar
            // Small models often emit a single point ("sample graph"); a lone
            // bar is a valid chart, a lone point on a line is not.
            guard points.count >= (kind == .line ? 2 : 1) else { return nil }
            return .chart(.init(kind: kind, title: title, unit: text(object["unit"], limit: 12), points: Array(points)))
        case "facts":
            let rows = ((object["rows"] as? [Any]) ?? (object["items"] as? [Any]) ?? []).prefix(maximumRows).compactMap { item -> Fact? in
                guard let pair = pair(item), let label = text(pair.label, limit: 40), let value = text(pair.value) else { return nil }
                return Fact(label: label, value: value)
            }
            return rows.isEmpty ? nil : .facts(title: title, rows: Array(rows))
        case "steps":
            let items = (object["items"] as? [Any] ?? []).prefix(maximumRows).compactMap { text($0) }
            return items.isEmpty ? nil : .steps(title: title, items: Array(items))
        case "stats":
            let items = (object["items"] as? [[String: Any]] ?? []).prefix(maximumStats).compactMap { item -> Stat? in
                guard let label = text(item["label"], limit: 32), let value = text(item["value"], limit: 20) else { return nil }
                return Stat(label: label, value: value, note: text(item["note"], limit: 32))
            }
            return items.isEmpty ? nil : .stats(Array(items))
        case "choices":
            let options = (object["options"] as? [Any] ?? []).prefix(maximumChoices).compactMap { text($0, limit: 80) }
            return options.count >= 2 ? .choices(title: title, options: Array(options)) : nil
        case "form":
            let fields = (object["fields"] as? [[String: Any]] ?? []).prefix(maximumFields).compactMap(field)
            return fields.isEmpty ? nil : .form(title: title, fields: Array(fields), submit: text(object["submit"], limit: 40))
        case "checklist":
            let items = (object["items"] as? [Any] ?? []).prefix(maximumRows).compactMap { text($0) }
            return items.isEmpty ? nil : .checklist(title: title, items: Array(items))
        case "options":
            let items = (object["items"] as? [[String: Any]] ?? []).prefix(maximumChoices).compactMap { item -> Option? in
                guard let name = text(item["title"], limit: 80) else { return nil }
                let facts = (item["facts"] as? [Any] ?? []).prefix(3).compactMap { entry -> Fact? in
                    guard let pair = pair(entry), let label = text(pair.label, limit: 32), let value = text(pair.value, limit: 60) else { return nil }
                    return Fact(label: label, value: value)
                }
                return Option(title: name, detail: text(item["detail"]), facts: Array(facts), action: text(item["action"], limit: 80))
            }
            return items.count >= 2 ? .options(title: title, items: Array(items)) : nil
        case "meter":
            guard let label = text(object["label"], limit: 80), let raw = number(object["value"]), raw >= 0 else { return nil }
            // A share, or a percentage: 0.62 and 62 are the same meter.
            return .meter(label: label, value: min(1, raw > 1 ? raw / 100 : raw), note: text(object["note"], limit: 120))
        case "timeline":
            let items = (object["items"] as? [Any] ?? []).prefix(maximumRows).compactMap { item -> Moment? in
                if let list = item as? [Any], list.count >= 2, let when = text(list[0], limit: 24), let what = text(list[1], limit: 120) {
                    return Moment(when: when, what: what, note: list.count > 2 ? text(list[2], limit: 160) : nil)
                }
                guard let entry = item as? [String: Any], let when = text(entry["when"] ?? entry["time"], limit: 24),
                      let what = text(entry["what"] ?? entry["title"], limit: 120) else { return nil }
                return Moment(when: when, what: what, note: text(entry["note"], limit: 160))
            }
            return items.count >= 2 ? .timeline(title: title, items: Array(items)) : nil
        case "note":
            guard let words = text(object["text"], limit: 400) else { return nil }
            let rawType = (object["type"] as? String ?? "").lowercased()
            let tone = (object["tone"] as? String ?? "").lowercased()
            let warning = tone == "warning" || tone == "alert"
                || rawType == "warning" || rawType == "alert" || rawType == "caution"
            return .note(text: words, warning: warning)
        case "diagram":
            return diagram(from: object, typeName: object["type"] as? String, title: title)
        case "compare":
            guard let left = side(object["left"]), let right = side(object["right"]) else { return nil }
            return .compare(title: title, left: left, right: right)
        default:
            return nil
        }
    }

    private static func diagram(from object: [String: Any], typeName: String?, title: String?) -> AnswerComponent? {
        // An explicit "kind" wins; otherwise the (aliased) type decides —
        // "type":"mindmap" with no kind must become a tree, not a flow.
        let rawKind = (object["kind"] as? String ?? typeName ?? "flow").lowercased()
        let kind: Diagram.Kind
        switch rawKind {
        case "tree", "mindmap", "mind-map", "hierarchy": kind = .tree
        case "flow", "flowchart", "sequence", "process": kind = .flow
        default: kind = .flow
        }
        let nodes: [Diagram.Node] = (object["nodes"] as? [Any] ?? []).prefix(maximumNodes).compactMap { item in
            // Small models name nodes by their label, so ids and edge ends are
            // cut at the label's length: a shorter cut broke every such edge.
            if let name = item as? String { return Diagram.Node(id: text(item, limit: 60) ?? name, label: text(item, limit: 60) ?? name, shape: .box) }
            guard let entry = item as? [String: Any],
                  let id = text(entry["id"] ?? entry["name"], limit: 60),
                  let label = text(entry["label"] ?? entry["name"] ?? entry["id"], limit: 60) else { return nil }
            let rawShape = (entry["shape"] as? String ?? "box").lowercased()
            let shape: Diagram.Node.Shape
            switch rawShape {
            case "decision", "diamond", "condition": shape = .decision
            case "start", "end", "terminal": shape = .terminal
            default: shape = .box
            }
            return Diagram.Node(id: id, label: label, shape: shape)
        }
        // Uniqueness of declared ids only — the >= 2 minimum is checked on
        // keptNodes AFTER edge-implied nodes are materialized, because the
        // common small-model shape is one named node plus a phantom edge.
        let originalIDs = Set(nodes.map(\.id))
        guard originalIDs.count == nodes.count else { return nil }
        let edgesRaw: [Diagram.Edge] = (object["edges"] as? [Any] ?? []).prefix(maximumEdges).compactMap { item in
            if let list = item as? [Any], list.count >= 2,
               let from = text(list[0], limit: 60), let to = text(list[1], limit: 60) {
                return Diagram.Edge(from: from, to: to, label: list.count > 2 ? text(list[2], limit: 16) : nil)
            }
            guard let entry = item as? [String: Any],
                  let from = text(entry["from"] ?? entry["source"], limit: 60),
                  let to = text(entry["to"] ?? entry["target"], limit: 60) else { return nil }
            return Diagram.Edge(from: from, to: to, label: text(entry["label"], limit: 16))
        }
        // Small models reference nodes they never defined ("edges":[["a","b"]]
        // with only node "a"): materialize each missing endpoint as a plain
        // box before filtering, so an edge never implies a phantom.
        var allNodes = nodes
        var ids = Set(allNodes.map(\.id))
        for edge in edgesRaw {
            for endpoint in [edge.from, edge.to] where !ids.contains(endpoint) {
                let label = endpoint.prefix(1).uppercased() + endpoint.dropFirst()
                allNodes.append(Diagram.Node(id: endpoint, label: String(label), shape: .box))
                ids.insert(endpoint)
                if allNodes.count >= maximumNodes { break }
            }
            if allNodes.count >= maximumNodes { break }
        }
        let edges = edgesRaw.filter { ids.contains($0.from) && ids.contains($0.to) && $0.from != $0.to }
        // Drop unreachable nodes so the layout never strands an orphan box.
        var reachable = Set<String>()
        if let first = nodes.first {
            var stack = [first.id]
            reachable.insert(first.id)
            while let current = stack.popLast() {
                for edge in edges where edge.from == current && !reachable.contains(edge.to) {
                    reachable.insert(edge.to)
                    stack.append(edge.to)
                }
            }
            ids = reachable
        }
        let keptNodes = allNodes.filter { ids.contains($0.id) }
        // A single node with no edges is degenerate but still renders — a
        // lone box card beats raw JSON text, and the 2 GB models routinely
        // emit exactly that shape. Zero nodes stays unparsable.
        guard keptNodes.count >= 1 else { return nil }
        return .diagram(Diagram(kind: kind, title: title, nodes: keptNodes, edges: edges))
    }

    private static func side(_ value: Any?) -> Side? {
        guard let object = value as? [String: Any],
              let label = text(object["label"] ?? object["title"], limit: 32) else { return nil }
        let points = (object["points"] as? [Any] ?? object["items"] as? [Any] ?? [])
            .prefix(maximumComparePoints)
            .compactMap { text($0, limit: 120) }
        guard !points.isEmpty else { return nil }
        return Side(label: label, points: points)
    }

    /// One field of a form. A choice needs two options to choose between; a
    /// number keeps its bounds in order.
    private static func field(_ object: [String: Any]) -> Field? {
        guard let label = text(object["label"], limit: 60) else { return nil }
        let options = (object["options"] as? [Any] ?? []).prefix(maximumChoices).compactMap { text($0, limit: 40) }
        let named = Field.Kind(rawValue: (object["kind"] as? String ?? "").lowercased())
        let kind = named ?? (options.count >= 2 ? .choice : .text)
        var field = Field(label: label, kind: kind)
        switch kind {
        case .text:
            field.placeholder = text(object["placeholder"], limit: 60)
            field.optional = object["optional"] as? Bool ?? false
        case .choice:
            guard options.count >= 2 else { return nil }
            field.options = Array(options)
        case .number:
            let low = number(object["min"]), high = number(object["max"])
            field.minimum = low
            field.maximum = high.flatMap { top in low.map { max($0, top) } ?? top }
            field.step = number(object["step"]).flatMap { $0 > 0 ? $0 : nil }
            field.number = number(object["value"]).map { min(max($0, field.minimum ?? $0), field.maximum ?? $0) }
        case .date, .toggle:
            break
        }
        return field
    }

    // MARK: A Markdown table

    /// `| a | b |` as cells. Nil for a line that is not a table row.
    static func cells(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var parts = trimmed.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if trimmed.hasPrefix("|") { parts.removeFirst() }
        if trimmed.hasSuffix("|"), !parts.isEmpty { parts.removeLast() }
        return parts.count >= 2 ? parts : nil
    }

    /// The `|---|:--:|` line under a table's heading.
    static func isRule(_ line: String) -> Bool {
        guard let cells = cells(line) else { return false }
        return cells.allSatisfy { cell in
            cell.contains("-") && cell.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    /// A table from its Markdown lines: the heading, the rule, then the rows.
    static func table(markdown lines: [String]) -> AnswerComponent? {
        guard lines.count >= 3, let heading = cells(lines[0]), isRule(lines[1]) else { return nil }
        let columns = Array(heading.prefix(maximumColumns))
        let rows = lines.dropFirst(2).prefix(maximumRows).compactMap(cells).map { row in
            (0..<columns.count).map { $0 < row.count ? String(row[$0].prefix(240)) : "" }
        }
        return rows.isEmpty ? nil : .table(title: nil, columns: columns, rows: rows)
    }

    // MARK: The same thing in words

    private static func row(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }

    private static func figure(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e12 ? String(Int(value)) : String(value)
    }

    /// As Markdown: what is copied, shared and written into an exported chat.
    var markdown: String {
        func titled(_ title: String?, _ body: [String]) -> String {
            ((title.map { ["**\($0)**", ""] } ?? []) + body).joined(separator: "\n")
        }
        switch self {
        case .table(let title, let columns, let rows):
            let width = max(columns.count, rows.map(\.count).max() ?? 0)
            let head = columns.isEmpty ? Array(repeating: "", count: width) : columns
            return titled(title, [Self.row(head), Self.row(Array(repeating: "---", count: head.count))] + rows.map(Self.row))
        case .chart(let chart):
            let unit = chart.unit.map { " " + $0 } ?? ""
            return titled(chart.title, chart.points.map { "- \($0.label): \(Self.figure($0.value))\(unit)" })
        case .facts(let title, let rows):
            return titled(title, rows.map { "- \($0.label): \($0.value)" })
        case .steps(let title, let items):
            return titled(title, items.enumerated().map { "\($0.offset + 1). \($0.element)" })
        case .stats(let items):
            return items.map { "- \($0.label): \($0.value)" + ($0.note.map { " (\($0))" } ?? "") }.joined(separator: "\n")
        case .choices(let title, let options):
            return titled(title, options.map { "- \($0)" })
        case .form(let title, let fields, _):
            return titled(title, fields.map { "- \($0.label)" })
        case .checklist(let title, let items):
            return titled(title, items.map { "- [ ] \($0)" })
        case .options(let title, let items):
            return titled(title, items.map { "- **\($0.title)**" + ($0.detail.map { ": \($0)" } ?? "") })
        case .meter(let label, let value, let note):
            return "\(label): \(Int((value * 100).rounded()))%" + (note.map { " (\($0))" } ?? "")
        case .timeline(let title, let items):
            return titled(title, items.map { "- \($0.when): \($0.what)" + ($0.note.map { " (\($0))" } ?? "") })
        case .note(let text, _):
            return "> \(text)"
        case .diagram(let diagram):
            return titled(diagram.title, diagram.nodes.map { node in
                let outs = diagram.edges.filter { $0.from == node.id }
                    .compactMap { edge in diagram.nodes.first(where: { $0.id == edge.to })?.label }
                return "- \(node.label)" + (outs.isEmpty ? "" : " → \(outs.joined(separator: ", "))")
            })
        case .compare(let title, let left, let right):
            return titled(title, ["**\(left.label)**"] + left.points.map { "- \($0)" }
                + ["", "**\(right.label)**"] + right.points.map { "- \($0)" })
        }
    }

    /// What a checklist has ticked, kept on this iPhone per message + block so
    /// ticks survive leaving the chat. nil when nothing was ever ticked.
    static func checkedIndices(messageID: String, blockIndex: Int) -> Set<Int> {
        let key = checklistKey(messageID: messageID, blockIndex: blockIndex)
        let stored = UserDefaults.standard.array(forKey: key) as? [Int] ?? []
        return Set(stored)
    }

    static func setChecked(_ indices: Set<Int>, messageID: String, blockIndex: Int) {
        UserDefaults.standard.set(Array(indices).sorted(), forKey: checklistKey(messageID: messageID, blockIndex: blockIndex))
    }

    static func checklistKey(messageID: String, blockIndex: Int) -> String {
        "answer.cards.checklist.\(messageID).\(blockIndex)"
    }
}

// MARK: - A reply with components in it

enum AnswerComponents {

    /// Fence bookkeeping shared with the view's block parser.
    struct Fence {
        let marker: Character
        let length: Int
        let language: String?

        init?(_ line: String) {
            let indent = line.prefix(while: { $0 == " " }).count
            guard indent <= 3 else { return nil }
            let trimmed = line.dropFirst(indent)
            guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
            let length = trimmed.prefix(while: { $0 == marker }).count
            guard length >= 3 else { return nil }
            let info = trimmed.dropFirst(length)
            guard marker != "`" || !info.contains("`") else { return nil }
            self.marker = marker
            self.length = length
            language = info.split(whereSeparator: \.isWhitespace).first?.lowercased()
        }

        var isComponent: Bool { language == AnswerComponent.tag }
        var isCardOrJSON: Bool { language == AnswerComponent.tag || language == "json" }

        func closes(with line: String) -> Bool {
            guard let close = Fence(line), close.marker == marker, close.length >= length else { return false }
            return line.dropFirst(line.prefix(while: { $0 == " " }).count + close.length)
                .allSatisfy(\.isWhitespace)
        }
    }

    /// True when a reply contains a complete component fence.
    static func containsComponentFence(_ reply: String) -> Bool {
        var fence: Fence?
        var saved: [String] = []
        for line in reply.components(separatedBy: "\n") {
            if let open = fence {
                if open.closes(with: line) {
                    if open.isComponent, !AnswerComponent.parse(saved.dropFirst().joined(separator: "\n")).isEmpty {
                        return true
                    }
                    saved.removeAll(keepingCapacity: true)
                    fence = nil
                } else {
                    saved.append(line)
                }
            } else if let open = Fence(line) {
                fence = open
                saved.append(line)
            }
        }
        return false
    }

    /// For copying, sharing and exporting: complete component blocks (including
    /// bare component JSON and non-JSON-mode `json` component fences rendered as
    /// cards) become their Markdown form. Unfinished or unreadable fences stay as-is.
    static func markdown(_ reply: String, isJSONMode: Bool = false) -> String {
        let normalized = isJSONMode ? reply : fencingBareComponents(fencingNativeCalls(reply))
        return replacing(in: normalized, keepUnfinished: true, acceptJSONFence: !isJSONMode) { $0.markdown }
    }

    /// The card functions LFM3 may call instead of writing a fenced card.
    static let cardFunctions = ["table", "chart", "checklist", "timeline", "diagram"]

    /// Whether a reply calls one of the card functions.
    static func containsCardCall(_ text: String) -> Bool {
        text.contains("<function=") && cardFunctions.contains { text.contains("<function=\($0)>") }
    }

    /// Turns complete native calls to a card function into ```cards blocks.
    /// LFM3 is trained to call functions, so it answers a request for a table
    /// with a `<function=table>` call rather than a fenced block. A call inside
    /// a code fence stays as written; a call that doesn't make a readable card
    /// is dropped from the shown text, never shown as markup.
    static func fencingNativeCalls(_ reply: String) -> String {
        guard containsCardCall(reply),
              let calls = try? NSRegularExpression(
                  pattern: #"<tool_call>\s*<function=([A-Za-z_]+)>([\s\S]*?)</function>\s*</tool_call>"#)
        else { return reply }
        // Reasoning is never shown as an answer, so calls inside it are left alone.
        let answer: String.Index
        if let end = reply.range(of: "</think>", options: .backwards) {
            answer = end.upperBound
        } else if reply.contains("<think>") {
            return reply
        } else {
            answer = reply.startIndex
        }
        var result = String(reply[..<answer])
        var cursor = answer
        var insideFence = false
        for match in calls.matches(in: reply, range: NSRange(answer..., in: reply)) {
            guard let whole = Range(match.range, in: reply),
                  let name = Range(match.range(at: 1), in: reply),
                  let body = Range(match.range(at: 2), in: reply) else { continue }
            let before = reply[cursor..<whole.lowerBound]
            for line in before.split(separator: "\n", omittingEmptySubsequences: false) where Fence(String(line)) != nil {
                insideFence.toggle()
            }
            result += before
            if insideFence {
                result += reply[whole]
            } else if let json = cardJSON(function: String(reply[name]), body: String(reply[body])) {
                if let last = result.last, last != "\n" { result += "\n" }
                result += "```\(AnswerComponent.tag)\n\(json)\n```\n"
            }
            // Otherwise an unreadable card call is dropped: its markup is never shown.
            cursor = whole.upperBound
        }
        return result + reply[cursor...]
    }

    /// A card call's parameters as one component object, if it is readable.
    private static func cardJSON(function: String, body: String) -> String? {
        guard let parameters = try? NSRegularExpression(pattern: #"<parameter=([^>\s]+)>\s*([\s\S]*?)\s*</parameter>"#) else { return nil }
        var object: [String: Any] = [:]
        for match in parameters.matches(in: body, range: NSRange(body.startIndex..., in: body)).prefix(16) {
            guard let key = Range(match.range(at: 1), in: body), let value = Range(match.range(at: 2), in: body) else { continue }
            object[String(body[key])] = parameter(String(body[value]))
        }
        object["type"] = function
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        let json = String(decoding: data, as: UTF8.self)
        return AnswerComponent.parse(json).isEmpty ? nil : json
    }

    /// A list as written, or the words themselves. Small models write 17,280,000
    /// for a number, which isn't JSON, and wrap a whole list in a second one.
    private static func parameter(_ raw: String) -> Any {
        guard raw.hasPrefix("[") else { return raw }
        let grouped = raw.replacingOccurrences(of: #"(:\s*)(\d{1,3}(?:,\d{3})+)(?=\s*[,}])"#, with: "$1\"$2\"", options: .regularExpression)
        for text in [raw, grouped] {
            guard var list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else { continue }
            while list.count == 1, let inner = list[0] as? [[Any]] { list = inner }
            return list
        }
        return raw
    }

    /// Wraps bare component JSON into proper fences. Small on-device models
    /// frequently skip the ```cards fence entirely and emit the JSON object
    /// straight into the reply (observed on Nemotron 3.5 Bolt 2B); without
    /// this pass the renderer never sees a code block and shows raw JSON.
    /// Only spans that parse as components are wrapped — tool-call markup,
    /// JSON-Mode replies, and example JSON stay untouched.
    static func fencingBareComponents(_ reply: String) -> String {
        // Line-segment pass: existing fences (component, code, diff…) pass
        // through verbatim — the .code branch owns them, and re-wrapping
        // their content would nest fences. Only text OUTSIDE any fence is
        // scanned for bare component JSON.
        var segments: [String] = []
        var plain = ""
        var fence: Fence? = nil
        var fenceBlock = ""

        func flushPlain() {
            guard !plain.isEmpty else { return }
            segments.append(scanForBareComponents(plain))
            plain = ""
        }

        for line in reply.components(separatedBy: "\n") {
            if fence != nil {
                fenceBlock += line + "\n"
                if fence!.closes(with: line) {
                    segments.append(fenceBlock)
                    fence = nil
                    fenceBlock = ""
                }
            } else if let f = Fence(line) {
                flushPlain()
                fence = f
                fenceBlock = line + "\n"
            } else {
                plain += line + "\n"
            }
        }
        flushPlain()
        if fence != nil { segments.append(fenceBlock) }   // unterminated fence
        // Every line entered a segment with its own "\n", so joining with ""
        // reconstructs the original text byte-for-byte (plus at most one
        // trailing newline when the reply lacked one).
        guard !segments.isEmpty else { return reply }
        var result = segments.joined()
        // The line pass appends "\n" after every line; drop the extra one so
        // a reply that had no trailing newline comes back unchanged.
        if !reply.hasSuffix("\n"), result.hasSuffix("\n") { result.removeLast() }
        return result
    }

    /// The actual scanner over fence-free text: a `{` that starts a line
    /// opens a balanced-brace span (string-literal aware); if the span parses
    /// as components it is wrapped in a ```cards fence, otherwise left as-is.
    private static func scanForBareComponents(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        while index < text.endIndex,
              let open = text[index...].firstIndex(of: "{") {
            let before = text[index..<open]
            // Component JSON starts where a paragraph would: at line start
            // or after whitespace, never glued to the end of a sentence.
            let lineStart = before.lastIndex(of: "\n")
                .map { text.index(after: $0) } ?? text.startIndex
            let linePrefix = text[lineStart..<open]
            guard linePrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                result += String(text[index...open])
                index = text.index(after: open)
                continue
            }
            var depth = 0
            var inString = false
            var escaped = false
            var cursor = open
            // Bound brace scanning to the maximum valid component size so
            // unfenced CSS/JS/HTML blocks with many `{` cannot degrade to O(N²).
            var scannedBytes = 0
            let maxScanBytes = AnswerComponent.maximumBlock + 2_048
            while cursor < text.endIndex, scannedBytes <= maxScanBytes {
                let ch = text[cursor]
                scannedBytes += ch.utf8.count
                if escaped {
                    escaped = false
                } else if ch == "\\" && inString {
                    escaped = true
                } else if ch == "\"" {
                    inString.toggle()
                } else if !inString {
                    if ch == "{" { depth += 1 }
                    if ch == "}" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                }
                cursor = text.index(after: cursor)
            }
            if depth == 0, cursor < text.endIndex {
                let candidate = String(text[open...cursor])
                if !AnswerComponent.parse(candidate).isEmpty {
                    result += before + "```cards\n" + candidate + "\n```"
                    index = text.index(after: cursor)
                    continue
                }
            }
            result += String(text[index...open])
            index = text.index(after: open)
        }
        result += String(text[index...])
        return result
    }

    /// Rewrites complete component blocks; other fences own their contents,
    /// including examples with smaller, nested fences.
    static func replacing(in reply: String, keepUnfinished: Bool = false,
                          acceptJSONFence: Bool = false,
                          _ words: (AnswerComponent) -> String) -> String {
        var output: [String] = []
        var fence: Fence?
        var saved: [String] = []
        for line in reply.components(separatedBy: "\n") {
            if let open = fence {
                if open.closes(with: line) {
                    let eligible = acceptJSONFence ? open.isCardOrJSON : open.isComponent
                    let parts = eligible
                        ? AnswerComponent.parse(saved.dropFirst().joined(separator: "\n"))
                        : []
                    output += parts.isEmpty ? saved + [line] : [parts.map(words).joined(separator: "\n\n")]
                    saved.removeAll(keepingCapacity: true)
                    fence = nil
                } else {
                    saved.append(line)
                }
            } else if let open = Fence(line) {
                fence = open
                saved.append(line)
            } else {
                output.append(line)
            }
        }
        if keepUnfinished || fence?.isComponent == false { output += saved }
        return output.joined(separator: "\n")
    }

    // MARK: Model instructions

    /// What an on-device model is told. Short: it is appended to a turn only
    /// when that turn asks for a chart, a table, a diagram, and similar — an
    /// 8K context window must not spend tokens on unused card grammar.
    static let deviceInstructions = """
    You CAN draw tables, charts, graphs, diagrams, flowcharts, timelines and checklists right now — never say you cannot draw or lack a tool. Drawing here means writing a fenced code block tagged cards holding one JSON object, NOT generating an image and NOT calling a tool. When the request asks for one, write that block as your answer instead of refusing or describing the structure in words. With at most one sentence before it. The shapes:
    {"type":"table","title":"…","columns":["…","…"],"rows":[["…","…"]]}
    {"type":"chart","kind":"bar","title":"…","unit":"…","points":[["label",12.5]]}
    {"type":"steps","title":"…","items":["…"]}
    {"type":"checklist","title":"…","items":["…"]}
    {"type":"diagram","kind":"flow","title":"…","nodes":[{"id":"a","label":"…"}],"edges":[["a","b"]]}
    Chart kinds: bar or line. Diagram kinds: flow (top-down) or tree (left-right); node shapes box or decision; edges may add a third short label. Tag the fence cards, never json. Each key appears once — write all nodes in one "nodes" array and all edges in one "edges" array. A diagram needs at least 3 named nodes connected by edges. At most 8 columns, 40 rows, 24 points, 14 nodes. The figures in a card come from this conversation or a tool result; when you make an example up, say in words that the figures are invented. For a plain answer, write no card.
    """

    /// What a hosted (Apple Private Cloud) model is told, only when the user
    /// turned cards on for it in Settings. Covers every card plus the
    /// interactive ones, whose results come back as the person's next message.
    static let hostedInstructions = """
    You can show part of an answer as a native card when that is clearly easier to read or to answer than sentences. Write each card in a fenced code block tagged cards (never json, never a plain block) that holds one JSON object, or an array of up to three:
    {"type":"table","title":"…","columns":["…","…"],"rows":[["…","…"]]}
    {"type":"chart","kind":"bar" or "line","title":"…","unit":"…","points":[["label",12.5]]}
    {"type":"facts","title":"…","rows":[["label","value"]]}
    {"type":"steps","title":"…","items":["…"]}
    {"type":"stats","items":[{"label":"…","value":"…","note":"…"}]}
    {"type":"meter","label":"…","value":0.62,"note":"…"}
    {"type":"checklist","title":"…","items":["…"]}
    {"type":"timeline","title":"…","items":[["when","what","note"]]}
    {"type":"note","tone":"tip" or "warning","text":"…"}
    {"type":"choices","title":"…","options":["…","…"]}
    {"type":"options","title":"…","items":[{"title":"…","detail":"…","facts":[["label","value"]],"action":"…"}]}
    {"type":"form","title":"…","fields":[{"label":"…","kind":"text" or "number" or "date" or "choice" or "toggle","options":["…"],"min":1,"max":10}],"submit":"…"}
    {"type":"diagram","kind":"flow" or "tree","title":"…","nodes":[{"id":"a","label":"…","shape":"box" or "decision" or "start"}],"edges":[["a","b","label?"]]}
    {"type":"compare","title":"…","left":{"label":"…","points":["…"]},"right":{"label":"…","points":["…"]}}
    What the person does comes to you as their next message, word for word: a tapped choice, an option's action, or a sent form as one "label: answer" line for each field. So write each choice and action as something they would say, and use a form when you need several things from them at once instead of asking one by one. A checklist's ticks are theirs alone. At most 8 columns, 40 rows, 24 points, 5 options, 6 fields, 14 nodes. Give at most one sentence before a card and never say a thing twice. The figures in a card come from this conversation or a tool result: when you make an example up, say in words that the figures are invented, and never name a source they did not come from. Do not repeat a card's content in words; add a sentence only for what the card does not say. For a plain answer, write no card.
    """

    // MARK: Keyword gate

    private static let cardWords: Set<String> = [
        "chart", "charts", "graph", "graphs", "pie", "table", "tables",
        "diagram", "diagrams", "flowchart", "flow", "mindmap", "mindmaps",
        "tree", "checklist", "checklists", "timeline", "timelines",
        "compare", "comparison", "comparisons", "pros", "cons", "versus", "vs",
    ]
    private static let cardStems = [
        "grafik", "tablo", "diyagram", "akis", "karne", "karsilastir",
        "karsilastirma", "zaman cizelge", "cizelge", "avantaj", "dezavantaj",
    ]

    /// Whether a request asks for one of the cards an on-device model can
    /// draw, English or Turkish. Conservative: a miss never hides a card —
    /// it only costs the short instruction block on that turn.
    static func wantsCards(_ request: String) -> Bool {
        let folded = request.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "ı", with: "i")
        let words = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return words.contains { word in
            cardWords.contains(word) || cardStems.contains { word.hasPrefix($0) }
        }
            || folded.contains("kontrol listesi")
            || folded.contains("karsi lastirma")
    }
}
