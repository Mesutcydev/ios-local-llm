import Foundation

// MARK: - Protocol Versions

public enum MCPProtocolVersion {
    public static let v2025_11_25 = "2025-11-25"
    public static let v2025_06_18 = "2025-06-18"
    public static let v2025_03_26 = "2025-03-26"
    public static let v2024_11_05 = "2024-11-05"

    public static let latest = v2025_11_25
    public static let supported: [String] = [
        v2025_11_25,
        v2025_06_18,
        v2025_03_26,
        v2024_11_05
    ]

    public static func isSupported(_ version: String) -> Bool {
        supported.contains(version)
    }
}

// MARK: - Implementation & Capabilities

public struct MCPImplementation: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let title: String?
    public let version: String

    public init(name: String, title: String? = nil, version: String) {
        self.name = name
        self.title = title
        self.version = version
    }
}

public struct MCPClientCapabilities: Codable, Equatable, Sendable {
    public struct Roots: Codable, Equatable, Sendable {
        public let listChanged: Bool?
        public init(listChanged: Bool? = true) { self.listChanged = listChanged }
    }

    public struct Sampling: Codable, Equatable, Sendable {
        public init() {}
    }

    public struct Elicitation: Codable, Equatable, Sendable {
        public struct EmptyObject: Codable, Equatable, Sendable {
            public init() {}
        }
        public let form: EmptyObject?
        public let url: EmptyObject?

        public init(form: Bool = true, url: Bool = true) {
            self.form = form ? EmptyObject() : nil
            self.url = url ? EmptyObject() : nil
        }
    }

    public let roots: Roots?
    public let sampling: Sampling?
    public let elicitation: Elicitation?
    public let experimental: [String: MCPJSONValue]?

    public init(
        roots: Roots? = nil,
        sampling: Sampling? = nil,
        elicitation: Elicitation? = nil,
        experimental: [String: MCPJSONValue]? = nil
    ) {
        self.roots = roots
        self.sampling = sampling
        self.elicitation = elicitation
        self.experimental = experimental
    }
}

public struct MCPServerCapabilities: Codable, Equatable, Sendable {
    public struct ListChangedCapability: Codable, Equatable, Sendable {
        public let listChanged: Bool?
        public init(listChanged: Bool? = nil) { self.listChanged = listChanged }
    }

    public struct ResourcesCapability: Codable, Equatable, Sendable {
        public let subscribe: Bool?
        public let listChanged: Bool?
        public init(subscribe: Bool? = nil, listChanged: Bool? = nil) {
            self.subscribe = subscribe
            self.listChanged = listChanged
        }
    }

    public struct EmptyCapability: Codable, Equatable, Sendable {
        public init() {}
    }

    public let tools: ListChangedCapability?
    public let resources: ResourcesCapability?
    public let prompts: ListChangedCapability?
    public let logging: EmptyCapability?
    public let completions: EmptyCapability?
    public let experimental: [String: MCPJSONValue]?

    public init(
        tools: ListChangedCapability? = nil,
        resources: ResourcesCapability? = nil,
        prompts: ListChangedCapability? = nil,
        logging: EmptyCapability? = nil,
        completions: EmptyCapability? = nil,
        experimental: [String: MCPJSONValue]? = nil
    ) {
        self.tools = tools
        self.resources = resources
        self.prompts = prompts
        self.logging = logging
        self.completions = completions
        self.experimental = experimental
    }

    public var supportsTools: Bool { tools != nil }
    public var supportsResources: Bool { resources != nil }
    public var supportsResourceSubscribe: Bool { resources?.subscribe == true }
    public var supportsPrompts: Bool { prompts != nil }
    public var supportsLogging: Bool { logging != nil }
    public var supportsCompletions: Bool { completions != nil }
}

public struct MCPInitializeParams: Codable, Equatable, Sendable {
    public let protocolVersion: String
    public let capabilities: MCPClientCapabilities
    public let clientInfo: MCPImplementation

