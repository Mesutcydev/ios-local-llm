import XCTest
@testable import IOSLocalLLM

final class HFHubMetadataTests: XCTestCase {
    @MainActor
    func testUnavailablePinnedRevisionFailsWithoutRequestingMain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let revision = String(repeating: "a", count: 40)
        var requests: [URL] = []
        let manager = HFModelDownloadManager(repoID: "test/model", destination: root, branch: revision) { request in
            requests.append(try XCTUnwrap(request.url))
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404,
                                            httpVersion: nil, headerFields: nil)!)
        }
        // Retrying must keep the pin as well.
        for _ in 0..<2 {
            manager.start()
            for _ in 0..<10_000 {
                if !manager.state.isActive { break }
                await Task.yield()
            }
            guard case .failed(let message) = manager.state else {
                return XCTFail("An unavailable pinned revision must fail")
            }
            XCTAssertTrue(message.contains(revision))
        }
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.path == "/api/models/test/model/tree/\(revision)" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor
    func testEmptyTreeFallbackUsesTheSelectedRevisionForMetadataAndSizes() async throws {
        for revision in ["main", String(repeating: "b", count: 40)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try Data([1]).write(to: root.appendingPathComponent("weights.bin"))
            var paths: [String] = []
            let manager = HFModelDownloadManager(
                repoID: "test/model", destination: root, branch: revision, fileAllowlist: ["weights.bin"]
            ) { request in
                let path = try XCTUnwrap(request.url).path
                paths.append(path)
                let infoPath = "/api/models/test/model" + (revision == "main" ? "" : "/revision/\(revision)")
                let body: Data
                switch path {
                case "/api/models/test/model/tree/\(revision)": body = Data("[]".utf8)
                case infoPath: body = Data(#"{"siblings":[{"rfilename":"weights.bin"}]}"#.utf8)
                case "/test/model/resolve/\(revision)/weights.bin": body = Data()
                default: throw URLError(.badURL)
                }
                return (body, HTTPURLResponse(url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: ["Content-Length": "1"])!)
            }
            manager.start()
            for _ in 0..<10_000 {
                if !manager.state.isActive { break }
                await Task.yield()
            }
            XCTAssertEqual(manager.state, .ready)
            XCTAssertEqual(paths, [
                "/api/models/test/model/tree/\(revision)",
                "/api/models/test/model" + (revision == "main" ? "" : "/revision/\(revision)"),
                "/test/model/resolve/\(revision)/weights.bin",
            ])
        }
    }

    func testLFSChecksumNormalization() {
        let digest = String(repeating: "ABCDEF01", count: 8)
        XCTAssertEqual(HFHubMetadata.normalizedSHA256("sha256:" + digest), digest.lowercased())
        XCTAssertEqual(HFHubMetadata.normalizedSHA256(digest), digest.lowercased())
        for invalid in ["sha256:abc", String(repeating: "z", count: 64), String(repeating: "Ｆ", count: 64)] {
            XCTAssertNil(HFHubMetadata.normalizedSHA256(invalid))
        }
    }

    func testNextCursorDecodesQueryAndMatchesWholeRelation() {
        let header = #"<https://example.com?cursor=old>; rel="prev", <https://huggingface.co/api/models/a/b/tree/main?cursor=a%2Bb%3D>; rel="last next""#
        XCTAssertEqual(HFHubMetadata.nextCursor(fromLinkHeader: header), "a+b=")
        XCTAssertNil(HFHubMetadata.nextCursor(fromLinkHeader: #"<https://example.com?cursor=x>; rel="nextish""#))
        XCTAssertNil(HFHubMetadata.nextCursor(fromLinkHeader: #"<https://example.com?cursor=>; rel="next""#))
        XCTAssertNil(HFHubMetadata.nextCursor(fromLinkHeader: nil))
    }

    @MainActor
    func testDownloaderCollectsAllPagesWithoutFollowingLinkHost() async throws {
        var requests: [URL] = []
        let digest = String(repeating: "A", count: 64)
        let manager = HFModelDownloadManager(repoID: "test/model", destination: .temporaryDirectory) { request in
            requests.append(try XCTUnwrap(request.url))
            let isFirst = requests.count == 1
            let entries: [[String: Any]] = isFirst
                ? [["path": "config.json", "type": "file", "size": 2]]
                : [["path": "config.json", "type": "file", "size": 2],
                   ["path": "model.safetensors", "type": "file", "size": 20,
                    "lfs": ["oid": "sha256:" + digest]]]
            let body = try JSONSerialization.data(withJSONObject: entries)
            let headers = isFirst ? ["Link": #"<https://untrusted.example?cursor=page%2B2>; rel="next""#] : [:]
            return (body, try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 200,
                                                      httpVersion: nil, headerFields: headers)))
        }
        let files = try await manager.fetchFileList()
        XCTAssertEqual(files.map(\.path), ["config.json", "model.safetensors"])
        XCTAssertEqual(files.last?.sha256, digest.lowercased())
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.host == "huggingface.co" && $0.path == "/api/models/test/model/tree/main" })
        let query = try XCTUnwrap(URLComponents(url: requests[1], resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "cursor" }?.value, "page+2")
        XCTAssertEqual(query.first { $0.name == "recursive" }?.value, "true")
    }

    @MainActor
    func testRepeatedCursorFailsInsteadOfLooping() async throws {
        var requests = 0
        let manager = HFModelDownloadManager(repoID: "test/model", destination: .temporaryDirectory) { request in
            requests += 1
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: ["Link": #"<https://huggingface.co?cursor=repeat>; rel="next""#])!)
        }
        do {
            _ = try await manager.fetchFileList()
            XCTFail("Repeated cursors must fail")
        } catch {
            XCTAssertEqual((error as NSError).code, -4)
        }
        XCTAssertEqual(requests, 2)
    }

    @MainActor
    func testMalformedLFSChecksumFailsBeforeDownload() async throws {
        let manager = HFModelDownloadManager(repoID: "test/model", destination: .temporaryDirectory) { request in
            (Data(#"[{"path":"model.safetensors","size":20,"lfs":{"oid":"sha256:bad"}}]"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await manager.fetchFileList()
            XCTFail("Invalid metadata must not disable integrity checks")
        } catch {
            XCTAssertEqual((error as NSError).code, -5)
        }
    }

    @MainActor
    func testLaterPageHTTPFailureDoesNotReturnPartialListing() async throws {
        var requests = 0
        let manager = HFModelDownloadManager(repoID: "test/model", destination: .temporaryDirectory) { request in
            requests += 1
            return (Data(#"[{"path":"config.json","size":2}]"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: requests == 1 ? 200 : 500,
                        httpVersion: nil, headerFields: ["Link": #"<https://huggingface.co?cursor=next>; rel="next""#])!)
        }
        do {
            _ = try await manager.fetchFileList()
            XCTFail("A partial listing must not mark a model ready")
        } catch {
            XCTAssertEqual((error as NSError).code, 500)
        }
    }

    @MainActor
    func testCancellationBetweenPagesStopsEnumeration() async throws {
        var requests = 0
        var task: Task<[HFModelDownloadManager.HFFileMeta], Error>!
        let manager = HFModelDownloadManager(repoID: "test/model", destination: .temporaryDirectory) { request in
            requests += 1
            task.cancel()
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: ["Link": #"<https://huggingface.co?cursor=next>; rel="next""#])!)
        }
        task = Task { try await manager.fetchFileList() }
        do {
            _ = try await task.value
            XCTFail("Cancellation must propagate")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(requests, 1)
    }
}

final class HFDownloadReadinessTests: XCTestCase {
    @MainActor
    func testMissingAllowlistedFileFailsBeforeDownloadingAvailableFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = HFModelDownloadManager(
            repoID: "test/model", destination: root,
            fileAllowlist: ["model.gguf", "LICENSE"]
        ) { request in
            (Data(#"[{"type":"file","path":"LICENSE","size":1},{"type":"file","path":"other/model.gguf","size":1}]"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        manager.start()
        for _ in 0..<10_000 {
            if !manager.state.isActive { break }
            await Task.yield()
        }
        guard case .failed(let message) = manager.state else {
            return XCTFail("An incomplete allowlist must fail")
        }
        XCTAssertTrue(message.contains("model.gguf"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor
    func testMLXFolderNeedsTokenizerAndCustomRuntimeIsDetected() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data([1]).write(to: dir.appendingPathComponent("model.safetensors"))
        XCTAssertFalse(HFModelDownloadManager.looksReady(in: dir))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
        XCTAssertTrue(HFModelDownloadManager.looksReady(in: dir))

        XCTAssertNil(HFModelDownloadManager.customRuntimeModelType(in: dir))
        try Data(#"{"model_type":"prism_hadamard_qwen35","requires_runtime":"runtime/artifact.py"}"#.utf8)
            .write(to: dir.appendingPathComponent("config.json"))
        XCTAssertEqual(HFModelDownloadManager.customRuntimeModelType(in: dir), "prism_hadamard_qwen35")
    }

    @MainActor
    func testGGUFRepositoryDownloadsOneVariantAndItsProjector() {
        typealias File = HFModelDownloadManager.HFFileMeta
        func file(_ path: String, _ size: Int64) -> File { File(path: path, name: path, size: size) }
        func picked(_ files: [File]) -> [String] {
            HFModelDownloadManager.selectingOneGGUFVariant(from: files).map(\.path).sorted()
        }
        // The real layout of ggml-org/SmolVLM2-500M-Video-Instruct-GGUF.
        XCTAssertEqual(picked([
            file("README.md", 289),
            file("SmolVLM2-500M-Video-Instruct-Q8_0.gguf", 436_808_704),
            file("SmolVLM2-500M-Video-Instruct-f16.gguf", 820_424_704),
            file("mmproj-SmolVLM2-500M-Video-Instruct-Q8_0.gguf", 108_785_184),
            file("mmproj-SmolVLM2-500M-Video-Instruct-f16.gguf", 199_470_624),
        ]), ["README.md", "SmolVLM2-500M-Video-Instruct-Q8_0.gguf", "mmproj-SmolVLM2-500M-Video-Instruct-Q8_0.gguf"])
        // 4-bit wins over smaller and larger quantizations; split parts stay together.
        XCTAssertEqual(picked([
            file("m-Q2_K.gguf", 1), file("m-Q8_0.gguf", 8),
            file("m-Q4_K_M-00001-of-00002.gguf", 4), file("m-Q4_K_M-00002-of-00002.gguf", 4),
        ]), ["m-Q4_K_M-00001-of-00002.gguf", "m-Q4_K_M-00002-of-00002.gguf"])
        // No known tag: the smallest variant. Non-GGUF repositories are untouched.
        XCTAssertEqual(picked([file("a-f32.gguf", 9), file("a-f16.gguf", 5)]), ["a-f16.gguf"])
        XCTAssertEqual(picked([file("config.json", 1), file("model.safetensors", 2)]),
                       ["config.json", "model.safetensors"])
    }

    @MainActor
    func testGGUFVariantSelectionSkipsSpeculativeDraftersAndDuplicateSafetensors() {
        typealias File = HFModelDownloadManager.HFFileMeta
        func file(_ path: String, _ size: Int64) -> File {
            File(path: path, name: URL(fileURLWithPath: path).lastPathComponent, size: size)
        }
        func picked(_ files: [File]) -> [String] {
            HFModelDownloadManager.selectingOneGGUFVariant(from: files).map(\.path).sorted()
        }

        // Exact layout of vaultpls/LFM3-1.7B-Looped: ships a smaller DSpark
        // speculative drafter alongside the looped 28-layer LLM AND raw PyTorch
        // safetensors. Must select the real LLM GGUF and skip both the drafter
        // and the duplicate safetensors weights.
        XCTAssertEqual(picked([
            file("README.md", 5_893),
            file("config.json", 1_554),
            file("tokenizer.json", 17_908_634),
            file("model.safetensors", 3_944_435_160),
            file("gguf/LFM3-1.7B-DSpark-loop-taps-Q8_0.gguf", 344_551_712),
            file("gguf/LFM3-1.7B-loop-8-11-Q8_0.gguf", 2_105_032_704),
        ]), ["README.md", "config.json", "gguf/LFM3-1.7B-loop-8-11-Q8_0.gguf", "tokenizer.json"])

        // DFlash, EAGLE-3, LiliCorr, suffix mmproj, and imatrix.gguf are skipped.
        XCTAssertEqual(picked([
            file("Model-DFlash-Q8_0.gguf", 100),
            file("Model-EAGLE3-Q8_0.gguf", 100),
            file("Model-LiliCorr-Q8_0.gguf", 100),
            file("Model-mmproj-Q8_0.gguf", 100),
            file("imatrix.gguf", 10),
            file("Model-Q8_0.gguf", 2_000),
        ]), ["Model-Q8_0.gguf", "Model-mmproj-Q8_0.gguf"])

        // Legitimate standalone models with similar tokens remain selectable.
        XCTAssertEqual(picked([file("RWKV-5-Eagle-7B-Q4_K_M.gguf", 4_000)]),
                       ["RWKV-5-Eagle-7B-Q4_K_M.gguf"])
        XCTAssertEqual(picked([file("Model-imatrix-Q4_K_M.gguf", 4_000)]),
                       ["Model-imatrix-Q4_K_M.gguf"])
        XCTAssertEqual(picked([file("DraftWriter-7B-Q4_K_M.gguf", 4_000)]),
                       ["DraftWriter-7B-Q4_K_M.gguf"])
        // When a primary LLM coexists with a generic draft GGUF, primary wins.
        XCTAssertEqual(picked([
            file("Foo-draft-Q8_0.gguf", 200),
            file("Foo-Q8_0.gguf", 2_000),
        ]), ["Foo-Q8_0.gguf"])

        // Drafter-only repository selects no GGUF model.
        XCTAssertEqual(picked([
            file("README.md", 100),
            file("LFM3-1.7B-DSpark-loop-taps-Q8_0.gguf", 344_551_712),
        ]), ["README.md"])

        // Real ggml-org/Qwen4-35B-A3B-GGUF layout: selects all three Q4_K_M
        // split shards + matching projector and drops mtp-* sidecars.
        XCTAssertEqual(picked([
            file("README.md", 1_259),
            file("Qwen4-35B-A3B-Q2_K-00001-of-00003.gguf", 10_948_256),
            file("Qwen4-35B-A3B-Q2_K-00002-of-00003.gguf", 23_459_811_904),
            file("Qwen4-35B-A3B-Q2_K-00003-of-00003.gguf", 4_393_913_760),
            file("Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf", 10_948_032),
            file("Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf", 27_989_660_224),
            file("Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf", 4_897_230_240),
            file("mmproj-Qwen4-35B-A3B-Q8_0.gguf", 614_194_208),
            file("mtp-Qwen4-35B-A3B-Q4_0.gguf", 1_087_188_640),
            file("mtp-Qwen4-35B-A3B-Q8_0.gguf", 2_006_806_176),
        ]), [
            "Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf",
            "Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf",
            "Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf",
            "README.md",
            "mmproj-Qwen4-35B-A3B-Q8_0.gguf",
        ])
    }

    func testGGUFLoaderPrefersFourBitThenName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let magic = Data([0x47, 0x47, 0x55, 0x46, 0x03, 0x00])
        for name in ["m-Q2_K.gguf", "m-f16.gguf", "m-Q4_K_M.gguf", "mmproj-m-f16.gguf", "mmproj-m-Q8_0.gguf"] {
            try magic.write(to: dir.appendingPathComponent(name))
        }
        XCTAssertEqual(LocalModelFileValidator.ggufLLM(in: dir)?.lastPathComponent, "m-Q4_K_M.gguf")
        XCTAssertEqual(LocalModelFileValidator.ggufProjector(in: dir)?.lastPathComponent, "mmproj-m-Q8_0.gguf")
    }

    func testResumeDataValidationRejectsCorruptAndExpiredXetBridgeURLs() throws {
        let now = Date(timeIntervalSince1970: 1_796_580_000)
        // Corrupt / non-plist bytes (cause of NSCocoaErrorDomain 259 in URLSession)
        XCTAssertFalse(BackgroundDownloadCoordinator.isUsableResumeData(Data(), now: now))
        XCTAssertFalse(BackgroundDownloadCoordinator.isUsableResumeData(Data("not a plist".utf8), now: now))

        // Valid plist whose HF Xet-bridge signed redirect URL already expired
        let expiredPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "NSURLSessionDownloadURL": "https://us.aws.cdn.hf.co/xet-bridge-us/abc/def?Expires=1796579000&Signature=xyz",
                "NSURLSessionResumeBytesReceived": 1024,
            ],
            format: .binary,
            options: 0
        )
        XCTAssertFalse(BackgroundDownloadCoordinator.isUsableResumeData(expiredPlist, now: now))

        // Valid plist whose HF Xet-bridge signed redirect URL is still fresh
        let freshPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "NSURLSessionDownloadURL": "https://us.aws.cdn.hf.co/xet-bridge-us/abc/def?Expires=1796583600&Signature=xyz",
                "NSURLSessionResumeBytesReceived": 1024,
            ],
            format: .binary,
            options: 0
        )
        XCTAssertTrue(BackgroundDownloadCoordinator.isUsableResumeData(freshPlist, now: now))

        // storeResumeData / consumeResumeData drop corrupt blobs instead of feeding URLSession
        let testURL = try XCTUnwrap(URL(string: "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/test/UD-IQ1_S/shard.gguf"))
        defer { BackgroundDownloadCoordinator.clearResumeData(for: testURL) }
        BackgroundDownloadCoordinator.storeResumeData(Data("corrupt".utf8), for: testURL)
        XCTAssertNil(BackgroundDownloadCoordinator.consumeResumeData(for: testURL))
    }

    @MainActor
    func testDownloadManagerRetriesCorruptFormatErrorsAndAllowsNestedUnslothPaths() throws {
        let cocoa259 = NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError)
        let cocoa3840 = NSError(domain: NSCocoaErrorDomain, code: NSPropertyListReadCorruptError)
        let decodingErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorDownloadDecodingFailedToComplete)
        let notFound = NSError(domain: "HFDownload", code: 404)
        XCTAssertTrue(HFModelDownloadManager.isRetryable(cocoa259))
        XCTAssertTrue(HFModelDownloadManager.isRetryable(cocoa3840))
        XCTAssertTrue(HFModelDownloadManager.isRetryable(decodingErr))
        XCTAssertFalse(HFModelDownloadManager.isRetryable(notFound))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = HFModelDownloadManager.containedDestination(
            for: "UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00001-of-00002.gguf",
            in: root
        )
        XCTAssertEqual(
            nested?.standardizedFileURL.path,
            root.appendingPathComponent("UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00001-of-00002.gguf").standardizedFileURL.path
        )

        // Two distinct repos sharing a tail get owner-prefixed folders, while
        // sibling presets from the SAME repo keep the historical repo-tail layout
        // so adding a sibling preset never relocates an existing 44 GB download.
        let unsloth = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen4-35b-a3b-iq1-gguf" })
        let ggml = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen4-35b-a3b-gguf" })
        let nvfp4 = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen4-35b-a3b-nvfp4-gguf" })
        let nvfp4Fast = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen4-35b-a3b-nvfp4-fast-gguf" })
        let qwen3 = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen3-4b-2507" })
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: unsloth), "unsloth_Qwen4-35B-A3B-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: ggml), "ggml-org_Qwen4-35B-A3B-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: nvfp4), "Qwen4-35B-A3B-NVFP4-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: nvfp4Fast), "Qwen4-35B-A3B-NVFP4-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: qwen3), "Qwen3-4B-Instruct-2507-4bit")

        // Unsloth calibration file (`imatrix_unsloth.gguf_file.gguf`) is skipped as auxiliary
        XCTAssertTrue(LocalModelFileValidator.isAuxiliaryGGUFName("imatrix_unsloth.gguf_file.gguf"))
        XCTAssertFalse(LocalModelFileValidator.isAuxiliaryGGUFName("Model-imatrix-Q4_K_M.gguf"))

        // NSKeyedArchiver-wrapped resume plist with expired Xet-bridge URL is also rejected
        let now = Date(timeIntervalSince1970: 1_796_580_000)
        let archivedExpired = try PropertyListSerialization.data(
            fromPropertyList: [
                "$archiver": "NSKeyedArchiver",
                "$version": 100000,
                "$objects": [
                    "$null",
                    "https://us.aws.cdn.hf.co/xet-bridge-us/abc/def?Expires=1796579000&Signature=xyz",
                ],
            ],
            format: .binary,
            options: 0
        )
        XCTAssertFalse(BackgroundDownloadCoordinator.isUsableResumeData(archivedExpired, now: now))

        // HFTokenStore only authorizes HTTPS Hugging Face hosts
        XCTAssertTrue(HFTokenStore.isHuggingFaceURL(URL(string: "https://huggingface.co/api/models")))
        XCTAssertTrue(HFTokenStore.isHuggingFaceURL(URL(string: "https://cdn-lfs.huggingface.co/blob")))
        XCTAssertFalse(HFTokenStore.isHuggingFaceURL(URL(string: "http://huggingface.co/api/models")))
        XCTAssertFalse(HFTokenStore.isHuggingFaceURL(URL(string: "https://evil-huggingface.co/api/models")))
        XCTAssertFalse(HFTokenStore.isHuggingFaceURL(URL(string: "https://example.com/model")))
    }
}
