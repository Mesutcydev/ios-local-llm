import XCTest
@testable import IOSLocalLLM

final class LocalAIFoundationTests: XCTestCase {
    func testUTF8DecoderHoldsIncompleteMultibyteTail() {
        let decoder = UTF8StreamDecoder()

        XCTAssertEqual(decoder.append([0xC3]), "")
        XCTAssertEqual(decoder.append([0xA9]), "é")
        XCTAssertEqual(decoder.finish(), "")
    }

    func testStreamingCoordinatorSendsFirstTokenAndCoalescedPartial() async throws {
        let events = LockedEvents()
        let coordinator = StreamingResponseCoordinator(uiBufferIntervalMs: 10) { event in
            events.append(event)
        }

        await coordinator.start()
        await coordinator.appendToken("Hel")
        await coordinator.appendToken("lo")
        try await Task.sleep(nanoseconds: 30_000_000)
        await coordinator.finish(tokensPerSecond: 12, inputTokens: 2, outputTokens: 1)

        let snapshot = events.snapshot()
        XCTAssertEqual(snapshot.first, .started)
        XCTAssertTrue(snapshot.contains(.token("Hel")))
        XCTAssertTrue(snapshot.contains(.partialText("Hello")))
        XCTAssertTrue(snapshot.contains(.usage(tokensPerSecond: 12, inputTokens: 2, outputTokens: 1)))
        XCTAssertEqual(snapshot.last, .completed)
    }

    func testPIIRedactorRemovesObviousSensitiveStrings() {
        let input = """
        Email me at person@example.com with Bearer abcdefghijklmnopqrstuvwxyz123.
        Local callback: http://127.0.0.1:8080/private.
        """

        let redacted = PIIRedactor.redact(input)

        XCTAssertFalse(redacted.contains("person@example.com"))
        XCTAssertFalse(redacted.contains("abcdefghijklmnopqrstuvwxyz123"))
        XCTAssertFalse(redacted.contains("127.0.0.1"))
        XCTAssertTrue(redacted.contains("[REDACTED_EMAIL]"))
        XCTAssertTrue(redacted.contains("[REDACTED_BEARER_TOKEN]"))
        XCTAssertTrue(redacted.contains("[REDACTED_PRIVATE_URL]"))
    }