    public init(
        protocolVersion: String = MCPProtocolVersion.latest,
        capabilities: MCPClientCapabilities = MCPClientCapabilities(),
        clientInfo: MCPImplementation
    ) {
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.clientInfo = clientInfo
    }
}

public struct MCPInitializeResult: Codable, Equatable, Sendable {
    public let protocolVersion: String
    public let capabilities: MCPServerCapabilities
    public let serverInfo: MCPImplementation
    public let instructions: String?

    public init(
        protocolVersion: String,
        capabilities: MCPServerCapabilities,
        serverInfo: MCPImplementation,
        instructions: String? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.serverInfo = serverInfo
        self.instructions = instructions
    }
}

// MARK: - Pagination

public struct MCPPaginatedResponse: Codable, Equatable, Sendable {
    public let nextCursor: String?
}

// MARK: - Content Blocks

public struct MCPResourceContents: Codable, Equatable, Hashable, Sendable {
    public let uri: String
    public let mimeType: String?
    public let text: String?
    public let blob: String?

    public init(uri: String, mimeType: String? = nil, text: String? = nil, blob: String? = nil) {
        self.uri = uri
        self.mimeType = mimeType
        self.text = text
        self.blob = blob
    }
}

public enum MCPContentBlock: Codable, Equatable, Hashable, Sendable {
    case text(String)
    case image(data: String, mimeType: String)
    case audio(data: String, mimeType: String)
    case resource(MCPResourceContents)
    case resourceLink(uri: String, name: String, title: String?, description: String?, mimeType: String?)

    private enum CodingKeys: String, CodingKey {
        case type, text, data, mimeType, resource, uri, name, title, description
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "image":
            self = .image(
                data: try container.decode(String.self, forKey: .data),
                mimeType: try container.decode(String.self, forKey: .mimeType)
            )
        case "audio":
            self = .audio(
                data: try container.decode(String.self, forKey: .data),
                mimeType: try container.decode(String.self, forKey: .mimeType)
            )
        case "resource":
            self = .resource(try container.decode(MCPResourceContents.self, forKey: .resource))
        case "resource_link":
            self = .resourceLink(
                uri: try container.decode(String.self, forKey: .uri),
                name: try container.decode(String.self, forKey: .name),
                title: try container.decodeIfPresent(String.self, forKey: .title),
                description: try container.decodeIfPresent(String.self, forKey: .description),
                mimeType: try container.decodeIfPresent(String.self, forKey: .mimeType)
            )
        default:
            // Preserve unknown content types safely as text summary instead of breaking decoding.
            self = .text("[Unsupported content type: \(type)]")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .image(let data, let mimeType):
            try container.encode("image", forKey: .type)
            try container.encode(data, forKey: .data)
            try container.encode(mimeType, forKey: .mimeType)
        case .audio(let data, let mimeType):
            try container.encode("audio", forKey: .type)
            try container.encode(data, forKey: .data)
            try container.encode(mimeType, forKey: .mimeType)
        case .resource(let contents):
            try container.encode("resource", forKey: .type)
            try container.encode(contents, forKey: .resource)
        case .resourceLink(let uri, let name, let title, let description, let mimeType):
            try container.encode("resource_link", forKey: .type)
            try container.encode(uri, forKey: .uri)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(title, forKey: .title)
            try container.encodeIfPresent(description, forKey: .description)
            try container.encodeIfPresent(mimeType, forKey: .mimeType)
        }
    }

    public var renderedText: String {
        switch self {
        case .text(let text):
            return text
        case .image(_, let mimeType):
            return "[Image content (\(mimeType))]"
        case .audio(_, let mimeType):
            return "[Audio content (\(mimeType))]"
        case .resource(let contents):
            if let text = contents.text {
                return "[\(contents.uri)]\n\(text)"
            }
            return "[Binary resource \(contents.uri) (\(contents.mimeType ?? "application/octet-stream"))]"
        case .resourceLink(let uri, let name, let title, let description, let mimeType):
            var parts = ["[Resource link: \(title ?? name) (\(uri))"]
            if let mimeType { parts.append("· \(mimeType)") }
            var line = parts.joined(separator: " ") + "]"
            if let description, !description.isEmpty { line += " — \(description)" }
            return line
        }
    }
}

