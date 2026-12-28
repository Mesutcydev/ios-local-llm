import XCTest
import os
@testable import IOSLocalLLM

final class Metal4LFM3IntegrationTests: XCTestCase {

    // MARK: - Streamed text batching

    func test_streamBatcherJoinsPiecesWithoutLosingTextOrDelayingToolCalls() {
        let sent = OSAllocatedUnfairLock(initialState: [String]())
        let batched = Metal4StreamBatcher(interval: .seconds(60)) { text in sent.withLock { $0.append(text) } }
        batched.add("a")            // the first piece is shown at once
        batched.add("b")
        batched.add("c")
        batched.add("}")            // may end a tool call
        batched.add("d")
        batched.flush()
        batched.flush()             // nothing left
        XCTAssertEqual(sent.withLock { $0 }, ["a", "bc}", "d"])

        sent.withLock { $0 = [] }
        let direct = Metal4StreamBatcher(interval: .zero) { text in sent.withLock { $0.append(text) } }
        ["a", "b", "c"].forEach(direct.add)
        direct.flush()
        XCTAssertEqual(sent.withLock { $0 }, ["a", "b", "c"], "callers that count pieces get every one")
    }

    // MARK: - Bundled drafter vocabulary

    /// Without this file the drafter can't be converted, and nothing fails until
    /// a user downloads LFM3. A regenerated project once left it out.
    func test_draftVocabularyIsBundled() throws {
        let url = try XCTUnwrap(LFM3MetalPackingLayout().draftVocabulary)
        XCTAssertEqual(try Data(contentsOf: url).count, 49_152 * MemoryLayout<Int32>.size)
    }

    // MARK: - 1. Capability Detection & llama.cpp Fallback Routing

    /// The system prompt is read before the first message. That only helps if
    /// a real turn starts with the same text, up to the reply's cue; the
    /// engine drops the last 32 tokens, which must cover that cue.
    @MainActor
    func test_warmedSystemPromptIsTheStartOfEveryTurn() {
        let system = ChatMessage(role: .system, content: "You are a concise local assistant.")
        var withCards = system
        withCards.content += "\n\n" + AnswerComponents.deviceInstructions
        let user = ChatMessage(role: .user, content: "Compare three phones in a table")
        let warmed = ChatTemplate.lfm3.format(messages: [system])
        for thinking in [false, true] {
            let turn = ChatTemplate.lfm3.format(messages: [system, user], enableThinking: thinking)
            let shared = warmed.commonPrefix(with: turn)
            XCTAssertTrue(shared.contains(system.content))
            XCTAssertLessThan(warmed.count - shared.count, 32)
        }
        let cards = ChatTemplate.lfm3.format(messages: [withCards, user])
        XCTAssertTrue(warmed.commonPrefix(with: cards).hasSuffix(system.content))
    }

