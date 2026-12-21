import XCTest
import UIKit
import CoreImage
@testable import IOSLocalLLM

final class GGUFGenerationProfileTests: XCTestCase {
    /// Opt-in integration check against separately downloaded, licensed weights.
    /// Normal source-only test runs skip this and never access the network.
    func test_nativeLFM3AudioAndSpeechWithExternalWeights() throws {
        guard let path = ProcessInfo.processInfo.environment["LFM3_NATIVE_SMOKE_DIR"] else {
            throw XCTSkip("Set LFM3_NATIVE_SMOKE_DIR to a reviewed model.gguf + mmproj.gguf pair.")
        }
        let runtime = try LlamaCppVLM(
            llmPath: path + "/model.gguf", mmprojPath: path + "/mmproj.gguf",
            nThreads: 4, contextSize: 2_048, gpuLayers: 0, enableAudio: true)
        let template: ChatTemplate = runtime.supportsVision ? .lfm3Omni : .lfm3Audio
        var text = ""
        let prompt = template.format(messages: [
            ChatMessage(role: .system, content: "Respond in text."),
            ChatMessage(role: .user, content: "Say hello."),
        ])
        let response = try runtime.generateLFM3(prompt: prompt, template: template, maxTokens: 32, sampler: .init(temperature: 0), onToken: { text += $0 })
        XCTAssertFalse(text.isEmpty)
        XCTAssertTrue(response.audioSamples.isEmpty)
        let asrPrompt = template.format(messages: [
            ChatMessage(role: .system, content: "Perform ASR in English. Respond in text."),
            ChatMessage(role: .user, content: ""),
        ])
        _ = try runtime.generateLFM3(prompt: asrPrompt, audio: Array(repeating: 0, count: 8_000), template: template, maxTokens: 16, onToken: { _ in })
        var streamed = 0
        let speech = try runtime.generateLFM3(prompt: prompt, generateSpeech: true, template: template, maxTokens: 192, onToken: { _ in },
                                              onAudioChunk: { samples, _ in streamed += samples.count })
        XCTAssertFalse(speech.audioSamples.isEmpty)
        // Voice plays these chunks as they arrive; together they are the reply.
        XCTAssertEqual(streamed, speech.audioSamples.count)
        XCTAssertEqual(speech.audioSampleRate, 24_000)
        XCTAssertTrue(speech.audioSamples.allSatisfy { $0.isFinite })
        if runtime.supportsVision {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { context in
                UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            }
            _ = try runtime.generateLFM3(prompt: prompt, image: image, template: template, maxTokens: 16, onToken: { _ in })
            _ = try runtime.generateLFM3(prompt: prompt, audio: Array(repeating: 0, count: 8_000), image: image, template: template, maxTokens: 16, onToken: { _ in })
        }
    }

    func test_nativeLFM3ToolsWithExternalAudioWeights() throws {
        guard let path = ProcessInfo.processInfo.environment["LFM3_NATIVE_SMOKE_DIR"] else {
            throw XCTSkip("Set LFM3_NATIVE_SMOKE_DIR to reviewed Audio/Omni weights.")
        }
        let runtime = try LlamaCppVLM(llmPath: path + "/model.gguf", mmprojPath: path + "/mmproj.gguf", nThreads: 4, contextSize: 2_048, gpuLayers: 0, enableAudio: true)
        let template: ChatTemplate = runtime.supportsVision ? .lfm3Omni : .lfm3Audio
        let tool = try XCTUnwrap(LFM3ToolCodec.localTools.first { $0.name == "calculator" })
        let toolMessages = LocalAPIToolCalling.messages(from: [
            ChatMessage(role: .user, content: "Use calculator to calculate 351 times 27. Call the function; do not calculate it yourself."),
        ], tools: [tool], choice: .function("calculator"), parallelToolCalls: false, nativeLFM3: true)
        var nativeCall = ""
        _ = try runtime.generateLFM3(prompt: template.format(messages: toolMessages), template: template, maxTokens: 192, sampler: .init(temperature: 0), onToken: { nativeCall += $0 })
        XCTAssertTrue(nativeCall.contains("<function=calculator>"))
        XCTAssertEqual(ToolRunner.extractCall(from: nativeCall)?.name, "calculator",
            "closed=\(nativeCall.contains("</tool_call>")), parameter=\(nativeCall.contains("<parameter=expression>")), anyParameter=\(nativeCall.contains("<parameter=")), reasoning=\(nativeCall.contains("</think>")), bytes=\(nativeCall.utf8.count)")
    }

    func test_nativeLFM3TextToolsWithExternalWeights() throws {
        guard let path = ProcessInfo.processInfo.environment["LFM3_NATIVE_TEXT_SMOKE_DIR"] else {
            throw XCTSkip("Set LFM3_NATIVE_TEXT_SMOKE_DIR to reviewed LFM3 text weights.")
        }
        let runtime = try LlamaCppVLM(llmPath: path + "/model.gguf", nThreads: 4, contextSize: 2_048, gpuLayers: 0)
        let tool = try XCTUnwrap(LFM3ToolCodec.localTools.first { $0.name == "calculator" })
        let messages = LocalAPIToolCalling.messages(from: [
            ChatMessage(role: .user, content: "Use calculator to calculate 351 times 27. Call the function; do not calculate it yourself."),
        ], tools: [tool], choice: .function("calculator"), parallelToolCalls: false, nativeLFM3: true)
        var output = ""
        _ = try runtime.generateText(prompt: ChatTemplate.lfm3.format(messages: messages), maxTokens: 192, sampler: .init(temperature: 0), reuseContext: true, onToken: { output += $0 })
        XCTAssertTrue(output.contains("<function=calculator>"))
        XCTAssertEqual(ToolRunner.extractCall(from: output)?.name, "calculator")
    }

    /// Opt-in: the default Metal load proves its placement with a warm-up
    /// decode (or falls back to CPU) and still generates with the repetition
    /// penalty in the sampler chain.
    func test_ggufWarmUpDecodeAndPenalizedGenerationWithExternalWeights() throws {
        guard let path = ProcessInfo.processInfo.environment["LFM3_NATIVE_TEXT_SMOKE_DIR"] else {
            throw XCTSkip("Set LFM3_NATIVE_TEXT_SMOKE_DIR to reviewed LFM3 text weights.")
        }
        let runtime = try LlamaCppVLM(
            llmPath: path + "/model.gguf", nThreads: 4, contextSize: 2_048,
            maxContextSize: 4_096, kvBudgetBytes: 1_000_000_000)
        print("GGUF warm-up · usesGPU=\(runtime.usesGPU) · context=\(runtime.contextSize)")
        // LFM3 lists its KV heads per layer; the window must still grow.
        XCTAssertEqual(runtime.contextSize, 4_096)
        var output = ""
        let result = try runtime.generateText(
            prompt: ChatTemplate.lfm3.format(messages: [
                ChatMessage(role: .user, content: "Count from one to five."),
            ]),
            maxTokens: 48, sampler: .init(temperature: 0, repetitionPenalty: 1.1),
            reuseContext: true, onToken: { output += $0 })
        XCTAssertFalse(output.isEmpty)
        XCTAssertGreaterThan(result.outputTokens, 0)
    }

