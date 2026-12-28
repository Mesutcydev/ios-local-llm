import Foundation

/// Pure helpers for in-chat activity cards. Kept off SwiftUI so the
/// transcript can render streaming / approval / tool-result chrome without
/// changing the generate or ToolRunner loops.
enum AssistantActivity {
    enum Status: Equatable {
        case generating
        case reasoning
        case preparingTool(String)
        case runningTool(String)
        case awaitingApproval(String)
    }

    struct ToolResultPayload: Equatable {
        let name: String
        let result: String
    }

    static func streamingStatus(
        content: String,
        detectedToolName: String?
    ) -> Status {
        if let name = detectedToolName, !name.isEmpty {
            return .preparingTool(name)
        }
        if isOpenReasoning(content) {
            return .reasoning
        }
        return .generating
    }

    static func isOpenReasoning(_ content: String) -> Bool {
        content.rangeOfMarker("<think>") != nil && content.rangeOfMarker("</think>") == nil
    }

    static func displayName(forTool name: String) -> String {
        if let mcp = ToolRegistry.shared.mcpInfo(forAlias: name) {
            return "\(mcp.serverName) · \(mcp.originalName)"
        }
        return name.replacingOccurrences(of: "_", with: " ").capitalized
    }

    static func symbol(forTool name: String) -> String {
        if ToolRegistry.shared.isMCPAlias(name) || name.hasPrefix("mcp_") { return "server.rack" }
        let lower = name.lowercased()
        if lower.contains("web") || lower.contains("search") { return "globe" }
        if lower.contains("file") { return "doc.text" }
        if lower == "generate_image" { return "photo.on.rectangle.angled" }
        if lower.contains("vision") || lower.contains("image") { return "eye" }
        if lower.contains("memory") || lower.contains("knowledge") { return "brain.head.profile" }
        if lower.contains("calc") { return "function" }
        if lower.contains("calendar") || lower.contains("event") { return "calendar" }
        if lower.contains("reminder") { return "checklist" }
        if lower.contains("date") || lower.contains("time") { return "clock" }
        return "wrench.and.screwdriver"
    }

