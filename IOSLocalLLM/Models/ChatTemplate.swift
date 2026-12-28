import Foundation

// MARK: - Assistant output cleanup

/// Removes small prompt-boundary artifacts emitted by some converted local
/// models. Keep this deliberately narrow: normal answer text must pass through
/// unchanged.
enum AssistantOutputSanitizer {
    static func clean(_ output: String) -> String {
        // Some converted local models emit the chat template's special tokens
        // as literal text (a Nemotron GGUF rendered a trailing <|im_end|>
        // inside the answer). Strip only the chat-control family — never the
        // `<think>` / `</think>` markers: parseBlocks splits on those downstream.
        let output = output
            .replacingOccurrences(of: "<|im_end|>", with: "")
            .replacingOccurrences(of: "<|im_start|>", with: "")
            .replacingOccurrences(of: "<|end|>", with: "")
            .replacingOccurrences(of: "<|eot_id|>", with: "")
        var lines = output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        lines.removeAll { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lowered = trimmed.lowercased()
            return lowered == "assistant: off."
                || lowered == "assistant: off"
        }

        // Some small models leak the chat template's role boundaries as bare
        // lowercase lines ("user", "assistant", "system") after a completed
        // block and then answer their own turn (observed on Nemotron 2B after
        // a component block). Keep the heuristic strict so legitimate prose,
        // capitalized headings ("User" / "System"), or plain role lists
        // ("system\nuser\nassistant") are never truncated.
        func isFenceMarker(_ line: String) -> (marker: Character, length: Int)? {
            let indent = line.prefix(while: { $0 == " " }).count
            guard indent <= 3 else { return nil }
            let trimmed = line.dropFirst(indent)
            guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
            let length = trimmed.prefix(while: { $0 == marker }).count
            return length >= 3 ? (marker, length) : nil
        }
        func isBareRoleLine(_ trimmed: String) -> Bool {
            trimmed == "user" || trimmed == "assistant" || trimmed == "system"
        }
        var cutAt: Array<String>.Index? = nil
        var fenceMarker: Character? = nil
        var fenceLength = 0
        var hasContentBefore = false
        var prevWasBoundary = false
        for (offset, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fenceMarker {
                if let close = isFenceMarker(line),
                   close.marker == marker, close.length >= fenceLength,
                   trimmed.count == close.length {
                    fenceMarker = nil
                    fenceLength = 0
                    prevWasBoundary = true
                }
                continue
            }
            if let open = isFenceMarker(line) {
                fenceMarker = open.marker
                fenceLength = open.length
                hasContentBefore = true
                prevWasBoundary = false
                continue
            }
            if trimmed.isEmpty {
                prevWasBoundary = true
                continue
            }
            if hasContentBefore, prevWasBoundary, isBareRoleLine(trimmed) {
                let nextNonEmpty = lines[(offset + 1)...]
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty }
                // Don't cut a list of role names like "system\nuser\nassistant".
                if nextNonEmpty == nil || !isBareRoleLine(nextNonEmpty!) {
                    cutAt = lines.index(lines.startIndex, offsetBy: offset)
                    break
                }
            }
            hasContentBefore = true
            prevWasBoundary = false
        }
        if let cutIndex = cutAt {
            lines.removeSubrange(cutIndex...)
            while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                lines.removeLast()
            }
        }

        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeFirst()
        }
        if lines.first?.trimmingCharacters(in: .whitespaces) == "." {
            lines.removeFirst()
            while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                lines.removeFirst()
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Foundation's full Markdown parser treats a single newline as a soft
    /// break and may collapse it without leaving visible separation. Local
    /// models frequently use single newlines for compact lists, so promote
    /// those boundaries to Markdown hard breaks while leaving blank-line
    /// paragraph boundaries unchanged.
    static func preservingLineBreaksForMarkdown(_ output: String) -> String {
        let repaired = repairingRunTogetherBoundaries(in: output)
        let lines = repaired
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        guard lines.count > 1 else { return repaired }

        var result = ""
        for index in lines.indices {
            let line = lines[index]
            result += line
            guard index < lines.index(before: lines.endIndex) else { continue }

            let next = lines[lines.index(after: index)]
            if !line.isEmpty, !next.isEmpty, !line.hasSuffix("  ") {
                result += "  "
            }
            result += "\n"
        }
        return result
    }

    private static let boundaryRegexes: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            (#"([.!?])([A-Z])"#, "$1\n\n$2"),
            (#"([.!?])([—–]{1,3})([A-Z])"#, "$1\n\n—$3"),
            (#":([A-Z])"#, ":\n$1"),
            (#"\)([A-Z])"#, ")\n$1"),
            (
                #"([a-z0-9])((?:Any|Approximate|Based|Calculations|Chip|City|Current|Description|Document|Draft|Elements|Email|Find|Help|Important|Instagram|It|Just|Keep|Key|Let|Memory|Model|Navigation|North|Note|Once|Or|Original|Please|Pricing|Product|Prompt|Provide|Purpose|Removals|Searching|Set|Something|Step|Stock|Storage|Submit|Temperature|The|This|Uses|Visible|Website|West|What|Working|Works|Would|You|Your)\b)"#,
                "$1\n$2"
            ),
            (
                #"([A-Z]{2,})(?=(?:Chip|Description|Elements|Memory|Model|Navigation|Note|Pricing|Product|Stock|Storage|Visible|Website)\b)"#,
                "$1\n"
            ),
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    /// Some small converted models omit whitespace at semantic boundaries
    /// even though their token stream looked acceptable while arriving.
    /// Repair only strong prose signals here; fenced code is separated before
    /// this formatter is called, so identifiers and source code stay intact.
    private static func repairingRunTogetherBoundaries(in output: String) -> String {
        var repaired = output
        for (regex, template) in boundaryRegexes {
            let range = NSRange(repaired.startIndex..., in: repaired)
            repaired = regex.stringByReplacingMatches(
                in: repaired,
                range: range,
                withTemplate: template
            )
        }
        return repaired
    }
}

// MARK: - Assistant Markdown blocks

/// One block of a rendered assistant answer.
struct AssistantMarkdownBlock: Equatable {
    enum Kind: Equatable {
        case paragraph
        case header(Int)
        case listItem(ordered: Bool, ordinal: Int, depth: Int)
        case quote
        case code
    }

    var kind: Kind
    var text: AttributedString
}

/// SwiftUI's `Text` shows inline styling (bold, italic, code, links) but
/// ignores Markdown block structure: headings, paragraphs and list items all
/// lose their line breaks and run together ("Trench WarfareWhat it was").
/// Parse once with Foundation's full Markdown, then split the result into
/// blocks by presentation intent so the view can lay each one out itself.
enum AssistantMarkdownBlocks {
    static func parse(_ source: String) -> [AssistantMarkdownBlock] {
        guard let attributed = try? AttributedString(
            markdown: source,
            options: .init(
                interpretedSyntax: .full,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) else {
            return [AssistantMarkdownBlock(kind: .paragraph, text: AttributedString(source))]
        }

        struct Pending {
            var key: [Int]
            var block: AssistantMarkdownBlock
            var cell: Int?
        }
        var pending: [Pending] = []

        for run in attributed.runs {
            let components = run.presentationIntent?.components ?? []
            var piece = AttributedString(attributed[run.range])
            piece.presentationIntent = nil

            var header: Int?
            var ordinal: Int?
            var itemIsOrdered: Bool?
            var listDepth = 0
            var isQuote = false
            var isCode = false
            var cell: Int?
            var rowIdentity: Int?
            for component in components {
                switch component.kind {
                case .header(let level): header = level
                case .listItem(let value):
                    if ordinal == nil { ordinal = value }   // innermost item wins
                case .orderedList, .unorderedList:
                    listDepth += 1
                    if ordinal != nil, itemIsOrdered == nil {
                        if case .orderedList = component.kind { itemIsOrdered = true } else { itemIsOrdered = false }
                    }
                case .blockQuote: isQuote = true
                case .codeBlock: isCode = true
                case .tableCell(let column): cell = column
                case .tableRow, .tableHeaderRow: rowIdentity = component.identity
                default: break
                }
            }

            let kind: AssistantMarkdownBlock.Kind
            if let header {
                kind = .header(header)
            } else if let ordinal {
                kind = .listItem(ordered: itemIsOrdered ?? false, ordinal: ordinal, depth: max(listDepth, 1))
            } else if isCode {
                kind = .code
            } else if isQuote {
                kind = .quote
            } else {
                kind = .paragraph
            }

            // A table row becomes one line with its cells separated by " | ".
            let key = rowIdentity.map { [$0] } ?? (components.isEmpty ? [-1] : components.map(\.identity))
            if let last = pending.indices.last, pending[last].key == key {
                if let cell, let previous = pending[last].cell, cell != previous {
                    pending[last].block.text += AttributedString("  |  ")
                }
                pending[last].block.text += piece
                pending[last].cell = cell ?? pending[last].cell
            } else {
                pending.append(Pending(key: key, block: AssistantMarkdownBlock(kind: kind, text: piece), cell: cell))
            }
        }
        return pending.map(\.block)
    }
}

// MARK: - Image grounding handoff cleanup

/// Cleans text produced by one local model before it is embedded inside
/// another model's chat template. Vision runtimes can occasionally surface
/// their own role/end tokens as ordinary text; passing those through verbatim
/// can close the receiving model's user turn and make it emit EOS immediately.
enum ImageGroundingSanitizer {
    static func clean(_ output: String) -> String {
        var cleaned = output
            .replacingOccurrences(of: "\r\n", with: "\n")

        let controlPatterns = [
            #"<\|[^>\n]{1,80}\|>"#,
            #"</?s>"#,
            #"<end_of_(?:utterance|turn)>"#,
            #"\[/?INST\]"#,
            #"<<\/?SYS>>"#,
        ]
        for pattern in controlPatterns {
            cleaned = cleaned.replacingOccurrences(
                of: pattern,
                with: " ",
                options: .regularExpression
            )
        }

        cleaned = cleaned.replacingOccurrences(
            of: #"(?im)^\s*(?:assistant|system|user)\s*:?\s*$\n?"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"(?im)^\s*(?:assistant|system|user)\s*:\s*"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"[ \t]+\n"#,
            with: "\n",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"\n{3,}"#,
            with: "\n\n",
            options: .regularExpression
        )
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - ChatTemplate
// Describes the prompt formatting rules for a specific model family.
// Used to properly format conversation history before tokenization.
// Different model families (Qwen, Llama, Gemma, Phi) use different
// control tokens and formatting conventions.

struct ChatTemplate: Codable, Hashable {
    /// Template format identifier: "chatml", "qwen35", "qwen4", "minicpm5", "lfm3", "lfm3_audio", "llama3", "gemma", "phi", "custom"
    let format: String
    /// Opening tag for a system message turn (e.g. "<|im_start|>system\n")
    let systemPrefix: String
    /// Closing tag for a system message (e.g. "<|im_end|>")
    let systemSuffix: String
    /// Opening tag for a user message turn
    let userPrefix: String
    let userSuffix: String
    /// Opening tag for the assistant message turn
    let assistantPrefix: String
    let assistantSuffix: String
    /// The prompt suffix that tells the model to start generating
    /// (e.g. "<|im_start|>assistant\n" for ChatML)
    let generationPrompt: String
    /// Whether the model supports a "thinking" mode toggle
    let supportsThinking: Bool
    /// Optional tag to suppress thinking (e.g. "/no_think" for Qwen3)
    let noThinkTag: String?
    /// Optional tag to enable thinking (e.g. "/think" for Qwen3)
    let thinkTag: String?
    /// Extra end-of-sequence tokens beyond the standard ones
    let extraEOSTokens: [String]

    // MARK: - Built-in templates

    /// ChatML — used by Qwen2.5, Qwen3, and many Chinese models.
    static let chatML = ChatTemplate(
        format: "chatml",
        systemPrefix: "<|im_start|>system\n",
        systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n",
        userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n",
        assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n",
        supportsThinking: true,
        noThinkTag: " /no_think",
        thinkTag: " /think",
        extraEOSTokens: ["<|im_end|>"]
    )

    /// Qwen 3.5 hybrid-attention models use ChatML turns but start every
    /// assistant response with an explicit thinking block. Bonsai 27B keeps
    /// this tokenizer contract even though its repository name omits Qwen.
    static let qwen35 = ChatTemplate(
        format: "qwen35",
        systemPrefix: "<|im_start|>system\n",
        systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n",
        userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n",
        assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n",
        supportsThinking: true,
        noThinkTag: "<think>\n\n</think>\n\n",
        thinkTag: "<think>\n",
        extraEOSTokens: ["<|im_end|>"]
    )

    /// Qwen 4 hybrid-attention / MoE models use ChatML turns with compact
    /// reasoning delimiters (`<think>` / `<think></think>`, no extra newlines)
    /// and a dedicated `<|im_start|>tool` role, matching llama.cpp's
    /// `Qwen4-35B-A3B.jinja`.
    static let qwen4 = ChatTemplate(
        format: "qwen4",
        systemPrefix: "<|im_start|>system\n",
        systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n",
        userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n",
        assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n",
        supportsThinking: true,
        noThinkTag: "<think></think>",
        thinkTag: "<think>",
        extraEOSTokens: ["<|im_end|>"]
    )

    /// MiniCPM5-15B-A2.5B (`minicpm5_moe`) uses ChatML turns with spaced
    /// reasoning delimiters (`<think>\n` / `<think>\n\n</think>\n\n`) and
    /// `<tool_response>` user turns matching OpenBMB's `chat_template.jinja`.
    /// Official GGUFs set `tokenizer.ggml.add_bos_token = true`, so `<s>` is
    /// added by llama.cpp tokenization rather than prefixed here.
    static let minicpm5 = ChatTemplate(
        format: "minicpm5",
        systemPrefix: "<|im_start|>system\n",
        systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n",
        userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n",
        assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n",
        supportsThinking: true,
        noThinkTag: "<think>\n\n</think>\n\n",
        thinkTag: "<think>\n",
        extraEOSTokens: ["<|im_end|>"]
    )

    /// Llama 3 — uses <|begin_of_text|> and <|eot_id|>
    static let llama3 = ChatTemplate(
        format: "llama3",
        systemPrefix: "<|start_header_id|>system<|end_header_id|>\n\n",
        systemSuffix: "<|eot_id|>",
        userPrefix: "<|start_header_id|>user<|end_header_id|>\n\n",
        userSuffix: "<|eot_id|>",
        assistantPrefix: "<|start_header_id|>assistant<|end_header_id|>\n\n",
        assistantSuffix: "<|eot_id|>",
        generationPrompt: "<|start_header_id|>assistant<|end_header_id|>\n\n",
        supportsThinking: false,
        noThinkTag: nil,
        thinkTag: nil,
        extraEOSTokens: ["<|eot_id|>"]
    )

    /// Gemma — uses <bos>, user/nmodel turns
    static let gemma = ChatTemplate(
        format: "gemma",
        systemPrefix: "",
        systemSuffix: "",
        userPrefix: "<start_of_turn>user\n",
        userSuffix: "<end_of_turn>\n",
        assistantPrefix: "<start_of_turn>model\n",
        assistantSuffix: "<end_of_turn>\n",
        generationPrompt: "<start_of_turn>model\n",
        supportsThinking: false,
        noThinkTag: nil,
        thinkTag: nil,
        extraEOSTokens: ["<end_of_turn>"]
    )

    /// Phi — uses <|user|>, <|assistant|>, <|system|>
    static let phi = ChatTemplate(
        format: "phi",
        systemPrefix: "<|system|>\n",
        systemSuffix: "<|end|>\n",
        userPrefix: "<|user|>\n",
        userSuffix: "<|end|>\n",
        assistantPrefix: "<|assistant|>\n",
        assistantSuffix: "<|end|>\n",
        generationPrompt: "<|assistant|>\n",
        supportsThinking: false,
        noThinkTag: nil,
        thinkTag: nil,
        extraEOSTokens: ["<|end|>", "<|endoftext|>"]
    )

    /// Generic / unknown — fallback to ChatML which is the most widely used.
    static let generic = ChatTemplate(
        format: "generic",
        systemPrefix: "<|im_start|>system\n",
        systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n",
        userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n",
        assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n",
        supportsThinking: false,
        noThinkTag: nil,
        thinkTag: nil,
        extraEOSTokens: ["<|im_end|>"]
    )

    // MARK: - Resolution

    /// LFM3 uses ChatML with an explicit reasoning prefix, not Qwen's
    /// /think commands. The official GGUF disables automatic BOS insertion.
    static let lfm3 = ChatTemplate(
        format: "lfm3",
        systemPrefix: "<|im_start|>system\n",
        systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n",
        userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n",
        assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n",
        supportsThinking: true,
        noThinkTag: "<think></think>",
        thinkTag: "<think>",
        extraEOSTokens: ["<|im_end|>"]
    )

    /// The shipped LFM3-Audio checkpoint's default template ends the turn with
    /// a bare assistant cue and carries no reasoning tag at all.
    static let lfm3Audio = ChatTemplate(
        format: "lfm3_audio",
        systemPrefix: "<|im_start|>system\n", systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n", userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n", assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n", supportsThinking: false,
        noThinkTag: nil, thinkTag: nil, extraEOSTokens: ["<|im_end|>"]
    )

    /// Omni keeps the text checkpoint's non-reasoning cue even though it is
    /// driven through the Audio pipeline. It is never offered as thinking.
    static let lfm3Omni = ChatTemplate(
        format: "lfm3_omni",
        systemPrefix: "<|im_start|>system\n", systemSuffix: "<|im_end|>\n",
        userPrefix: "<|im_start|>user\n", userSuffix: "<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n", assistantSuffix: "<|im_end|>\n",
        generationPrompt: "<|im_start|>assistant\n<think></think>", supportsThinking: false,
        noThinkTag: nil, thinkTag: nil, extraEOSTokens: ["<|im_end|>"]
    )

    /// Detect the best template for a model based on its repo ID or display name.
    static func detect(for repoID: String) -> ChatTemplate {
        let lower = repoID.lowercased()
        if lower.contains("lfm3-audio") { return .lfm3Audio }
        if lower.contains("lfm3-omni") { return .lfm3Omni }
        if lower.contains("lfm3") { return .lfm3 }
        // Pack of Pups is a Qwen4-35B-A3B fine-tune that ships Qwen 4's template.
        if lower.contains("qwen4") || lower.contains("qwen-4") || lower.contains("qwen_4")
            || lower.contains("pack-of-pups") {
            return .qwen4
        }
        if lower.contains("minicpm5") || lower.contains("minicpm-5") || lower.contains("minicpm_5") {
            return .minicpm5
        }
        if lower.contains("qwen3.5") || lower.contains("qwen3_5")
            || lower.contains("ornith")
            || (lower.contains("bonsai") && lower.contains("27b")) {
            return .qwen35
        }
        if lower.contains("bonsai") { return .chatML }
        if lower.contains("qwen")   { return .chatML }
        if lower.contains("llama")  { return .llama3 }
        if lower.contains("gemma")  { return .gemma }
        if lower.contains("phi")    { return .phi }
        if lower.contains("smol")   { return .chatML }
        return .generic
    }

    /// Whether the chat template shipped in `directory` reads
    /// `enable_thinking`. Returns `nil` when the folder carries no JSON/Jinja
    /// template (e.g. standalone GGUF or Core AI packs).
    static func readsThinkingSwitch(in directory: URL) -> Bool? {
        var templates: [String] = []
        if let jinja = try? String(contentsOf: directory.appendingPathComponent("chat_template.jinja"), encoding: .utf8) {
            templates.append(jinja)
        }
        for name in ["tokenizer_config.json", "chat_template.json"] {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if let template = json["chat_template"] as? String {
                templates.append(template)
            } else if let named = json["chat_template"] as? [[String: Any]] {
                templates += named.compactMap { $0["template"] as? String }
            }
        }
        return templates.isEmpty ? nil : templates.contains { $0.contains("enable_thinking") }
    }

    // MARK: - Formatting

    /// Format an array of ChatMessage into the model's prompt format.
    func format(
        messages: [ChatMessage],
        enableThinking: Bool = false,
        leaveLastAssistantOpen: Bool = false,
        inputBudgetTokens: Int? = nil
    ) -> String {
        let isLFM3 = format.hasPrefix("lfm3")
        let isQwen4 = format == "qwen4"
        let isMiniCPM5 = format == "minicpm5"
        var parts: [String] = isLFM3 ? ["<|startoftext|>"]
            : isQwen4 ? [Self.qwen4EffortTurn(thinking: supportsThinking && enableThinking)] : []
        var pendingSystem: [String] = []

        func flushPendingSystem(into userContent: String) -> String {
            guard !pendingSystem.isEmpty else { return userContent }
            let system = pendingSystem.joined(separator: "\n\n")
            pendingSystem.removeAll()
            let trimmedUser = userContent.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedUser.isEmpty ? system : system + "\n\n" + userContent
        }

        func emitUserTurn(_ content: String) {
            parts.append("\(userPrefix)\(content)\(userSuffix)")
        }

        // LFM3 renders tool results as tool turns, so they are not the user's turn.
        func isLFM3ToolResult(_ msg: ChatMessage) -> Bool {
            isLFM3 && msg.role == .user && (msg.contentForModel.hasPrefix("[Tool result")
                || msg.contentForModel.hasPrefix("```tool_result")
                || msg.contentForModel.hasPrefix("TOOL RESULT:"))
        }

        // Chat drops the model's call turn from the transcript and keeps the
        // call on its result; replay it so LFM3 sees call → response, as trained.
        func emitLFM3ToolResponse(_ msg: ChatMessage, at index: Int) {
            if index == 0 || messages[index - 1].role != .assistant,
               let json = msg.toolCallJSON, let call = LFM3ToolCodec.nativeCall(json: json) {
                let cue = self.format == "lfm3_audio" ? "" : "<think></think>"
                parts.append("\(assistantPrefix)\(cue)\(call)\(assistantSuffix)")
            }
            parts.append("<|im_start|>tool\n<tool_response>\n\(msg.contentForModel)\n</tool_response><|im_end|>\n")
        }

        let lastIndex = messages.indices.last
        let lastUserIndex = messages.lastIndex(where: { $0.role == .user && !isLFM3ToolResult($0) })
        let openLastAssistant = leaveLastAssistantOpen && messages.last?.role == .assistant

        for (index, msg) in messages.enumerated() {
            switch msg.role {
            case .system:
                if !systemPrefix.isEmpty {
                    let content: String
                    if isLFM3 {
                        let tools = ToolRegistry.shared.lfm3Tools(
                            includeMCP: true,
                            inputBudgetTokens: inputBudgetTokens
                        )
                        let mcpSummary = ToolRegistry.shared.lfm3MCPSummary(
                            includeMCP: true,
                            inputBudgetTokens: inputBudgetTokens,
                            includedDefinitions: tools
                        )
                        content = ToolPromptBuilder.replacingToolAddendum(
                            in: msg.contentForModel,
                            with: LFM3ToolCodec.instructions(tools: tools, mcpSummary: mcpSummary)
                        )
                    } else {
                        content = msg.contentForModel
                    }
                    parts.append("\(systemPrefix)\(content)\(systemSuffix)")
                } else {
                    // Gemma (and other templates without a system role) fold
                    // instructions into the next user turn once. The previous
                    // path emitted `System: X\n\nX` as its own user turn,
                    // which duplicated a long prompt and made small models
                    // imitate or invent the instructions.
                    pendingSystem.append(msg.contentForModel)
                }
            case .user:
                if isLFM3ToolResult(msg) {
                    emitLFM3ToolResponse(msg, at: index)
                } else {
                    emitUserTurn(flushPendingSystem(into: msg.contentForModel))
                }
            case .assistant:
                if !pendingSystem.isEmpty {
                    emitUserTurn(flushPendingSystem(into: ""))
                }
                let rawContent = isLFM3 ? LFM3ToolCodec.historyContent(msg.contentForModel) : AssistantOutputSanitizer.clean(msg.contentForModel)
                // LFM3 (text/Omni) and Qwen 4 give every assistant turn a
                // compact `<think>...</think>` cue; MiniCPM5 uses spaced
                // `<think>\n...\n</think>\n\n` cues; LFM3 Audio has none.
                let content: String
                if (isLFM3 && format != "lfm3_audio") || isQwen4 {
                    content = Self.compactThinkHistoryContent(
                        rawContent,
                        beforeLatestUser: lastUserIndex.map { index < $0 } ?? false,
                        openReasoning: openLastAssistant && index == lastIndex
                            && supportsThinking && enableThinking
                    )
                } else if isMiniCPM5 {
                    content = Self.spacedThinkHistoryContent(
                        rawContent,
                        beforeLatestUser: lastUserIndex.map { index < $0 } ?? false,
                        openReasoning: openLastAssistant && index == lastIndex
                            && supportsThinking && enableThinking
                    )
                } else {
                    content = rawContent
                }
                if openLastAssistant && index == lastIndex {
                    parts.append("\(assistantPrefix)\(content)")
                } else {
                    parts.append("\(assistantPrefix)\(content)\(assistantSuffix)")
                }
            case .tool:
                if isLFM3 {
                    emitLFM3ToolResponse(msg, at: index)
                } else if isQwen4 {
                    parts.append("<|im_start|>tool\n\(msg.contentForModel)\n<|im_end|>\n")
                } else if isMiniCPM5 {
                    parts.append("<|im_start|>user\n<tool_response>\n\(msg.contentForModel)\n</tool_response><|im_end|>\n")
                } else {
                    emitUserTurn(flushPendingSystem(into: "Tool result:\n\(msg.contentForModel)"))
                }
            }
        }
        if !pendingSystem.isEmpty {
            emitUserTurn(flushPendingSystem(into: ""))
        }

        if openLastAssistant {
            return parts.joined()
        }

        // Build the generation prompt — the model responds after this.
        var prompt = generationPrompt
        if supportsThinking && enableThinking, let tag = thinkTag {
            prompt += tag
        } else if supportsThinking && !enableThinking, let tag = noThinkTag {
            prompt += tag
        }
        parts.append(prompt)

        return parts.joined()
    }

    /// Formats only the leading system message(s) (with no generation cue) so
    /// a GGUF runtime can pre-warm the static system prompt right after load
    /// and match the exact leading token prefix of Turn 1. Returns nil for
    /// templates without a dedicated system role (e.g. Gemma).
    func formatSystemPrefix(messages: [ChatMessage], enableThinking: Bool = false, inputBudgetTokens: Int? = nil) -> String? {
        guard !systemPrefix.isEmpty else { return nil }
        let isLFM3 = format.hasPrefix("lfm3")
        let lfm3Start = ["<|", "startoftext", "|>"].joined()
        var parts: [String] = isLFM3 ? [lfm3Start]
            : format == "qwen4" ? [Self.qwen4EffortTurn(thinking: supportsThinking && enableThinking)] : []
        var emittedSystem = false
        for msg in messages {
            guard msg.role == .system else { break }
            let content: String
            if isLFM3 {
                let tools = ToolRegistry.shared.lfm3Tools(
                    includeMCP: true,
                    inputBudgetTokens: inputBudgetTokens
                )
                let mcpSummary = ToolRegistry.shared.lfm3MCPSummary(
                    includeMCP: true,
                    inputBudgetTokens: inputBudgetTokens,
                    includedDefinitions: tools
                )
                content = ToolPromptBuilder.replacingToolAddendum(
                    in: msg.contentForModel,
                    with: LFM3ToolCodec.instructions(tools: tools, mcpSummary: mcpSummary)
                )
            } else {
                content = msg.contentForModel
            }
            parts.append("\(systemPrefix)\(content)\(systemSuffix)")
            emittedSystem = true
        }
        return emittedSystem ? parts.joined() : nil
    }

    /// Qwen 4's official template always opens with this system turn. Without
    /// "off" the model ignores the `<think></think>` prefill and reasons anyway.
    private static func qwen4EffortTurn(thinking: Bool) -> String {
        "<|im_start|>system\nReasoning effort is set to \(thinking ? "high" : "off").<|im_end|>\n"
    }

    /// Matches the compact-think assistant replay used by LFM3 and Qwen 4.
    /// Turns before the latest user turn drop stored reasoning behind
    /// `<think></think>`. Later turns (tool-call steps, continuation targets)
    /// keep their reasoning, restoring the `<think>` the prompt prefilled.
    private static func compactThinkHistoryContent(_ content: String, beforeLatestUser: Bool, openReasoning: Bool) -> String {
        if let end = content.range(of: "</think>", options: .backwards) {
            if beforeLatestUser {
                return "<think></think>" + content[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return content.hasPrefix("<think>") ? content : "<think>" + content
        }
        return (openReasoning ? "<think>" : "<think></think>") + content
    }

    /// Matches OpenBMB's `MiniCPM5-15B-A2.5B` `chat_template.jinja` assistant
    /// replay: prior turns drop stored reasoning behind `<think>\n\n</think>\n\n`,
    /// while in-flight multi-step turns retain their `<think>\n...\n</think>\n\n`.
    private static func spacedThinkHistoryContent(_ content: String, beforeLatestUser: Bool, openReasoning: Bool) -> String {
        if let end = content.range(of: "</think>", options: .backwards) {
            let answer = content[end.upperBound...].trimmingCharacters(in: .newlines)
            if beforeLatestUser {
                return "<think>\n\n</think>\n\n" + answer
            }
            let reasoning = content[..<end.lowerBound]
                .replacingOccurrences(of: "<think>", with: "")
                .trimmingCharacters(in: .newlines)
            return "<think>\n\(reasoning)\n</think>\n\n\(answer)"
        }
        let cleaned = content.trimmingCharacters(in: .newlines)
        return (openReasoning ? "<think>\n" : "<think>\n\n</think>\n\n") + cleaned
    }
}

// MARK: - ChatMessage template extension

extension [ChatMessage] {
    /// Format messages using a specific chat template.
    func formattedWithTemplate(
        _ template: ChatTemplate,
        enableThinking: Bool = false,
        leaveLastAssistantOpen: Bool = false,
        inputBudgetTokens: Int? = nil
    ) -> String {
        template.format(
            messages: self,
            enableThinking: enableThinking,
            leaveLastAssistantOpen: leaveLastAssistantOpen,
            inputBudgetTokens: inputBudgetTokens
        )
    }
}

// Native LFM3 XML-style calls are not XML documents: `<function=name>` and
// `<parameter=name>` are model delimiters. Parse only complete, bounded calls.
enum LFM3ToolCodec {
    struct Call {
        let name: String
        let arguments: [String: Any]
    }

    /// The API decoder's stable text history remains unchanged for other
    /// models. Reconstruct native assistant calls only while formatting LFM3.
    static func historyContent(_ content: String) -> String {
        guard content.contains("[Previous tool calls]"),
              let regex = try? NSRegularExpression(pattern: #"(?m)^call_id=\S+ name=([A-Za-z_][A-Za-z0-9_.-]*) arguments=(\{.*\})$"#) else { return AssistantOutputSanitizer.clean(content) }
        var result = content
        for match in regex.matches(in: content, range: NSRange(content.startIndex..., in: content)).reversed() {
            guard let range = Range(match.range, in: content),
                  let nameRange = Range(match.range(at: 1), in: content),
                  let argsRange = Range(match.range(at: 2), in: content),
                  let args = (try? JSONSerialization.jsonObject(with: Data(content[argsRange].utf8))) as? [String: Any] else { continue }
            result.replaceSubrange(range, with: nativeCall(name: String(content[nameRange]), arguments: args))
        }
        return result.replacingOccurrences(of: "[Previous tool calls]\n", with: "")
    }

    /// One call in the released template's `render_tool_calls` form.
    static func nativeCall(name: String, arguments: [String: Any]) -> String {
        let parameters = arguments.keys.sorted().compactMap { key -> String? in
            let value: String
            if let text = arguments[key] as? String { value = text }
            else if let argument = arguments[key], let data = try? JSONSerialization.data(withJSONObject: argument, options: [.fragmentsAllowed, .sortedKeys]) {
                value = String(decoding: data, as: UTF8.self)
            } else { return nil }
            return "<parameter=\(key)>\n\(value)\n</parameter>\n"
        }.joined()
        return "<tool_call>\n<function=\(name)>\n\(parameters)</function>\n</tool_call>"
    }

    /// Replays a `ChatMessage.toolCallJSON` as a native call.
    static func nativeCall(json: String) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let name = object["name"] as? String else { return nil }
        return nativeCall(name: name, arguments: object["arguments"] as? [String: Any] ?? [:])
    }

    // Descriptions carry the same guidance as `ToolRunner.systemPromptAddendum`,
    // which this catalog replaces for LFM3; without them the model sees bare
    // names and calls `file_read` or `index_document` at random.
    static let localTools: [LocalAPIToolDefinition] = [
        definition("calculator", "Evaluate an arithmetic expression.", ["expression": "string"], required: ["expression"]),
        definition("datetime", "Current date and time, optionally in an IANA timezone.", ["timezone": "string"]),
        definition("unit_convert", "Convert a value between basic SI and imperial units.", ["value": "number", "from": "string", "to": "string"], required: ["value", "from", "to"]),
        definition("web_search", "Search the web, or fetch a page when query is an http(s) URL. Returns extracted text to quote. Only for current events, live data or facts you do not know. Never for writing code, HTML, websites or text you can write yourself.", ["query": "string"], required: ["query"]),
        definition("file_read", "Ask the user to pick local files and return their text. Only when the request needs a file they have not attached.", ["prompt": "string"]),
        definition("describe_image", "Describe the most recently attached image with the local vision model.", ["prompt": "string"]),
        definition("knowledge_base", "Search the user's own indexed documents. Use for questions about their files.", ["query": "string"], required: ["query"]),
        definition("index_document", "Save text to the user's Knowledge Base when they ask you to remember a snippet or document.", ["text": "string", "name": "string"], required: ["text"]),
        definition("calendar_events", "List the user's upcoming calendar events (default 7 days, max 30). Only when they ask about their schedule. The user is asked first.", ["days": "number"]),
        definition("add_event", "Add a calendar event. start and end are ISO 8601 local time such as 2026-11-14T15:00; end defaults to one hour. The user is asked first.", ["title": "string", "start": "string", "end": "string", "notes": "string"], required: ["title", "start"]),
        definition("add_reminder", "Add a reminder, optionally due at an ISO 8601 local time such as 2026-11-14T15:00. The user is asked first.", ["title": "string", "due": "string", "notes": "string"], required: ["title"]),
        definition("generate_image", "Generate an image on-device with the downloaded diffusion model. Only when the user asks for a picture, photo or drawing. Never for code, HTML or animations.", ["prompt": "string", "model": "string"], required: ["prompt"]),
    ]

    /// Card functions. LFM3 writes a table, chart, checklist, timeline or
    /// diagram as a call to one of these, and `AnswerComponents` draws the
    /// card. They never run as tools.
    static let cardTools: [LocalAPIToolDefinition] = [
        definition("table", "Show a table. Use it whenever the user asks for a table, a comparison, or pros and cons, instead of writing the table as text.", ["title": "string", "columns": "array", "rows": "array"], required: ["columns", "rows"]),
        definition("chart", "Show a chart or graph of numbers. kind is bar or line. points is a list of [label, value].", ["title": "string", "kind": "string", "unit": "string", "points": "array"], required: ["points"]),
        definition("checklist", "Show a checklist the user can tick.", ["title": "string", "items": "array"], required: ["items"]),
        definition("timeline", "Show a timeline. items is a list of at least three [when, what] pairs, one for each step or date.", ["title": "string", "items": "array"], required: ["items"]),
        definition("diagram", "Show a flowchart, mind map or tree. kind is flow or tree. nodes is a list of names. edges is a list of [from, to] using those names. Use this for diagrams, never generate_image.", ["title": "string", "kind": "string", "nodes": "array", "edges": "array"], required: ["nodes", "edges"]),
    ]

    /// The card functions for the prompt, while answer cards are on in Settings.
    static var promptCardTools: [LocalAPIToolDefinition] {
        ((UserDefaults.standard.object(forKey: "answerCardsEnabled") as? Bool) ?? true) ? cardTools : []
    }

    private static func definition(_ name: String, _ description: String, _ fields: [String: String], required: [String] = []) -> LocalAPIToolDefinition {
        let schema: [String: Any] = ["type": "object", "properties": fields.mapValues { ["type": $0] }, "required": required]
        // `name`, `description`, `fields` and `required` are literal Swift strings,
        // so serialization cannot fail in practice; fall back to a valid empty
        // object schema instead of trapping if that assumption ever breaks.
        let data = (try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]))
            ?? Data(#"{"type":"object","properties":{},"required":[]}"#.utf8)
        return .init(name: name, description: description, parametersJSON: String(decoding: data, as: UTF8.self))
    }

    static func instructions(tools: [LocalAPIToolDefinition], mcpSummary: String? = nil) -> String {
        // The released template renders one unwrapped function per line as
        // `{"name": …, "description": …, "parameters": …}` (key order and
        // separators from its `tool_to_json`). Match that training format.
        let lines = tools.compactMap { tool -> String? in
            guard let data = tool.parametersJSON.data(using: .utf8),
                  let parameters = try? JSONSerialization.jsonObject(with: data),
                  let parametersJSON = try? JSONSerialization.data(withJSONObject: parameters, options: [.sortedKeys, .withoutEscapingSlashes]),
                  let name = try? JSONSerialization.data(withJSONObject: ToolPromptBuilder.sanitizePromptLabel(tool.name), options: [.fragmentsAllowed, .withoutEscapingSlashes]),
                  let description = try? JSONSerialization.data(withJSONObject: ToolPromptBuilder.sanitizePromptLabel(tool.description ?? ""), options: [.fragmentsAllowed, .withoutEscapingSlashes])
            else { return nil }
            let safeParameters = ToolPromptBuilder.sanitizeParametersJSON(String(decoding: parametersJSON, as: UTF8.self))
            return "{\"name\": \(String(decoding: name, as: UTF8.self)), "
                + "\"description\": \(String(decoding: description, as: UTF8.self)), "
                + "\"parameters\": \(safeParameters)}"
        }.joined(separator: "\n")
        let mcpNote: String = {
            guard let mcpSummary, !mcpSummary.isEmpty else { return "" }
            return "\n\(mcpSummary)"
        }()
        return """
        You have access to the following functions. Use them only when needed. Use the exact function and parameter names in their schemas. Never invent results; wait for a tool response. Ordinary answers need no tool call. Never claim you searched the web, read a file, looked at an image, or generated an image without its tool response.
        <tools>
        \(lines)
        </tools>\(mcpNote)
        Emit function calls in the native tool_call format, then stop. Object and array parameter values must be valid JSON. Do not call unavailable functions.
        """
    }

    static func parse(_ output: String, tools: [LocalAPIToolDefinition]) -> [Call] {
        let definitions = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return completeCalls(in: output).compactMap { name, body in
            guard let definition = definitions[name],
                  let schemaData = definition.parametersJSON.data(using: .utf8),
                  let schema = (try? JSONSerialization.jsonObject(with: schemaData)) as? [String: Any],
                  let arguments = parameters(body, schema: schema) else { return nil }
            return Call(name: definition.name, arguments: arguments)
        }
    }

    /// The first complete call whatever its name and arguments, read loosely
    /// as strings. For telling the model why it can't run, never for running it.
    static func firstCallIgnoringSchema(in output: String) -> Call? {
        guard let (name, body) = completeCalls(in: output).first,
              let regex = try? NSRegularExpression(pattern: #"<parameter=([^>\s]+)>\s*([\s\S]*?)\s*</parameter>"#) else { return nil }
        var arguments: [String: Any] = [:]
        for match in regex.matches(in: body, range: NSRange(body.startIndex..., in: body)).prefix(128) {
            guard let key = Range(match.range(at: 1), in: body), let value = Range(match.range(at: 2), in: body) else { continue }
            arguments[String(body[key])] = String(body[value])
        }
        return Call(name: name, arguments: arguments)
    }

    private static func completeCalls(in output: String) -> [(name: String, body: String)] {
        guard output.utf8.count <= 1_048_576 else { return [] }
        // Reasoning is never executable. Strip complete <think>...</think> blocks
        // sequentially so a literal "</think>" inside a later tool argument does
        // not break parsing; wait if an unclosed <think> remains.
        let text: String
        if output.contains("<think>") {
            var stripped = ""
            var cursor = output.startIndex
            while cursor < output.endIndex {
                if let open = output.range(of: "<think>", range: cursor..<output.endIndex) {
                    stripped.append(contentsOf: output[cursor..<open.lowerBound])
                    guard let close = output.range(of: "</think>", range: open.upperBound..<output.endIndex) else {
                        return []
                    }
                    cursor = close.upperBound
                } else {
                    stripped.append(contentsOf: output[cursor..<output.endIndex])
                    break
                }
            }
            text = stripped
        } else if let end = output.range(of: "</think>") {
            if let callStart = output.range(of: "<tool_call>"), callStart.lowerBound < end.lowerBound {
                text = output
            } else {
                text = String(output[end.upperBound...])
            }
        } else {
            text = output
        }
        guard let regex = try? NSRegularExpression(pattern: #"<tool_call>\s*<function=([A-Za-z_][A-Za-z0-9_.-]*)>([\s\S]*?)</function>\s*</tool_call>"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(64).compactMap { match in
            guard let nameRange = Range(match.range(at: 1), in: text),
                  let bodyRange = Range(match.range(at: 2), in: text) else { return nil }
            return (String(text[nameRange]), String(text[bodyRange]))
        }
    }

    private static func parameters(_ body: String, schema: [String: Any]) -> [String: Any]? {
        let fields = schema["properties"] as? [String: [String: Any]] ?? [:]
        var remaining = body.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [String: Any] = [:]
        while !remaining.isEmpty {
            guard result.count < 128, remaining.hasPrefix("<parameter="),
                  let nameEnd = remaining.firstIndex(of: ">"),
                  let valueEnd = remaining.range(of: "</parameter>") else { return nil }
            let name = String(remaining[remaining.index(remaining.startIndex, offsetBy: 11)..<nameEnd])
            guard result[name] == nil, let field = fields[name] else { return nil }
            var raw = String(remaining[remaining.index(after: nameEnd)..<valueEnd.lowerBound])
            if raw.hasPrefix("\n") { raw.removeFirst() }
            if raw.hasSuffix("\n") { raw.removeLast() }
            guard !raw.contains("<parameter="), !raw.contains("<function="), !raw.contains("<tool_call>") else { return nil }
            let type = field["type"] as? String
            let typeList = field["type"] as? [String]
            let acceptsString = type == "string" || typeList?.contains("string") == true
            let acceptsNull = type == "null" || typeList?.contains("null") == true
            let decoded = raw.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
            let value: Any
            if acceptsNull && raw == "null" {
                value = NSNull()
            } else if acceptsString && (type == "string" || !(decoded is NSNumber || decoded is [Any] || decoded is [String: Any])) {
                value = raw
            } else {
                let candidate = decoded ?? raw
                if !valid(candidate, schema: field), valid(raw, schema: field) {
                    value = raw
                } else {
                    value = candidate
                }
            }
            guard valid(value, schema: field) else { return nil }
            result[name] = value
            remaining = String(remaining[valueEnd.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard (schema["required"] as? [String] ?? []).allSatisfy({ result[$0] != nil }) else { return nil }
        return result
    }

    private static func valid(_ value: Any, schema: [String: Any]) -> Bool {
        if let allowed = schema["enum"] as? [Any], !allowed.contains(where: { String(describing: $0) == String(describing: value) }) { return false }
        if let anyOf = schema["anyOf"] as? [[String: Any]], !anyOf.isEmpty {
            return anyOf.contains { valid(value, schema: $0) }
        }
        if let oneOf = schema["oneOf"] as? [[String: Any]], !oneOf.isEmpty {
            return oneOf.contains { valid(value, schema: $0) }
        }
        if let typeList = schema["type"] as? [String], !typeList.isEmpty {
            return typeList.contains { typeName in
                var single = schema
                single["type"] = typeName
                return valid(value, schema: single)
            }
        }
        guard let type = schema["type"] as? String else { return true }
        switch type {
        case "string": return value is String
        case "boolean": return (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        case "number", "integer":
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return false }
            return type == "number" || number.doubleValue.rounded() == number.doubleValue
        case "array":
            guard let values = value as? [Any] else { return false }
            return values.count <= 1024 && values.allSatisfy { valid($0, schema: schema["items"] as? [String: Any] ?? [:]) }
        case "object":
            guard let values = value as? [String: Any] else { return false }
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            return (schema["required"] as? [String] ?? []).allSatisfy { values[$0] != nil }
                && values.allSatisfy { key, value in
                    if let property = properties[key] { return valid(value, schema: property) }
                    return schema["additionalProperties"] as? Bool != false
                }
        case "null": return value is NSNull
        default: return false
        }
    }
}