// MARK: - Tools

public struct MCPToolAnnotations: Codable, Equatable, Hashable, Sendable {
    public let title: String?
    public let readOnlyHint: Bool?
    public let destructiveHint: Bool?
    public let idempotentHint: Bool?
    public let openWorldHint: Bool?

    public init(
        title: String? = nil,
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.title = title
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

public struct MCPTool: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let title: String?
    public let description: String?
    public let inputSchema: MCPJSONValue
    public let outputSchema: MCPJSONValue?
    public let annotations: MCPToolAnnotations?

    public init(
        name: String,
        title: String? = nil,
        description: String? = nil,
        inputSchema: MCPJSONValue = .object(["type": .string("object"), "properties": .object([:])]),
        outputSchema: MCPJSONValue? = nil,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }

    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let annTitle = annotations?.title, !annTitle.isEmpty { return annTitle }
        return name
    }
}

public struct MCPCallToolParams: Codable, Equatable, Sendable {
    public let name: String
    public let arguments: MCPJSONValue?
    public let _meta: [String: MCPJSONValue]?

    public init(name: String, arguments: MCPJSONValue? = nil, meta: [String: MCPJSONValue]? = nil) {
        self.name = name
        self.arguments = arguments
        self._meta = meta
    }
}

public struct MCPCallToolResult: Codable, Equatable, Sendable {
    public let content: [MCPContentBlock]
    public let structuredContent: MCPJSONValue?
    public let isError: Bool?

    public init(
        content: [MCPContentBlock],
        structuredContent: MCPJSONValue? = nil,
        isError: Bool? = nil
    ) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }

    public var renderedText: String {
        var parts = content.map(\.renderedText).filter { !$0.isEmpty }
        if let structuredContent {
            let rendered = structuredContent.canonicalJSONString()
            if !parts.contains(rendered) {
                parts.append(rendered)
            }
        }
        if parts.isEmpty {
            return isError == true ? "Tool reported an error without details." : "(empty tool result)"
        }
        return parts.joined(separator: "\n\n")
    }
}

public struct MCPListToolsResult: Codable, Equatable, Sendable {
    public let tools: [MCPTool]
    public let nextCursor: String?
}

// MARK: - Resources

public struct MCPResource: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { uri }
    public let uri: String
    public let name: String
    public let title: String?
    public let description: String?
    public let mimeType: String?
    public let size: Int64?

    public init(
        uri: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil,
        size: Int64? = nil
    ) {
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
        self.size = size
    }

    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return name
    }
}