    static func parseToolResult(_ content: String) -> ToolResultPayload? {
        let t = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("```tool_result") else { return nil }
        let inner = t
            .replacingOccurrences(of: "```tool_result", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = inner.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let name = (obj["name"] as? String) ?? "tool"
        let result: String = {
            if let s = obj["result"] as? String { return s }
            if let r = obj["result"] { return String(describing: r) }
            return ""
        }()
        return ToolResultPayload(name: name, result: result)
    }

    static func statusTitle(_ status: Status) -> String {
        switch status {
        case .generating: return LocalizationService.shared.t("Generating")
        case .reasoning: return LocalizationService.shared.t("Thinking")
        case .preparingTool(let name): return LocalizationService.shared.t("Preparing \(displayName(forTool: name))")
        case .runningTool(let name): return LocalizationService.shared.t("Running \(displayName(forTool: name))")
        case .awaitingApproval(let name): return LocalizationService.shared.t("Needs approval · \(displayName(forTool: name))")
        }
    }

    /// Stop means the user cancelled the turn. A late tool result may still
    /// land, but it must not start another generate.
    static func shouldFollowUpAfterTool(aborted: Bool) -> Bool {
        !aborted
    }

    static func canResumeTruncatedReply(
        hitTokenLimit: Bool?,
        isStreaming: Bool,
        wasInterrupted: Bool?
    ) -> Bool {
        hitTokenLimit == true && !isStreaming && wasInterrupted != true
    }

    static func continuationMessageIndex(in messages: [ChatMessage]) -> Int? {
        guard let idx = messages.lastIndex(where: { $0.role == .assistant }) else {
            return nil
        }
        let message = messages[idx]
        guard canResumeTruncatedReply(
            hitTokenLimit: message.hitTokenLimit,
            isStreaming: message.isStreaming,
            wasInterrupted: message.wasInterrupted
        ) else { return nil }
        return idx
    }

    enum ToolResultKind: Equatable {
        case web, file, calculator, image, datetime, knowledge, mcp, other
    }

    static func toolResultKind(name: String) -> ToolResultKind {
        if ToolRegistry.shared.isMCPAlias(name) || name.hasPrefix("mcp_") { return .mcp }
        let lower = name.lowercased()
        if lower.contains("web") || lower.contains("search") { return .web }
        if lower.contains("file") { return .file }
        if lower.contains("calc") { return .calculator }
        if lower.contains("image") || lower.contains("vision") { return .image }
        if lower.contains("date") || lower.contains("time") { return .datetime }
        if lower.contains("knowledge") || lower.contains("index") { return .knowledge }
        return .other
    }

    static func toolResultSummary(name: String, result: String) -> String {
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.split(separator: "\n", omittingEmptySubsequences: true)
            .first.map(String.init) ?? trimmed
        switch toolResultKind(name: name) {
        case .calculator:
            return firstLine.isEmpty ? "Calculated on device" : firstLine
        case .file:
            if firstLine.isEmpty { return "Read a local file" }
            return "File · \(firstLine)"
        case .web:
            // The result is the model's WEB CONTEXT block; its first line is
            // an internal marker, so summarize the sources instead.
            let siteLines = trimmed.split(separator: "\n").filter { $0.hasPrefix("Site: ") }
            if !siteLines.isEmpty {
                var names: [String] = []
                for line in siteLines {
                    let site = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    if !site.isEmpty, !names.contains(site) { names.append(site) }
                }
                let label = siteLines.count == 1 ? "1 source" : "\(siteLines.count) sources"
                return names.isEmpty ? label : "\(label) · \(names.prefix(3).joined(separator: ", "))"
            }
            if firstLine.isEmpty || firstLine.hasPrefix("WEB CONTEXT") { return "Web search finished" }
            return String(firstLine.prefix(80))
        case .image:
            return "Image generated on device"
        case .datetime:
            return firstLine.isEmpty ? "Current time" : firstLine
        case .knowledge:
            return firstLine.isEmpty ? "Knowledge Base result" : String(firstLine.prefix(80))
        case .mcp:
            if let mcp = ToolRegistry.shared.mcpInfo(forAlias: name) {
                return firstLine.isEmpty
                    ? LocalizationService.shared.t("Completed via {{0}}").replacingOccurrences(of: "{{0}}", with: mcp.serverName)
                    : "\(mcp.serverName) · \(String(firstLine.prefix(64)))"
            }
            return firstLine.isEmpty
                ? LocalizationService.shared.t("Completed via MCP server")
                : "MCP · \(String(firstLine.prefix(64)))"
        case .other:
            return firstLine.isEmpty ? "Completed on device" : String(firstLine.prefix(80))
        }
    }

    /// True when the conversation contains private local context or untrusted
    /// external data that could be exfiltrated by an automatic outbound request.
    @MainActor
    static func hasTaintedOrPrivateContext(
        _ messages: [ChatMessage],
        hasPendingAttachments: Bool = false
    ) -> Bool {
        if hasPendingAttachments { return true }
        let privateTools: Set<String> = [
            "calendar_events", "add_event", "add_reminder", "knowledge_base", "file_read", "describe_image", "web_search"
        ]
        return messages.contains { msg in
            if let toolName = parseToolResult(msg.content)?.name {
                if privateTools.contains(toolName) || ToolRegistry.shared.isMCPAlias(toolName) || toolName.hasPrefix("mcp_") {
                    return true
                }
            }
            if msg.imageThumbnailData != nil || !msg.imageThumbnails.isEmpty {
                return true
            }
            let body = msg.content
            let modelBody = msg.modelContent ?? ""
            let markers = [
                "[Mac context]",
                "[Mac context:",
                "ATTACHED FILES",
                "[ATTACHED FILE",
                "[MCP RESOURCE",
                "KNOWLEDGE BASE CONTEXT",
                "WEB CONTEXT START",
                "[ON-DEVICE IMAGE ANALYSIS]"
            ]
            for marker in markers where body.contains(marker) || modelBody.contains(marker) {
                return true
            }
            if BridgeAgentMode.shared.isMacCommand(body) {
                return true
            }
            return false
        }
    }

    /// True once the user declined or cancelled a tool since their last
    /// message. The rest of that turn answers without tools: offered them
    /// again, small models asked for another one (a declined image, then a
    /// web search) instead of answering.
    static func userDeclinedToolThisTurn(_ messages: [ChatMessage]) -> Bool {
        for message in messages.reversed() where message.role == .user {
            guard let result = parseToolResult(message.content)?.result
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
            if result.hasPrefix("the user cancelled") || result.hasPrefix("the user declined")
                || result.hasPrefix(skippedToolResult.lowercased()) { return true }
        }
        return false
    }

    /// Tool result for a web_search or generate_image the app skipped; counts
    /// as a decline. Its card is hidden. The wording keeps small models from
    /// opening with "I don't have an image tool, but…".
    static let skippedToolResult = "Not needed for this request. Reply directly with the finished answer and do not mention tools."

    /// Streaming text up to a tool call the model is still writing. The call
    /// only parses once complete; until then its raw markup showed in the bubble.
    static func hidingToolCallMarkup(_ text: String) -> String {
        var start = text.rangeOfMarker("<tool_call")?.lowerBound
        var from = text.startIndex
        // ```tool, but not ```tool_result or ```toolbar.
        while let fence = text.rangeOfMarker("```tool", from: from), fence.lowerBound < start ?? text.endIndex {
            let next = text[fence.upperBound...].unicodeScalars.first
            if next.map({ $0 == "_" || ($0.isASCII && $0.properties.isAlphabetic) || ("0"..."9").contains($0) }) != true {
                start = fence.lowerBound
                break
            }
            from = fence.upperBound
        }
        return start.map { String(text[..<$0]) } ?? text
    }

    /// A finished reply without the tool call it ended in; `note` stands in
    /// when the call was all there was. Other replies come back unchanged.
    static func replacingLeftoverToolCall(in reply: String, with note: String) -> String {
        let visible = hidingToolCallMarkup(reply)
        guard visible.utf8.count < reply.utf8.count,
              ToolRunner.extractCall(from: reply, includingUnusable: true) != nil else { return reply }
        let answer = LocalAPIToolCalling.outsideReasoning(visible) ?? ""
        return answer.allSatisfy(\.isWhitespace) ? visible + note : visible
    }

    /// Whether a reply that is still being written has anything to show yet.
    static func hasVisibleText(_ text: String) -> Bool {
        let body = text.drop { $0.isWhitespace }
        // Longer than either marker, so the rest of the reply isn't scanned.
        return !hidingToolCallMarkup(String(body.prefix(16))).isEmpty
    }

    /// The user's own latest message, skipping tool-result turns.
    static func latestUserRequest(_ messages: [ChatMessage]) -> String? {
        messages.last { $0.role == .user && parseToolResult($0.content) == nil }?.content
    }

    /// True for a "write / build me X" request that asks for no live data.
    /// Small models still call web_search for "write a website html"; the
    /// chat skips that search.
    /// ponytail: keyword heuristic. A miss only lets the search run, as before.
    static func isOfflineAuthoringRequest(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("http://") || lower.contains("https://") || lower.contains("www.")
            || lower.contains("look up") { return false }
        let words = Set(lower.split { !$0.isLetter }.map(String.init))
        let authoring: Set<String> = ["write", "create", "build", "make", "code", "design",
                                      "draft", "implement", "compose", "generate"]
        let searching: Set<String> = ["search", "google", "lookup"]
        let liveData: Set<String> = ["latest", "news", "today", "tonight", "current", "currently",
                                     "recent", "price", "prices", "weather"]
        guard !words.isDisjoint(with: authoring), words.isDisjoint(with: searching) else { return false }
        // In a code spec these words describe what is being built ("change
        // weather conditions"), not data to fetch: one of them sent a
        // build-this-page request to the web and the reply summarized the page.
        return words.isDisjoint(with: liveData) || !words.isDisjoint(with: codeWords)
    }

    /// True for a "build me X" request that names nothing to read. Models
    /// call file_read for "create an index.html" because they want to save a
    /// file; no tool does that, and the user got a file picker instead of code.
    /// ponytail: keyword heuristic. A miss only shows the picker, as before.
    static func isAuthoringRequestWithoutFile(_ text: String) -> Bool {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        let existingFile: Set<String> = ["file", "files", "attached", "attachment", "attachments",
                                         "document", "documents", "pdf", "upload", "uploaded",
                                         "open", "read", "import"]
        return isOfflineAuthoringRequest(text) && words.isDisjoint(with: existingFile)
    }

    private static let codeWords: Set<String> = ["html", "css", "javascript", "code", "website", "webpage",
                                                 "script", "swift", "python", "function", "json", "sql", "svg"]

    /// True for a code request that never asks for a picture. Small models
    /// still call generate_image for "an HTML page with a pastel background";
    /// the chat skips that image.
    /// ponytail: keyword heuristic. A miss only lets the image run, as before.
    static func isCodeRequestWithoutImage(_ text: String) -> Bool {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        let code = codeWords
        let picture: Set<String> = ["image", "images", "picture", "pictures", "photo", "photos",
                                    "draw", "drawing", "paint", "painting", "illustration",
                                    "sketch", "wallpaper"]
        return !words.isDisjoint(with: code) && words.isDisjoint(with: picture)
    }

    static func citationTitle(visibleCount: Int) -> String {
        visibleCount == 1 ? "Used 1 web source" : "Used \(visibleCount) web sources"
    }

    enum ImageStatus: Equatable {
        case downloading(Double)
        case loading
        case generating(Double)
        case checking
        case failed(String)
    }

    static func imageGenerationSubtitle(_ status: ImageStatus) -> String {
        switch status {
        case .downloading(let p):
            return LocalizationService.shared.t("Downloading · \(Int((p * 100).rounded()))%")
        case .loading:
            return LocalizationService.shared.t("Loading image model")
        case .generating(let p):
            return LocalizationService.shared.t("Generating · \(Int((p * 100).rounded()))%")
        case .checking:
            return LocalizationService.shared.t("Checking image locally")
        case .failed:
            return LocalizationService.shared.t("Image generation failed")
        }
    }
}
