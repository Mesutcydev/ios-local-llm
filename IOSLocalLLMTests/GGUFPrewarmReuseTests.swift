import XCTest
@testable import IOSLocalLLM

/// Runs the real llama.cpp bridge on a small hybrid GGUF (recurrent + attention
/// layers, like Qwen 4 and Pack of Pups) to check that the post-load system
/// prompt pre-warm is reused by the first turn instead of re-prefilled.
/// Skipped unless `GGUF_PREWARM_TEST_MODEL` names a local GGUF.
final class GGUFPrewarmReuseTests: XCTestCase {
    /// Build 214: load warmed with thinking off, the user turned thinking on,
    /// and the send re-prefilled all 748 warmed tokens.
    func test_thinkingFlipAfterWarmMisses() throws {
        let log = try firstTurnLog(warmedWithThinking: [false])
        XCTAssertTrue(log.contains { $0.hasPrefix("GGUF prefix miss") }, log.joined(separator: "\n"))
    }

    /// The composer's thinking toggle re-warms the new variant.
    func test_rewarmAfterThinkingFlipIsReused() throws {
        let log = try firstTurnLog(warmedWithThinking: [false, true])
        XCTAssertTrue(log.contains { $0.hasPrefix("GGUF prefix reuse") }, log.joined(separator: "\n"))
        XCTAssertFalse(log.contains { $0.hasPrefix("GGUF prefix miss") }, log.joined(separator: "\n"))
    }

    /// The chat stops the model after every tool call. The next prompt repeats
    /// what was read so far, so none of it should be read again.
    func test_stoppedReplyStaysCached() throws {
        let model = try loadModel()
        let prompt = "<|im_start|>user\nCount from one to fifty in words.<|im_end|>\n<|im_start|>assistant\n"
        var reply = ""
        var pieces = 0
        XCTAssertThrowsError(try model.generateText(
            prompt: prompt, maxTokens: 64, sampler: .init(temperature: 0), reuseContext: true
        ) { piece in
            reply += piece
            pieces += 1
            if pieces == 8 { model.cancelCurrent(); model.disallowContinue() }
        }) { error in
            guard case LlamaCppError.cancelled = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(model.hasContinuableCache)

        _ = try model.generateText(
            prompt: prompt + reply + "<|im_end|>\n<|im_start|>user\nGo on.<|im_end|>\n",
            maxTokens: 2, reuseContext: true) { _ in }
        let reused = try XCTUnwrap(lastLog("GGUF prefix"))
        XCTAssertTrue(reused.hasPrefix("GGUF prefix reuse"), reused)
    }

    /// Continue has to pick up exactly where a reply hit its token limit.
    func test_continueAfterTokenLimitMatchesOneLongReply() throws {
        let model = try loadModel()
        let prompt = "<|im_start|>user\nCount from one to fifty in words.<|im_end|>\n<|im_start|>assistant\n"
        let greedy = LlamaCppVLM.GGUFSamplerSpec(temperature: 0, repetitionPenalty: 1.0)
        var whole = ""
        _ = try model.generateText(prompt: prompt, maxTokens: 24, sampler: greedy, reuseContext: true) { whole += $0 }
        for limit in 9...12 {
            var split = ""
            model.invalidateTokenCache()
            _ = try model.generateText(prompt: prompt, maxTokens: limit, sampler: greedy, reuseContext: true) { split += $0 }
            XCTAssertTrue(model.hasContinuableCache, "limit \(limit)")
            _ = try model.continueText(maxTokens: 24 - limit, sampler: greedy) { split += $0 }
            XCTAssertEqual(split, whole, "limit \(limit)")
        }
    }

    private func lastLog(_ prefix: String) -> String? {
        Diagnostics.shared.recentEntries(category: "assistant").map(\.message).last { $0.hasPrefix(prefix) }
    }

    private func loadModel() throws -> LlamaCppVLM {
        let path = ProcessInfo.processInfo.environment["GGUF_PREWARM_TEST_MODEL"] ?? ""
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Set GGUF_PREWARM_TEST_MODEL to a local GGUF to run this test.")
        }
        return try LlamaCppVLM(
            llmPath: path, nThreads: 4, contextSize: 2048, gpuLayers: 0,
            maxContextSize: 2048, kvBudgetBytes: 0
        )
    }

    /// Warms the system prefix once per entry, sends a first turn with
    /// thinking on, and returns the bridge log after the last warm.
    private func firstTurnLog(warmedWithThinking warms: [Bool]) throws -> ArraySlice<String> {
        let model = try loadModel()
        let template = ChatTemplate.qwen4
        let system = ConsumerContentPolicy.messagesWithSafetyInstructions([
            ChatMessage(role: .system, content: String(
                repeating: "You are a careful on-device assistant. Answer briefly and check facts. ",
                count: 8
            ))
        ])
        for thinking in warms {
            let prefix = try XCTUnwrap(template.formatSystemPrefix(messages: system, enableThinking: thinking))
            model.armPrewarm()
            model.prewarmPrefix(prefix)
        }
        let prompt = GGUFGenerationProfile.standard.prompt(
            from: system + [ChatMessage(role: .user, content: "Hey")],
            template: template, enableThinking: true, leaveLastAssistantOpen: false
        )
        _ = try model.generateText(prompt: prompt, maxTokens: 2, reuseContext: true) { _ in }

        let log = Diagnostics.shared.recentEntries(category: "assistant").map(\.message)
        let warmed = try XCTUnwrap(log.lastIndex { $0.hasPrefix("GGUF prewarm complete") })
        return log[(warmed + 1)...]
    }
}