    /// Opt-in: verifies DFlash2 speculative decoding produces token-for-token
    /// identical greedy output to plain LFM3 decoding on real licensed weights,
    /// and exercises the sampled rejection-sampling path cleanly. Uses a
    /// wide-margin deterministic prompt so CPU GEMV-vs-GEMM FP32 rounding
    /// near-ties do not mask genuine rollback or drafting bugs.
    func test_nativeLFM3DFlash2SpeculativeDecodingWithExternalWeights() throws {
        guard let dir = ProcessInfo.processInfo.environment["LFM3_DFLASH2_SMOKE_DIR"] else {
            throw XCTSkip("Set LFM3_DFLASH2_SMOKE_DIR to a folder with LFM3-1.7B-QAD-Q4_0.gguf and LFM3-1.7B-DFlash2-Q4_0.gguf.")
        }
        let llmURL = URL(fileURLWithPath: dir).appendingPathComponent("LFM3-1.7B-QAD-Q4_0.gguf")
        let draftURL = URL(fileURLWithPath: dir).appendingPathComponent("LFM3-1.7B-DFlash2-Q4_0.gguf")
        let prompt = ChatTemplate.lfm3.format(messages: [
            ChatMessage(role: .user, content: "Count from 1 to 25, separated by commas, with no other text."),
        ])
        let plain = try LlamaCppVLM(llmPath: llmURL.path, nThreads: 4, contextSize: 2_048, gpuLayers: 0)
        var plainText = ""
        _ = try plain.generateText(
            prompt: prompt, maxTokens: 64, sampler: .init(temperature: 0),
            reuseContext: true, onToken: { plainText += $0 })

        let spec = try LlamaCppVLM(
            llmPath: llmURL.path, draftModelPath: draftURL.path,
            nThreads: 4, contextSize: 2_048, gpuLayers: 0)
        XCTAssertTrue(spec.usesDFlash2)
        var specText = ""
        _ = try spec.generateText(
            prompt: prompt, maxTokens: 64, sampler: .init(temperature: 0),
            reuseContext: true, onToken: { specText += $0 })
        XCTAssertEqual(specText, plainText)

        var sampledText = ""
        let sampledResult = try spec.generateText(
            prompt: ChatTemplate.lfm3.format(messages: [
                ChatMessage(role: .user, content: "Write a short Python function `def factorial(n):` using a loop."),
            ]),
            maxTokens: 32,
            sampler: .init(temperature: 0.7, topP: 0.9, seed: 42),
            reuseContext: false,
            onToken: { sampledText += $0 })
        XCTAssertGreaterThan(sampledResult.outputTokens, 0)
        XCTAssertFalse(sampledText.isEmpty)
    }

    /// Opt-in Metal GPU benchmark diagnosing DFlash2 per-stage latency,
    /// graph-split / CPU fallback logs, prefix/checkpoint reuse acceptance,
    /// prompt/sampler effects, and `maxDraft` / `pMin` trade-offs.
    func test_nativeLFM3DFlash2MetalPerformanceProfileWithExternalWeights() throws {
        guard let dir = ProcessInfo.processInfo.environment["LFM3_DFLASH2_BENCH_DIR"] else {
            throw XCTSkip("Set LFM3_DFLASH2_BENCH_DIR to a folder with LFM3-1.7B-QAD-Q4_0.gguf and LFM3-1.7B-DFlash2-Q4_0.gguf.")
        }
        let llmURL = URL(fileURLWithPath: dir).appendingPathComponent("LFM3-1.7B-QAD-Q4_0.gguf")
        let draftURL = URL(fileURLWithPath: dir).appendingPathComponent("LFM3-1.7B-DFlash2-Q4_0.gguf")

        let longSystemText = String(
            repeating: "You are a concise, accurate local assistant running offline on Apple silicon. Prefer clear structure, short direct answers, and correct technical details. Never fabricate tool results or unavailable state. ",
            count: 34
        )
        let turn2HardcodedPrompt = ChatTemplate.lfm3.format(messages: [
            ChatMessage(role: .system, content: longSystemText),
            ChatMessage(role: .user, content: "Hello!"),
            ChatMessage(role: .assistant, content: "Hi! How can I help you today?"),
            ChatMessage(role: .user, content: "Explain the difference between a process and a thread in clear paragraphs."),
        ])
        let shortChatPrompt = ChatTemplate.lfm3.format(messages: [
            ChatMessage(role: .system, content: "You are a helpful assistant."),
            ChatMessage(role: .user, content: "Explain the difference between a process and a thread in clear paragraphs."),
        ])
        let codePrompt = ChatTemplate.lfm3.format(messages: [
            ChatMessage(role: .system, content: "You are a helpful assistant."),
            ChatMessage(role: .user, content: "Write a complete, well-commented Python implementation of merge sort and binary search, with example usage."),
        ])

        let appDefaultSampler = LlamaCppVLM.GGUFSamplerSpec(
            temperature: 0.6, topP: 0.95, topK: 50, repetitionPenalty: 1.05, seed: 42
        )
        let greedySampler = LlamaCppVLM.GGUFSamplerSpec(
            temperature: 0, topP: 0.95, topK: 0, repetitionPenalty: 1.0, seed: nil
        )

        func latestAssistantLines(after count: Int) -> [String] {
            let entries = Diagnostics.shared.recentEntries(category: "assistant")
            guard entries.count > count else { return [] }
            return entries.suffix(entries.count - count).map(\.message)
        }

        func formatBenchLine(
            label: String,
            result: LlamaCppVLM.GGUFTextResult,
            diagLines: [String]
        ) -> String {
            let dflashLine = diagLines.last(where: { $0.hasPrefix("GGUF DFlash2 generation") }) ?? ""
            var perRound = ""
            if let rRange = dflashLine.range(of: "rounds="),
               let rEnd = dflashLine[rRange.upperBound...].firstIndex(of: " "),
               let rounds = Double(dflashLine[rRange.upperBound..<rEnd]), rounds > 0 {
                func metric(_ key: String) -> String {
                    guard let k = dflashLine.range(of: "\(key)=") else { return "?" }
                    let tail = dflashLine[k.upperBound...]
                    let end = tail.firstIndex(of: " ") ?? tail.endIndex
                    guard let val = Double(tail[..<end]) else { return "?" }
                    return String(format: "%.1f", val / rounds)
                }
                perRound = " | /rd: d=\(metric("draftMs")) v=\(metric("verifyMs")) s=\(metric("sampleMs")) i=\(metric("injectMs")) r=\(metric("rmMs"))"
            }
            let specTag = dflashLine.isEmpty ? "" : " | \(dflashLine)"
            return "BENCH \(label) · \(String(format: "%.2f", result.tokensPerSecond)) tok/s (\(result.outputTokens) tok, p=\(result.promptTokens))\(perRound)\(specTag)"
        }

        func runOnModel(
            _ model: LlamaCppVLM,
            label: String,
            prompt: String,
            sampler: LlamaCppVLM.GGUFSamplerSpec
        ) throws {
            model.invalidateTokenCache()
            let before = Diagnostics.shared.recentEntries(category: "assistant").count
            let r = try model.generateText(
                prompt: prompt,
                maxTokens: 160,
                sampler: sampler,
                reuseContext: true,
                onToken: { _ in }
            )
            let diag = latestAssistantLines(after: before)
            print(formatBenchLine(label: label, result: r, diagLines: diag))
        }

        var plainGreedyChat = ""
        var plainGreedyCode = ""
        do {
            let plainModel = try LlamaCppVLM(
                llmPath: llmURL.path,
                draftModelPath: nil,
                nThreads: 4,
                contextSize: 4_096,
                gpuLayers: 999,
                maxContextSize: 16_384,
                kvBudgetBytes: 3_000_000_000
            )
            try runOnModel(plainModel, label: "plain_t2_s", prompt: turn2HardcodedPrompt, sampler: appDefaultSampler)
            try runOnModel(plainModel, label: "plain_chat_s", prompt: shortChatPrompt, sampler: appDefaultSampler)
            plainModel.invalidateTokenCache()
            let pgChat = try plainModel.generateText(prompt: shortChatPrompt, maxTokens: 160, sampler: greedySampler, reuseContext: true) { plainGreedyChat += $0 }
            print(formatBenchLine(label: "plain_chat_g", result: pgChat, diagLines: []))
            try runOnModel(plainModel, label: "plain_code_s", prompt: codePrompt, sampler: appDefaultSampler)
            plainModel.invalidateTokenCache()
            let pgCode = try plainModel.generateText(prompt: codePrompt, maxTokens: 160, sampler: greedySampler, reuseContext: true) { plainGreedyCode += $0 }
            print(formatBenchLine(label: "plain_code_g", result: pgCode, diagLines: []))
        }

        let specModel = try LlamaCppVLM(
            llmPath: llmURL.path,
            draftModelPath: draftURL.path,
            nThreads: 4,
            contextSize: 4_096,
            gpuLayers: 999,
            maxContextSize: 16_384,
            kvBudgetBytes: 3_000_000_000
        )
        XCTAssertTrue(specModel.usesDFlash2, "expected DFlash2 active")
        XCTAssertEqual(specModel.dflashMaxDraftTokens, GGUFLoadPolicy.dflashDefaultMaxDraftTokens)
        try runOnModel(specModel, label: "dflash2_t2_s", prompt: turn2HardcodedPrompt, sampler: appDefaultSampler)
        try runOnModel(specModel, label: "dflash2_chat_s", prompt: shortChatPrompt, sampler: appDefaultSampler)
        do {
            specModel.invalidateTokenCache()
            let before = Diagnostics.shared.recentEntries(category: "assistant").count
            var specGreedyChat = ""
            let sgChat = try specModel.generateText(prompt: shortChatPrompt, maxTokens: 160, sampler: greedySampler, reuseContext: true) { specGreedyChat += $0 }
            print(formatBenchLine(label: "dflash2_chat_g", result: sgChat, diagLines: latestAssistantLines(after: before)))
            XCTAssertEqual(specGreedyChat, plainGreedyChat, "greedy chat parity mismatch between plain and DFlash2 adaptive tree")
        }
        try runOnModel(specModel, label: "dflash2_code_s", prompt: codePrompt, sampler: appDefaultSampler)
        do {
            specModel.invalidateTokenCache()
            let before = Diagnostics.shared.recentEntries(category: "assistant").count
            var specGreedyCode = ""
            let sgCode = try specModel.generateText(prompt: codePrompt, maxTokens: 160, sampler: greedySampler, reuseContext: true) { specGreedyCode += $0 }
            print(formatBenchLine(label: "dflash2_code_g", result: sgCode, diagLines: latestAssistantLines(after: before)))
            XCTAssertEqual(specGreedyCode, plainGreedyCode, "greedy code parity mismatch between plain and DFlash2 adaptive tree")
        }
    }

