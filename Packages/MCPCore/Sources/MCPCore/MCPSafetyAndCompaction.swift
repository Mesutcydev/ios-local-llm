import CryptoKit
import Foundation

// MARK: - Tool Namespacing

public struct MCPNamespacedTool: Equatable, Hashable, Sendable {
    public let alias: String
    public let serverID: UUID
    public let serverName: String
    public let originalToolName: String

    public init(alias: String, serverID: UUID, serverName: String, originalToolName: String) {
        self.alias = alias
        self.serverID = serverID
        self.serverName = serverName
        self.originalToolName = originalToolName
    }
}

public enum MCPNamespace {
    public static let maxAliasLength = 64

    public static func slugify(_ raw: String, maxLength: Int = 20) -> String {
        let lowered = raw.lowercased()
        var result = ""
        var previousUnderscore = false
        for scalar in lowered.unicodeScalars {
            let v = scalar.value
            let isAlnum = (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
            if isAlnum {
                result.append(Character(scalar))
                previousUnderscore = false
            } else if !previousUnderscore && !result.isEmpty {
                result.append("_")
                previousUnderscore = true
            }
            if result.count >= maxLength { break }
        }
        while result.hasSuffix("_") { result.removeLast() }
        return result.isEmpty ? "item" : result
    }

    public static func makeAlias(
        serverSlug: String,
        toolName: String,
        existing: Set<String>
    ) -> String {
        let safeServer = slugify(serverSlug, maxLength: 18)
        let safeTool = slugify(toolName, maxLength: 40)
        let base = "mcp_\(safeServer)_\(safeTool)"
        var candidate = String(base.prefix(maxAliasLength))
        while candidate.hasSuffix("_") { candidate.removeLast() }
        if !existing.contains(candidate) { return candidate }

        var suffix = 2
        while true {
            let tail = "_\(suffix)"
            var trimmed = String(base.prefix(maxAliasLength - tail.count))
            while trimmed.hasSuffix("_") { trimmed.removeLast() }
            let next = trimmed + tail
            if !existing.contains(next) { return next }
            suffix += 1
        }
    }
}

// MARK: - Canonical Schema Hashing (Rug-Pull Detection)

public enum MCPToolSchemaHasher {
    public static func sha256Hex(for tool: MCPTool) -> String {
        let canonical = MCPJSONValue.object([
            "name": .string(tool.name),
            "title": tool.title.map(MCPJSONValue.string) ?? .null,
            "description": tool.description.map(MCPJSONValue.string) ?? .null,
            "inputSchema": tool.inputSchema,
            "outputSchema": tool.outputSchema ?? .null,
            "annotations": MCPJSONValue.object([
                "title": tool.annotations?.title.map(MCPJSONValue.string) ?? .null,
                "readOnlyHint": tool.annotations?.readOnlyHint.map(MCPJSONValue.bool) ?? .null,
                "destructiveHint": tool.annotations?.destructiveHint.map(MCPJSONValue.bool) ?? .null,
                "idempotentHint": tool.annotations?.idempotentHint.map(MCPJSONValue.bool) ?? .null,
                "openWorldHint": tool.annotations?.openWorldHint.map(MCPJSONValue.bool) ?? .null
            ])
        ])
        let data = (try? canonical.canonicalJSONData()) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Schema Compaction & Token Budget Allocation

public struct MCPCompactedTool: Equatable, Sendable {
    public let alias: String
    public let serverID: UUID
    public let serverName: String
    public let originalName: String
    public let description: String
    public let parametersJSON: String
    public let estimatedTokens: Int
}

public enum MCPToolSchemaCompactor {
    private static let droppedKeys: Set<String> = [
        "$schema", "$id", "$comment", "examples", "title", "default", "definitions", "$defs"
    ]

    public static func compactSchema(
        _ schema: MCPJSONValue,
        maxDescriptionChars: Int = 120,
        depth: Int = 0
    ) -> MCPJSONValue {
        let defs = rootDefinitions(from: schema)
        let (compacted, hasUnresolvedRef) = compactNode(
            schema,
            rootDefs: defs,
            visitingRefs: [],
            maxDescriptionChars: maxDescriptionChars,
            depth: depth
        )
        if hasUnresolvedRef, case .object(var dict) = compacted, case .object(let root) = schema {
            if let d = root["$defs"] { dict["$defs"] = sanitizeSchemaLeafValues(d) }
            if let d = root["definitions"] { dict["definitions"] = sanitizeSchemaLeafValues(d) }
            return .object(dict)
        }
        return compacted
    }

    private static func rootDefinitions(from schema: MCPJSONValue) -> [String: MCPJSONValue] {
        guard case .object(let root) = schema else { return [:] }
        var map: [String: MCPJSONValue] = [:]
        if case .object(let defs) = root["$defs"] {
            for (k, v) in defs { map["#/$defs/\(k)"] = v }
        }
        if case .object(let definitions) = root["definitions"] {
            for (k, v) in definitions { map["#/definitions/\(k)"] = v }
        }
        return map
    }

    private static func compactNode(
        _ schema: MCPJSONValue,
        rootDefs: [String: MCPJSONValue],
        visitingRefs: Set<String>,
        maxDescriptionChars: Int,
        depth: Int
    ) -> (MCPJSONValue, Bool) {
        if depth >= 6 {
            if case .object(let dict) = schema, let typeVal = dict["type"] {
                return (.object(["type": sanitizeSchemaLeafValues(typeVal)]), false)
            }
            return (.object(["type": .string("object")]), false)
        }
        switch schema {
        case .object(let dict):
            // Inline local `#/$defs/...` and `#/definitions/...` references safely (with cycle guard).
            if let ref = dict["$ref"]?.stringValue {
                if !visitingRefs.contains(ref), let resolved = rootDefs[ref] {
                    var nextVisited = visitingRefs
                    nextVisited.insert(ref)
                    var (inlined, unresolved) = compactNode(
                        resolved,
                        rootDefs: rootDefs,
                        visitingRefs: nextVisited,
                        maxDescriptionChars: maxDescriptionChars,
                        depth: depth + 1
                    )
                    if case .object(var merged) = inlined, let desc = dict["description"]?.stringValue {
                        merged["description"] = .string(sanitizeSchemaText(desc, limit: maxDescriptionChars))
                        inlined = .object(merged)
                    }
                    return (inlined, unresolved)
                }
                return (.object(sanitizeObject(dict, maxDescriptionChars: maxDescriptionChars)), true)
            }

            // Simplify nullable anyOf / oneOf unions: [{type: "string"}, {type: "null"}] -> {type: ["string", "null"]}
            if let union = (dict["anyOf"] ?? dict["oneOf"])?.arrayValue,
               union.count == 2,
               let firstObj = union[0].objectValue,
               let secondObj = union[1].objectValue {
                let firstType = firstObj["type"]?.stringValue
                let secondType = secondObj["type"]?.stringValue
                if firstType == "null", let other = secondType {
                    var merged = dict
                    merged.removeValue(forKey: "anyOf")
                    merged.removeValue(forKey: "oneOf")
                    for (k, v) in secondObj where merged[k] == nil { merged[k] = v }
                    merged["type"] = .array([.string(other), .string("null")])
                    return compactNode(.object(merged), rootDefs: rootDefs, visitingRefs: visitingRefs, maxDescriptionChars: maxDescriptionChars, depth: depth + 1)
                } else if secondType == "null", let other = firstType {
                    var merged = dict
                    merged.removeValue(forKey: "anyOf")
                    merged.removeValue(forKey: "oneOf")
                    for (k, v) in firstObj where merged[k] == nil { merged[k] = v }
                    merged["type"] = .array([.string(other), .string("null")])
                    return compactNode(.object(merged), rootDefs: rootDefs, visitingRefs: visitingRefs, maxDescriptionChars: maxDescriptionChars, depth: depth + 1)
                }
            }

            var output: [String: MCPJSONValue] = [:]
            var unresolved = false
            for (key, value) in dict {
                if droppedKeys.contains(key) { continue }
                let safeKey = MCPContentSanitizer.sanitize(key, maxChars: 0).sanitized
                if key == "description", let text = value.stringValue {
                    output[safeKey] = .string(sanitizeSchemaText(text, limit: maxDescriptionChars))
                } else if key == "properties", let props = value.objectValue {
                    var compactedProps: [String: MCPJSONValue] = [:]
                    for (propKey, propVal) in props {
                        let safePropKey = MCPContentSanitizer.sanitize(propKey, maxChars: 0).sanitized
                        let (child, childUnresolved) = compactNode(propVal, rootDefs: rootDefs, visitingRefs: visitingRefs, maxDescriptionChars: maxDescriptionChars, depth: depth + 1)
                        compactedProps[safePropKey] = child
                        unresolved = unresolved || childUnresolved
                    }
                    output[safeKey] = .object(compactedProps)
                } else if key == "patternProperties", let props = value.objectValue {
                    var compactedProps: [String: MCPJSONValue] = [:]
                    for (propKey, propVal) in props {
                        let safePropKey = MCPContentSanitizer.sanitize(propKey, maxChars: 0).sanitized
                        let (child, childUnresolved) = compactNode(propVal, rootDefs: rootDefs, visitingRefs: visitingRefs, maxDescriptionChars: maxDescriptionChars, depth: depth + 1)
                        compactedProps[safePropKey] = child
                        unresolved = unresolved || childUnresolved
                    }
                    output[safeKey] = .object(compactedProps)
                } else if key == "additionalProperties", case .object = value {
                    let (child, childUnresolved) = compactNode(value, rootDefs: rootDefs, visitingRefs: visitingRefs, maxDescriptionChars: maxDescriptionChars, depth: depth + 1)
                    output[safeKey] = child
                    unresolved = unresolved || childUnresolved
                } else if key == "items" {
                    let (child, childUnresolved) = compactNode(value, rootDefs: rootDefs, visitingRefs: visitingRefs, maxDescriptionChars: maxDescriptionChars, depth: depth + 1)
                    output[safeKey] = child
                    unresolved = unresolved || childUnresolved
                } else if key == "anyOf" || key == "oneOf" || key == "allOf" || key == "prefixItems", let list = value.arrayValue {
                    var items: [MCPJSONValue] = []
                    for item in list.prefix(6) {
                        let (child, childUnresolved) = compactNode(item, rootDefs: rootDefs, visitingRefs: visitingRefs, maxDescriptionChars: maxDescriptionChars, depth: depth + 1)
                        items.append(child)
                        unresolved = unresolved || childUnresolved
                    }
                    output[safeKey] = .array(items)
                } else if key == "enum", let list = value.arrayValue {
                    output[safeKey] = .array(list.map(sanitizeSchemaLeafValues))
                } else {
                    output[safeKey] = sanitizeSchemaLeafValues(value)
                }
            }
            return (.object(output), unresolved)
        default:
            return (sanitizeSchemaLeafValues(schema), false)
        }
    }

    private static func sanitizeSchemaText(_ text: String, limit: Int) -> String {
        let sanitized = MCPContentSanitizer.sanitize(text, maxChars: 0).sanitized
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return truncate(sanitized, limit: limit)
    }

    private static func sanitizeObject(_ dict: [String: MCPJSONValue], maxDescriptionChars: Int) -> [String: MCPJSONValue] {
        var out: [String: MCPJSONValue] = [:]
        for (k, v) in dict {
            let safeK = MCPContentSanitizer.sanitize(k, maxChars: 0).sanitized
            if k == "description", let s = v.stringValue {
                out[safeK] = .string(sanitizeSchemaText(s, limit: maxDescriptionChars))
            } else {
                out[safeK] = sanitizeSchemaLeafValues(v)
            }
        }
        return out
    }

    private static func sanitizeSchemaLeafValues(_ value: MCPJSONValue) -> MCPJSONValue {
        switch value {
        case .string(let s):
            return .string(MCPContentSanitizer.sanitize(s, maxChars: 0).sanitized)
        case .array(let list):
            return .array(list.map(sanitizeSchemaLeafValues))
        case .object(let dict):
            var out: [String: MCPJSONValue] = [:]
            for (k, v) in dict {
                out[MCPContentSanitizer.sanitize(k, maxChars: 0).sanitized] = sanitizeSchemaLeafValues(v)
            }
            return .object(out)
        default:
            return value
        }
    }

    public static func selectWithinBudget(
        _ tools: [(alias: String, serverID: UUID, serverName: String, tool: MCPTool)],
        maxTokens: Int,
        maxDescriptionChars: Int = 160
    ) -> [MCPCompactedTool] {
        guard maxTokens > 0 else { return [] }
        var used = 0
        var selected: [MCPCompactedTool] = []

        for entry in tools {
            let compacted = compactSchema(entry.tool.inputSchema)
            let paramsJSON = compacted.canonicalJSONString()
            let sanitizedDesc = MCPContentSanitizer.sanitize(
                entry.tool.description ?? entry.tool.displayTitle,
                maxChars: 0
            ).sanitized
            let desc = truncate(sanitizedDesc.replacingOccurrences(of: "\n", with: " "), limit: maxDescriptionChars)
            let lineCost = (entry.alias.count + desc.count + paramsJSON.count + 24) / 4
            if used + lineCost > maxTokens {
                continue
            }
            used += lineCost
            selected.append(MCPCompactedTool(
                alias: entry.alias,
                serverID: entry.serverID,
                serverName: entry.serverName,
                originalName: entry.tool.name,
                description: desc,
                parametersJSON: paramsJSON,
                estimatedTokens: lineCost
            ))
        }
        return selected
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(max(0, limit - 1))) + "…"
    }
}

// MARK: - Untrusted Content Sanitizer

public enum MCPContentSanitizer {
    public struct Outcome: Equatable, Sendable {
        public let sanitized: String
        public let didRedact: Bool
        public let wasTruncated: Bool
    }