public struct MCPResourceTemplate: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { uriTemplate }
    public let uriTemplate: String
    public let name: String
    public let title: String?
    public let description: String?
    public let mimeType: String?

    public init(
        uriTemplate: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil
    ) {
        self.uriTemplate = uriTemplate
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }

    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return name
    }

    /// Extracts RFC 6570 placeholder variable names in order of appearance.
    public var variableNames: [String] {
        var names: [String] = []
        var idx = uriTemplate.startIndex
        while let open = uriTemplate[idx...].firstIndex(of: "{") {
            let afterOpen = uriTemplate.index(after: open)
            guard let close = uriTemplate[afterOpen...].firstIndex(of: "}") else { break }
            let (_, specs) = Self.parseExpression(String(uriTemplate[afterOpen..<close]))
            for spec in specs {
                if !spec.name.isEmpty, !names.contains(spec.name) {
                    names.append(spec.name)
                }
            }
            idx = uriTemplate.index(after: close)
        }
        return names
    }

    /// Expands RFC 6570 URI templates supporting simple `{var}`, reserved `{+var}`,
    /// fragment `{#var}`, path `{/var}`, and query `{?a,b}` / `{&a,b}` expressions.
    /// Simple, path, and query expansions encode everything outside RFC 3986 `unreserved`
    /// (`A-Za-z0-9-._~`) so `/` and `../` cannot escape a path segment.
    public func expanding(values: [String: String]) -> String {
        var output = ""
        var idx = uriTemplate.startIndex
        while let open = uriTemplate[idx...].firstIndex(of: "{") {
            output.append(contentsOf: uriTemplate[idx..<open])
            let afterOpen = uriTemplate.index(after: open)
            guard let close = uriTemplate[afterOpen...].firstIndex(of: "}") else {
                output.append(contentsOf: uriTemplate[open...])
                return output
            }
            let rawExpr = String(uriTemplate[afterOpen..<close])
            let (op, specs) = Self.parseExpression(rawExpr)
            let isQuery = (op == "?" || op == "&")
            let allowsReserved = (op == "+" || op == "#")
            let lead: String
            let sep: String
            switch op {
            case "#": lead = "#"; sep = ","
            case ".": lead = "."; sep = "."
            case "/": lead = "/"; sep = "/"
            case ";": lead = ";"; sep = ";"
            case "?": lead = "?"; sep = "&"
            case "&": lead = "&"; sep = "&"
            default:  lead = "";  sep = ","
            }

            var rendered: [String] = []
            for spec in specs {
                guard let rawValue = values[spec.name] else { continue }
                if isQuery && rawValue.isEmpty && op == "?" {
                    rendered.append("\(spec.name)=")
                    continue
                }
                let sliced = spec.maxLength.map { String(rawValue.prefix($0)) } ?? rawValue
                if (op == nil || op == "+" || op == "#" || op == "/" || op == ".") && sliced.isEmpty {
                    continue
                }
                let encoded = allowsReserved
                    ? Self.encodeRFC3986Reserved(sliced)
                    : Self.encodeRFC3986Unreserved(sliced)
                if isQuery {
                    rendered.append("\(spec.name)=\(encoded)")
                } else if op == ";" {
                    rendered.append(encoded.isEmpty ? spec.name : "\(spec.name)=\(encoded)")
                } else {
                    rendered.append(encoded)
                }
            }

            if !rendered.isEmpty {
                output.append(lead)
                output.append(rendered.joined(separator: sep))
            }
            idx = uriTemplate.index(after: close)
        }
        output.append(contentsOf: uriTemplate[idx...])
        return output
    }

    private struct TemplateVarSpec {
        let name: String
        let maxLength: Int?
        let explode: Bool
    }

    private static func parseExpression(_ raw: String) -> (Character?, [TemplateVarSpec]) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return (nil, []) }
        let operators: Set<Character> = ["+", "#", ".", "/", ";", "?", "&"]
        let op: Character? = operators.contains(first) ? first : nil
        let body = op != nil ? String(trimmed.dropFirst()) : trimmed
        let specs: [TemplateVarSpec] = body.split(separator: ",").compactMap { piece in
            var token = piece.trimmingCharacters(in: .whitespaces)
            var explode = false
            var maxLength: Int?
            if token.hasSuffix("*") {
                explode = true
                token.removeLast()
            } else if let colon = token.firstIndex(of: ":") {
                let lenStr = String(token[token.index(after: colon)...])
                maxLength = Int(lenStr)
                token = String(token[..<colon])
            }
            guard !token.isEmpty else { return nil }
            return TemplateVarSpec(name: token, maxLength: maxLength, explode: explode)
        }
        return (op, specs)
    }

    private static let unreservedCharset: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static let unreservedPlusReservedCharset: CharacterSet = {
        var set = unreservedCharset
        set.insert(charactersIn: ":/?#[]@!$&'()*+,;=")
        return set
    }()

    private static func encodeRFC3986Unreserved(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharset) ?? value
    }

    private static func encodeRFC3986Reserved(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedPlusReservedCharset) ?? value
    }
}

public struct MCPListResourcesResult: Codable, Equatable, Sendable {
    public let resources: [MCPResource]
    public let nextCursor: String?
}

public struct MCPListResourceTemplatesResult: Codable, Equatable, Sendable {
    public let resourceTemplates: [MCPResourceTemplate]
    public let nextCursor: String?
}

public struct MCPReadResourceResult: Codable, Equatable, Sendable {
    public let contents: [MCPResourceContents]