    // MARK: - DFlash2 policy & selector

    func test_ggufPrewarmAndDFlashUbatchPolicies() {
        XCTAssertTrue(GGUFLoadPolicy.shouldPrewarmGGUFSystemPrompt(isAudioModel: false, profile: .standard))
        XCTAssertFalse(GGUFLoadPolicy.shouldPrewarmGGUFSystemPrompt(isAudioModel: true, profile: .standard))
        XCTAssertFalse(GGUFLoadPolicy.shouldPrewarmGGUFSystemPrompt(isAudioModel: false, profile: .compact))

        XCTAssertEqual(GGUFLoadPolicy.dflashDraftUbatchSize(configuredBatch: 512, blockSize: 16), 512)
        XCTAssertEqual(GGUFLoadPolicy.dflashDraftUbatchSize(configuredBatch: 1_024, blockSize: 16), 512)
        XCTAssertEqual(GGUFLoadPolicy.dflashDraftUbatchSize(configuredBatch: 256, blockSize: 16), 256)
        XCTAssertEqual(GGUFLoadPolicy.dflashDraftUbatchSize(configuredBatch: 8, blockSize: 16), 16)
    }

    func test_dflash2TreePlannerChoosesChainVsForkByExpectedValue() {
        let topK = 4
        let nBlock = 8
        let embedDim = 32
        var lattice = [Float](repeating: 0, count: nBlock * embedDim)

        func setRow(_ pos: Int, ids: [Int32], scores: [[Float]]) {
            let base = pos * embedDim
            for k in 0..<topK { lattice[base + k] = Float(ids[k]) }
            for pred in 0..<topK {
                for succ in 0..<topK {
                    lattice[base + topK + pred * topK + succ] = scores[pred][succ]
                }
            }
        }

        func uniformScores() -> [[Float]] {
            Array(repeating: Array(repeating: Float(0), count: topK), count: topK)
        }

        var noRNG: DFlash2RNG? = nil

        // Case 1: High confidence everywhere -> selects 7-draft chain.
        for pos in 1..<nBlock {
            var s = uniformScores()
            for pred in 0..<topK { s[pred][0] = 10 }
            setRow(pos, ids: [Int32(pos * 10 + 1), Int32(pos * 10 + 2), Int32(pos * 10 + 3), Int32(pos * 10 + 4)], scores: s)
        }
        let chainPlan = lattice.withUnsafeBufferPointer { buf in
            DFlash2Selector.planVerification(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0, maxDraftTokens: 7, allowTwoBranch: true, rng: &noRNG
            )
        }
        guard case .chain(let chain) = chainPlan else {
            return XCTFail("expected .chain on high-confidence lattice, got \(chainPlan)")
        }
        XCTAssertEqual(chain.tokens.count, 7)

        // Case 2: Uncertain pos 1 (50/50 split between id 11 & id 12), confident after both -> depth-1 fork (forkDepth == 0).
        lattice = [Float](repeating: 0, count: nBlock * embedDim)
        var s1 = uniformScores()
        s1[0][0] = 5.0; s1[0][1] = 4.9
        setRow(1, ids: [11, 12, 13, 14], scores: s1)
        var s2 = uniformScores()
        s2[0][0] = 10; s2[1][1] = 10
        setRow(2, ids: [21, 22, 23, 24], scores: s2)
        var s3 = uniformScores()
        s3[0][0] = 10; s3[1][1] = 10
        setRow(3, ids: [31, 32, 33, 34], scores: s3)
        for pos in 4..<nBlock {
            setRow(pos, ids: [Int32(pos * 10 + 1), Int32(pos * 10 + 2), Int32(pos * 10 + 3), Int32(pos * 10 + 4)], scores: uniformScores())
        }
        let fork0Plan = lattice.withUnsafeBufferPointer { buf in
            DFlash2Selector.planVerification(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0, maxDraftTokens: 7, allowTwoBranch: true, rng: &noRNG
            )
        }
        guard case .twoBranch(let d0, let b0, let b1, let q2_0) = fork0Plan else {
            return XCTFail("expected .twoBranch(forkDepth: 0), got \(fork0Plan)")
        }
        XCTAssertEqual(d0, 0)
        XCTAssertEqual(b0.tokens, [11, 21, 31])
        XCTAssertEqual(b1.tokens, [12, 22, 32])
        XCTAssertNil(q2_0)

        // Case 4: Same uncertain 50/50 lattice in sampled mode -> stays on full 7-token chain.
        var sampledRNG: DFlash2RNG? = DFlash2RNG(seed: 42)
        let sampledPlan = lattice.withUnsafeBufferPointer { buf in
            DFlash2Selector.planVerification(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0.6, maxDraftTokens: 7, allowTwoBranch: true, rng: &sampledRNG
            )
        }
        guard case .chain(let sampledChain) = sampledPlan else {
            return XCTFail("expected .chain in sampled mode even on uncertain lattice, got \(sampledPlan)")
        }
        XCTAssertEqual(sampledChain.tokens.count, 7)

        // Case 3: Confident pos 1 (id 11), uncertain pos 2 (50/50 between 21 & 22), confident pos 3 -> depth-2 fork (forkDepth == 1).
        lattice = [Float](repeating: 0, count: nBlock * embedDim)
        var c1 = uniformScores(); c1[0][0] = 10
        setRow(1, ids: [11, 12, 13, 14], scores: c1)
        var c2 = uniformScores(); c2[0][0] = 5.0; c2[0][1] = 4.9
        setRow(2, ids: [21, 22, 23, 24], scores: c2)
        var c3 = uniformScores(); c3[0][0] = 10; c3[1][1] = 10
        setRow(3, ids: [31, 32, 33, 34], scores: c3)
        for pos in 4..<nBlock {
            setRow(pos, ids: [Int32(pos * 10 + 1), Int32(pos * 10 + 2), Int32(pos * 10 + 3), Int32(pos * 10 + 4)], scores: uniformScores())
        }
        let fork1Plan = lattice.withUnsafeBufferPointer { buf in
            DFlash2Selector.planVerification(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0, maxDraftTokens: 7, allowTwoBranch: true, rng: &noRNG
            )
        }
        guard case .twoBranch(let d1, let fb0, let fb1, _) = fork1Plan else {
            return XCTFail("expected .twoBranch(forkDepth: 1), got \(fork1Plan)")
        }
        XCTAssertEqual(d1, 1)
        XCTAssertEqual(fb0.tokens, [11, 21, 31])
        XCTAssertEqual(fb1.tokens, [11, 22, 32])
    }

