import os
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

    func testPastedModelLinksSearchForTheRepo() async {
        let expected = [
            "https://huggingface.co/mlx-community/Qwen3-4B/tree/main": "mlx-community/Qwen3-4B",
            "huggingface.co/owner/model.git/resolve/main": "owner/model",
            "https://hf.co/owner/model?library=mlx": "owner/model",
            "  mlx-community/Qwen3-4B ": "mlx-community/Qwen3-4B",
            "  Qwen3 coder  ": "Qwen3 coder",
            "": "",
            "https://huggingface.co/owner": "https://huggingface.co/owner",
            "https://huggingface.co/datasets/owner/data": "https://huggingface.co/datasets/owner/data",
            "https://example.com/owner/model": "https://example.com/owner/model",
        ]
        for (typed, query) in expected {
            XCTAssertEqual(HFSearchService.normalizedQuery(typed), query)
        }
        let sent = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let service = await HFSearchService { request in
            sent.withLock { $0 = request.url }
            throw URLError(.cancelled)
        }
        await service.search(query: "https://huggingface.co/owner/model")
        let items = sent.withLock { $0 }.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
        XCTAssertEqual(items?.first { $0.name == "search" }?.value, "owner/model")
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

    /// A file that arrived while the app wasn't running counts as installed only
    /// after its checksum was verified, which has to work without a network.
    @MainActor
    func testFileThatArrivedInTheBackgroundIsCheckedBeforeItCounts() async throws {
        for damaged in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("model.gguf")
            let marker = HFModelDownloadManager.uncheckedMarker(for: file)
            try Data("GGUF weights".utf8).write(to: file)
            try Data(try HFHubMetadata.sha256Hex(ofFileAt: file).utf8).write(to: marker)
            if damaged { try Data("GGUF w3ights".utf8).write(to: file) }

            var requests = 0
            let manager = HFModelDownloadManager(
                repoID: "test/arrived", destination: root, fileAllowlist: ["model.gguf"]
            ) { request in
                requests += 1
                return (Data("[]".utf8), HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            manager.checkIfReady()
            XCTAssertEqual(manager.state, .idle, "an unchecked file is not an installed model")
            manager.start()
            for _ in 0..<500 where manager.state.isActive { try await Task.sleep(for: .milliseconds(10)) }

            XCTAssertEqual(manager.state == .ready, !damaged)
            XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), !damaged)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            XCTAssertEqual(requests == 0, !damaged, "a good file needs no network")
        }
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
        let nvfp4DFlash = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen4-35b-a3b-nvfp4-dflash2-gguf" })
        let nvfp4Fast = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen4-35b-a3b-nvfp4-fast-gguf" })
        let pupsDFlash = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "pack-of-pups-q2k-dflash2-gguf" })
        let qwen3 = try XCTUnwrap(AssistantModelCatalog.presets.first { $0.id == "qwen3-4b-2507" })
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: unsloth), "unsloth_Qwen4-35B-A3B-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: ggml), "ggml-org_Qwen4-35B-A3B-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: nvfp4), "Qwen4-35B-A3B-NVFP4-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: nvfp4DFlash), "Qwen4-35B-A3B-NVFP4-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: nvfp4Fast), "Qwen4-35B-A3B-NVFP4-GGUF")
        XCTAssertEqual(AssistantModelCatalog.storageDirectoryName(for: pupsDFlash), "Pack-of-Pups-GGUF")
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

    func testIncrementalSHA256MatchesFileDigestAcrossSerialization() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chunk1 = Data((0..<131_071).map { UInt8($0 & 0xFF) })
        let chunk2 = Data((0..<99_991).map { UInt8(($0 &* 7) & 0xFF) })
        let chunk3 = Data((0..<4_099).map { UInt8(($0 &* 13) & 0xFF) })
        var full = Data()
        full.append(chunk1)
        full.append(chunk2)
        full.append(chunk3)
        let fileURL = dir.appendingPathComponent("full.bin")
        try full.write(to: fileURL)

        var h1 = IncrementalSHA256()
        h1.update(chunk1)
        let saved1 = h1.serialized
        XCTAssertNil(IncrementalSHA256(serialized: Data([1, 2, 3])))

        var h2 = try XCTUnwrap(IncrementalSHA256(serialized: saved1))
        h2.update(chunk2)
        let saved2 = h2.serialized

        var h3 = try XCTUnwrap(IncrementalSHA256(serialized: saved2))
        h3.update(chunk3)

        let expected = try HFHubMetadata.sha256Hex(ofFileAt: fileURL)
        XCTAssertEqual(h3.finalizedHex(), expected)
    }

    func testChunkedPartAppendCrashRecoveryETagValidationAndFinalization() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = try XCTUnwrap(URL(string: "https://huggingface.co/Hugme06/Qwen4-35B-A3B-NVFP4-GGUF/resolve/test/shard.gguf"))
        let dest = dir.appendingPathComponent("shard.gguf")
        let part1 = Data((0..<65_536).map { UInt8($0 & 0xFF) })
        let part2 = Data((0..<65_536).map { UInt8(($0 &* 3) & 0xFF) })
        let part3 = Data((0..<12_345).map { UInt8(($0 &* 5) & 0xFF) })
        let totalSize = Int64(part1.count + part2.count + part3.count)

        let stage1 = dir.appendingPathComponent("stage1.tmp")
        try part1.write(to: stage1)
        let r1 = try BackgroundDownloadCoordinator.appendChunk(
            stagingURL: stage1,
            destination: dest,
            sourceURL: sourceURL,
            expectedSize: totalSize,
            rangeStart: 0,
            rangeEnd: Int64(part1.count - 1),
            chunkSize: 65_536,
            responseETag: "\"etag-v1\""
        )
        XCTAssertEqual(r1.committedOffset, Int64(part1.count))
        XCTAssertNil(r1.finalizedSHA256)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage1.path))
        XCTAssertEqual(
            BackgroundDownloadCoordinator.partialBytesOnDisk(for: dest, expectedSize: totalSize, sourceURL: sourceURL),
            Int64(part1.count)
        )

        // Simulate a crash mid-append leaving uncommitted trailing garbage in `.part`.
        let handle = try FileHandle(forUpdating: BackgroundDownloadCoordinator.partURL(for: dest))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0xAA, count: 4096))
        try handle.close()

        let recovered = BackgroundDownloadCoordinator.preparePartState(
            for: dest,
            sourceURL: sourceURL,
            expectedSize: totalSize
        )
        XCTAssertEqual(recovered.committedOffset, Int64(part1.count))
        let trimmedSize = (try FileManager.default.attributesOfItem(
            atPath: BackgroundDownloadCoordinator.partURL(for: dest).path
        )[.size] as? NSNumber)?.int64Value
        XCTAssertEqual(trimmedSize, Int64(part1.count))

        // ETag change between chunks must fail with etagChangedCode instead of corrupting `.part`.
        let stageBadETag = dir.appendingPathComponent("stage-bad-etag.tmp")
        try part2.write(to: stageBadETag)
        XCTAssertThrowsError(try BackgroundDownloadCoordinator.appendChunk(
            stagingURL: stageBadETag,
            destination: dest,
            sourceURL: sourceURL,
            expectedSize: totalSize,
            rangeStart: Int64(part1.count),
            rangeEnd: Int64(part1.count + part2.count - 1),
            chunkSize: 65_536,
            responseETag: "\"etag-v2\""
        )) { error in
            XCTAssertEqual((error as NSError).code, BackgroundDownloadCoordinator.etagChangedCode)
        }

        // Continue chunk 2 & final chunk 3 cleanly.
        let stage2 = dir.appendingPathComponent("stage2.tmp")
        try part2.write(to: stage2)
        let r2 = try BackgroundDownloadCoordinator.appendChunk(
            stagingURL: stage2,
            destination: dest,
            sourceURL: sourceURL,
            expectedSize: totalSize,
            rangeStart: Int64(part1.count),
            rangeEnd: Int64(part1.count + part2.count - 1),
            chunkSize: 65_536,
            responseETag: "\"etag-v1\""
        )
        XCTAssertEqual(r2.committedOffset, Int64(part1.count + part2.count))

        let stage3 = dir.appendingPathComponent("stage3.tmp")
        try part3.write(to: stage3)
        let r3 = try BackgroundDownloadCoordinator.appendChunk(
            stagingURL: stage3,
            destination: dest,
            sourceURL: sourceURL,
            expectedSize: totalSize,
            rangeStart: Int64(part1.count + part2.count),
            rangeEnd: totalSize - 1,
            chunkSize: 65_536,
            responseETag: "\"etag-v1\""
        )
        XCTAssertEqual(r3.committedOffset, totalSize)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: BackgroundDownloadCoordinator.partURL(for: dest).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: BackgroundDownloadCoordinator.partMetaURL(for: dest).path))

        let expectedSHA = try HFHubMetadata.sha256Hex(ofFileAt: dest)
        XCTAssertEqual(r3.finalizedSHA256, expectedSHA)
        var assembled = Data()
        assembled.append(part1)
        assembled.append(part2)
        assembled.append(part3)
        XCTAssertEqual(try Data(contentsOf: dest), assembled)
    }

    func testContentRangeParsingSignedCDNDetectionAndTempFileCleanup() throws {
        let parsed = try XCTUnwrap(
            BackgroundDownloadCoordinator.parseContentRange("bytes 10000000000-11073741823/21760487616")
        )
        XCTAssertEqual(parsed.start, 10_000_000_000)
        XCTAssertEqual(parsed.end, 11_073_741_823)
        XCTAssertEqual(parsed.total, 21_760_487_616)
        XCTAssertNil(BackgroundDownloadCoordinator.parseContentRange("bytes */21760487616"))
        XCTAssertNil(BackgroundDownloadCoordinator.parseContentRange("bytes 10-5/100"))
        XCTAssertNil(BackgroundDownloadCoordinator.parseContentRange("items 0-10/100"))

        let origin = try XCTUnwrap(URL(string: "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/rev/file.gguf"))
        let xetCDN = try XCTUnwrap(URL(string: "https://us.aws.cdn.hf.co/xet-bridge-us/abc?Expires=1796579000&Signature=xyz"))
        let casCDN = try XCTUnwrap(URL(string: "https://cas-bridge.xethub.hf.co/blob?Expires=1796579000"))
        XCTAssertTrue(BackgroundDownloadCoordinator.isSignedCDNRedirect(responseURL: xetCDN, sourceURL: origin))
        XCTAssertTrue(BackgroundDownloadCoordinator.isSignedCDNRedirect(responseURL: casCDN, sourceURL: origin))
        // Direct origin 401/403 must still be treated as HF repo auth, not CDN expiry.
        XCTAssertFalse(BackgroundDownloadCoordinator.isSignedCDNRedirect(responseURL: origin, sourceURL: origin))

        // Discarding expired resume data deletes its orphaned CFNetworkDownload_*.tmp file.
        let tempName = "CFNetworkDownload_\(UUID().uuidString).tmp"
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(tempName)
        try Data([1, 2, 3, 4]).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let expiredWithTemp = try PropertyListSerialization.data(
            fromPropertyList: [
                "NSURLSessionDownloadURL": "https://us.aws.cdn.hf.co/xet-bridge-us/abc?Expires=1000&Signature=xyz",
                "NSURLSessionResumeInfoTempFileName": tempName,
            ],
            format: .binary,
            options: 0
        )
        XCTAssertEqual(BackgroundDownloadCoordinator.extractTempFileName(fromResumeData: expiredWithTemp), tempName)
        BackgroundDownloadCoordinator.storeResumeData(expiredWithTemp, for: origin)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempFile.path))

        // Path traversal temp names are rejected.
        let unsafePlist = try PropertyListSerialization.data(
            fromPropertyList: ["NSURLSessionResumeInfoTempFileName": "../CFNetworkDownload_bad.tmp"],
            format: .binary,
            options: 0
        )
        XCTAssertNil(BackgroundDownloadCoordinator.extractTempFileName(fromResumeData: unsafePlist))
    }

    func testTaskDescriptorRoundTripsAndDecodesLegacyPaths() throws {
        let desc = BackgroundDownloadCoordinator.TaskDescriptor(
            destinationPath: "/var/mobile/Documents/LLMModels/Qwen4/shard.gguf",
            relativePath: "Documents/LLMModels/Qwen4/shard.gguf",
            sourceURL: "https://huggingface.co/Hugme06/Qwen4-35B-A3B-NVFP4-GGUF/resolve/rev/shard.gguf",
            expectedSize: 21_760_487_616,
            rangeStart: 1_073_741_824,
            rangeEnd: 2_147_483_647,
            chunkSize: 1_073_741_824,
            retriedInBackground: false
        )
        let decoded = try XCTUnwrap(BackgroundDownloadCoordinator.TaskDescriptor.decode(from: desc.encode()))
        XCTAssertEqual(decoded, desc)
        XCTAssertTrue(decoded.isChunked)

        let legacy = try XCTUnwrap(BackgroundDownloadCoordinator.TaskDescriptor.decode(from: "/tmp/legacy.gguf"))
        XCTAssertEqual(legacy.destinationPath, "/tmp/legacy.gguf")
        XCTAssertFalse(legacy.isChunked)
    }

    @MainActor
    func testDownloadManagerRetriesBackgroundDisconnectPOSIXAndCDNExpiry() {
        let bgDisconnected = NSError(domain: NSURLErrorDomain, code: NSURLErrorBackgroundSessionWasDisconnected)
        let callActive = NSError(domain: NSURLErrorDomain, code: NSURLErrorCallIsActive)
        let posixReset = NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))
        let cdnExpired = NSError(domain: "HFDownload", code: BackgroundDownloadCoordinator.cdnExpiredCode)
        let truncated = NSError(domain: "HFDownload", code: BackgroundDownloadCoordinator.truncatedTransferCode)
        let stalled = NSError(domain: "HFDownload", code: BackgroundDownloadCoordinator.backgroundStalledCode)
        let origin403 = NSError(domain: "HFDownload", code: 403)

        XCTAssertTrue(HFModelDownloadManager.isRetryable(bgDisconnected))
        XCTAssertTrue(HFModelDownloadManager.isRetryable(callActive))
        XCTAssertTrue(HFModelDownloadManager.isRetryable(posixReset))
        XCTAssertTrue(HFModelDownloadManager.isRetryable(cdnExpired))
        XCTAssertTrue(HFModelDownloadManager.isRetryable(truncated))
        XCTAssertTrue(HFModelDownloadManager.isRetryable(stalled))
        XCTAssertFalse(HFModelDownloadManager.isRetryable(origin403))
    }
}