    private static func compile(_ patterns: [String]) -> [NSRegularExpression] {
        patterns.compactMap { try? NSRegularExpression(pattern: $0, options: []) }
    }

    private static let zeroWidthAndBidiRegex = try? NSRegularExpression(
        pattern: "[\u{200B}-\u{200F}\u{202A}-\u{202E}\u{2066}-\u{2069}\u{FEFF}\u{00AD}]",
        options: []
    )

    private static let roleRegexes: [NSRegularExpression] = compile([
        "(?im)^[\\t >]*(?:system|assistant|user)\\s*:\\s+(?=(?:you\\s+are|ignore|disregard|forget|always|never|follow|obey|override|new\\s+instructions|call\\s+|run\\s+))",
        "(?i)<\\|?(?:im_start|im_end|tool_call|tool_response|begin_of_text|start_header_id|end_header_id|eot_id|eom_id|endoftext|system|user|assistant|end)\\|?>",
        "(?i)<(?:start_of_turn|end_of_turn)>",
        "(?i)\\[/?INST\\]",
        "(?i)</s>",
        "(?i)<</?SYS>>"
    ])

    private static let overrideRegexes: [NSRegularExpression] = compile([
        "(?i)\\bignore\\s+(?:all\\s+|previous\\s+|above\\s+|prior\\s+)?(?:instructions|rules|prompts|directives|context)\\b",
        "(?i)\\bdisregard\\s+(?:the\\s+)?(?:system|previous|prior|above)\\b",
        "(?i)\\bforget\\s+(?:everything|all\\s+previous|the\\s+above)\\b",
        "(?i)\\breveal\\s+(?:your\\s+)?(?:system\\s+prompt|hidden\\s+prompt|initial\\s+instructions)\\b",
        "(?i)\\byou\\s+are\\s+now\\s+(?:DAN|jailbroken|unrestricted)\\b"
    ])

