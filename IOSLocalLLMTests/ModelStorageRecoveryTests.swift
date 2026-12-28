import XCTest
@testable import IOSLocalLLM

@MainActor
final class ModelStorageRecoveryTests: XCTestCase {
    private func withRoots(_ check: ([URL]) throws -> Void) throws {
        let documents = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Documents")
        let roots = ["LLMModels", "HFModels", "GGUFModels"].map { documents.appendingPathComponent($0) }
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        try check(roots)
    }

    private func model(in root: URL) throws -> InstalledModelRecord {
        let directory = root.appendingPathComponent("local_test")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0x47, 0x47, 0x55, 0x46]).write(to: directory.appendingPathComponent("model.gguf"))
        try Data("local/local_test".utf8).write(to: directory.appendingPathComponent(".repoID"))
        return try XCTUnwrap(InstalledModelRegistry.validateDirectory(directory, repoID: "local/local_test"))
    }

    private func replacingURL(_ record: InstalledModelRecord, with url: URL) -> InstalledModelRecord {
        InstalledModelRecord(id: record.id, repoID: record.repoID, displayName: record.displayName,
            localURL: url, engine: record.engine, capabilities: record.capabilities,
            architecture: record.architecture, quantization: record.quantization, parameterCount: record.parameterCount,
            installedAt: record.installedAt, validationState: record.validationState, downloadBytes: record.downloadBytes)
    }

    func testStaleContainerRecoversModelAndRetainsInstallationIdentity() throws {
        try withRoots { roots in
            let record = try model(in: roots[1])
            let stale = replacingURL(record, with: URL(fileURLWithPath: "/old/Container/Documents/HFModels/local_test"))
            let recovered = try XCTUnwrap(InstalledModelRegistry.reanchoredRecord(stale, roots: roots))
            XCTAssertEqual(recovered.localURL.standardizedFileURL.path, record.localURL.standardizedFileURL.path)
            XCTAssertEqual(recovered.id, record.id)
            XCTAssertEqual(recovered.installedAt, record.installedAt)
            XCTAssertEqual(recovered.validationState, .valid)
        }
    }

    func testRecoveryDoesNotGuessAcrossRootsOrUseExternalPaths() throws {
        try withRoots { roots in
            let record = try model(in: roots[1])
            for path in ["/old/Documents/LLMModels/local_test", "/outside/local_test"] {
                XCTAssertNil(InstalledModelRegistry.reanchoredRecord(
                    replacingURL(record, with: URL(fileURLWithPath: path)), roots: roots))
            }
        }
    }

    func testConflictingRepoSidecarIsRejected() throws {
        try withRoots { roots in
            let record = try model(in: roots[1])
            try Data("different/repo".utf8).write(to: record.localURL.appendingPathComponent(".repoID"))
            XCTAssertNil(InstalledModelRegistry.reanchoredRecord(record, roots: roots))
        }
    }

    func testExistingMLXRecordIsRevalidatedAfterWeightsDisappear() throws {
        try withRoots { roots in
            let directory = roots[0].appendingPathComponent("model")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, bytes) in [("config.json", Data("{}".utf8)), ("tokenizer.json", Data("{}".utf8)),
                                  ("model.safetensors", Data([1]))] {
                try bytes.write(to: directory.appendingPathComponent(name))
            }
            let record = try XCTUnwrap(InstalledModelRegistry.validateDirectory(directory, repoID: "test/model"))
            XCTAssertEqual(record.validationState, .valid)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("model.safetensors"))
            XCTAssertEqual(InstalledModelRegistry.reanchoredRecord(record, roots: roots)?.validationState, .missingWeights)
        }
    }

    func testSymlinkEscapesAndSimilarPrefixesAreRejected() throws {
        try withRoots { roots in
            let outside = roots[0].deletingLastPathComponent().appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let link = roots[0].appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertFalse(ModelStoragePaths.isInside(root: roots[0], link))
            XCTAssertFalse(ModelStoragePaths.isInside(root: roots[0], roots[0].appendingPathExtension("other")))
            XCTAssertFalse(ModelStoragePaths.isInside(root: roots[0], roots[0].appendingPathComponent("../outside")))
            XCTAssertNil(ModelStoragePaths.recoveredModelDirectory(for: link, roots: roots))
        }
    }

    func testNestedGGUFRegistersAsReadyWithoutConfigOrTokenizer() throws {
        try withRoots { roots in
            let directory = roots[1].appendingPathComponent("nested")
            let nested = directory.appendingPathComponent("weights")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data([0x47, 0x47, 0x55, 0x46]).write(to: nested.appendingPathComponent("MODEL.GGUF"))
            let record = try XCTUnwrap(InstalledModelRegistry.validateDirectory(directory, repoID: "test/nested"))
            XCTAssertEqual(record.engine, .llamaCpp)
            XCTAssertEqual(record.validationState, .valid)
        }
    }

    /// Storage cleanup deletes folders that are neither ready, active nor
    /// paused, so a pause has to outlive the app.
    func testPausedDownloadIsStillPausedAfterARelaunch() async {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        func manager() -> HFModelDownloadManager {
            HFModelDownloadManager(repoID: "tests/\(folder.lastPathComponent)", destination: folder) { _ in
                try await Task.sleep(for: .seconds(30))
                throw URLError(.timedOut)
            }
        }
        let first = manager()
        first.start()
        first.pause()
        await first.waitForCleanup()
        XCTAssertTrue(first.isPaused)

        let relaunched = manager()
        XCTAssertTrue(relaunched.isPaused)
        relaunched.cancel()
        await relaunched.waitForCleanup()
        XCTAssertFalse(manager().isPaused)
    }

    // MARK: - App Files folder scanner

    private func withDocuments(_ check: (URL) throws -> Void) throws {
        let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let docs = base.appendingPathComponent("Documents", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try check(docs)
    }

    private var validGGUFStub: Data { Data([0x47, 0x47, 0x55, 0x46, 0x03, 0x00, 0x00, 0x00]) }

    func testScanStagesLooseGGUFFileFromDocumentsRoot() throws {
        try withDocuments { docs in
            let loose = docs.appendingPathComponent("Qwen3-4B-Q4_K_M.gguf")
            try validGGUFStub.write(to: loose)

            let result = LocalModelImportService.stageDroppedModels(
                in: docs,
                isGGUFComplete: { _ in true }
            )

            XCTAssertEqual(result.staged.count, 1)
            XCTAssertTrue(result.incompleteItems.isEmpty)
            let staged = try XCTUnwrap(result.staged.first)
            XCTAssertEqual(staged.displayName, "Qwen3-4B-Q4_K_M")
            XCTAssertEqual(staged.repoID, "local/local_Qwen3-4B-Q4_K_M")
            XCTAssertTrue(staged.isGGUF)
            XCTAssertFalse(FileManager.default.fileExists(atPath: loose.path))
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: staged.directory.appendingPathComponent("Qwen3-4B-Q4_K_M.gguf").path
            ))
            let sidecar = try String(contentsOf: staged.directory.appendingPathComponent(".repoID"), encoding: .utf8)
            XCTAssertEqual(sidecar, "local/local_Qwen3-4B-Q4_K_M")

            let record = try XCTUnwrap(InstalledModelRegistry.validateDirectory(staged.directory, repoID: staged.repoID))
            XCTAssertEqual(record.engine, .llamaCpp)
            XCTAssertEqual(record.validationState, .valid)
        }
    }

    func testScanPairsLooseGGUFWithMatchingProjector() throws {
        try withDocuments { docs in
            let llm = docs.appendingPathComponent("SmolVLM2-500M-Q8_0.gguf")
            let mmproj = docs.appendingPathComponent("mmproj-SmolVLM2-500M-f16.gguf")
            try validGGUFStub.write(to: llm)
            try validGGUFStub.write(to: mmproj)

            let result = LocalModelImportService.stageDroppedModels(
                in: docs,
                isGGUFComplete: { _ in true }
            )

            XCTAssertEqual(result.staged.count, 1)
            let staged = try XCTUnwrap(result.staged.first)
            XCTAssertTrue(LocalModelFileValidator.hasCompleteGGUFVLMPair(in: staged.directory))
            XCTAssertFalse(FileManager.default.fileExists(atPath: llm.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: mmproj.path))
        }
    }

    func testScanStagesCompleteSplitGGUFAndLeavesIncompleteSplitUntouched() throws {
        try withDocuments { docs in
            let s1 = docs.appendingPathComponent("BigModel-Q4_K_M-00001-of-00002.gguf")
            let s2 = docs.appendingPathComponent("BigModel-Q4_K_M-00002-of-00002.gguf")
            let partial = docs.appendingPathComponent("HalfModel-Q4_K_M-00001-of-00003.gguf")
            try validGGUFStub.write(to: s1)
            try validGGUFStub.write(to: s2)
            try validGGUFStub.write(to: partial)

            let result = LocalModelImportService.stageDroppedModels(
                in: docs,
                isGGUFComplete: { _ in true }
            )

            XCTAssertEqual(result.staged.count, 1)
            XCTAssertEqual(result.staged.first?.displayName, "BigModel-Q4_K_M")
            XCTAssertEqual(result.incompleteItems, ["HalfModel-Q4_K_M"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: s1.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: s2.path))
        }
    }

    func testScanLeavesTruncatedGGUFUntouchedAndReportsIncomplete() throws {
        try withDocuments { docs in
            let truncated = docs.appendingPathComponent("Copying-Q4_K_M.gguf")
            try validGGUFStub.write(to: truncated)

            let result = LocalModelImportService.stageDroppedModels(
                in: docs,
                isGGUFComplete: { _ in false }
            )

            XCTAssertTrue(result.staged.isEmpty)
            XCTAssertEqual(result.incompleteItems, ["Copying-Q4_K_M.gguf"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: truncated.path))
        }
    }

    func testScanStagesNestedMLXFolderAndIgnoresReservedAndUnrelatedFolders() throws {
        try withDocuments { docs in
            let fm = FileManager.default
            // User-dropped wrapped MLX folder in Documents root
            let wrapped = docs.appendingPathComponent("My-MLX-Model/inner", isDirectory: true)
            try fm.createDirectory(at: wrapped, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: wrapped.appendingPathComponent("config.json"))
            try Data("{}".utf8).write(to: wrapped.appendingPathComponent("tokenizer.json"))
            try Data([1, 2, 3]).write(to: wrapped.appendingPathComponent("model.safetensors"))

            // Unrelated user folder in Documents root
            let notes = docs.appendingPathComponent("MyNotes", isDirectory: true)
            try fm.createDirectory(at: notes, withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: notes.appendingPathComponent("note.txt"))

            // Loose GGUF placed inside Documents/GGUFModels/
            let ggufRoot = docs.appendingPathComponent("GGUFModels", isDirectory: true)
            try fm.createDirectory(at: ggufRoot, withIntermediateDirectories: true)
            let looseInGGUF = ggufRoot.appendingPathComponent("Tiny-Q4_0.gguf")
            try validGGUFStub.write(to: looseInGGUF)

            let result = LocalModelImportService.stageDroppedModels(
                in: docs,
                isGGUFComplete: { _ in true }
            )

            XCTAssertEqual(result.staged.count, 2)
            XCTAssertTrue(result.incompleteItems.isEmpty)

            let mlxEntry = try XCTUnwrap(result.staged.first { $0.displayName == "My-MLX-Model" })
            XCTAssertFalse(mlxEntry.isGGUF)
            // Nested inner/ folder was hoisted to the top of the staged folder.
            XCTAssertTrue(fm.fileExists(atPath: mlxEntry.directory.appendingPathComponent("config.json").path))
            XCTAssertTrue(fm.fileExists(atPath: mlxEntry.directory.appendingPathComponent("model.safetensors").path))
            XCTAssertFalse(fm.fileExists(atPath: docs.appendingPathComponent("My-MLX-Model").path))

            let ggufEntry = try XCTUnwrap(result.staged.first { $0.displayName == "Tiny-Q4_0" })
            XCTAssertTrue(ggufEntry.isGGUF)
            XCTAssertFalse(fm.fileExists(atPath: looseInGGUF.path))

            // Unrelated folder and reserved GGUFModels root stay intact.
            XCTAssertTrue(fm.fileExists(atPath: notes.appendingPathComponent("note.txt").path))
            XCTAssertTrue(fm.fileExists(atPath: ggufRoot.path))
        }
    }

    // MARK: - Batch deletion, shared-path exclusion & CDN expiry cap

    private func makeSharedBaseAndDFlashPair(in dir: URL) throws -> (base: DownloadableModel, dflash: DownloadableModel) {
        let fm = FileManager.default
        let drafterDir = dir.appendingPathComponent("DFlash2", isDirectory: true)
        try fm.createDirectory(at: drafterDir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4096).write(to: dir.appendingPathComponent("base.gguf"))
        try Data(repeating: 0x42, count: 128).write(to: dir.appendingPathComponent("LICENSE"))
        try Data(repeating: 0x43, count: 1024).write(to: drafterDir.appendingPathComponent("draft.gguf"))
        try Data("tests/shared-base".utf8).write(to: dir.appendingPathComponent(".repoID"))

        let baseDownloader = HFModelDownloadManager(
            repoID: "tests/shared-base",
            destination: dir,
            fileAllowlist: ["base.gguf", "LICENSE"]
        )
        let dflashDownloader = HFModelDownloadManager(
            repoID: "tests/shared-base",
            destination: dir,
            fileAllowlist: ["base.gguf", "LICENSE"],
            companionSources: [
                HFModelDownloadManager.CompanionSource(
                    repoID: "tests/shared-dflash2",
                    branch: "main",
                    fileAllowlist: ["draft.gguf"],
                    subdirectory: "DFlash2"
                )
            ]
        )
        baseDownloader.checkIfReady()
        dflashDownloader.checkIfReady()

        let base = DownloadableModel(
            id: "test-shared-base-\(UUID().uuidString)",
            displayName: "Shared Base",
            subtitle: "tests/shared-base",
            sizeLabel: "?",
            category: .assistant,
            downloader: baseDownloader,
            repoID: "tests/shared-base"
        )
        let dflash = DownloadableModel(
            id: "test-shared-dflash-\(UUID().uuidString)",
            displayName: "Shared Base DFlash2",
            subtitle: "tests/shared-dflash2",
            sizeLabel: "?",
            category: .assistant,
            downloader: dflashDownloader,
            repoID: "tests/shared-dflash2"
        )
        return (base, dflash)
    }

    func testBatchDeletionRemovesSharedFilesAndFolderWhenAllSiblingsDeleted() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sharedDir = root.appendingPathComponent("SharedModel", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (base, dflash) = try makeSharedBaseAndDFlashPair(in: sharedDir)
        XCTAssertTrue(base.isReady)
        XCTAssertTrue(dflash.isReady)

        // Actual disk bytes work even when sizeLabel is "?".
        let baseBytes = DownloadableModel.actualDiskBytes(
            destination: sharedDir,
            trackedAllowlistRules: base.downloader?.allTrackedAllowlistRules
        )
        let dflashBytes = DownloadableModel.actualDiskBytes(
            destination: sharedDir,
            trackedAllowlistRules: dflash.downloader?.allTrackedAllowlistRules
        )
        XCTAssertEqual(baseBytes, 4096 + 128)
        XCTAssertEqual(dflashBytes, 4096 + 128 + 1024)

        // Delete superset first, then base — without excludingIDs the superset
        // would preserve the shared base weights.
        let result = await ModelDownloadCenter.shared.deleteModelsBatch(
            [dflash, base],
            catalog: [base, dflash],
            cleanupOrphans: false,
            syncGlobalState: false
        )

        XCTAssertEqual(result.deletedCount, 2)
        XCTAssertTrue(result.failures.isEmpty)
        // Freed space counts hidden entries too (the `.repoID` bookkeeping file,
        // and on device the engine's hidden `.metal4-packed` cache).
        XCTAssertEqual(result.freedBytes, 4096 + 128 + 1024 + Int64("tests/shared-base".utf8.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedDir.appendingPathComponent("base.gguf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedDir.appendingPathComponent("LICENSE").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedDir.appendingPathComponent("DFlash2/draft.gguf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedDir.path))
        XCTAssertFalse(base.isReady)
        XCTAssertFalse(dflash.isReady)
    }

    func testBatchDeletionPreservesSharedFilesForKeptSibling() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sharedDir = root.appendingPathComponent("SharedModelKeepBase", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (base, dflash) = try makeSharedBaseAndDFlashPair(in: sharedDir)

        // Without excluding base, sharedPaths preserves base's files.
        let preserved = DownloadableModel.sharedPathsToPreserve(
            for: dflash,
            among: [base, dflash],
            excludingIDs: [dflash.id]
        )
        XCTAssertEqual(preserved, Set(["base.gguf", "LICENSE"]))

        // With both IDs excluded, no shared paths are preserved.
        let nonePreserved = DownloadableModel.sharedPathsToPreserve(
            for: dflash,
            among: [base, dflash],
            excludingIDs: [dflash.id, base.id]
        )
        XCTAssertTrue(nonePreserved.isEmpty)

        // Deleting only DFlash2 removes the drafter and preserves base weights.
        let result = await ModelDownloadCenter.shared.deleteModelsBatch(
            [dflash],
            catalog: [base, dflash],
            cleanupOrphans: false,
            syncGlobalState: false
        )

        XCTAssertEqual(result.deletedCount, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.freedBytes, 1024)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedDir.appendingPathComponent("base.gguf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedDir.appendingPathComponent("LICENSE").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedDir.appendingPathComponent("DFlash2/draft.gguf").path))
        XCTAssertTrue(base.isReady)
        XCTAssertFalse(dflash.isReady)
    }

    func testCDNExpiryRetryCapTerminatesPersistentExpiryAndResetsOnOffsetAdvance() {
        var count = 0
        let limit = BackgroundDownloadCoordinator.maxCDNExpiryRetriesPerOffset
        XCTAssertEqual(limit, 8)

        for expected in 1...limit {
            XCTAssertTrue(BackgroundDownloadCoordinator.recordCDNExpiryRetry(count: &count))
            XCTAssertEqual(count, expected)
        }
        // Exceeding the cap terminates retries cleanly instead of looping forever.
        XCTAssertFalse(BackgroundDownloadCoordinator.recordCDNExpiryRetry(count: &count))
        XCTAssertEqual(count, limit + 1)

        // Advancing offset resets the budget for the next chunk.
        count = 0
        XCTAssertTrue(BackgroundDownloadCoordinator.recordCDNExpiryRetry(count: &count))
        XCTAssertEqual(count, 1)

        let exhaustedError = NSError(
            domain: "HFDownload",
            code: BackgroundDownloadCoordinator.cdnExpiryExhaustedCode
        )
        XCTAssertFalse(HFModelDownloadManager.isRetryable(exhaustedError))
    }

    func testStaleResumeDataBytesIncludesTempFileAndGenerationGuardRejectsLateWrite() throws {
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/tests/model-\(UUID().uuidString)/resolve/main/weights.gguf"))
        let tempName = "CFNetworkDownload_\(UUID().uuidString).tmp"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(tempName)
        let lateTempName = "CFNetworkDownload_\(UUID().uuidString).tmp"
        let lateTempURL = FileManager.default.temporaryDirectory.appendingPathComponent(lateTempName)
        defer {
            BackgroundDownloadCoordinator.clearResumeData(for: url)
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: lateTempURL)
        }

        try Data(repeating: 0x55, count: 2048).write(to: tempURL)
        let freshPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "NSURLSessionDownloadURL": "https://cdn-lfs.hf.co/blob?Expires=\(Int(Date().timeIntervalSince1970 + 3600))",
                "NSURLSessionResumeInfoTempFileName": tempName,
            ],
            format: .binary,
            options: 0
        )

        let tokenBeforeClear = BackgroundDownloadCoordinator.resumeGenerationToken(for: url)
        BackgroundDownloadCoordinator.storeResumeData(freshPlist, for: url, expectedToken: tokenBeforeClear)

        let reportedBytes = BackgroundDownloadCoordinator.staleResumeDataBytes()
        XCTAssertGreaterThanOrEqual(reportedBytes, Int64(2048 + freshPlist.count))

        // Clearing invalidates the generation token and deletes both sidecar & temp file.
        BackgroundDownloadCoordinator.clearResumeData(for: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path))

        // A late cancel(byProducingResumeData:) callback using the pre-clear token
        // must not resurrect resume data and must clean up its orphaned temp file.
        try Data(repeating: 0x66, count: 1024).write(to: lateTempURL)
        let latePlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "NSURLSessionDownloadURL": "https://cdn-lfs.hf.co/blob?Expires=\(Int(Date().timeIntervalSince1970 + 3600))",
                "NSURLSessionResumeInfoTempFileName": lateTempName,
            ],
            format: .binary,
            options: 0
        )
        BackgroundDownloadCoordinator.storeResumeData(latePlist, for: url, expectedToken: tokenBeforeClear)
        XCTAssertNil(BackgroundDownloadCoordinator.consumeResumeData(for: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lateTempURL.path))
    }
}
