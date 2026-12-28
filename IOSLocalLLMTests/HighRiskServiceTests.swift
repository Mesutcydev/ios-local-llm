import XCTest
@testable import IOSLocalLLM

// Focused regression coverage for the three services with the largest
// persistence, download, and inference blast radius.

final class ModelDownloadCenterServiceTests: XCTestCase {
    @MainActor
    func testDownloadableVisionModelAppearsInAssistantAndVisionCategories() {
        let model = DownloadableModel(
            id: "test-vlm",
            displayName: "Test VLM",
            subtitle: "Qwen/Test-VL",
            sizeLabel: "1 GB",
            category: .assistant,
            repoID: "Qwen/Test-VL",
            capabilities: [.vision]
        )

        XCTAssertEqual(model.sourceRepoID, "Qwen/Test-VL")
        XCTAssertEqual(model.vendor, .qwen)
        XCTAssertTrue(model.supportsCategory(.assistant))
        XCTAssertTrue(model.supportsCategory(.vlm))
        XCTAssertFalse(model.supportsCategory(.voice))
    }

    @MainActor
    func testModelWithoutDownloaderHasSafeIdleState() {
        let model = DownloadableModel(
            id: "metadata-only",
            displayName: "Metadata Only",
            subtitle: "example/model",
            sizeLabel: "Unknown",
            category: .assistant
        )

        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(model.progress, 0)
        XCTAssertFalse(model.isReady)
    }

    // MARK: Deleting a model that is in use

    @MainActor
    func testDeletingTheChatModelResetsItEverywhere() async throws {
        let model = try makeModelOnDisk()
        try await withRestoredSelections {
            // The default is another model; only the open chat uses this one.
            AppSettings.shared.assistantModelID = Self.otherDefault.id
            AppSettings.shared.voiceConversationModelID = "custom:\(model.id)"
            await CodingAssistantService.shared.adoptSelectionWithoutLoading(Self.chatModel(model.id))

            await ModelDownloadCenter.shared.handleDeletion(of: model).value

            XCTAssertFalse(FileManager.default.fileExists(atPath: self.directory(of: model).path))
            XCTAssertEqual(CodingAssistantService.shared.activeSelectionID, Self.otherDefault.id)
            XCTAssertEqual(AppSettings.shared.assistantModelID, Self.otherDefault.id)
            XCTAssertEqual(AppSettings.shared.voiceConversationModelID, "")
        }
    }

    @MainActor
    func testDeletingAnUnusedModelLeavesTheSelectionsAlone() async throws {
        let model = try makeModelOnDisk()
        try await withRestoredSelections {
            AppSettings.shared.assistantModelID = Self.otherDefault.id
            AppSettings.shared.voiceConversationModelID = "custom:example/voice"
            await CodingAssistantService.shared.adoptSelectionWithoutLoading(Self.chatModel("example/chat"))

            await ModelDownloadCenter.shared.handleDeletion(of: model).value

            XCTAssertEqual(CodingAssistantService.shared.activeSelectionID, "custom:example/chat")
            XCTAssertEqual(AppSettings.shared.assistantModelID, Self.otherDefault.id)
            XCTAssertEqual(AppSettings.shared.voiceConversationModelID, "custom:example/voice")
        }
    }

    @MainActor
    func testFailedDeleteKeepsTheSelections() async throws {
        for batch in [false, true] {
            let model = try makeModelOnDisk(removable: false)
            let selection = "custom:\(model.id)"
            try await withRestoredSelections {
                AppSettings.shared.assistantModelID = selection
                AppSettings.shared.hasPickedAssistantModel = true
                AppSettings.shared.voiceConversationModelID = selection
                await CodingAssistantService.shared.adoptSelectionWithoutLoading(Self.chatModel(model.id))

                if batch {
                    let result = await ModelDownloadCenter.shared.deleteModelsBatch([model])
                    XCTAssertEqual(result.failures, [model.displayName])
                } else {
                    await ModelDownloadCenter.shared.handleDeletion(of: model).value
                }

                XCTAssertTrue(FileManager.default.fileExists(atPath: self.directory(of: model).path), "batch \(batch)")
                XCTAssertEqual(AppSettings.shared.assistantModelID, selection, "batch \(batch)")
                XCTAssertTrue(AppSettings.shared.hasPickedAssistantModel, "batch \(batch)")
                XCTAssertEqual(AppSettings.shared.voiceConversationModelID, selection, "batch \(batch)")
                XCTAssertEqual(CodingAssistantService.shared.activeSelectionID, selection, "batch \(batch)")
            }
        }
    }