    func test_routingSelectsMetal4OnlyWhenApple10AndOS27AndProviderAndLibraryPresent() {
        let apple10OS27 = Metal4AcceleratorCapability.Snapshot(
            deviceName: "Apple A19 Pro GPU",
            supportsApple10GPU: true,
            osMajorVersion: 27,
            osMinorVersion: 0,
            isSimulator: false,
            isMacCatalyst: false,
            hasCompiledMetal4Library: true
        )
        let route = LFM3BackendRoutingPolicy.resolve(
            capability: apple10OS27,
            providerID: "test.metal4",
            modelArchitecture: "lfm3",
            primaryQuantization: "q4_0"
        )
        XCTAssertEqual(route, .metal4Accelerated(providerID: "test.metal4"))
        XCTAssertTrue(route.usesMetal4)

        // Newer point release (27.3) also qualifies.
        let apple10OS273 = Metal4AcceleratorCapability.Snapshot(
            deviceName: "Apple M5 Max",
            supportsApple10GPU: true,
            osMajorVersion: 27,
            osMinorVersion: 3,
            isSimulator: false,
            isMacCatalyst: true,
            hasCompiledMetal4Library: true
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: apple10OS273,
                providerID: "test.metal4",
                modelArchitecture: "LFM3",
                primaryQuantization: "Q4_0"
            ),
            .metal4Accelerated(providerID: "test.metal4")
        )
    }

    func test_routingFallsBackToLlamaCppAcrossUnsupportedMatrix() {
        // Older iOS (26.5 / 18.0) — prevents Metal 4 iOS 26 vs 27 compiler mismatch.
        let os26 = Metal4AcceleratorCapability.Snapshot(
            deviceName: "Apple A19 Pro GPU",
            supportsApple10GPU: true,
            osMajorVersion: 26,
            osMinorVersion: 5,
            isSimulator: false,
            isMacCatalyst: false,
            hasCompiledMetal4Library: true
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: os26,
                providerID: "test.metal4",
                modelArchitecture: "lfm3",
                primaryQuantization: "q4_0"
            ),
            .llamaCppFallback(reason: .unsupportedOSVersion(major: 26, minor: 5))
        )

        // Older silicon (pre-Apple10, e.g. A18 Pro / M4).
        let apple9 = Metal4AcceleratorCapability.Snapshot(
            deviceName: "Apple A18 Pro GPU",
            supportsApple10GPU: false,
            osMajorVersion: 27,
            osMinorVersion: 1,
            isSimulator: false,
            isMacCatalyst: false,
            hasCompiledMetal4Library: true
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: apple9,
                providerID: "test.metal4",
                modelArchitecture: "lfm3",
                primaryQuantization: "q4_0"
            ),
            .llamaCppFallback(reason: .unsupportedGPUFamily(deviceName: "Apple A18 Pro GPU"))
        )

        // iOS Simulator always falls back.
        let simulator = Metal4AcceleratorCapability.Snapshot(
            deviceName: "Apple M5 GPU",
            supportsApple10GPU: true,
            osMajorVersion: 27,
            osMinorVersion: 3,
            isSimulator: true,
            isMacCatalyst: false,
            hasCompiledMetal4Library: true
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: simulator,
                providerID: "test.metal4",
                modelArchitecture: "lfm3",
                primaryQuantization: "q4_0"
            ),
            .llamaCppFallback(reason: .simulatorUnsupported)
        )

        // Missing registered provider (default open-source build).
        let capable = Metal4AcceleratorCapability.Snapshot(
            deviceName: "Apple A19 Pro GPU",
            supportsApple10GPU: true,
            osMajorVersion: 27,
            osMinorVersion: 0,
            isSimulator: false,
            isMacCatalyst: false,
            hasCompiledMetal4Library: true
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: capable,
                providerID: nil,
                modelArchitecture: "lfm3",
                primaryQuantization: "q4_0"
            ),
            .llamaCppFallback(reason: .noRegisteredProvider)
        )

        // Missing compiled Metal 4 metallib.
        let noLib = Metal4AcceleratorCapability.Snapshot(
            deviceName: "Apple A19 Pro GPU",
            supportsApple10GPU: true,
            osMajorVersion: 27,
            osMinorVersion: 0,
            isSimulator: false,
            isMacCatalyst: false,
            hasCompiledMetal4Library: false
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: noLib,
                providerID: "test.metal4",
                modelArchitecture: "lfm3",
                primaryQuantization: "q4_0"
            ),
            .llamaCppFallback(reason: .missingMetal4Library)
        )

        // Unsupported architecture / quantization / policy disabled.
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: capable,
                providerID: "test.metal4",
                modelArchitecture: "qwen4",
                primaryQuantization: "q4_0"
            ),
            .llamaCppFallback(reason: .unsupportedModelArchitecture("qwen4"))
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: capable,
                providerID: "test.metal4",
                modelArchitecture: "lfm3",
                primaryQuantization: "q4_k_m"
            ),
            .llamaCppFallback(reason: .unsupportedQuantization("q4_k_m"))
        )
        XCTAssertEqual(
            LFM3BackendRoutingPolicy.resolve(
                capability: capable,
                providerID: "test.metal4",
                modelArchitecture: "lfm3",
                primaryQuantization: "q4_0",
                isMetal4Enabled: false
            ),
            .llamaCppFallback(reason: .disabledByPolicy)
        )
    }

    // MARK: - 2. Pure-Foundation GGUF v3 Inspector & Q4_0 Codec

    func test_ggufInspectorParsesLFM3AndDFlash2MetadataAndReadsQ40Tensor() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a synthetic Q4_0 block (32 weights = 18 bytes) with scale d = 0.5
        // and nibble values 0..15 / 15..0.
        let scaleBits = Float16(0.5).bitPattern
        var rawBlock = Data()
        rawBlock.append(UInt8(scaleBits & 0xFF))
        rawBlock.append(UInt8(scaleBits >> 8))
        for j in 0..<16 {
            let lo = UInt8(j & 0x0F)
            let hi = UInt8((15 - j) & 0x0F)
            rawBlock.append(lo | (hi << 4))
        }

        let targetURL = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeSyntheticGGUF(
            to: targetURL,
            metadata: [
                ("general.architecture", .string("lfm3")),
                ("lfm3.block_count", .uint32(24)),
                ("lfm3.embedding_length", .uint32(2048)),
                ("lfm3.attention.head_count", .uint32(16)),
                ("lfm3.attention.head_count_kv", .uint32(4)),
                ("lfm3.attention.key_length", .uint32(128)),
                ("lfm3.shortconv.l_cache", .uint32(7)),
                ("lfm3.attention.sliding_window", .uint32(4096)),
                ("lfm3.rope.freq_base", .float32(1_000_000)),
                ("lfm3.attention.layer_norm_rms_epsilon", .float32(1e-5)),
                ("tokenizer.ggml.tokens", .stringArray(["<|startoftext|>", "hello", "world"])),
            ],
            tensors: [
                (name: "blk.0.attn_q.weight", dims: [32, 1], type: .q4_0, payload: rawBlock),
            ]
        )

        let summary = try GGUFStructureInspector.inspect(url: targetURL)
        XCTAssertEqual(summary.version, 3)
        XCTAssertEqual(summary.architecture, "lfm3")
        XCTAssertEqual(summary.blockCount, 24)
        XCTAssertEqual(summary.embeddingLength, 2048)
        XCTAssertEqual(summary.attentionHeadCount, 16)
        XCTAssertEqual(summary.attentionKVHeadCount, 4)
        XCTAssertEqual(summary.attentionKeyLength, 128)
        XCTAssertEqual(summary.convCacheWidth, 7)
        XCTAssertEqual(summary.slidingWindow, 4096)
        XCTAssertEqual(summary.dominantMatrixQuantization, "q4_0")
        // Tokenizer token array is deliberately skipped to keep RAM minimal.
        XCTAssertNil(summary.metadata["tokenizer.ggml.tokens"])

        let tensor = try XCTUnwrap(summary.tensor(named: "blk.0.attn_q.weight"))
        XCTAssertEqual(tensor.tensorType, .q4_0)
        XCTAssertEqual(tensor.byteLength, 18)

        let readBytes = try GGUFStructureInspector.readTensorBytes(from: summary, tensor: tensor)
        XCTAssertEqual(readBytes, rawBlock)

        let split = try GGUFQ40BlockCodec.splitBlocks(readBytes)
        XCTAssertEqual(split.scaleBits, [scaleBits])
        let deq = GGUFQ40BlockCodec.dequantize(split)
        XCTAssertEqual(deq.count, 32)
        // Element 0 had nibble 0 -> 0.5 * (0 - 8) = -4.0; element 16 had nibble 15 -> 0.5 * (15 - 8) = +3.5.
        XCTAssertEqual(deq[0], -4.0, accuracy: 1e-4)
        XCTAssertEqual(deq[8], 0.0, accuracy: 1e-4)
        XCTAssertEqual(deq[16], 3.5, accuracy: 1e-4)
        XCTAssertEqual(deq[31], -4.0, accuracy: 1e-4)

        // Symmetric quantize -> dequantize round-trip stays exact for representable grid values.
        let requantized = try GGUFQ40BlockCodec.quantizeSymmetric(deq)
        let roundTrip = GGUFQ40BlockCodec.dequantize(requantized)
        for i in 0..<32 {
            XCTAssertEqual(roundTrip[i], deq[i], accuracy: 1e-3)
        }

        // Also verify DFlash2 drafter metadata extraction.
        let draftURL = dir.appendingPathComponent("LFM3-1.7B-DFlash2-Q4_0.gguf")
        try Self.writeSyntheticGGUF(
            to: draftURL,
            metadata: [
                ("general.architecture", .string("dflash")),
                ("dflash.block_size", .uint32(16)),
                ("dflash.selector_rank", .uint32(64)),
                ("dflash.selector_top_k", .uint32(32)),
                ("dflash.target_layers", .uint32Array([4, 8, 12, 16, 20])),
                ("tokenizer.ggml.mask_token_id", .uint32(124893)),
            ],
            tensors: []
        )
        let draftSummary = try GGUFStructureInspector.inspect(url: draftURL)
        XCTAssertTrue(draftSummary.isDFlashDrafter)
        XCTAssertEqual(draftSummary.dflashBlockSize, 16)
        XCTAssertEqual(draftSummary.dflashSelectorRank, 64)
        XCTAssertEqual(draftSummary.dflashSelectorTopK, 32)
        XCTAssertEqual(draftSummary.dflashTargetLayers, [4, 8, 12, 16, 20])
        XCTAssertEqual(draftSummary.dflashMaskTokenID, 124893)
    }

    // MARK: - 3. Pre-Packed Discovery, On-Device Packing, Cancellation & Cache Eviction

    func test_packedWeightCacheConvertsAtomicallyReusesCacheAndInvalidatesOnChange() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x01)

        let layout = MockPackingLayout()
        let cache = Metal4PackedWeightCache(availableDiskSpaceProvider: { _ in 10_000_000_000 })
        let token = Metal4CancellationToken()

        // First call converts on device.
        let first = try cache.prepareArtifacts(
            modelDirectory: dir,
            targetGGUF: targetGGUF,
            draftGGUF: nil,
            visionGGUF: nil,
            layout: layout,
            cancellation: token
        )
        XCTAssertEqual(layout.targetPackCount, 1)
        XCTAssertEqual(first.manifest.origin, .convertedOnDevice)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.targetBinaryURL.path))

        // Second call hits cache without re-running packer.
        let second = try cache.prepareArtifacts(
            modelDirectory: dir,
            targetGGUF: targetGGUF,
            draftGGUF: nil,
            visionGGUF: nil,
            layout: layout,
            cancellation: token
        )
        XCTAssertEqual(layout.targetPackCount, 1)
        XCTAssertEqual(second.targetBinaryURL, first.targetBinaryURL)

        // Mutating the source GGUF changes its fingerprint and forces a clean re-pack.
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x02, padTailBytes: 64)
        _ = try cache.prepareArtifacts(
            modelDirectory: dir,
            targetGGUF: targetGGUF,
            draftGGUF: nil,
            visionGGUF: nil,
            layout: layout,
            cancellation: token
        )
        XCTAssertEqual(layout.targetPackCount, 2)

        // Purging removes converted cache and reports non-zero reclaimed bytes.
        let reclaimed = cache.purgeConvertedCache(in: dir)
        XCTAssertGreaterThan(reclaimed, 0)
        XCTAssertNil(
            cache.findValidPackedArtifacts(
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: nil,
                visionGGUF: nil,
                layoutIdentifier: layout.layoutIdentifier,
                layoutVersion: layout.layoutVersion
            )
        )
    }

    func test_packedWeightCachePrefersPrePackedArtifactsAndRejectsLowDiskAndCleansUpCancel() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x03)

        let layout = MockPackingLayout()

        // 1. Low disk space fails before creating any files.
        let lowDiskCache = Metal4PackedWeightCache(availableDiskSpaceProvider: { _ in 1024 })
        XCTAssertThrowsError(
            try lowDiskCache.prepareArtifacts(
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: nil,
                visionGGUF: nil,
                layout: layout,
                cancellation: Metal4CancellationToken()
            )
        ) { error in
            guard case Metal4WeightPackerError.insufficientDiskSpace = error else {
                XCTFail("Expected insufficientDiskSpace, got \(error)")
                return
            }
        }
        XCTAssertEqual(layout.targetPackCount, 0)

        // 2. Cooperative cancellation mid-pack cleans up temporary files cleanly.
        let cancellingLayout = MockPackingLayout(cancelMidPack: true)
        let okCache = Metal4PackedWeightCache(availableDiskSpaceProvider: { _ in 10_000_000_000 })
        let cancelToken = Metal4CancellationToken()
        XCTAssertThrowsError(
            try okCache.prepareArtifacts(
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: nil,
                visionGGUF: nil,
                layout: cancellingLayout,
                cancellation: cancelToken
            )
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
        let cacheDir = dir.appendingPathComponent(Metal4PackedWeightCache.cacheSubdirectoryName)
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        XCTAssertTrue(leftover.isEmpty, "Cancelled pack must leave no temp/partial files: \(leftover)")

        // 3. Pre-packed `.bin` + manifest at model root is discovered with zero conversion.
        let prePackedBin = dir.appendingPathComponent("LFM3-1.7B-Q4_0.prepacked.bin")
        try Data(repeating: 0x5A, count: 256).write(to: prePackedBin)
        let prePackedManifest = Metal4PackedArtifactManifest(
            schemaVersion: Metal4PackedArtifactManifest.currentSchemaVersion,
            layoutIdentifier: layout.layoutIdentifier,
            layoutVersion: layout.layoutVersion,
            architecture: "lfm3",
            sourceTarget: try Metal4SourceFingerprint.measure(url: targetGGUF),
            sourceDraft: nil,
            sourceVision: nil,
            packedTargetFilename: prePackedBin.lastPathComponent,
            packedDraftFilename: nil,
            packedVisionFilename: nil,
            totalPackedBytes: 256,
            origin: .prePacked
        )
        let manifestURL = dir.appendingPathComponent(Metal4PackedWeightCache.manifestFilename)
        try JSONEncoder().encode(prePackedManifest).write(to: manifestURL)

        let resolved = try okCache.prepareArtifacts(
            modelDirectory: dir,
            targetGGUF: targetGGUF,
            draftGGUF: nil,
            visionGGUF: nil,
            layout: layout,
            cancellation: Metal4CancellationToken()
        )
        XCTAssertEqual(layout.targetPackCount, 0)
        XCTAssertEqual(resolved.manifest.origin, .prePacked)
        XCTAssertEqual(resolved.targetBinaryURL, prePackedBin)
    }

    // MARK: - 4. Public-API Safety & Residency Gate (Zero Private Thermal APIs)

    @MainActor
    func test_safetyAdmissionRefusesCriticalThermalPressureCooldownAndLowMemory() {
        let base = makeHealthySafety()

        // Critical thermal refuses immediately.
        let criticalCoord = makeCoordinator(safety: base.with(thermalState: .critical))
        XCTAssertNotNil(criticalCoord.evaluateSafetyAdmission(modelID: "lfm3-1.7b"))

        // Sustained memory pressure refuses.
        let pressureCoord = makeCoordinator(safety: base.with(stopReason: .memoryPressure))
        XCTAssertNotNil(pressureCoord.evaluateSafetyAdmission(modelID: "lfm3-1.7b"))

        // Active post-pressure cooldown with tight headroom refuses.
        let cooldownCoord = makeCoordinator(
            safety: base.with(availableMemoryBytes: 500_000_000, pressureCooldownRemaining: 12)
        )
        XCTAssertNotNil(
            cooldownCoord.evaluateSafetyAdmission(
                modelID: "lfm3-1.7b",
                estimatedResidentBytes: 1_200_000_000
            )
        )

        // Insufficient live memory refuses.
        let lowMemCoord = makeCoordinator(safety: base.with(availableMemoryBytes: 900_000_000))
        XCTAssertNotNil(
            lowMemCoord.evaluateSafetyAdmission(
                modelID: "lfm3-1.7b",
                estimatedResidentBytes: 1_200_000_000
            )
        )

        // `.serious` thermal state is NOT a hard refusal (matches Apple & DeviceSafetyMonitor policy).
        let seriousCoord = makeCoordinator(safety: base.with(thermalState: .serious, recommendedMaxTokens: 1536))
        XCTAssertNil(
            seriousCoord.evaluateSafetyAdmission(
                modelID: "lfm3-1.7b",
                estimatedResidentBytes: 1_200_000_000
            )
        )
    }

    // MARK: - 5. Full Chat Lifecycle: Prefix Reuse, Tools, Cancel, Thermal Guard, Cleanup & Fallback

    @MainActor
    func test_multiTurnPrefixReuseToolCallsAndCheckpointRestore() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x05)

        let session = MockMetal4Session(
            supportsPartialStateRollback: false, // hybrid LFM3 ShortConv + Attention
            scriptedReplies: [
                "<tool_call>\n<function=calculator>\n<parameter=expression>\n6 * 7\n</parameter>\n</function>\n</tool_call>",
                "The answer is 42.",
                "Thinking step by step: 42.",
            ]
        )
        let provider = MockMetal4Provider(session: session)
        let safetyBox = SafetyCallRecorder()
        let coordinator = makeCoordinator(
            safety: makeHealthySafety(recorder: safetyBox),
            provider: provider
        )

        let request = Metal4SessionOpenRequest(
            modelID: "LiquidAI/LFM3-1.7B-GGUF",
            repoID: "LiquidAI/LFM3-1.7B-GGUF",
            modelDirectory: dir,
            targetGGUF: targetGGUF,
            draftGGUF: nil,
            visionGGUF: nil,
            contextSize: 4096,
            maxPromptTokens: 2048,
            speculativeNodes: 15
        )
        let outcome = await coordinator.prepareOrFallback(request: request)
        XCTAssertTrue(outcome.usesMetal4)
        XCTAssertTrue(coordinator.isLoaded)
        XCTAssertGreaterThanOrEqual(safetyBox.cancelPrefetchCount, 1)
        XCTAssertGreaterThanOrEqual(safetyBox.recordPeakCount, 1)

        // Turn 1: full prefill + native LFM3 tool call parsing.
        let system = ChatMessage(role: .system, content: "You are a concise local assistant.")
        let user1 = ChatMessage(role: .user, content: "Compute 6 * 7")
        let turn1 = try await coordinator.generateChatTurn(
            request: .init(
                messages: [system, user1],
                template: .lfm3,
                enableThinking: false,
                availableTools: LFM3ToolCodec.localTools
            ),
            onToken: { _ in }
        )
        XCTAssertFalse(turn1.wasCancelled)
        XCTAssertEqual(turn1.stats.reusedPrefixTokens, 0)
        XCTAssertEqual(turn1.toolCalls.count, 1)
        XCTAssertEqual(turn1.toolCalls.first?.name, "calculator")
        XCTAssertGreaterThan(coordinator.cachedPrefixTokenCount, 0)
        XCTAssertGreaterThan(coordinator.savedCheckpointCount, 0)

        // Turn 2: append tool response -> strict prefix reuse on hybrid cache.
        let assistant1 = ChatMessage(role: .assistant, content: turn1.text)
        let user2 = ChatMessage(role: .user, content: "[Tool result for calculator]: 42")
        let turn2 = try await coordinator.generateChatTurn(
            request: .init(
                messages: [system, user1, assistant1, user2],
                template: .lfm3,
                enableThinking: false,
                availableTools: LFM3ToolCodec.localTools
            ),
            onToken: { _ in }
        )
        XCTAssertEqual(turn2.text, "The answer is 42.")
        XCTAssertGreaterThan(turn2.stats.reusedPrefixTokens, 0, "Multi-turn continuation should reuse KV/conv prefix")
        XCTAssertLessThan(session.recordedPlans[1].deltaTokens.count, turn2.stats.promptTokens)

        // Turn 3: edit/branch from Turn 1 prompt with thinking enabled -> restores saved checkpoint
        // rather than discarding the entire prefix on a hybrid ShortConv session.
        let turn3 = try await coordinator.generateChatTurn(
            request: .init(
                messages: [system, user1, assistant1, user2, ChatMessage(role: .assistant, content: turn2.text), ChatMessage(role: .user, content: "Explain why.")],
                template: .lfm3,
                enableThinking: true,
                availableTools: LFM3ToolCodec.localTools
            ),
            onToken: { _ in }
        )
        XCTAssertGreaterThan(turn3.stats.reusedPrefixTokens, 0)
        if case .appendFromCache = session.recordedPlans[2] {
            // Valid strict append when Turn 2's sequence is a prefix of Turn 3.
        } else if case .restoreCheckpoint = session.recordedPlans[2] {
            // Valid checkpoint restore when template boundary differs.
        } else {
            XCTFail("Expected prefix reuse or checkpoint restore, got \(session.recordedPlans[2])")
        }

        // Background cleanup drains and closes session deterministically.
        await coordinator.unloadAndWaitForCleanup()
        XCTAssertFalse(coordinator.isLoaded)
        XCTAssertFalse(coordinator.hasResidentSession)
        XCTAssertTrue(session.isClosed)
        XCTAssertEqual(coordinator.cachedPrefixTokenCount, 0)
    }

    @MainActor
    func test_cooperativeCancellationAndCriticalThermalAbortInvalidateCache() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x09)

        let thermalStateLock = OSAllocatedUnfairLock<ProcessInfo.ThermalState>(initialState: .nominal)
        let session = MockMetal4Session(
            supportsPartialStateRollback: true,
            scriptedReplies: ["token1 token2 token3 token4"],
            stepDelayNanoseconds: 20_000_000
        )
        let provider = MockMetal4Provider(session: session)
        let coordinator = makeCoordinator(
            safety: makeHealthySafety(thermalStateProvider: { thermalStateLock.withLock { $0 } }),
            provider: provider
        )

        let openReq = Metal4SessionOpenRequest(
            modelID: "LiquidAI/LFM3-1.7B-GGUF",
            repoID: "LiquidAI/LFM3-1.7B-GGUF",
            modelDirectory: dir,
            targetGGUF: targetGGUF,
            draftGGUF: nil,
            visionGGUF: nil,
            contextSize: 2048,
            maxPromptTokens: 1024,
            speculativeNodes: 8
        )
        let outcome = await coordinator.prepareOrFallback(request: openReq)
        XCTAssertTrue(outcome.usesMetal4)

        // Drive a live critical thermal transition mid-generation via public InferenceThermalGuard.
        var continuation: AsyncStream<Void>.Continuation!
        let thermalStream = AsyncStream<Void> { continuation = $0 }
        let genTask = Task {
            try await coordinator.generateChatTurn(
                request: .init(
                    messages: [ChatMessage(role: .user, content: "Long story")],
                    template: .lfm3
                ),
                thermalEvents: thermalStream,
                onToken: { _ in }
            )
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        thermalStateLock.withLock { $0 = .critical }
        continuation.yield(())
        continuation.finish()

        let result = try await genTask.value
        XCTAssertTrue(result.wasCancelled)
        XCTAssertTrue(result.stoppedForThermalCritical)
        XCTAssertEqual(coordinator.cachedPrefixTokenCount, 0)
        XCTAssertGreaterThanOrEqual(session.clearPrefixCacheCount, 1)

        await coordinator.unloadAndWaitForCleanup()
        XCTAssertTrue(session.isClosed)
    }

    @MainActor
    func test_backendLoadFailureFallsBackCleanlyToLlamaCpp() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x0A)

        let failingProvider = MockMetal4Provider(session: nil, openError: Metal4WeightPackerError.packingFailed("simulated GPU error"))
        let coordinator = makeCoordinator(
            safety: makeHealthySafety(),
            provider: failingProvider
        )

        let outcome = await coordinator.prepareOrFallback(
            request: .init(
                modelID: "LiquidAI/LFM3-1.7B-GGUF",
                repoID: "LiquidAI/LFM3-1.7B-GGUF",
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: nil,
                visionGGUF: nil,
                contextSize: 4096,
                maxPromptTokens: 2048,
                speculativeNodes: 15
            )
        )
        guard case let .fallbackToLlamaCpp(reason) = outcome,
              case .backendLoadFailed = reason else {
            XCTFail("Expected fallbackToLlamaCpp(.backendLoadFailed), got \(outcome)")
            return
        }
        XCTAssertFalse(coordinator.isLoaded)
        XCTAssertFalse(coordinator.hasResidentSession)
    }

    // MARK: - 6. Audit Regression Tests (Security, Bounds, Concurrency, Epoch & Deferred Clear)

    func test_manifestRejectsPathTraversalTruncatedBinaryAndMissingDraftSource() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x11)
        let targetFP = try Metal4SourceFingerprint.measure(url: targetGGUF)

        // Create a real sibling file outside `dir` to ensure traversal cannot resolve it.
        let outsideFile = dir.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).bin")
        try Data(repeating: 0x42, count: 128).write(to: outsideFile)
        defer { try? FileManager.default.removeItem(at: outsideFile) }

        let cache = Metal4PackedWeightCache(availableDiskSpaceProvider: { _ in 10_000_000_000 })
        let manifestURL = dir.appendingPathComponent(Metal4PackedWeightCache.manifestFilename)

        // 1. Path traversal filename in manifest must be rejected.
        let traversalManifest = Metal4PackedArtifactManifest(
            schemaVersion: Metal4PackedArtifactManifest.currentSchemaVersion,
            layoutIdentifier: "test.lfm3.v1",
            layoutVersion: 1,
            architecture: "lfm3",
            sourceTarget: targetFP,
            sourceDraft: nil,
            sourceVision: nil,
            packedTargetFilename: "../\(outsideFile.lastPathComponent)",
            packedDraftFilename: nil,
            packedVisionFilename: nil,
            totalPackedBytes: 128,
            origin: .prePacked
        )
        try JSONEncoder().encode(traversalManifest).write(to: manifestURL)
        XCTAssertNil(
            cache.findValidPackedArtifacts(
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: nil,
                visionGGUF: nil,
                layoutIdentifier: "test.lfm3.v1",
                layoutVersion: 1
            )
        )

        // 2. Truncated packed binary (byte count != manifest.totalPackedBytes) must be rejected.
        let truncatedBin = dir.appendingPathComponent("LFM3.prepacked.bin")
        try Data(repeating: 0x42, count: 64).write(to: truncatedBin)
        let mismatchManifest = Metal4PackedArtifactManifest(
            schemaVersion: Metal4PackedArtifactManifest.currentSchemaVersion,
            layoutIdentifier: "test.lfm3.v1",
            layoutVersion: 1,
            architecture: "lfm3",
            sourceTarget: targetFP,
            sourceDraft: nil,
            sourceVision: nil,
            packedTargetFilename: truncatedBin.lastPathComponent,
            packedDraftFilename: nil,
            packedVisionFilename: nil,
            totalPackedBytes: 128,
            origin: .prePacked
        )
        try JSONEncoder().encode(mismatchManifest).write(to: manifestURL)
        XCTAssertNil(
            cache.findValidPackedArtifacts(
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: nil,
                visionGGUF: nil,
                layoutIdentifier: "test.lfm3.v1",
                layoutVersion: 1
            )
        )

        // 3. Passing a nonexistent draftGGUF must NOT match a target-only manifest.
        let validTargetOnly = Metal4PackedArtifactManifest(
            schemaVersion: Metal4PackedArtifactManifest.currentSchemaVersion,
            layoutIdentifier: "test.lfm3.v1",
            layoutVersion: 1,
            architecture: "lfm3",
            sourceTarget: targetFP,
            sourceDraft: nil,
            sourceVision: nil,
            packedTargetFilename: truncatedBin.lastPathComponent,
            packedDraftFilename: nil,
            packedVisionFilename: nil,
            totalPackedBytes: 64,
            origin: .prePacked
        )
        try JSONEncoder().encode(validTargetOnly).write(to: manifestURL)
        XCTAssertNil(
            cache.findValidPackedArtifacts(
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: dir.appendingPathComponent("missing-draft.gguf"),
                visionGGUF: nil,
                layoutIdentifier: "test.lfm3.v1",
                layoutVersion: 1
            )
        )
    }

    func test_ggufInspectorRejectsTruncatedTensorPayloadAndCodecHandlesNonFiniteWeights() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Write a valid GGUF then truncate 4 bytes from the tensor payload.
        let truncatedURL = dir.appendingPathComponent("truncated.gguf")
        try Self.writeMinimalLFM3GGUF(to: truncatedURL, extraByte: 0x07)
        let fullData = try Data(contentsOf: truncatedURL)
        try fullData.dropLast(4).write(to: truncatedURL)
        XCTAssertThrowsError(try GGUFStructureInspector.inspect(url: truncatedURL)) { error in
            XCTAssertEqual(error as? GGUFInspectorError, .truncatedHeader)
        }

        // Quantizing NaN/Infinity must never trap and must produce finite dequantized output.
        var weights = [Float](repeating: 0.25, count: 32)
        weights[0] = .nan
        weights[1] = .infinity
        weights[2] = -.infinity
        let split = try GGUFQ40BlockCodec.quantizeSymmetric(weights)
        let deq = GGUFQ40BlockCodec.dequantize(split)
        XCTAssertEqual(deq.count, 32)
        XCTAssertTrue(deq.allSatisfy(\.isFinite))

        // Mismatched SplitQ40Matrix bounds must not crash dequantize.
        let malformed = GGUFQ40BlockCodec.SplitQ40Matrix(packedCodes: [0, 0], scaleBits: [0x3C00, 0x3C00])
        XCTAssertTrue(GGUFQ40BlockCodec.dequantize(malformed).isEmpty)
    }

    @MainActor
    func test_stopGenerationDefersClearPrefixCacheUntilWorkerUnwindsAndRejectsConcurrentTurns() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x0B)

        let session = MockMetal4Session(
            supportsPartialStateRollback: true,
            scriptedReplies: ["abcdefghij"],
            stepDelayNanoseconds: 20_000_000
        )
        let provider = MockMetal4Provider(session: session)
        let coordinator = makeCoordinator(safety: makeHealthySafety(), provider: provider)

        let outcome = await coordinator.prepareOrFallback(
            request: .init(
                modelID: "LiquidAI/LFM3-1.7B-GGUF",
                repoID: "LiquidAI/LFM3-1.7B-GGUF",
                modelDirectory: dir,
                targetGGUF: targetGGUF,
                draftGGUF: nil,
                visionGGUF: nil,
                contextSize: 4096,
                maxPromptTokens: 2048,
                speculativeNodes: 15
            )
        )
        XCTAssertTrue(outcome.usesMetal4)

        let genTask = Task {
            try await coordinator.generateChatTurn(
                request: .init(messages: [ChatMessage(role: .user, content: "Hello")], template: .lfm3),
                onToken: { _ in }
            )
        }

        // Wait until the worker thread is actively inside `runGeneration`.
        try await Task.sleep(nanoseconds: 25_000_000)

        // Concurrent second generation on the same session must be refused cleanly.
        do {
            _ = try await coordinator.generateChatTurn(
                request: .init(messages: [ChatMessage(role: .user, content: "Second")], template: .lfm3),
                onToken: { _ in }
            )
            XCTFail("Expected generationInProgress error for overlapping generateChatTurn")
        } catch let err as Metal4LFM3Coordinator.CoordinatorError {
            XCTAssertEqual(err, .generationInProgress)
        }

        // Calling stopGeneration while worker is active must NOT race clearPrefixCache() concurrently.
        coordinator.stopGeneration()
        let result = try await genTask.value
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(session.hadConcurrentClearDuringRun, "clearPrefixCache() must never overlap runGeneration()")
        XCTAssertEqual(session.clearPrefixCacheCount, 1)

        await coordinator.unloadAndWaitForCleanup()
    }

    @MainActor
    func test_unloadDuringInFlightLoadDiscardsStaleSessionWithoutLeak() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x0C)

        let session = MockMetal4Session(supportsPartialStateRollback: true, scriptedReplies: ["ok"])
        let slowProvider = MockMetal4Provider(session: session, openDelayNanoseconds: 60_000_000)
        let coordinator = makeCoordinator(safety: makeHealthySafety(), provider: slowProvider)

        let loadTask = Task {
            await coordinator.prepareOrFallback(
                request: .init(
                    modelID: "LiquidAI/LFM3-1.7B-GGUF",
                    repoID: "LiquidAI/LFM3-1.7B-GGUF",
                    modelDirectory: dir,
                    targetGGUF: targetGGUF,
                    draftGGUF: nil,
                    visionGGUF: nil,
                    contextSize: 4096,
                    maxPromptTokens: 2048,
                    speculativeNodes: 15
                )
            )
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        await coordinator.unloadAndWaitForCleanup()
        let outcome = await loadTask.value

        XCTAssertFalse(outcome.usesMetal4)
        XCTAssertFalse(coordinator.isLoaded)
        XCTAssertFalse(coordinator.hasResidentSession)
    }

    /// Stopping a reply that waits for LFM3 used to cancel LFM3's own loading,
    /// which left the model on llama.cpp.
    /// Leaving the app still has to cancel it: no GPU work in the background.
    @MainActor
    func test_stopDuringInFlightLoadCancelsItOnlyWhenLeavingTheApp() async throws {
        for keepingLoad in [true, false] {
            try await checkStopDuringLoad(keepingLoad: keepingLoad)
        }
    }

    @MainActor
    private func checkStopDuringLoad(keepingLoad: Bool) async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let targetGGUF = dir.appendingPathComponent("LFM3-1.7B-Q4_0.gguf")
        try Self.writeMinimalLFM3GGUF(to: targetGGUF, extraByte: 0x0D)
        let session = MockMetal4Session(supportsPartialStateRollback: true, scriptedReplies: ["ok"])
        let slowProvider = MockMetal4Provider(session: session, openDelayNanoseconds: 400_000_000)
        let coordinator = makeCoordinator(safety: makeHealthySafety(), provider: slowProvider)

        let loadTask = Task {
            await coordinator.prepareOrFallback(
                request: .init(
                    modelID: "LiquidAI/LFM3-1.7B-GGUF",
                    repoID: "LiquidAI/LFM3-1.7B-GGUF",
                    modelDirectory: dir,
                    targetGGUF: targetGGUF,
                    draftGGUF: nil,
                    visionGGUF: nil,
                    contextSize: 4096,
                    maxPromptTokens: 2048,
                    speculativeNodes: 15
                )
            )
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(coordinator.isLoaded, "Stop has to arrive while LFM3 is still loading.")
        coordinator.stopGeneration(keepingLoad: keepingLoad)
        let outcome = await loadTask.value

        XCTAssertEqual(outcome.usesMetal4, keepingLoad)
        XCTAssertEqual(coordinator.isLoaded, keepingLoad)
        await coordinator.unloadAndWaitForCleanup()
    }

    // MARK: - Test Helpers

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private final class SafetyCallRecorder: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: (cancelPrefetch: 0, schedulePrefetch: 0, recordPeak: 0))
        var cancelPrefetchCount: Int { lock.withLock { $0.cancelPrefetch } }
        var schedulePrefetchCount: Int { lock.withLock { $0.schedulePrefetch } }
        var recordPeakCount: Int { lock.withLock { $0.recordPeak } }
        func noteCancelPrefetch() { lock.withLock { $0.cancelPrefetch += 1 } }
        func noteSchedulePrefetch() { lock.withLock { $0.schedulePrefetch += 1 } }
        func noteRecordPeak() { lock.withLock { $0.recordPeak += 1 } }
    }

    private struct SafetyBuilder {
        var thermalState: ProcessInfo.ThermalState = .nominal
        var thermalStateProvider: (@Sendable () -> ProcessInfo.ThermalState)?
        var stopReason: DeviceSafetyMonitor.StopReason? = nil
        var recommendedMaxTokens: Int = 8192
        var safetyBlocker: String? = nil
        var availableMemoryBytes: Int64 = 4_000_000_000
        var pressureCooldownRemaining: TimeInterval? = nil
        var recorder: SafetyCallRecorder?

        func with(
            thermalState: ProcessInfo.ThermalState? = nil,
            stopReason: DeviceSafetyMonitor.StopReason? = nil,
            recommendedMaxTokens: Int? = nil,
            availableMemoryBytes: Int64? = nil,
            pressureCooldownRemaining: TimeInterval? = nil
        ) -> SafetyBuilder {
            var copy = self
            if let thermalState { copy.thermalState = thermalState }
            if let stopReason { copy.stopReason = stopReason }
            if let recommendedMaxTokens { copy.recommendedMaxTokens = recommendedMaxTokens }
            if let availableMemoryBytes { copy.availableMemoryBytes = availableMemoryBytes }
            if let pressureCooldownRemaining { copy.pressureCooldownRemaining = pressureCooldownRemaining }
            return copy
        }

        func build() -> Metal4LFM3Coordinator.SafetyEnvironment {
            let thermal = thermalState
            let thermalProvider = thermalStateProvider
            let stop = stopReason
            let maxTok = recommendedMaxTokens
            let blocker = safetyBlocker
            let avail = availableMemoryBytes
            let cooldown = pressureCooldownRemaining
            let rec = recorder
            return Metal4LFM3Coordinator.SafetyEnvironment(
                thermalState: { thermalProvider?() ?? thermal },
                stopReason: { stop },
                recommendedMaxTokens: { maxTok },
                safetyBlocker: { _, _ in blocker },
                availableMemoryBytes: { avail },
                pressureCooldownRemaining: { cooldown },
                beginPeakProbe: { MemoryAdvisor.PeakProbe(modelID: $0, baseline: 100, peakBefore: 100) },
                recordPeak: { _ in rec?.noteRecordPeak() },
                cancelPrefetch: { rec?.noteCancelPrefetch() },
                schedulePrefetch: { rec?.noteSchedulePrefetch() }
            )
        }
    }

    private func makeHealthySafety(
        recorder: SafetyCallRecorder? = nil,
        thermalStateProvider: (@Sendable () -> ProcessInfo.ThermalState)? = nil
    ) -> SafetyBuilder {
        SafetyBuilder(
            thermalStateProvider: thermalStateProvider,
            recorder: recorder
        )
    }

    @MainActor
    private func makeCoordinator(
        safety: SafetyBuilder,
        provider: Metal4LFM3BackendProvider? = nil,
        apple10: Bool = true,
        osMajor: Int = 27
    ) -> Metal4LFM3Coordinator {
        let cache = Metal4PackedWeightCache(availableDiskSpaceProvider: { _ in 10_000_000_000 })
        return Metal4LFM3Coordinator(
            safety: safety.build(),
            weightCache: cache,
            capabilityProbe: { hasLib in
                Metal4AcceleratorCapability.Snapshot(
                    deviceName: apple10 ? "Apple A19 Pro GPU" : "Apple A18 Pro GPU",
                    supportsApple10GPU: apple10,
                    osMajorVersion: osMajor,
                    osMinorVersion: 0,
                    isSimulator: false,
                    isMacCatalyst: false,
                    hasCompiledMetal4Library: hasLib
                )
            },
            providerLookup: { provider }
        )
    }

    // MARK: - Synthetic GGUF v3 Binary Writer

    private enum SyntheticKV {
        case string(String)
        case uint32(UInt32)
        case float32(Float)
        case uint32Array([UInt32])
        case stringArray([String])
    }

    private static func writeMinimalLFM3GGUF(to url: URL, extraByte: UInt8, padTailBytes: Int = 0) throws {
        var block = Data(repeating: extraByte, count: 18)
        block[0] = 0x00
        block[1] = 0x38 // fp16 0.5
        try writeSyntheticGGUF(
            to: url,
            metadata: [
                ("general.architecture", .string("lfm3")),
                ("lfm3.block_count", .uint32(1)),
                ("lfm3.embedding_length", .uint32(32)),
            ],
            tensors: [
                (name: "blk.0.attn_q.weight", dims: [32, 1], type: .q4_0, payload: block),
            ],
            padTailBytes: padTailBytes
        )
    }

    private static func writeSyntheticGGUF(
        to url: URL,
        metadata: [(String, SyntheticKV)],
        tensors: [(name: String, dims: [UInt64], type: GGUFTensorType, payload: Data)],
        padTailBytes: Int = 0
    ) throws {
        var out = Data()
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendU64(_ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendStr(_ s: String) {
            let utf8 = Data(s.utf8)
            appendU64(UInt64(utf8.count))
            out.append(utf8)
        }

        out.append(contentsOf: [0x47, 0x47, 0x55, 0x46]) // "GGUF"
        appendU32(3) // version 3
        appendU64(UInt64(tensors.count))
        appendU64(UInt64(metadata.count))

        for (key, value) in metadata {
            appendStr(key)
            switch value {
            case let .uint32(v):
                appendU32(4)
                appendU32(v)
            case let .float32(v):
                appendU32(6)
                appendU32(v.bitPattern)
            case let .string(s):
                appendU32(8)
                appendStr(s)
            case let .uint32Array(arr):
                appendU32(9)
                appendU32(4)
                appendU64(UInt64(arr.count))
                for v in arr { appendU32(v) }
            case let .stringArray(arr):
                appendU32(9)
                appendU32(8)
                appendU64(UInt64(arr.count))
                for s in arr { appendStr(s) }
            }
        }

        var relOffset: UInt64 = 0
        var offsets: [UInt64] = []
        for t in tensors {
            appendStr(t.name)
            appendU32(UInt32(t.dims.count))
            for d in t.dims { appendU64(d) }
            appendU32(t.type.rawValue)
            appendU64(relOffset)
            offsets.append(relOffset)
            relOffset = GGUFStructureInspector.alignUp(relOffset + UInt64(t.payload.count), to: 32)
        }

        let alignedStart = GGUFStructureInspector.alignUp(UInt64(out.count), to: 32)
        if Int(alignedStart) > out.count {
            out.append(Data(repeating: 0, count: Int(alignedStart) - out.count))
        }
        for (idx, t) in tensors.enumerated() {
            let targetPos = Int(alignedStart + offsets[idx])
            if targetPos > out.count {
                out.append(Data(repeating: 0, count: targetPos - out.count))
            }
            out.append(t.payload)
        }
        if padTailBytes > 0 {
            out.append(Data(repeating: 0, count: padTailBytes))
        }
        try out.write(to: url, options: .atomic)
    }

    // MARK: - Mock Packing Layout, Provider & Session

    private final class MockPackingLayout: Metal4WeightPackingLayout, @unchecked Sendable {
        let layoutIdentifier = "test.lfm3.v1"
        let layoutVersion = 1
        private let cancelMidPack: Bool
        private let counter = OSAllocatedUnfairLock(initialState: 0)

        var targetPackCount: Int { counter.withLock { $0 } }

        init(cancelMidPack: Bool = false) {
            self.cancelMidPack = cancelMidPack
        }

        func estimatedPackedBytes(target: GGUFModelSummary, draft: GGUFModelSummary?, vision: GGUFModelSummary?) -> UInt64 {
            target.fileSizeBytes + (draft?.fileSizeBytes ?? 0) + (vision?.fileSizeBytes ?? 0)
        }

        func packTarget(
            summary: GGUFModelSummary,
            destinationURL: URL,
            cancellation: Metal4CancellationToken,
            onProgress: @Sendable (Double) -> Void
        ) throws {
            onProgress(0.25)
            try Data(repeating: 0xAA, count: 128).write(to: destinationURL)
            if cancelMidPack {
                cancellation.cancel()
                try cancellation.throwIfCancelled()
            }
            counter.withLock { $0 += 1 }
            onProgress(1.0)
        }

        func packDraft(
            summary: GGUFModelSummary,
            targetSummary: GGUFModelSummary,
            destinationURL: URL,
            cancellation: Metal4CancellationToken,
            onProgress: @Sendable (Double) -> Void
        ) throws {
            try cancellation.throwIfCancelled()
            try Data(repeating: 0xBB, count: 64).write(to: destinationURL)
            onProgress(1.0)
        }

        func packVision(
            summary: GGUFModelSummary,
            destinationURL: URL,
            cancellation: Metal4CancellationToken,
            onProgress: @Sendable (Double) -> Void
        ) throws {
            try cancellation.throwIfCancelled()
            try Data(repeating: 0xCC, count: 64).write(to: destinationURL)
            onProgress(1.0)
        }
    }

    private final class MockMetal4Provider: Metal4LFM3BackendProvider, @unchecked Sendable {
        let identifier = "mock.metal4.lfm3"
        let supportedArchitectures: Set<String> = ["lfm3"]
        let supportedQuantizations: Set<String> = ["q4_0"]
        let packingLayout: Metal4WeightPackingLayout = MockPackingLayout()
        private let session: MockMetal4Session?
        private let openError: Error?
        private let openDelayNanoseconds: UInt64

        init(session: MockMetal4Session?, openError: Error? = nil, openDelayNanoseconds: UInt64 = 0) {
            self.session = session
            self.openError = openError
            self.openDelayNanoseconds = openDelayNanoseconds
        }

        func isMetal4LibraryAvailable() -> Bool { true }

        func openSession(
            artifacts: Metal4PackedArtifacts,
            request: Metal4SessionOpenRequest,
            cancellation: Metal4CancellationToken,
            onProgress: @Sendable (Double) -> Void
        ) throws -> Metal4LFM3EngineSession {
            if openDelayNanoseconds > 0 {
                usleep(useconds_t(openDelayNanoseconds / 1_000))
            }
            try cancellation.throwIfCancelled()
            onProgress(1.0)
            if let openError { throw openError }
            guard let session else {
                throw Metal4WeightPackerError.packingFailed("no mock session")
            }
            return session
        }
    }

    private final class MockMetal4Session: Metal4LFM3EngineSession, @unchecked Sendable {
        let backendIdentifier = "mock.metal4.lfm3"
        let contextSize = 4096
        let usesSpeculativeDrafter = true
        let supportsVision = false
        let supportsPartialStateRollback: Bool
        let estimatedResidentBytes: UInt64 = 1_100_000_000
        let eosTokenIDs: Set<Int32> = [2]

        private struct State {
            var replyIndex = 0
            var plans: [Metal4PrefillPlan] = []
            var clearCount = 0
            var inRunGeneration = false
            var concurrentClearDetected = false
            var closed = false
        }

        private let scriptedReplies: [String]
        private let stepDelayNanoseconds: UInt64
        private let state = OSAllocatedUnfairLock(initialState: State())

        var recordedPlans: [Metal4PrefillPlan] { state.withLock { $0.plans } }
        var clearPrefixCacheCount: Int { state.withLock { $0.clearCount } }
        var hadConcurrentClearDuringRun: Bool { state.withLock { $0.concurrentClearDetected } }
        var isClosed: Bool { state.withLock { $0.closed } }

        init(
            supportsPartialStateRollback: Bool,
            scriptedReplies: [String],
            stepDelayNanoseconds: UInt64 = 0
        ) {
            self.supportsPartialStateRollback = supportsPartialStateRollback
            self.scriptedReplies = scriptedReplies
            self.stepDelayNanoseconds = stepDelayNanoseconds
        }

        // Byte-level deterministic tokenizer so prefixes align strictly across turns.
        func tokenize(_ text: String, addSpecial: Bool) throws -> [Int32] {
            var ids = text.utf8.map { Int32($0) + 10 }
            if addSpecial { ids.insert(1, at: 0) }
            return ids
        }

        func detokenize(_ tokens: [Int32]) -> String {
            let bytes = tokens.compactMap { $0 >= 10 ? UInt8(clamping: $0 - 10) : nil }
            return String(decoding: bytes, as: UTF8.self)
        }

        func runGeneration(
            plan: Metal4PrefillPlan,
            checkpoints: [Metal4PrefixCheckpoint],
            sampler: Metal4SamplingConfig,
            cancellation: Metal4CancellationToken,
            onToken: @Sendable (Int32, String) -> Void
        ) throws -> Metal4RunOutput {
            let reply: String = state.withLock { s in
                s.inRunGeneration = true
                s.plans.append(plan)
                let idx = min(s.replyIndex, max(0, scriptedReplies.count - 1))
                s.replyIndex += 1
                return scriptedReplies.isEmpty ? "" : scriptedReplies[idx]
            }
            defer { state.withLock { $0.inRunGeneration = false } }

            // Capture an exact prompt-boundary checkpoint during prefill (before decode mutates state).
            var midCheckpoints: [Metal4PrefixCheckpoint] = []
            if case let .fullPrefill(promptTokens) = plan, !promptTokens.isEmpty {
                midCheckpoints.append(
                    Metal4PrefixCheckpoint(
                        tokens: promptTokens,
                        stateData: Data("prefill-ckpt:\(promptTokens.count)".utf8)
                    )
                )
            }

            var emitted: [Int32] = []
            for ch in reply {
                if stepDelayNanoseconds > 0 {
                    usleep(useconds_t(stepDelayNanoseconds / 1_000))
                }
                try cancellation.throwIfCancelled()
                let piece = String(ch)
                let ids = try tokenize(piece, addSpecial: false)
                emitted.append(contentsOf: ids)
                onToken(ids.first ?? 0, piece)
            }
            let stats = Metal4GenerationStats(
                backendID: backendIdentifier,
                promptTokens: plan.totalPromptTokens,
                reusedPrefixTokens: plan.reusedPrefixCount,
                outputTokens: emitted.count,
                prefillMilliseconds: 4.0,
                decodeMilliseconds: 10.0,
                speculativeCycles: 3,
                speculativeAccepted: emitted.count,
                hitTokenLimit: false
            )
            return Metal4RunOutput(
                generatedTokens: emitted,
                stats: stats,
                capturedCheckpoints: midCheckpoints
            )
        }

        func captureRecurrentCheckpoint(for tokens: [Int32]) -> Data? {
            Data("ckpt:\(tokens.count)".utf8)
        }

        func clearPrefixCache() {
            state.withLock { s in
                if s.inRunGeneration {
                    s.concurrentClearDetected = true
                }
                s.clearCount += 1
            }
        }

        func close() {
            state.withLock { $0.closed = true }
        }
    }
}