    func testGGUFPairRequiresMagicBytes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("NOPE".utf8).write(to: dir.appendingPathComponent("model.gguf"))
        try Data("NOPE".utf8).write(to: dir.appendingPathComponent("mmproj-model.gguf"))
        XCTAssertFalse(LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir))
        XCTAssertFalse(ModelCacheProbe.isUsableModelDirectory(dir))

        try Data([0x47, 0x47, 0x55, 0x46, 0x03, 0x00]).write(to: dir.appendingPathComponent("model.gguf"))
        try Data([0x47, 0x47, 0x55, 0x46, 0x03, 0x00]).write(to: dir.appendingPathComponent("mmproj-model.gguf"))
        XCTAssertTrue(LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir))
        XCTAssertTrue(ModelCacheProbe.isUsableModelDirectory(dir))
    }

    func testCuratedGGUFUsesExactModelAndProjectorPaths() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let nested = dir.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let magic = Data("GGUF".utf8)
        for name in ["old-Q4_K_M.gguf", "mmproj-old-Q4_K_M.gguf", "selected/model-Q2_0.gguf", "selected/mmproj-model.gguf"] {
            try magic.write(to: dir.appendingPathComponent(name))
        }
        let allowed = ["selected/model-Q2_0.gguf", "selected/mmproj-model.gguf", "LICENSE"]
        XCTAssertEqual(LocalModelFileValidator.ggufLLM(in: dir, allowedFiles: allowed),
                       nested.appendingPathComponent("model-Q2_0.gguf"))
        XCTAssertEqual(LocalModelFileValidator.ggufProjector(in: dir, allowedFiles: allowed),
                       nested.appendingPathComponent("mmproj-model.gguf"))
        // Generic imports keep their established ranking.
        XCTAssertEqual(LocalModelFileValidator.ggufLLM(in: dir)?.lastPathComponent, "old-Q4_K_M.gguf")
        try FileManager.default.removeItem(at: nested.appendingPathComponent("model-Q2_0.gguf"))
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir, allowedFiles: allowed))
        try Data("NOPE".utf8).write(to: nested.appendingPathComponent("model-Q2_0.gguf"))
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir, allowedFiles: allowed))
        try FileManager.default.removeItem(at: nested.appendingPathComponent("mmproj-model.gguf"))
        XCTAssertNil(LocalModelFileValidator.ggufProjector(in: dir, allowedFiles: allowed))
    }

    func testGGUFValidatorSkipsAuxiliaryDraftersByNameAndHeader() throws {
        func makeGGUFHeader(architecture: String, type: String = "model") -> Data {
            var data = Data([0x47, 0x47, 0x55, 0x46]) // "GGUF"
            func appendU32(_ v: UInt32) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            func appendU64(_ v: UInt64) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            func appendString(_ s: String) {
                let utf8 = Data(s.utf8)
                appendU64(UInt64(utf8.count))
                data.append(utf8)
            }
            appendU32(3) // version 3
            appendU64(0) // tensor count
            appendU64(2) // kv count
            appendString("general.architecture")
            appendU32(8) // GGUF_TYPE_STRING
            appendString(architecture)
            appendString("general.type")
            appendU32(8) // GGUF_TYPE_STRING
            appendString(type)
            return data
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Drafter alone is never accepted as a standalone text LLM (even if renamed).
        let dspark = dir.appendingPathComponent("LFM3-1.7B-DSpark-loop-taps-Q8_0.gguf")
        try makeGGUFHeader(architecture: "dflash").write(to: dspark)
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))
        XCTAssertFalse(LocalModelFileValidator.hasValidGGUFTextModel(in: dir))

        let renamedDraft = dir.appendingPathComponent("aaa-renamed-Q4_K_M.gguf")
        try makeGGUFHeader(architecture: "dflash").write(to: renamedDraft)
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))
        XCTAssertFalse(LocalModelFileValidator.hasValidGGUFTextModel(in: dir))

        let loraAdapter = dir.appendingPathComponent("bbb-Q4_K_M.gguf")
        try makeGGUFHeader(architecture: "lfm3", type: "adapter").write(to: loraAdapter)
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))

        // Suffix-named mmproj resolves as projector, never as LLM.
        let suffixProj = dir.appendingPathComponent("Bonsai-mmproj-Q8_0.gguf")
        try makeGGUFHeader(architecture: "clip").write(to: suffixProj)
        XCTAssertEqual(LocalModelFileValidator.ggufProjector(in: dir)?.lastPathComponent,
                       "Bonsai-mmproj-Q8_0.gguf")
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))

        // Adding the real looped LFM3 GGUF selects it even though DSpark sorts earlier.
        let looped = dir.appendingPathComponent("LFM3-1.7B-loop-8-11-Q8_0.gguf")
        try makeGGUFHeader(architecture: "lfm3").write(to: looped)
        XCTAssertEqual(LocalModelFileValidator.ggufLLM(in: dir)?.lastPathComponent,
                       "LFM3-1.7B-loop-8-11-Q8_0.gguf")
        XCTAssertTrue(LocalModelFileValidator.hasValidGGUFTextModel(in: dir))
    }

    func testGGUFValidatorResolvesDFlash2DrafterSeparatelyFromStandaloneLLM() throws {
        func makeGGUFHeader(architecture: String) -> Data {
            var data = Data([0x47, 0x47, 0x55, 0x46]) // "GGUF"
            func appendU32(_ v: UInt32) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            func appendU64(_ v: UInt64) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            func appendString(_ s: String) {
                let utf8 = Data(s.utf8)
                appendU64(UInt64(utf8.count))
                data.append(utf8)
            }
            appendU32(3)
            appendU64(0)
            appendU64(1)
            appendString("general.architecture")
            appendU32(8)
            appendString(architecture)
            return data
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let draftDir = dir.appendingPathComponent("DFlash2", isDirectory: true)
        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)

        let llmURL = dir.appendingPathComponent("LFM3-1.7B-QAD-Q4_0.gguf")
        let draftURL = draftDir.appendingPathComponent("LFM3-1.7B-DFlash2-Q4_0.gguf")
        try makeGGUFHeader(architecture: "lfm3").write(to: llmURL)
        try makeGGUFHeader(architecture: "dflash").write(to: draftURL)

        XCTAssertEqual(LocalModelFileValidator.ggufLLM(in: dir)?.lastPathComponent,
                       "LFM3-1.7B-QAD-Q4_0.gguf")
        XCTAssertEqual(LocalModelFileValidator.ggufDFlashDrafter(in: dir)?.lastPathComponent,
                       "LFM3-1.7B-DFlash2-Q4_0.gguf")
        XCTAssertEqual(
            LocalModelFileValidator.ggufDFlashDrafter(
                in: dir,
                allowedFiles: ["DFlash2/LFM3-1.7B-DFlash2-Q4_0.gguf"]
            )?.lastPathComponent,
            "LFM3-1.7B-DFlash2-Q4_0.gguf"
        )
        XCTAssertNil(LocalModelFileValidator.ggufDFlashDrafter(in: dir, allowedFiles: ["../escape.gguf"]))
        XCTAssertNil(LocalModelFileValidator.ggufDFlashDrafter(in: dir, allowedFiles: ["LFM3-1.7B-QAD-Q4_0.gguf"]))
    }

    func testSplitGGUFRequiresAllShardsAndSkipsQwen4MTP() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let magic = Data([0x47, 0x47, 0x55, 0x46, 0x03, 0x00])

        // Qwen4 MTP sidecars and imatrix files carry general.architecture=qwen4exp
        // or standalone headers, so filename filtering keeps them from masquerading
        // as standalone LLMs.
        let mtp = dir.appendingPathComponent("mtp-Qwen4-35B-A3B-Q4_0.gguf")
        let imatrix = dir.appendingPathComponent("Qwen4-35B-A3B-imatrix.gguf")
        try magic.write(to: mtp)
        try magic.write(to: imatrix)
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))
        XCTAssertFalse(LocalModelFileValidator.hasValidGGUFTextModel(in: dir))

        // Partial split GGUF (shard 1 of 3 only, or shard 2 without shard 1) is incomplete.
        let shard1 = dir.appendingPathComponent("Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf")
        let shard2 = dir.appendingPathComponent("Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf")
        let shard3 = dir.appendingPathComponent("Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf")
        try magic.write(to: shard1)
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))

        try magic.write(to: shard2)
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))

        // Once all 3 shards are present and valid, shard 1 resolves as the entry point
        // and ggufSplitShards enumerates all 3 shards for memory/disk sizing.
        try magic.write(to: shard3)
        XCTAssertEqual(LocalModelFileValidator.ggufLLM(in: dir)?.lastPathComponent, shard1.lastPathComponent)
        XCTAssertTrue(LocalModelFileValidator.hasValidGGUFTextModel(in: dir))
        XCTAssertEqual(
            LocalModelFileValidator.ggufSplitShards(for: shard1).map(\.lastPathComponent),
            [shard1.lastPathComponent, shard2.lastPathComponent, shard3.lastPathComponent]
        )

        // Removing shard 1 invalidates the split even when shards 2 and 3 remain.
        try FileManager.default.removeItem(at: shard1)
        XCTAssertNil(LocalModelFileValidator.ggufLLM(in: dir))
    }

    func testShardedSafetensorsRequireEveryShard() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))
        let index = #"{"weight_map":{"a":"model-00001-of-00002.safetensors","b":"model-00002-of-00002.safetensors"}}"#
        try Data(index.utf8).write(to: dir.appendingPathComponent("model.safetensors.index.json"))
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("model-00001-of-00002.safetensors"))

        XCTAssertFalse(ModelCacheProbe.isUsableModelDirectory(dir))

        try Data([4, 5, 6]).write(to: dir.appendingPathComponent("model-00002-of-00002.safetensors"))
        XCTAssertTrue(ModelCacheProbe.isUsableModelDirectory(dir))
    }

    func testPendingIndexQueueProcessesOnlyWhenPolicyAllows() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent("queue.json")
        let docURL = dir.appendingPathComponent("doc.txt")
        try Data("hello".utf8).write(to: docURL)

        let processed = LockedStrings()
        let blocked = PendingIndexQueue(
            storeURL: storeURL,
            policyProvider: {
                PendingIndexPolicySnapshot(
                    canProcessBulkIngestion: false,
                    blockedReason: "testing"
                )
            },
            processor: { job in
                processed.append(job.documentID)
            }
        )
        try await blocked.enqueue(documentURL: docURL, documentID: "doc-1")
        let blockedCount = try await blocked.processNextBatch(limit: 1)
        XCTAssertEqual(blockedCount, 0)
        XCTAssertEqual(processed.snapshot(), [])

        let allowed = PendingIndexQueue(
            storeURL: storeURL,
            policyProvider: { .allowed },
            processor: { job in
                processed.append(job.documentID)
            }
        )
        let allowedCount = try await allowed.processNextBatch(limit: 1)
        XCTAssertEqual(allowedCount, 1)
        XCTAssertEqual(processed.snapshot(), ["doc-1"])
        let pending = await allowed.pendingJobs()
        XCTAssertTrue(pending.isEmpty)
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalAIFoundationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private final class LockedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TokenEvent] = []

    func append(_ event: TokenEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [TokenEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