    private static let otherDefault = AssistantModelCatalog.presets[1]

    private static func chatModel(_ repoID: String) -> AssistantModel {
        AssistantModel(
            id: "custom:\(repoID)", repoID: repoID, displayName: "Test", subtitle: "",
            approxRAMBytes: 1, tags: [], contextWindowTokens: 4096
        )
    }

    @MainActor
    private func directory(of model: DownloadableModel) -> URL {
        model.downloader!.destination
    }

    /// A model folder in its own temporary parent. With `removable` false the
    /// parent is read-only, so deleting the folder fails.
    @MainActor
    private func makeModelOnDisk(removable: Bool = true) throws -> DownloadableModel {
        let fm = FileManager.default
        let repoID = "example/delete-\(UUID().uuidString)"
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = parent.appendingPathComponent("model")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: destination.appendingPathComponent("model.safetensors"))
        if !removable { try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path) }
        addTeardownBlock {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
            try? fm.removeItem(at: parent)
        }
        return DownloadableModel(
            id: repoID, displayName: "Delete Test", subtitle: repoID, sizeLabel: "1 GB",
            category: .assistant,
            downloader: HFModelDownloadManager(repoID: repoID, destination: destination)
        )
    }

    @MainActor
    private func withRestoredSelections(_ body: @MainActor () async throws -> Void) async throws {
        let settings = AppSettings.shared
        let saved = (settings.assistantModelID, settings.hasPickedAssistantModel, settings.voiceConversationModelID)
        let active = CodingAssistantService.shared.activeModel
        defer {
            (settings.assistantModelID, settings.hasPickedAssistantModel, settings.voiceConversationModelID) = saved
        }
        try await body()
        await CodingAssistantService.shared.adoptSelectionWithoutLoading(active)
    }
}

/// Stop has to reach a reply that is still waiting for its model, and nobody
/// else's. The models here are refused before anything is downloaded.
final class WaitingReplyTests: XCTestCase {
    @MainActor
    func testStopDropsTheCallersWaitingReply() async {
        let owner = UUID()
        let result = await reply(owner: owner) { $0.stopGeneration(owner: owner) }
        XCTAssertNil(result.error, "A stopped reply is a cancellation, not a failure.")
        XCTAssertEqual(result.state, .unloaded, "Nothing should load for a reply nobody wants.")
    }

    @MainActor
    func testStopLeavesOtherWaitingRepliesAlone() async {
        let someoneElse = await reply(owner: UUID()) { $0.stopGeneration(owner: UUID()) }
        XCTAssertNotNil(someoneElse.error, "The reply should have gone on to load its model.")

        let internalStop = await reply(owner: UUID()) { $0.stopGeneration() }
        XCTAssertNotNil(internalStop.error, "A stop by the app itself must not drop a waiting reply.")

        let unowned = await reply(owner: nil) { $0.stopGeneration(owner: UUID()) }
        XCTAssertNotNil(unowned.error)
    }

    /// Loads a real GGUF and queues a second reply behind a running one.
    /// Skipped unless `GGUF_PREWARM_TEST_MODEL` names a local GGUF.
    @MainActor
    func testStopWithARealModelKeepsOnlyTheOtherCallersReply() async throws {
        let path = ProcessInfo.processInfo.environment["GGUF_PREWARM_TEST_MODEL"] ?? ""
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Set GGUF_PREWARM_TEST_MODEL to a local GGUF to run this test.")
        }
        let fm = FileManager.default
        let folder = "waiting-reply-test-\(UUID().uuidString)"
        let directory = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LLMModels").appendingPathComponent(folder)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        try fm.copyItem(atPath: path, toPath: directory.appendingPathComponent("model.gguf").path)

