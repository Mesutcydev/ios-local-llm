import XCTest
@testable import IOSLocalLLM

@MainActor
final class WipeKeychainTests: XCTestCase {

    func test_wipeAll_clearsWebAPIKeys() async {
        KeychainStore.set("test-brave", account: "brave.apiKey")
        KeychainStore.set("test-tavily", account: "tavily.apiKey")
        XCTAssertTrue(KeychainStore.has(account: "brave.apiKey"))
        XCTAssertTrue(KeychainStore.has(account: "tavily.apiKey"))

        let receipt = await WipeAllDataService.wipeAll()

        XCTAssertFalse(KeychainStore.has(account: "brave.apiKey"))
        XCTAssertFalse(KeychainStore.has(account: "tavily.apiKey"))
        XCTAssertGreaterThanOrEqual(receipt.keychainItemsCleared, 2)
    }

    func test_wipeAll_doesNotRestoreUserContentFromLiveStores() async {
        MemoryStore.shared.add("private memory fixture")
        SnippetStore.shared.add(title: "private snippet fixture", body: "fixture prompt")
        AppSettings.shared.iCloudSyncEnabled = true
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let gguf = docs.appendingPathComponent("GGUFModels/wipe-fixture")
        try? FileManager.default.createDirectory(at: gguf, withIntermediateDirectories: true)

        let receipt = await WipeAllDataService.wipeAll()
        ConversationStore.shared.flush()

        XCTAssertGreaterThan(receipt.memoriesDeleted, 0)
        XCTAssertGreaterThan(receipt.snippetsDeleted, 0)
        XCTAssertTrue(MemoryStore.shared.facts.isEmpty)
        XCTAssertTrue(SnippetStore.shared.snippets.isEmpty)
        XCTAssertTrue(WebActivityLogger.shared.entries.isEmpty)
        XCTAssertNil(UserDefaults.standard.data(forKey: "memoryFacts.v1"))
        XCTAssertNil(UserDefaults.standard.data(forKey: "promptSnippets.v1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gguf.path))
        XCTAssertFalse(AppSettings.shared.iCloudSyncEnabled)
    }

    func test_wipeAll_clearsHFToken() async {
        _ = HFTokenStore.shared.save("hf_test_token_12345678")
        XCTAssertTrue(HFTokenStore.shared.hasToken)

        let receipt = await WipeAllDataService.wipeAll()

        XCTAssertFalse(HFTokenStore.shared.hasToken)
        XCTAssertGreaterThanOrEqual(receipt.keychainItemsCleared, 1)
        XCTAssertFalse(HFTokenStore.shared.clear(), "Clearing an already-absent HF token must not report an item deleted")
    }

    func test_wipeAll_purgesTemporaryFilesPreservesTombstonesAndClearsInMemoryStores() async throws {
        let fm = FileManager.default
        let mdExport = fm.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString).md")
        let cafAudio = fm.temporaryDirectory.appendingPathComponent("tts-\(UUID().uuidString).caf")
        try Data("# Private Transcript".utf8).write(to: mdExport)
        try Data([0x01, 0x02, 0x03]).write(to: cafAudio)

        AppSettings.shared.iCloudSyncEnabled = false
        let conv = ConversationStore.shared.create(title: "Wiped Local Chat")
        let priorTombstone = UUID()
        CloudSyncTombstones.mark(priorTombstone)
        defer {
            CloudSyncTombstones.clear(conv.id.uuidString)
            CloudSyncTombstones.clear(priorTombstone.uuidString)
        }

        ModelUsageTracker.shared.recordGeneration(modelID: "test/model", tokens: 42, tokensPerSecond: 15)
        LoRAAdapterStore.shared.add(LoRAAdapter(id: "lora-1", name: "Test", baseModelID: "test/model"))
        AssistantModelSettingsStore.shared.save(.standard, for: "test/model", supportsThinking: false)
        KeychainStore.set("local-bearer-fixture", account: "localAPI.bearerKey")
        UserDefaults(suiteName: AppBridge.appGroupID)?.set("fr", forKey: "uiLanguage")

        var receivedWipeNotification = false
        let token = NotificationCenter.default.addObserver(
            forName: .appDidWipeAllData,
            object: nil,
            queue: .main
        ) { _ in
            receivedWipeNotification = true
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let receipt = await WipeAllDataService.wipeAll()

        XCTAssertFalse(fm.fileExists(atPath: mdExport.path))
        XCTAssertFalse(fm.fileExists(atPath: cafAudio.path))
        XCTAssertFalse(KeychainStore.has(account: "localAPI.bearerKey"))
        XCTAssertGreaterThanOrEqual(receipt.keychainItemsCleared, 1)
        XCTAssertTrue(ModelUsageTracker.shared.stats.isEmpty)
        XCTAssertTrue(LoRAAdapterStore.shared.adapters.isEmpty)
        XCTAssertTrue(AssistantModelSettingsStore.shared.overrides.isEmpty)
        XCTAssertNil(UserDefaults(suiteName: AppBridge.appGroupID)?.string(forKey: "uiLanguage"))
        XCTAssertTrue(receivedWipeNotification)
        // When iCloud is unavailable in tests, tombstones for wiped conversations +
        // prior tombstones remain recorded even though iCloudSyncEnabled was false.
        if !(await CloudSyncService.shared.iCloudAvailable()) {
            XCTAssertNotNil(CloudSyncTombstones.deletionDate(conv.id.uuidString))
            XCTAssertNotNil(CloudSyncTombstones.deletionDate(priorTombstone.uuidString))
        }
    }
}