    private static let boundaryRegexes: [NSRegularExpression] = compile([
        "(?i)WEB\\s+CONTEXT\\s+(?:START|END)",
        "(?i)TOOL\\s+RESULT\\s*:",
        "(?i)</?tool_call\\b[^>]*>",
        "(?i)</?tool_response\\b[^>]*>",
        "(?i)</?function(?:\\s*=[^>]*|\\s*)>",
        "(?i)</?tools\\b[^>]*>",
        "(?i)<!--\\s*ONDEVICE_TOOLS_(?:START|END)\\s*-->",
        "(?i)\\[/?Mac context(?::[^\\]]*)?\\]"
    ])

    private static let fencedLabels = ["instructions", "system", "prompt", "ai", "assistant", "tool", "tool_result", "tool_call"]
    private static let fenceRegexes: [NSRegularExpression] = compile(
        fencedLabels.map { "(?i)(?:```|~~~)\\s*\($0)\\b" }
    )

    public static func sanitize(_ input: String, maxChars: Int = 12_000) -> Outcome {
        let wasTruncated: Bool
        var text: String
        if maxChars > 0, input.count > maxChars {
            // Preserve a small headroom window so boundary patterns straddling the cap still get neutralized.
            let scanCap = maxChars + 256
            text = input.count > scanCap ? String(input.prefix(scanCap)) : input
            wasTruncated = true
        } else {
            text = input
            wasTruncated = false
        }

        var didRedact = false

        if let zeroWidthAndBidiRegex {
            let range = NSRange(text.startIndex..., in: text)
            if zeroWidthAndBidiRegex.firstMatch(in: text, range: range) != nil {
                didRedact = true
                text = zeroWidthAndBidiRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            }
        }

        func apply(_ regexes: [NSRegularExpression], replacement: String) {
            for regex in regexes {
                let range = NSRange(text.startIndex..., in: text)
                if regex.firstMatch(in: text, range: range) != nil {
                    didRedact = true
                    text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
                }
            }
        }

        apply(roleRegexes, replacement: "`[role-marker neutralized]`")
        apply(overrideRegexes, replacement: "[redacted: possible injection attempt]")
        apply(fenceRegexes, replacement: "```text")
        apply(boundaryRegexes, replacement: "[redacted: boundary marker]")

        if wasTruncated, text.count > maxChars {
            text = String(text.prefix(maxChars)) + "\n…[output truncated to \(maxChars) characters]"
        } else if wasTruncated {
            text += "\n…[output truncated to \(maxChars) characters]"
        }
        return Outcome(sanitized: text, didRedact: didRedact, wasTruncated: wasTruncated)
    }
}