        let assistant = CodingAssistantService.shared
        let original = assistant.activeModel
        await assistant.adoptSelectionWithoutLoading(AssistantModel(
            id: "custom:test/\(folder)", repoID: "test/\(folder)", displayName: "Test", subtitle: "",
            approxRAMBytes: 1, tags: [], contextWindowTokens: 2048, runtime: .llamaCpp
        ))

        for sameOwner in [true, false] {
            let owner = UUID()
            let running = expectation(description: "first reply is writing")
            running.assertForOverFulfill = false
            let firstDone = expectation(description: "first reply ended")
            let secondDone = expectation(description: "second reply ended")
            let secondText = TextBox()
            assistant.generate(
                messages: [ChatMessage(role: .user, content: "Count from one to five hundred in words.")],
                owner: owner, maxTokensOverride: 400,
                onToken: { _ in running.fulfill() },
                onComplete: { _ in firstDone.fulfill() }
            )
            await fulfillment(of: [running], timeout: 120)
            assistant.generate(
                messages: [ChatMessage(role: .user, content: "Say hello.")],
                owner: sameOwner ? owner : UUID(), maxTokensOverride: 8,
                onToken: { secondText.append($0) },
                onComplete: { _ in secondDone.fulfill() }
            )
            assistant.stopGeneration(owner: owner)
            await fulfillment(of: [firstDone, secondDone], timeout: 120)
            XCTAssertEqual(secondText.value.isEmpty, sameOwner, "same owner: \(sameOwner)")
            XCTAssertEqual(assistant.state, .ready)
        }
        await assistant.adoptSelectionWithoutLoading(original)
    }

    private final class TextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ piece: String) { lock.withLock { text += piece } }
        var value: String { lock.withLock { text } }
    }

    /// Asks for a reply from a model that isn't loaded, runs `stop` while it
    /// waits, and returns how the reply and the model ended up.
    @MainActor
    private func reply(
        owner: UUID?,
        stop: (CodingAssistantService) -> Void
    ) async -> (error: String?, state: CodingAssistantService.ServiceState) {
        let assistant = CodingAssistantService.shared
        let original = assistant.activeModel
        await assistant.adoptSelectionWithoutLoading(AssistantModel(
            id: "waiting-reply-test", repoID: "test/waiting-reply", displayName: "Test", subtitle: "",
            approxRAMBytes: 1, tags: [], contextWindowTokens: 4096,
            platformCompatibility: .macOnly, runtime: .llamaCpp
        ))
        let done = expectation(description: "reply ended")
        let error = TextBox()
        assistant.generate(
            messages: [ChatMessage(role: .user, content: "Hello")],
            owner: owner,
            onToken: { _ in XCTFail("The model can't write anything.") },
            onComplete: { _ in done.fulfill() },
            onError: { error.append($0) }
        )
        stop(assistant)
        await fulfillment(of: [done], timeout: 30)
        let state = assistant.state
        await assistant.adoptSelectionWithoutLoading(original)
        return (error.value.isEmpty ? nil : error.value, state)
    }
}

final class CodingAssistantServicePolicyTests: XCTestCase {
    func testGGUFAdmissionRefusesZeroAndInsufficientHeadroomInBothModes() {
        for paging in [false, true] {
            let policy = GGUFLoadPolicy.resolve(fileBytes: 2_000_000_000, pagingEnabled: paging, metalBudget: 0)
            XCTAssertFalse(policy.admits(availableBytes: 0))
            XCTAssertFalse(policy.admits(availableBytes: -1))
            XCTAssertFalse(policy.admits(availableBytes: policy.minimumAvailableBytes - 1))
            XCTAssertTrue(policy.admits(availableBytes: policy.minimumAvailableBytes))
        }
    }