    public var renderedText: String {
        contents.map { content in
            if let text = content.text { return text }
            return "[Binary resource \(content.uri) (\(content.mimeType ?? "application/octet-stream"))]"
        }.joined(separator: "\n\n")
    }
}

// MARK: - Prompts

public struct MCPPromptArgument: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let description: String?
    public let required: Bool?

    public init(name: String, description: String? = nil, required: Bool? = nil) {
        self.name = name
        self.description = description
        self.required = required
    }
}

public struct MCPPrompt: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let title: String?
    public let description: String?
    public let arguments: [MCPPromptArgument]?

    public init(
        name: String,
        title: String? = nil,
        description: String? = nil,
        arguments: [MCPPromptArgument]? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
    }

    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return name
    }
}

public struct MCPPromptMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: MCPContentBlock

    public init(role: String, content: MCPContentBlock) {
        self.role = role
        self.content = content
    }
}

public struct MCPListPromptsResult: Codable, Equatable, Sendable {
    public let prompts: [MCPPrompt]
    public let nextCursor: String?
}

public struct MCPGetPromptResult: Codable, Equatable, Sendable {
    public let description: String?
    public let messages: [MCPPromptMessage]

    public var combinedText: String {
        messages.map { msg in
            let body = msg.content.renderedText
            return msg.role == "user" ? body : "[\(msg.role)]\n\(body)"
        }.joined(separator: "\n\n")
    }
}

// MARK: - Completions

public enum MCPCompletionReference: Codable, Equatable, Sendable {
    case prompt(name: String)
    case resource(uri: String)

    private enum CodingKeys: String, CodingKey {
        case type, name, uri
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "ref/prompt":
            self = .prompt(name: try container.decode(String.self, forKey: .name))
        case "ref/resource":
            self = .resource(uri: try container.decode(String.self, forKey: .uri))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unsupported completion ref type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .prompt(let name):
            try container.encode("ref/prompt", forKey: .type)
            try container.encode(name, forKey: .name)
        case .resource(let uri):
            try container.encode("ref/resource", forKey: .type)
            try container.encode(uri, forKey: .uri)
        }
    }
}

public struct MCPCompletionArgument: Codable, Equatable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct MCPCompletionContext: Codable, Equatable, Sendable {
    public let arguments: [String: String]

    public init(arguments: [String: String]) {
        self.arguments = arguments
    }
}

public struct MCPCompletionResult: Codable, Equatable, Sendable {
    public struct CompletionValues: Codable, Equatable, Sendable {
        public let values: [String]
        public let total: Int?
        public let hasMore: Bool?

        public init(values: [String], total: Int? = nil, hasMore: Bool? = nil) {
            self.values = values
            self.total = total
            self.hasMore = hasMore
        }
    }

    public let completion: CompletionValues
}

// MARK: - Logging, Progress, and Cancellation

public enum MCPLogLevel: String, Codable, CaseIterable, Equatable, Sendable {
    case debug, info, notice, warning, error, critical, alert, emergency
}

public struct MCPLogMessage: Codable, Equatable, Sendable {
    public let level: MCPLogLevel
    public let logger: String?
    public let data: MCPJSONValue

    public init(level: MCPLogLevel, logger: String? = nil, data: MCPJSONValue) {
        self.level = level
        self.logger = logger
        self.data = data
    }
}

public enum MCPProgressToken: Codable, Equatable, Hashable, Sendable {
    case int(Int64)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Progress token must be an integer or string"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }
}

public struct MCPProgressNotification: Codable, Equatable, Sendable {
    public let progressToken: MCPProgressToken
    public let progress: Double
    public let total: Double?
    public let message: String?

    public init(progressToken: MCPProgressToken, progress: Double, total: Double? = nil, message: String? = nil) {
        self.progressToken = progressToken
        self.progress = progress
        self.total = total
        self.message = message
    }
}

public struct MCPCancellableNotification: Codable, Equatable, Sendable {
    public let requestId: JSONRPCID
    public let reason: String?

