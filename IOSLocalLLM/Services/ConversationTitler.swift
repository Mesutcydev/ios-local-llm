import Foundation

// MARK: - ConversationTitler
// Uses the active assistant model to produce a short (3-5 word) title for
// a conversation based on its first user message. Runs once per conversation
// after the first reply finishes, so the cost is amortized.
//
// Why not just take the first 40 chars? Because the first message is often
// "Hi" or a long paste of code. The model gives titles that scan well in
// the picker list and capture the actual topic.

@MainActor
enum ConversationTitler {

    /// Generates a title for `firstUserMessage` and writes it to the
    /// conversation in `store`. Skips when the title was already
    /// auto-titled or manually edited. Best-effort — fails silently.
    static func titleIfNeeded(
        conversationID: UUID,
        firstUserMessage: String
    ) async {
        let store = ConversationStore.shared
        let assistant = CodingAssistantService.shared
        guard let conv = store.conversations.first(where: { $0.id == conversationID }) else { return }
        // Only retitle if the existing title is the default or a raw prefix
        // of the user's first message — i.e. we haven't titled it yet.
        let needsTitle =
            conv.title == "New Chat" ||
            firstUserMessage.hasPrefix(conv.title.trimmingCharacters(in: .whitespaces)) ||
            conv.title.hasPrefix(String(firstUserMessage.prefix(40)))
        guard needsTitle else { return }

        // Must have a ready model. Skip silently otherwise so chat keeps
        // working even when the user is offline / model unloaded.
        guard case .ready = assistant.state else { return }

        // A local GGUF context holds a live KV/recurrent prefix cache for the
        // active conversation (and MoE models stream routed experts from flash).
        // Running an unrelated 150-token title prompt through that same context
        // wipes the conversation cache and forces Turn 2 to re-prefill from
        // token 0. Use an instant zero-cost heuristic title instead.
        if assistant.activeModel.runtime == .llamaCpp {
            let title = heuristicTitle(from: firstUserMessage)
            if !title.isEmpty {
                store.setTitle(title, for: conversationID)
            }
            return
        }

        // The opening of the request is enough for a title. A 4.5K-character
        // first message made this an 18 s, 1.2K-token prefill on a 27B GGUF.
        let prompt = "Summarize the following user request in 3 to 5 words. Lowercase, no punctuation, no quotes. Just the title.\n\nRequest:\n\(firstUserMessage.prefix(600))"
        let messages: [ChatMessage] = [
            ChatMessage(role: .system, content: "You produce ultra-short conversation titles. Output only the title."),
            ChatMessage(role: .user, content: prompt)
        ]

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            final class Acc: @unchecked Sendable { var value = "" }
            let acc = Acc()
            // maxTokensOverride=16 keeps this nano-generate fast without
            // touching AppSettings — avoids clobbering the user's setting if
            // they send a message while the title is being generated.
            assistant.generate(
                messages: messages,
                maxTokensOverride: 16,
                // Titles never need reasoning — and with only 16 tokens a
                // thinking model would spend the entire budget inside an
                // unclosed <think> block, making the title literally "<think>…".
                forceNoThinking: true,
                onToken: { token in acc.value += token },
                onComplete: { _ in
                    Task { @MainActor in
                        let title = cleanTitle(acc.value)
                        guard !title.isEmpty else { cont.resume(); return }
                        // Re-fetch in case the conversation was deleted mid-flight.
                        // ConversationStore.conversations is private(set), so we
                        // round-trip through saveConversation with the existing
                        // messages but the new title applied via setTitle below.
                        store.setTitle(title, for: conversationID)
                        cont.resume()
                    }
                }
            )
        }
    }

    private static func cleanTitle(_ raw: String) -> String {
        var s = raw
        // Drop any reasoning the model emitted. Prefer text AFTER a closing
        // </think>; if the block is unclosed (small token budget), nothing
        // before <think> is usable, so treat as empty (caller keeps the
        // default title, which stays eligible for re-titling).
        if let close = s.range(of: "</think>", options: [.backwards]) {
            s = String(s[close.upperBound...])
        } else if let open = s.range(of: "<think>") {
            s = String(s[..<open.lowerBound])
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip wrapping quotes and trailing punctuation the model adds.
        s = s.replacingOccurrences(of: "\"", with: "")
             .replacingOccurrences(of: "'", with: "")
             .replacingOccurrences(of: "Title:", with: "", options: .caseInsensitive)
             .trimmingCharacters(in: .whitespaces)
        // Cap word count to 5 in case the model rambles.
        let words = s.split(separator: " ").prefix(5).map(String.init)
        return words.joined(separator: " ").lowercased()
    }

    /// Fast local fallback title that preserves a live GGUF KV/recurrent cache.
    static func heuristicTitle(from raw: String) -> String {
        // Drop fenced code blocks and URLs so pasted code doesn't become the title.
        var text = raw.replacingOccurrences(
            of: #"```[\s\S]*?```"#,
            with: " ",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"https?://\S+"#,
            with: " ",
            options: .regularExpression
        )
        // Strip leading slash commands (e.g. "/diagram ") so the topic leads.
        text = text.replacingOccurrences(
            of: #"^\s*/[a-zA-Z0-9_-]+\s*"#,
            with: "",
            options: .regularExpression
        )
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        let cleaned = firstLine
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s-]"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .prefix(5)
            .map(String.init)
            .joined(separator: " ")
            .lowercased()
        return cleaned
    }
}