    func test_dflash2TwoBranchRejectionSamplingPreservesExactTargetDistribution() {
        let q1: [DFlash2Candidate] = [
            DFlash2Candidate(token: 1, probability: 0.45),
            DFlash2Candidate(token: 2, probability: 0.35),
            DFlash2Candidate(token: 3, probability: 0.15),
            DFlash2Candidate(token: 4, probability: 0.05),
        ]
        let target: [(token: Int32, probability: Float)] = [
            (1, 0.15),
            (2, 0.40),
            (3, 0.30),
            (4, 0.10),
            (5, 0.05),
        ]
        var rng = DFlash2RNG(seed: 12_345)
        let trials = 60_000
        var counts: [Int32: Int] = [:]

        for _ in 0..<trials {
            var u = rng.nextUnitFloat()
            let first = q1.first(where: { c in u -= c.probability; return u < 0 }) ?? q1.last!
            let remaining = q1.filter { $0.token != first.token }
            let z = remaining.reduce(Float(0)) { $0 + $1.probability }
            let q2 = remaining.map { DFlash2Candidate(token: $0.token, probability: $0.probability / z) }
            var u2 = rng.nextUnitFloat()
            let second = q2.first(where: { c in u2 -= c.probability; return u2 < 0 }) ?? q2.last!

            let step = DFlash2Selector.verifyTwoBranchRejectionStep(
                primaryToken: first.token,
                primaryDistribution: q1,
                secondaryToken: second.token,
                secondaryDistribution: q2,
                targetCandidates: target,
                uniform1: rng.nextUnitFloat(),
                uniform2: rng.nextUnitFloat(),
                residualDraw: rng.nextUnitFloat()
            )
            counts[step.chosenToken, default: 0] += 1
        }

        for entry in target {
            let empirical = Double(counts[entry.token, default: 0]) / Double(trials)
            XCTAssertEqual(empirical, Double(entry.probability), accuracy: 0.015,
                           "token \(entry.token) empirical=\(empirical) expected=\(entry.probability)")
        }
    }