    func testStorageBackedGGUFPolicyDisablesGPULayersAndBoundsHeadroom() {
        let policy = GGUFLoadPolicy.resolve(
            fileBytes: 8 * 1_024 * 1_024 * 1_024,
            pagingEnabled: true,
            metalBudget: 0
        )

        XCTAssertTrue(policy.storageBacked)
        XCTAssertEqual(policy.gpuLayers, 0)
        XCTAssertEqual(
            policy.minimumAvailableBytes,
            GGUFLoadPolicy.storageBackedHeadroom
        )
    }

    func testNormalLargeGGUFPolicyKeepsAcceleratedLayerBudget() {
        let policy = GGUFLoadPolicy.resolve(
            fileBytes: 4 * 1_024 * 1_024 * 1_024,
            pagingEnabled: false,
            metalBudget: 0
        )

        XCTAssertFalse(policy.storageBacked)
        #if targetEnvironment(macCatalyst)
        XCTAssertEqual(policy.gpuLayers, 999)
        #else
        XCTAssertEqual(policy.gpuLayers, 12)
        #endif
        XCTAssertGreaterThan(policy.minimumAvailableBytes, 4_000_000_000)
    }

    func testDisabledLowMemoryPolicyDoesNotOverrideAllocatorLimits() {
        let policy = MLXLowMemoryPolicy.resolve(
            enabled: false,
            physicalMemoryBytes: 8_000_000_000,
            processCeilingBytes: 6_000_000_000
        )

        XCTAssertNil(policy.memoryLimitBytes)
        XCTAssertNil(policy.cacheLimitBytes)
    }
}

final class CloudSyncServiceTests: XCTestCase {
    func testPartialPushErrorReportsFailedAndTotalCounts() {
        let error = CloudSyncError.partialPush(failed: 2, total: 5)
        XCTAssertEqual(
            error.errorDescription,
            "iCloud sync incomplete — 2 of 5 conversations failed to upload."
        )
    }

    func testDeletionTombstoneRoundTrip() throws {
        let id = UUID()
        CloudSyncTombstones.clear(id.uuidString)
        defer { CloudSyncTombstones.clear(id.uuidString) }

        CloudSyncTombstones.mark(id)
        let deletionDate = try XCTUnwrap(
            CloudSyncTombstones.deletionDate(id.uuidString)
        )

        XCTAssertLessThan(abs(deletionDate.timeIntervalSinceNow), 2)
        CloudSyncTombstones.clear(id.uuidString)
        XCTAssertNil(CloudSyncTombstones.deletionDate(id.uuidString))
    }
}