    public init(requestId: JSONRPCID, reason: String? = nil) {
        self.requestId = requestId
        self.reason = reason
    }
}

public struct MCPResourceUpdatedNotification: Codable, Equatable, Sendable {
    public let uri: String
}

// MARK: - Server -> Client: Roots, Sampling, Elicitation

public struct MCPRoot: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { uri }
    public let uri: String
    public let name: String?

    public init(uri: String, name: String? = nil) {
        self.uri = uri
        self.name = name
    }
}

public struct MCPListRootsResult: Codable, Equatable, Sendable {
    public let roots: [MCPRoot]
    public init(roots: [MCPRoot]) { self.roots = roots }
}

public struct MCPSamplingMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: MCPContentBlock

    public init(role: String, content: MCPContentBlock) {
        self.role = role
        self.content = content
    }
}

public struct MCPModelPreferences: Codable, Equatable, Sendable {
    public struct Hint: Codable, Equatable, Sendable {
        public let name: String?
        public init(name: String? = nil) { self.name = name }
    }

    public let hints: [Hint]?
    public let costPriority: Double?
    public let speedPriority: Double?
    public let intelligencePriority: Double?

    public init(
        hints: [Hint]? = nil,
        costPriority: Double? = nil,
        speedPriority: Double? = nil,
        intelligencePriority: Double? = nil
    ) {
        self.hints = hints
        self.costPriority = costPriority
        self.speedPriority = speedPriority
        self.intelligencePriority = intelligencePriority
    }
}

public struct MCPSamplingCreateMessageParams: Codable, Equatable, Sendable {
    public let messages: [MCPSamplingMessage]
    public let modelPreferences: MCPModelPreferences?
    public let systemPrompt: String?
    public let includeContext: String?
    public let temperature: Double?
    public let maxTokens: Int
    public let stopSequences: [String]?
    public let metadata: MCPJSONValue?

    public init(
        messages: [MCPSamplingMessage],
        modelPreferences: MCPModelPreferences? = nil,
        systemPrompt: String? = nil,
        includeContext: String? = nil,
        temperature: Double? = nil,
        maxTokens: Int,
        stopSequences: [String]? = nil,
        metadata: MCPJSONValue? = nil
    ) {
        self.messages = messages
        self.modelPreferences = modelPreferences
        self.systemPrompt = systemPrompt
        self.includeContext = includeContext
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.stopSequences = stopSequences
        self.metadata = metadata
    }
}

public struct MCPSamplingCreateMessageResult: Codable, Equatable, Sendable {
    public let role: String
    public let content: MCPContentBlock
    public let model: String
    public let stopReason: String?

    public init(
        role: String = "assistant",
        content: MCPContentBlock,
        model: String,
        stopReason: String? = "endTurn"
    ) {
        self.role = role
        self.content = content
        self.model = model
        self.stopReason = stopReason
    }
}

public enum MCPElicitationMode: String, Codable, Equatable, Sendable {
    case form
    case url
}

public struct MCPElicitationCreateParams: Codable, Equatable, Sendable {
    public let mode: MCPElicitationMode?
    public let message: String
    public let requestedSchema: MCPJSONValue?
    public let url: String?
    public let elicitationId: String?

    public var effectiveMode: MCPElicitationMode {
        if let mode { return mode }
        return url != nil ? .url : .form
    }

    public init(
        mode: MCPElicitationMode? = .form,
        message: String,
        requestedSchema: MCPJSONValue? = nil,
        url: String? = nil,
        elicitationId: String? = nil
    ) {
        self.mode = mode
        self.message = message
        self.requestedSchema = requestedSchema
        self.url = url
        self.elicitationId = elicitationId
    }
}

public enum MCPElicitationAction: String, Codable, Equatable, Sendable {
    case accept
    case decline
    case cancel
}

public struct MCPElicitationResult: Codable, Equatable, Sendable {
    public let action: MCPElicitationAction
    public let content: [String: MCPJSONValue]?

    public init(action: MCPElicitationAction, content: [String: MCPJSONValue]? = nil) {
        self.action = action
        self.content = content
    }
}