    func test_dflash2DraftDepthPolicyEnforcesHeadroomAndBounds() {
        let q4Bytes: Int64 = 231_948_000
        let defaultCap = GGUFLoadPolicy.dflashDefaultMaxDraftTokens
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 16, nRsSeq: 15, usesGPU: true,
                spareMemoryBytes: q4Bytes + 300_000_000, draftFileBytes: q4Bytes),
            defaultCap
        )
        // Clamped by nRsSeq when target allocates fewer recurrent snapshots.
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 16, nRsSeq: 2, usesGPU: true,
                spareMemoryBytes: q4Bytes + 300_000_000, draftFileBytes: q4Bytes),
            2
        )
        // Hard cap at dflashDefaultMaxDraftTokens even for larger block sizes.
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 32, nRsSeq: 31, usesGPU: true,
                spareMemoryBytes: q4Bytes + 300_000_000, draftFileBytes: q4Bytes),
            defaultCap
        )
        // Insufficient headroom disables drafter cleanly.
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 16, nRsSeq: 15, usesGPU: true,
                spareMemoryBytes: q4Bytes + 200_000_000, draftFileBytes: q4Bytes),
            0
        )
        // CPU allows smaller compute reserve than GPU.
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 16, nRsSeq: 15, usesGPU: false,
                spareMemoryBytes: q4Bytes + 200_000_000, draftFileBytes: q4Bytes),
            defaultCap
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 1, nRsSeq: 15, usesGPU: true,
                spareMemoryBytes: 2_000_000_000, draftFileBytes: q4Bytes),
            0
        )
    }

    func test_dflash2AdaptiveRoundDraftCapScalesBetweenFiveAndSeven() {
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 7, frontier: 1311, isSampled: false, lastAcceptedDrafts: 0, ewmaAcceptedDrafts: 0.5
            ),
            7
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 7, frontier: 42, isSampled: true, lastAcceptedDrafts: 0, ewmaAcceptedDrafts: 1.0
            ),
            7
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 7, frontier: 1150, isSampled: true, lastAcceptedDrafts: 0, ewmaAcceptedDrafts: 1.0
            ),
            5
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 7, frontier: 1150, isSampled: true, lastAcceptedDrafts: 4, ewmaAcceptedDrafts: 1.0
            ),
            7
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 7, frontier: 1150, isSampled: true, lastAcceptedDrafts: 2, ewmaAcceptedDrafts: 1.6
            ),
            7
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 3, frontier: 1150, isSampled: false, lastAcceptedDrafts: 0, ewmaAcceptedDrafts: 0.0
            ),
            3
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 3, frontier: 42, isSampled: true, lastAcceptedDrafts: 5, ewmaAcceptedDrafts: 3.0
            ),
            3
        )
    }

    func test_dflash2LatticeWalkGreedyAndSampled() {
        let topK = 4
        let nBlock = 4
        let embedDim = 32 // >= 4 * 5 = 20
        var lattice = [Float](repeating: 0, count: nBlock * embedDim)

        func setRow(_ pos: Int, ids: [Int32], scores: [[Float]]) {
            let base = pos * embedDim
            for k in 0..<topK { lattice[base + k] = Float(ids[k]) }
            for pred in 0..<topK {
                for succ in 0..<topK {
                    lattice[base + topK + pred * topK + succ] = scores[pred][succ]
                }
            }
        }

        // pos 1: pred 0 picks succ index 2 (token 102)
        setRow(1, ids: [100, 101, 102, 103], scores: [
            [0, 1, 5, 0], [0, 0, 0, 0], [0, 0, 0, 0], [0, 0, 0, 0],
        ])
        // pos 2: pred 2 picks succ index 1 (token 201)
        setRow(2, ids: [200, 201, 202, 203], scores: [
            [9, 0, 0, 0], [0, 0, 0, 0], [1, 6, 0, 0], [0, 0, 0, 0],
        ])
        // pos 3: pred 1 picks succ index 3 (token 303)
        setRow(3, ids: [300, 301, 302, 303], scores: [
            [0, 0, 0, 0], [0, 1, 2, 7], [0, 0, 0, 0], [0, 0, 0, 0],
        ])

        var noRNG: DFlash2RNG? = nil
        let greedy = lattice.withUnsafeBufferPointer { buf in
            DFlash2Selector.walkLattice(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0, pMin: 0, rng: &noRNG)
        }
        XCTAssertEqual(greedy.tokens, [102, 201, 303])
        XCTAssertNil(greedy.distributions)

        // High pMin stops early when softmax top-1 probability falls below threshold.
        setRow(2, ids: [200, 201, 202, 203], scores: [
            [0, 0, 0, 0], [0, 0, 0, 0], [1, 1, 1, 1], [0, 0, 0, 0],
        ])
        let pruned = lattice.withUnsafeBufferPointer { buf in
            DFlash2Selector.walkLattice(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0, pMin: 0.5, rng: &noRNG)
        }
        XCTAssertEqual(pruned.tokens, [102])

        // Fixed seed produces identical sampled chains & normalized distributions,
        // invariant to candidate permutation (ggml_top_k is unordered).
        var rng1: DFlash2RNG? = DFlash2RNG(seed: 42)
        var rng2: DFlash2RNG? = DFlash2RNG(seed: 42)
        let s1 = lattice.withUnsafeBufferPointer { buf in
            DFlash2Selector.walkLattice(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0.8, pMin: 0, rng: &rng1)
        }
        // Permute pos 1 candidates and matching score columns.
        var permuted = lattice
        let b1 = embedDim
        let perm = [3, 1, 0, 2]
        for (newK, oldK) in perm.enumerated() {
            permuted[b1 + newK] = lattice[b1 + oldK]
            permuted[b1 + topK + newK] = lattice[b1 + topK + oldK]
        }
        // Also permute pos 2 predecessor rows to match pos 1's new indices.
        for (newPred, oldPred) in perm.enumerated() {
            for succ in 0..<topK {
                permuted[2 * embedDim + topK + newPred * topK + succ] =
                    lattice[2 * embedDim + topK + oldPred * topK + succ]
            }
        }
        let s2 = permuted.withUnsafeBufferPointer { buf in
            DFlash2Selector.walkLattice(
                lattice: buf.baseAddress!, nBlockTokens: nBlock, embedDim: embedDim,
                topK: topK, temperature: 0.8, pMin: 0, rng: &rng2)
        }
        XCTAssertEqual(s1.tokens, s2.tokens)
        XCTAssertEqual(s1.distributions?.count, 3)
        for dist in s1.distributions ?? [] {
            let sum = dist.reduce(Float(0)) { $0 + $1.probability }
            XCTAssertEqual(sum, 1.0, accuracy: 1e-4)
        }
    }

    func test_dflash2RejectionSamplingAcceptsAndResamplesResidual() {
        let draftDist = [
            DFlash2Candidate(token: 10, probability: 0.6),
            DFlash2Candidate(token: 20, probability: 0.4),
        ]
        // p(10) >= q(10) always accepts.
        let alwaysAccept = DFlash2Selector.verifyRejectionStep(
            draftToken: 10,
            draftDistribution: draftDist,
            targetCandidates: [(10, 0.7), (20, 0.3)],
            uniformDraw: 0.99,
            residualDraw: 0.5
        )
        XCTAssertTrue(alwaysAccept.accepted)
        XCTAssertEqual(alwaysAccept.chosenToken, 10)

        // p(10) / q(10) = 0.2 / 0.6 = 0.333... -> uniformDraw 0.2 accepts, 0.5 rejects.
        let targetSplit: [(token: Int32, probability: Float)] = [(10, 0.2), (20, 0.3), (30, 0.5)]
        let acceptRatio = DFlash2Selector.verifyRejectionStep(
            draftToken: 10,
            draftDistribution: draftDist,
            targetCandidates: targetSplit,
            uniformDraw: 0.2,
            residualDraw: 0.5
        )
        XCTAssertTrue(acceptRatio.accepted)
        XCTAssertEqual(acceptRatio.chosenToken, 10)

        // Residual mass is only on token 30 (0.5 - 0 = 0.5).
        let rejected = DFlash2Selector.verifyRejectionStep(
            draftToken: 10,
            draftDistribution: draftDist,
            targetCandidates: targetSplit,
            uniformDraw: 0.5,
            residualDraw: 0.1
        )
        XCTAssertFalse(rejected.accepted)
        XCTAssertEqual(rejected.chosenToken, 30)
    }

    func test_dflash2FastTargetDistributionMatchesLlamaSamplerChain() {
        let vocabSize = 256
        var logits = [Float](repeating: -6.0, count: vocabSize)
        // High positive penalized tokens, negative penalized tokens, and exact ties.
        logits[3] = 5.0    // penalized down to 5.0 / 1.25 = 4.0
        logits[7] = 4.2    // unpenalized -> rises above token 3
        logits[11] = 3.5   // tie with 19
        logits[19] = 3.5   // tie with 11 (lower ID 11 wins tie)
        logits[25] = 2.8
        logits[31] = 2.2
        logits[42] = 1.9
        logits[55] = 1.4
        logits[88] = -0.5  // negative penalized token -> -0.5 * 1.25 = -0.625
        logits[102] = 1.2
        logits[140] = 0.8
        logits[200] = 0.5
        let accepted: [Int32] = [3, 88, 3]
        let counts: [Int32: Int] = [3: 2, 88: 1]

        let cases: [(topK: Int, topP: Float, temp: Float, rep: Float)] = [
            (topK: 5, topP: 0.90, temp: 0.6, rep: 1.25),
            (topK: 8, topP: 1.00, temp: 0.1, rep: 1.10),
            (topK: 50, topP: 0.95, temp: 0.6, rep: 1.05),
            (topK: 4, topP: 0.65, temp: 1.5, rep: 1.00),
            (topK: 10, topP: 0.95, temp: 0.7, rep: 1.50),
        ]

        for cfg in cases {
            let expected = LlamaCppVLM.samplerChainProbabilitiesForTesting(
                logits: logits,
                acceptedTokens: accepted,
                repetitionPenalty: cfg.rep,
                topK: Int32(cfg.topK),
                topP: cfg.topP,
                temperature: cfg.temp
            )
            let actual = logits.withUnsafeBufferPointer { buf in
                DFlash2Selector.fastTargetDistribution(
                    logits: buf.baseAddress!,
                    vocabSize: vocabSize,
                    recentTokenCounts: counts,
                    repetitionPenalty: cfg.rep,
                    topK: cfg.topK,
                    topP: cfg.topP,
                    temperature: cfg.temp
                )
            }
            let expectedMap = Dictionary(uniqueKeysWithValues: expected.map { ($0.token, $0.probability) })
            let actualMap = Dictionary(uniqueKeysWithValues: actual.map { ($0.token, $0.probability) })
            XCTAssertEqual(actualMap.keys.sorted(), expectedMap.keys.sorted(), "Mismatch for \(cfg)")
            for (token, prob) in expectedMap {
                XCTAssertEqual(actualMap[token] ?? -1, prob, accuracy: 1e-5, "Token \(token) mismatch for \(cfg)")
            }
        }

        // Also test negative-only logits with repetition penalty.
        let negLogits: [Float] = [-1.0, -1.2, -1.5, -2.0, -3.0, -4.0]
        let negExpected = LlamaCppVLM.samplerChainProbabilitiesForTesting(
            logits: negLogits, acceptedTokens: [0], repetitionPenalty: 1.5,
            topK: 3, topP: 0.9, temperature: 0.6
        )
        let negActual = negLogits.withUnsafeBufferPointer { buf in
            DFlash2Selector.fastTargetDistribution(
                logits: buf.baseAddress!, vocabSize: negLogits.count,
                recentTokenCounts: [0: 1], repetitionPenalty: 1.5,
                topK: 3, topP: 0.9, temperature: 0.6
            )
        }
        let negExpMap = Dictionary(uniqueKeysWithValues: negExpected.map { ($0.token, $0.probability) })
        let negActMap = Dictionary(uniqueKeysWithValues: negActual.map { ($0.token, $0.probability) })
        XCTAssertEqual(negActMap.keys.sorted(), negExpMap.keys.sorted())
        for (token, prob) in negExpMap {
            XCTAssertEqual(negActMap[token] ?? -1, prob, accuracy: 1e-5)
        }

        // Verify vectorized greedy argmax handles negative values and exact ties.
        let tieLogits: [Float] = [-5.0, -2.0, -2.0, -3.5]
        let tieIdx = tieLogits.withUnsafeBufferPointer { buf in
            DFlash2Selector.fastGreedyArgmax(logits: buf.baseAddress!, vocabSize: tieLogits.count)
        }
        XCTAssertEqual(tieIdx, 1)
    }

    // MARK: - Profile resolution

    func test_lfm3VisionUsesSingleResidencyBoundedProfile() {
        let profile = LlamaCppVLMExecutionProfile.resolve(repoID: "LiquidAI/LFM3-VL-2B-GGUF")
        XCTAssertEqual(profile.contextSize, 4_096)
        XCTAssertEqual(profile.maxOutputTokens, 256)
        XCTAssertTrue(profile.requiresSingleResidency)
    }

    /// Only a GGUF text+vision preset is shared across Assistant and Lens, and
    /// a Lens-loaded copy must cover the Assistant's 8K audio window.
    func test_lfm3OmniIsSharedGGUFWithAssistantContext() {
        XCTAssertTrue(DualRoleModelPolicy.isSharedGGUF(repoID: "LiquidAI/LFM3-Omni-2B-GGUF"))
        XCTAssertFalse(DualRoleModelPolicy.isSharedGGUF(repoID: "LiquidAI/LFM3-Audio-2B-GGUF"))
        XCTAssertFalse(DualRoleModelPolicy.isSharedGGUF(repoID: "mlx-community/Qwen3-4B-Instruct-2507-4bit"))
        XCTAssertEqual(
            LlamaCppVLMExecutionProfile.resolve(repoID: "LiquidAI/LFM3-Omni-2B-GGUF").contextSize, 8_192)
    }

    /// Live captions send one small tile instead of the 1080×1920 frame.
    @MainActor
    func test_liveCaptionFrameIsCappedTo512LongSide() {
        let frame = CIImage(color: CIColor(red: 1, green: 0, blue: 0))
            .cropped(to: CGRect(x: 0, y: 0, width: 1080, height: 1920))
        let live = AnalysisService.liveSized(frame)
        XCTAssertEqual(live.extent.height, 512, accuracy: 0.5)
        XCTAssertEqual(live.extent.width, 288, accuracy: 0.5)
        let small = frame.cropped(to: CGRect(x: 0, y: 0, width: 300, height: 400))
        XCTAssertEqual(AnalysisService.liveSized(small).extent, small.extent)
    }

    func test_recurrentGemma4ByRepoID_getsCompactProfile() {
        let profile = GGUFGenerationProfile.resolve(
            repoID: "local_gemma-4-e4b-it-Q4_K_M",
            displayName: "gemma-4-e4b-it-Q4_K_M"
        )
        XCTAssertEqual(profile, .compact)
    }

    func test_recurrentGemma4ByDisplayName_getsCompactProfile() {
        let profile = GGUFGenerationProfile.resolve(
            repoID: "local_import-2",
            displayName: "Gemma4 E4B instruct"
        )
        XCTAssertEqual(profile, .compact)
    }

    func test_qwenImport_getsStandardProfile() {
        // Regression: the compact Gemma workaround previously applied to
        // every imported GGUF, truncating Qwen replies to ~128 tokens
        // mid-sentence.
        let profile = GGUFGenerationProfile.resolve(
            repoID: "local_Qwen3.8-9B-Q4_K_M",
            displayName: "local_Qwen3.8-9B-Q4_K_M"
        )
        XCTAssertEqual(profile, .standard)
    }

    func test_llamaAndGemma3Imports_getStandardProfile() {
        XCTAssertEqual(
            GGUFGenerationProfile.resolve(
                repoID: "local_Llama-3.2-3B-Q4_K_M",
                displayName: "local_Llama-3.2-3B-Q4_K_M"
            ),
            .standard
        )
        // Gemma 3 is NOT the recurrent family that needs the workaround.
        XCTAssertEqual(
            GGUFGenerationProfile.resolve(
                repoID: "ggml-org/gemma-3-4b-it-GGUF",
                displayName: "Gemma 3 4B IT (Q4_K_M GGUF)"
            ),
            .standard
        )
    }

    func test_recurrentGemma3n_getsCompactProfile() {
        // Gemma 3n uses the same recurrent (MatFormer) architecture and needs
        // the same bounded-context workaround as Gemma 4 E-series.
        XCTAssertEqual(
            GGUFGenerationProfile.resolve(
                repoID: "ggml-org/gemma-3n-E2B-it-GGUF",
                displayName: "Gemma 3n E2B IT (Q4_K_M GGUF)"
            ),
            .compact
        )
        XCTAssertEqual(
            GGUFGenerationProfile.resolve(
                repoID: "local_gemma3n-e4b-it-q4_k_m",
                displayName: "local_gemma3n-e4b-it-q4_k_m"
            ),
            .compact
        )
    }

    func test_denseGemma4Imports_getStandardProfile() {
        // 12B / 31B Gemma 4 are not the recurrent E-series that abort on a
        // 4K context. Applying the compact 128-token cap to them would
        // silently truncate every reply.
        XCTAssertEqual(
            GGUFGenerationProfile.resolve(
                repoID: "bartowski/gemma-4-12B-it-Q4_K_M",
                displayName: "gemma-4-12B-it-Q4_K_M"
            ),
            .standard
        )
        XCTAssertEqual(
            GGUFGenerationProfile.resolve(
                repoID: "local_gemma-4-31B-it",
                displayName: "Gemma 4 31B"
            ),
            .standard
        )
    }

    // MARK: - Budgets

    func test_compactProfile_keepsBoundedBudgets() {
        let profile = GGUFGenerationProfile.compact
        XCTAssertEqual(profile.contextTokens, 512)
        XCTAssertEqual(profile.inputBudget(requestedOutputTokens: 2_048), 240)
        XCTAssertEqual(profile.clampedOutputTokens(2_048), 448)
        // Prompt budget + the bridge's half-window reply reserve fit in 512.
        XCTAssertLessThanOrEqual(240 + profile.contextTokens / 2, profile.contextTokens)
    }

    func test_standardProfile_allowsFullUserOutputSetting() {
        let profile = GGUFGenerationProfile.standard
        XCTAssertEqual(profile.contextTokens, 4_096)
        XCTAssertEqual(profile.clampedOutputTokens(2_048), 2_048)
    }

    func test_standardInputBudget_reservesRequestedOutput() {
        let profile = GGUFGenerationProfile.standard
        // Default 2048-token reply setting: prompt gets the other half.
        XCTAssertEqual(profile.inputBudget(requestedOutputTokens: 2_048), 2_032)
        // Output reserve never exceeds half the window.
        XCTAssertEqual(profile.inputBudget(requestedOutputTokens: 8_192), 2_032)
        // Small requests leave more room for the prompt.
        XCTAssertEqual(profile.inputBudget(requestedOutputTokens: 512), 3_568)
    }

    func test_outputTokenCap_compactWinsOverUserSetting() {
        XCTAssertEqual(
            GGUFGenerationProfile.outputTokenCap(
                isGGUF: true,
                profile: .compact,
                requested: 2_048,
                thermalCap: 4_096
            ),
            448
        )
    }

    func test_outputTokenCap_standardHonorsThermalCap() {
        XCTAssertEqual(
            GGUFGenerationProfile.outputTokenCap(
                isGGUF: true,
                profile: .standard,
                requested: 2_048,
                thermalCap: 512
            ),
            512
        )
    }

    func test_outputTokenCap_nonGGUFIgnoresProfile() {
        XCTAssertEqual(
            GGUFGenerationProfile.outputTokenCap(
                isGGUF: false,
                profile: .compact,
                requested: 2_048,
                thermalCap: 4_096
            ),
            2_048
        )
    }

    // MARK: - Runtime messages / prompt

    func test_standardProfile_keepsSystemAndToolInstructions() {
        let messages = [
            ChatMessage(role: .system, content: "You are a coding assistant. Use tools."),
            ChatMessage(role: .user, content: "List files"),
        ]
        let kept = GGUFGenerationProfile.standard.messagesForRuntime(messages)
        XCTAssertEqual(kept.map(\.role), [.system, .user])
        XCTAssertEqual(kept.first?.content, "You are a coding assistant. Use tools.")
    }

    func test_compactProfile_dropsPersonaButKeepsConversationMemory() {
        let messages = [
            ChatMessage(role: .system, content: "You are a coding assistant. Use tools."),
            ChatMessage(role: .system, content: "[CONVERSATION MEMORY]\nUser likes Swift."),
            ChatMessage(role: .user, content: "Hi"),
        ]
        let kept = GGUFGenerationProfile.compact.messagesForRuntime(messages)
        XCTAssertEqual(kept.map(\.role), [.user, .user])
        XCTAssertTrue(kept[0].content.hasPrefix("[CONVERSATION MEMORY]"))
        XCTAssertEqual(kept[1].content, "Hi")
    }

    func test_standardQwenPrompt_usesChatMLAndGenerationCue() {
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Hello"),
        ]
        let prompt = GGUFGenerationProfile.standard.prompt(
            from: messages,
            template: .chatML,
            enableThinking: false
        )
        XCTAssertTrue(prompt.contains("<|im_start|>system\nBe brief.<|im_end|>"))
        XCTAssertTrue(prompt.contains("<|im_start|>user\nHello<|im_end|>"))
        XCTAssertTrue(prompt.hasSuffix("<|im_start|>assistant\n /no_think"))
        XCTAssertFalse(prompt.contains("user: Hello"))
    }

    func test_compactPrompt_usesPlainRolesAndAssistantCue() {
        let messages = [
            ChatMessage(role: .system, content: "Ignore this persona."),
            ChatMessage(role: .user, content: "Hello"),
        ]
        let prompt = GGUFGenerationProfile.compact.prompt(
            from: messages,
            template: .gemma,
            enableThinking: false
        )
        XCTAssertTrue(prompt.hasSuffix("user: Hello\n\nassistant:"))
        XCTAssertTrue(prompt.contains(CodingAssistantService.compactGroundingPrompt))
        XCTAssertFalse(prompt.contains("<start_of_turn>"))
        XCTAssertFalse(prompt.contains("Ignore this persona."))
    }

    func test_standardQwenPrompt_keepsToolInstructions() {
        let system = "Be brief." + ToolRunner.systemPromptAddendum
        let messages = [
            ChatMessage(role: .system, content: system),
            ChatMessage(role: .user, content: "What is 2+2 and search if needed"),
        ]
        let kept = GGUFGenerationProfile.standard.messagesForRuntime(messages)
        XCTAssertTrue(kept.contains { $0.content.contains("web_search") })
        XCTAssertTrue(kept.contains { $0.content.contains("file_read") })
        let prompt = GGUFGenerationProfile.standard.prompt(
            from: kept,
            template: .chatML,
            enableThinking: false
        )
        XCTAssertTrue(prompt.contains("```tool"))
        XCTAssertTrue(prompt.contains("web_search"))
        XCTAssertTrue(prompt.contains("file_read"))
        XCTAssertTrue(prompt.contains("calculator"))
        XCTAssertTrue(prompt.contains("Do not invent a tool result"))
    }

    func test_compactPrompt_stillOmitsToolAddendum() {
        let messages = [
            ChatMessage(role: .system, content: "Be brief." + ToolRunner.systemPromptAddendum),
            ChatMessage(role: .user, content: "Hi"),
        ]
        let prompt = GGUFGenerationProfile.compact.prompt(
            from: messages,
            template: .gemma,
            enableThinking: false
        )
        XCTAssertFalse(prompt.contains("web_search"))
        XCTAssertFalse(prompt.contains("```tool"))
    }

    func test_continuationPrompt_leavesLastAssistantOpen() {
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Write a story"),
            ChatMessage(role: .assistant, content: "Once upon a time"),
        ]
        let prompt = GGUFGenerationProfile.standard.prompt(
            from: messages,
            template: .chatML,
            enableThinking: false,
            leaveLastAssistantOpen: true
        )
        XCTAssertTrue(prompt.hasSuffix("<|im_start|>assistant\nOnce upon a time"))
        XCTAssertFalse(prompt.hasSuffix("<|im_start|>assistant\n /no_think"))
        XCTAssertFalse(prompt.contains("Please continue from where you left off"))
    }

    func test_compactContinuationPrompt_doesNotAddSecondAssistantCue() {
        let messages = [
            ChatMessage(role: .user, content: "Write a story"),
            ChatMessage(role: .assistant, content: "Once upon"),
        ]
        let prompt = GGUFGenerationProfile.compact.prompt(
            from: messages,
            template: .gemma,
            enableThinking: false,
            leaveLastAssistantOpen: true
        )
        XCTAssertTrue(prompt.hasSuffix("assistant: Once upon"))
        XCTAssertFalse(prompt.hasSuffix("assistant: Once upon\n\nassistant:"))
    }

    func test_prefixCache_reusesSharedTokens() {
        XCTAssertEqual(GGUFPrefixCache.commonPrefixLength([1, 2, 3, 4], [1, 2, 9]), 2)
        XCTAssertEqual(
            GGUFPrefixCache.reuseOffset(cached: [1, 2, 3], next: [1, 2, 3, 4, 5], reuseContext: true),
            3
        )
        // Exact match holds back 1 token so the final token's logits are refreshed.
        XCTAssertEqual(
            GGUFPrefixCache.reuseOffset(cached: [1, 2, 3], next: [1, 2, 3], reuseContext: true),
            2
        )
        XCTAssertEqual(
            GGUFPrefixCache.reuseOffset(cached: [1, 2, 3], next: [1, 2, 3, 4], reuseContext: false),
            0
        )
        XCTAssertEqual(
            GGUFPrefixCache.reuseOffset(cached: [9, 8], next: [1, 2], reuseContext: true),
            0
        )
    }

    func test_prefixCache_selectsLongestValidHybridCheckpoint() {
        let checkpoints = [
            [1, 2],
            [1, 2, 3, 4],
            [1, 2, 3, 9],      // diverges from cached & next
            [1, 2, 3, 4, 5],   // equals next.count (must leave >=1 token to decode)
        ]
        let cached = [1, 2, 3, 4, 5, 6, 7]
        let next = [1, 2, 3, 4, 5]
        XCTAssertEqual(
            GGUFPrefixCache.bestCheckpointIndex(checkpoints: checkpoints, cached: cached, next: next),
            1
        )
        // If live KV no longer holds the checkpoint prefix, reject it.
        XCTAssertNil(
            GGUFPrefixCache.bestCheckpointIndex(checkpoints: [[1, 2]], cached: [9, 9], next: [1, 2, 3])
        )
    }

    func test_ggufPrefillBatchAndThreadPolicies() {
        XCTAssertEqual(GGUFLoadPolicy.preferredBatchSize(contextSize: 4_096, isMacCatalyst: false), 512)
        XCTAssertEqual(
            GGUFLoadPolicy.preferredBatchSize(
                contextSize: 16_384,
                streamMoEExpertsFromStorage: true,
                spareMemoryBytes: 4_000_000_000,
                isMacCatalyst: false
            ),
            1_024
        )
        XCTAssertEqual(
            GGUFLoadPolicy.preferredBatchSize(
                contextSize: 16_384,
                streamMoEExpertsFromStorage: true,
                spareMemoryBytes: 1_500_000_000,
                isMacCatalyst: false
            ),
            512
        )
        XCTAssertEqual(GGUFLoadPolicy.preferredBatchSize(contextSize: 4_096, isMacCatalyst: true), 1_024)
        XCTAssertEqual(GGUFLoadPolicy.preferredBatchSize(contextSize: 256, isMacCatalyst: true), 256)

        XCTAssertEqual(GGUFLoadPolicy.prefillChunkSize(configuredBatch: 512, reuseContext: true), 512)
        XCTAssertEqual(GGUFLoadPolicy.prefillChunkSize(configuredBatch: 1_024, reuseContext: true), 1_024)
        XCTAssertEqual(GGUFLoadPolicy.prefillChunkSize(configuredBatch: 512, reuseContext: false), 64)

        let iosThreads = GGUFLoadPolicy.threadCounts(activeProcessors: 6, performanceCores: 2, isMacCatalyst: false)
        XCTAssertEqual(iosThreads.decode, 4)
        XCTAssertEqual(iosThreads.batch, 4)

        let macThreads = GGUFLoadPolicy.threadCounts(activeProcessors: 10, performanceCores: 8, isMacCatalyst: true)
        XCTAssertEqual(macThreads.decode, 8)
        XCTAssertEqual(macThreads.batch, 8)
    }

    func test_postAllocationSpareMemoryAndPrewarmPolicies() {
        // Exact telemetry from iPhone19,3 (6.00 GiB Jetsam ceiling) loading Qwen4-35B-A3B NVFP4 Fast.
        let postSpare = GGUFLoadPolicy.postAllocationSpareMemory(
            availableBytes: 6_281_377_592,
            moeCacheBytes: 3_536_055_474,
            kvBudgetBytes: 589_342_579
        )
        XCTAssertEqual(postSpare, 2_155_979_539)
        XCTAssertEqual(
            GGUFLoadPolicy.preferredBatchSize(
                contextSize: 16_384,
                streamMoEExpertsFromStorage: true,
                spareMemoryBytes: postSpare,
                isMacCatalyst: false
            ),
            512
        )
        XCTAssertEqual(
            GGUFLoadPolicy.preferredBatchSize(
                contextSize: 16_384,
                streamMoEExpertsFromStorage: true,
                spareMemoryBytes: 2_500_000_000,
                isMacCatalyst: false
            ),
            1_024
        )
        XCTAssertEqual(
            GGUFLoadPolicy.postAllocationSpareMemory(
                availableBytes: 1_000_000_000,
                moeCacheBytes: 800_000_000,
                kvBudgetBytes: 500_000_000
            ),
            0
        )

        XCTAssertEqual(
            GGUFLoadPolicy.prewarmChunkSize(
                configuredBatch: 512,
                streamMoEExpertsFromStorage: true,
                isMacCatalyst: false
            ),
            256
        )
        XCTAssertEqual(
            GGUFLoadPolicy.prewarmChunkSize(
                configuredBatch: 1_024,
                streamMoEExpertsFromStorage: true,
                isMacCatalyst: false
            ),
            256
        )
        XCTAssertEqual(
            GGUFLoadPolicy.prewarmChunkSize(
                configuredBatch: 1_024,
                streamMoEExpertsFromStorage: false,
                isMacCatalyst: false
            ),
            512
        )
        XCTAssertEqual(
            GGUFLoadPolicy.prewarmChunkSize(
                configuredBatch: 1_024,
                streamMoEExpertsFromStorage: true,
                isMacCatalyst: true
            ),
            1_024
        )
        XCTAssertEqual(
            GGUFLoadPolicy.prewarmChunkSize(
                configuredBatch: 128,
                streamMoEExpertsFromStorage: true,
                isMacCatalyst: false
            ),
            128
        )

        XCTAssertTrue(CodingAssistantService.shouldUnloadModelForCamera(processAvailableBytes: 500_000_000, isGenerating: false))
        XCTAssertFalse(CodingAssistantService.shouldUnloadModelForCamera(processAvailableBytes: 600_000_000, isGenerating: false))
        XCTAssertFalse(CodingAssistantService.shouldUnloadModelForCamera(processAvailableBytes: 0, isGenerating: false))
        XCTAssertFalse(CodingAssistantService.shouldUnloadModelForCamera(processAvailableBytes: 300_000_000, isGenerating: true))
    }

    @MainActor
    func test_conversationTitlerHeuristicStripsSlashCommandsCodeAndURLs() {
        XCTAssertEqual(
            ConversationTitler.heuristicTitle(from: "/diagram Show how Swift concurrency works in detail"),
            "show how swift concurrency works"
        )
        XCTAssertEqual(
            ConversationTitler.heuristicTitle(from: "Fix crash in https://example.com/a\n```swift\nlet x = 1\n```"),
            "fix crash in"
        )
    }

    func test_ggufMTPAndQ4KVPolicies() {
        // Depth 1 (fastest on Metal per llama.cpp #33832), only on single-head
        // MTP models with comfortable spare headroom.
        XCTAssertEqual(GGUFLoadPolicy.mtpDraftDepth(nLayerNextN: 1, usesGPU: true, spareMemoryBytes: 2_500_000_000), 1)
        XCTAssertEqual(GGUFLoadPolicy.mtpDraftDepth(nLayerNextN: 1, usesGPU: true, spareMemoryBytes: 1_000_000_000), 0)
        XCTAssertEqual(GGUFLoadPolicy.mtpDraftDepth(nLayerNextN: 2, usesGPU: true, spareMemoryBytes: 2_500_000_000), 0)
        XCTAssertEqual(GGUFLoadPolicy.mtpDraftDepth(nLayerNextN: 1, usesGPU: false, spareMemoryBytes: 2_500_000_000), 0)

        // The MTP layer gets its own small Metal expert cache only while the
        // trunk streams MoE experts and already earned a large one.
        XCTAssertEqual(
            GGUFLoadPolicy.mtpMoECacheBudget(mainMoECacheBytes: 3_221_225_472, streamMoEExpertsFromStorage: true),
            192 * 1024 * 1024
        )
        XCTAssertEqual(GGUFLoadPolicy.mtpMoECacheBudget(mainMoECacheBytes: 256 * 1024 * 1024, streamMoEExpertsFromStorage: true), 0)
        XCTAssertEqual(GGUFLoadPolicy.mtpMoECacheBudget(mainMoECacheBytes: 3_221_225_472, streamMoEExpertsFromStorage: false), 0)

        // 4-bit K/V only for MoE-streaming quantized text contexts.
        XCTAssertTrue(GGUFLoadPolicy.prefersQ4KV(streamMoEExpertsFromStorage: true, quantizedKV: true))
        XCTAssertFalse(GGUFLoadPolicy.prefersQ4KV(streamMoEExpertsFromStorage: false, quantizedKV: true))
        XCTAssertFalse(GGUFLoadPolicy.prefersQ4KV(streamMoEExpertsFromStorage: true, quantizedKV: false))
    }

    func test_qwen4SystemPrefixMatchesFormattedPromptLeadingBytes() {
        let messages = [
            ChatMessage(role: .system, content: "You are helpful."),
            ChatMessage(role: .user, content: "Hello"),
        ]
        let prefix = ChatTemplate.qwen4.formatSystemPrefix(messages: [messages[0]])
        let full = ChatTemplate.qwen4.format(messages: messages, enableThinking: false)
        XCTAssertNotNil(prefix)
        XCTAssertTrue(full.hasPrefix(prefix ?? ""))
        XCTAssertNil(ChatTemplate.gemma.formatSystemPrefix(messages: [messages[0]]))
    }

    /// The post-load pre-warm only pays off when its prefix is byte-for-byte
    /// the start of the first real prompt, thinking on or off. Hybrid models
    /// (Qwen 4, Pack of Pups) cannot trim a mismatched prefix and re-prefill
    /// from token 0.
    func test_systemPrefixMatchesFirstTurnPromptWithThinkingOnAndOff() {
        let system = ConsumerContentPolicy.messagesWithSafetyInstructions([
            ChatMessage(role: .system, content: "You are helpful.")
        ])
        let turn = system + [ChatMessage(role: .user, content: "Hello")]
        let templates: [ChatTemplate] = [
            ChatTemplate.detect(for: "Hugme06/Pack-of-Pups-GGUF"), .qwen4,
        ]
        for template in templates {
            for thinking in [false, true] {
                let prefix = template.formatSystemPrefix(messages: system, enableThinking: thinking)
                let full = GGUFGenerationProfile.standard.prompt(
                    from: turn, template: template,
                    enableThinking: thinking, leaveLastAssistantOpen: false
                )
                XCTAssertNotNil(prefix, "\(template.format) thinking=\(thinking)")
                XCTAssertTrue(
                    full.hasPrefix(prefix ?? "\u{0}"),
                    "\(template.format) thinking=\(thinking)\nprefix: \((prefix ?? "").prefix(160).debugDescription)\nfull:   \(full.prefix(160).debugDescription)"
                )
            }
        }
    }

    func test_continuationStartsAfterCachedSequence() {
        XCTAssertEqual(
            GGUFPrefixCache.continuationDecodePosition(
                cachedTokenCount: 120,
                generatedSinceResume: 0
            ),
            120
        )
        XCTAssertEqual(
            GGUFPrefixCache.continuationDecodePosition(
                cachedTokenCount: 120,
                generatedSinceResume: 3
            ),
            123
        )
    }

    func test_continuationLimitLeavesContextSentinelSpace() {
        XCTAssertEqual(
            GGUFPrefixCache.continuationLimit(
                contextSize: 512,
                cachedTokenCount: 400,
                requested: 256
            ),
            111
        )
        XCTAssertEqual(
            GGUFPrefixCache.continuationLimit(
                contextSize: 512,
                cachedTokenCount: 511,
                requested: 256
            ),
            0
        )
    }

    func test_mlXProfileDoesNotCapGGUFOutput() {
        XCTAssertEqual(
            AssistantGenerationBudget.maxTokens(
                runtime: .llamaCpp,
                requested: 2_048,
                thermalCap: 4_096,
                backendCap: 256
            ),
            2_048
        )
        XCTAssertEqual(
            AssistantGenerationBudget.maxTokens(
                runtime: .mlx,
                requested: 2_048,
                thermalCap: 4_096,
                backendCap: 256
            ),
            256
        )
    }

    func test_ornithUsesQwen35PromptContract() {
        XCTAssertEqual(
            ChatTemplate.detect(for: "local_Ornith-1.5-9B-Q5_K_M").format,
            ChatTemplate.qwen35.format
        )
    }

    func test_prefetchPolicyRequiresChargingAndNominalThermalState() {
        XCTAssertTrue(
            ModelResidency.allowsBackgroundPrefetch(
                thermalState: .nominal,
                isCharging: true,
                lowPowerMode: false
            )
        )
        XCTAssertFalse(
            ModelResidency.allowsBackgroundPrefetch(
                thermalState: .nominal,
                isCharging: false,
                lowPowerMode: false
            )
        )
        XCTAssertFalse(
            ModelResidency.allowsBackgroundPrefetch(
                thermalState: .serious,
                isCharging: true,
                lowPowerMode: false
            )
        )
    }

    func test_samplerSpec_preservesUserSettings() {
        let spec = LlamaCppVLM.GGUFSamplerSpec(
            temperature: 0.2,
            topP: 0.8,
            topK: 40,
            repetitionPenalty: 1.1,
            seed: 7
        )
        XCTAssertEqual(spec.temperature, 0.2)
        XCTAssertEqual(spec.topP, 0.8)
        XCTAssertEqual(spec.topK, 40)
        XCTAssertEqual(spec.repetitionPenalty, 1.1)
        XCTAssertEqual(spec.seed, 7)
    }
}