@MainActor
final class DownloadLifecycleReleaseTests: XCTestCase {
    func testCancelThenRetryWaitsForOldRunAndPreservesReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("config.json")
        try Data("old".utf8).write(to: file)
        var first: CheckedContinuation<(Data, URLResponse), Error>?
        var calls = 0
        let manager = HFModelDownloadManager(repoID: "test/model", destination: root) { request in
            calls += 1
            if calls == 1 {
                return try await withCheckedThrowingContinuation { first = $0 }
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
            return (Data(#"[{"type":"file","path":"config.json","size":2}]"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        manager.start()
        manager.start()
        while first == nil { await Task.yield() }
        XCTAssertEqual(calls, 1)
        manager.cancel()
        manager.start()
        await Task.yield()
        XCTAssertEqual(calls, 1, "Retry must wait for the old operation")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        first!.resume(throwing: URLError(.cancelled))
        for _ in 0..<10_000 {
            if manager.state == .ready { break }
            await Task.yield()
        }
        XCTAssertEqual(manager.state, .ready)
        XCTAssertEqual(try Data(contentsOf: file), Data("{}".utf8))
        XCTAssertEqual(calls, 2)
    }

    func testSecondDeletionCannotReportSuccessBeforeTheFirstFinishes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var pending: CheckedContinuation<(Data, URLResponse), Error>?
        let manager = HFModelDownloadManager(repoID: "test/model", destination: root) { _ in
            try await withCheckedThrowingContinuation { pending = $0 }
        }
        manager.start()
        while pending == nil { await Task.yield() }
        let deletion = Task { try await manager.delete() }
        while manager.state.isActive { await Task.yield() }
        do {
            try await manager.delete()
            XCTFail("A duplicate caller must not unregister a model while deletion is pending")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        }
        pending!.resume(throwing: URLError(.cancelled))
        try await deletion.value
    }

    func testDeletingAllowlistedVariantPreservesSibling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sibling = root.appendingPathComponent("sibling.bin")
        let selected = root.appendingPathComponent("selected.bin")
        try Data([1]).write(to: sibling)
        try Data([2]).write(to: selected)
        let manager = HFModelDownloadManager(repoID: "test/model", destination: root,
                                            fileAllowlist: ["selected.bin"])
        try await manager.delete()
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
    }

    func testReadyDownloadDropsSupersededProjector() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["LFM3-Audio-2B-Q4_K_M.gguf", "mmproj-LFM3-Audio-2B-Q8_0.gguf", "mmproj-LFM3-Audio-2B-Q4_K_M.gguf"] {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        let manager = HFModelDownloadManager(repoID: "test/model", destination: root,
                                            fileAllowlist: ["LFM3-Audio-2B-Q4_K_M.gguf", "mmproj-LFM3-Audio-2B-Q4_K_M.gguf"])
        manager.checkIfReady()
        XCTAssertEqual(manager.state, .ready)
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        XCTAssertEqual(left, ["LFM3-Audio-2B-Q4_K_M.gguf", "mmproj-LFM3-Audio-2B-Q4_K_M.gguf"])
    }

    func testCancellationBeforeTaskRegistrationCancelsOnlyThatTask() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let first = session.downloadTask(with: URL(string: "https://example.com/a")!)
        let sibling = session.downloadTask(with: URL(string: "https://example.com/b")!)
        let cancellation = DownloadCancellation()
        cancellation.cancel()
        cancellation.install(first)
        XCTAssertTrue(first.state == .canceling || first.state == .completed)
        XCTAssertEqual(sibling.state, .suspended)
    }
}

@MainActor
final class CloudSyncReleaseTests: XCTestCase {
    func testAllPagesAreCollectedIncludingAnEmptyIntermediatePage() async throws {
        var cursors: [Int?] = []
        let result: [Int] = try await CloudSyncService.collectPages { (cursor: Int?) in
            cursors.append(cursor)
            switch cursor {
            case nil: return ([1, 2], 1)
            case 1: return ([], 2)
            default: return ([3], nil)
            }
        }
        XCTAssertEqual(result, [1, 2, 3])
        XCTAssertEqual(cursors.count, 3)
    }

    func testPageFailureDoesNotReturnPartialHistory() async {
        do {
            let _: [Int] = try await CloudSyncService.collectPages { (cursor: Int?) in
                if cursor == nil { return ([1], 1) }
                throw URLError(.networkConnectionLost)
            }
            XCTFail("Partial history must not be merged")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
    }

    func testConcurrentSyncAndOptOutDuringAvailability() async {
        var pending: CheckedContinuation<Bool, Never>?
        var enabled = true
        var syncCount = 0
        let service = CloudSyncService(availability: {
            await withCheckedContinuation { pending = $0 }
        }, synchronize: { syncCount += 1 }, isEnabled: { enabled })
        let first = Task { await service.syncNow() }
        while pending == nil { await Task.yield() }
        XCTAssertTrue(service.isSyncing)
        await service.syncNow()
        enabled = false
        pending!.resume(returning: true)
        await first.value
        XCTAssertEqual(syncCount, 0)
        XCTAssertNil(service.lastSyncAt)
        XCTAssertNil(service.lastError)
        XCTAssertFalse(service.isSyncing)
    }
}
