import Foundation
import CoreSpotlight

extension Notification.Name {
    /// Posted on the main actor after `WipeAllDataService.wipeAll()` finishes
    /// clearing on-device state so mounted views (e.g. VM previews) can reset.
    static let appDidWipeAllData = Notification.Name("com.codelens.appDidWipeAllData")
}

// MARK: - WipeAllDataService
// Single button: clear every piece of user data the app has stored locally.
// Used for testing AND for privacy-conscious users who want to start over
// before, say, lending their device. Does NOT touch system caches owned by
// other components (e.g., MLX's HF hub cache lives in ~/Library/Caches and
// we wipe it too).
//
// Returns a Receipt of what was wiped so the UI can show a confirmation.

@MainActor
enum WipeAllDataService {

    struct Receipt {
        var modelsDeleted: Int = 0
        var bytesFreed: Int64 = 0
        var conversationsDeleted: Int = 0
        var snippetsDeleted: Int = 0
        var memoriesDeleted: Int = 0
        var settingsCleared: Bool = false
        var keychainItemsCleared: Int = 0
        var failures: [String] = []
    }

    static func wipeAll() async -> Receipt {
        var r = Receipt()
        guard ImageGenerationParentalControls.shared.canGenerate else {
            r.failures = ["Enter the parental PIN in Settings before resetting app data."]
            return r
        }
        KnowledgeBaseService.shared.cancelImports()
        await CoreAIDownloadCenter.shared.cancelAndDrainForWipe()
        defer { CoreAIDownloadCenter.shared.finishWipe() }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        func remove(_ url: URL) {
            guard fm.fileExists(atPath: url.path) else { return }
            do { try fm.removeItem(at: url) }
            catch { r.failures.append("Some local files could not be deleted. Close active tasks and retry the reset.") }
        }

        // Stop consumers before removing their data. Disabling iCloud first
        // and cancelling any active sync task ensures an in-flight push cannot
        // merge old history locally or re-upload after remote deletion.
        let hadCloudSync = AppSettings.shared.iCloudSyncEnabled
        let knownCloudIDs = Array(
            Set(ConversationStore.shared.conversations.map(\.id))
                .union(CloudSyncTombstones.markedIDs)
        )
        AppSettings.shared.iCloudSyncEnabled = false
        await CloudSyncService.shared.cancelAndWaitForWipe()

        // iCloud keeps its own copy of every synced conversation. Attempt to
        // delete remote copies whenever iCloud is reachable (even if sync was
        // previously toggled off). Otherwise preserve deletion markers for all
        // wiped conversations + prior tombstones regardless of `hadCloudSync`
        // so re-enabling sync later removes them instead of resurrecting them.
        var cloudMarkers: [UUID] = []
        if await CloudSyncService.shared.iCloudAvailable() {
            do {
                try await CloudSyncService.shared.deleteAllRemoteConversations()
            } catch {
                cloudMarkers = knownCloudIDs
                r.failures.append("iCloud copies of your conversations could not be deleted now. They are removed the next time iCloud sync runs.")
            }
        } else {
            cloudMarkers = knownCloudIDs
            if hadCloudSync {
                r.failures.append("iCloud copies of your conversations could not be deleted now. They are removed the next time iCloud sync runs.")
            }
        }
        AppSettings.shared.localAPIEnabled = false
        await LocalAPIManager.shared.stop()
        await BridgeManager.shared.stop()
        await WebToolService.shared.cancelAndWait()
        VoiceConversationService.shared.stop()
        for model in ModelDownloadCenter.shared.models { model.cancel() }
        for model in ModelDownloadCenter.shared.models {
            await model.downloader?.waitForCleanup()
        }
        await BackgroundDownloadCoordinator.shared.cancelAllForWipe()
        defer { BackgroundDownloadCoordinator.shared.finishWipe() }
        BenchmarkService.shared.cancel()
        ImageGenerationService.shared.clearForWipe()
        LensInferenceLoop.shared.suspendNewRequests()
        await CodingAssistantService.shared.cancelAndDrainInference()
        // Measure MCP disk usage BEFORE clearAllForWipe() removes servers.json/activity.json,
        // and drain local inference first so an active sampling reply cannot log after wipe.
        let appSupportBeforeWipe = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        r.bytesFreed += dirSize(at: appSupportBeforeWipe.appendingPathComponent("MCP", isDirectory: true))
        let mcpCredentialsCleared = await MCPManager.shared.clearAllForWipe()
        await CodingAssistantService.shared.unloadAndWaitForCleanup()
        await LensInferenceLoop.shared.unloadAndWaitForCleanup()
        await FastVLMService.shared.unloadAndWaitForCleanup()
        await LlamaCppVLMService.shared.unloadAndWaitForCleanup()
        VoiceService.shared.unloadAll()
        WhisperRuntime.shared.unload()
        let coreAIStore = CoreAIModelStore.shared
        r.bytesFreed += dirSize(at: coreAIStore.modelDirectory)
        r.modelsDeleted += coreAIStore.installations.count
        do { try coreAIStore.removeAllModels() }
        catch { r.failures.append("Core AI packs could not be deleted.") }

        // 1. Downloaded models
        for sub in ["HFModels", "FastVLMModels", "LLMModels", "VoiceModels", "GGUFModels", "WhisperModels"] {
            let url = docs.appendingPathComponent(sub, isDirectory: true)
            r.bytesFreed += dirSize(at: url)
            if fm.fileExists(atPath: url.path) {
                let count = (try? fm.contentsOfDirectory(atPath: url.path).count) ?? 0
                r.modelsDeleted += count
                remove(url)
            }
        }

        // Lens debug frames ("save last model input" in Settings) land in the
        // Documents root, which the Files app shows.
        for name in (try? fm.contentsOfDirectory(atPath: docs.path)) ?? []
        where name.hasPrefix("lens-model-input-") && name.hasSuffix(".png") {
            remove(docs.appendingPathComponent(name))
        }

        // 2. MLX HubApi cache. swift-transformers' HubApi defaults its
        // downloadBase to Documents/huggingface — NOT Caches/huggingface
        // as an earlier comment in this file claimed. The previous version
        // of this code wiped the wrong path entirely, leaving the actual
        // MLX downloads behind. Now we wipe both for belt-and-suspenders
        // (some HubApi setups in older swift-transformers releases did use
        // Caches/, so a real install in the wild could have leftover files
        // in either place).
        let hubRoots = [
            docs.appendingPathComponent("huggingface", isDirectory: true),
            caches.appendingPathComponent("huggingface", isDirectory: true),
        ]
        for root in hubRoots where fm.fileExists(atPath: root.path) {
            r.bytesFreed += dirSize(at: root)
            remove(root)
        }

        // 2b. Purge temporary directory (exported .md/.json transcripts, temp
        //     .caf speech audio, staged CloudKit assets, etc.) without removing
        //     the system-owned tmp/ directory itself.
        if let tmpItems = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: nil
        ) {
            for item in tmpItems where !item.lastPathComponent.hasPrefix(".com.apple.") {
                r.bytesFreed += itemSize(at: item)
                do {
                    try fm.removeItem(at: item)
                } catch {
                    if fm.fileExists(atPath: item.path) {
                        Diagnostics.shared.warning(
                            "temporary item could not be removed during wipe",
                            category: "wipe"
                        )
                    }
                }
            }
        }

        // 3. Conversations (current location in Application Support + legacy Documents copy)
        let appSupportRoot = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let convLocations = [
            appSupportRoot.appendingPathComponent("Conversations/conversations.json"),
            docs.appendingPathComponent("conversations.json")
        ]
        for conv in convLocations where fm.fileExists(atPath: conv.path) {
            if let data = try? Data(contentsOf: conv),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                r.conversationsDeleted += arr.count
            }
            remove(conv)
        }
        let convDir = appSupportRoot.appendingPathComponent("Conversations", isDirectory: true)
        if fm.fileExists(atPath: convDir.path) {
            r.bytesFreed += dirSize(at: convDir)
            remove(convDir)
        }
        // Clear the in-memory store too (and cancel its pending debounced
        // save). Otherwise a later flush() on scene-phase background would
        // rewrite conversations.json AND re-index the just-wiped chats back
        // into Spotlight from memory, silently undoing steps 3 and 6.
        ConversationStore.shared.clearAllForWipe()

        // 4. Clear live stores as well as their actual persistence keys.
        r.snippetsDeleted = SnippetStore.shared.snippets.count
        r.memoriesDeleted = MemoryStore.shared.facts.count
        SnippetStore.shared.clearAllForWipe()
        MemoryStore.shared.clearAllForWipe()
        PersonaStore.shared.clearAllForWipe()
        MacroStore.shared.clearAllForWipe()
        WebActivityLogger.shared.clear()
        WebToolService.shared.settings = WebToolSettings()
        WebToolService.shared.cancel()
        BenchmarkService.shared.clearHistory()
        MetricKitHandler.shared.clear()
        ModelArenaStore.shared.reset()
        ModelUsageTracker.shared.clearForWipe()
        ModelQualityEval.shared.clearForWipe()
        LoRAAdapterStore.shared.clearForWipe()
        AssistantModelSettingsStore.shared.clearForWipe()
        VoiceSettingsStore.shared.resetForWipe()
        URLCache.shared.removeAllCachedResponses()

        // 5. Remove this app's preferences (standard and shared App Group suite),
        // including prompts, selections, legal acknowledgements and legacy keys.
        // Do not modify other apps.
        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        UserDefaults(suiteName: AppBridge.appGroupID)?
            .removePersistentDomain(forName: AppBridge.appGroupID)
        r.settingsCleared = true
        cloudMarkers.forEach(CloudSyncTombstones.mark)

        // 6. CoreSpotlight index. Chats were indexed (title + first ~200 chars
        //    of the first message). Cancel pending indexing and drain the
        //    serial Spotlight queue before deleting so pre-wipe callbacks
        //    cannot re-index wiped conversations.
        do { try await SpotlightIndexer.cancelAndDeleteAll() }
        catch { r.failures.append("The search index could not be cleared. Retry the reset to remove searchable history.") }

        // 7. App Group staged share files (SharedImages / SharedText) the share
        //    extension wrote but the app may not have consumed — otherwise this
        //    user content survives a full wipe.
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: AppBridge.appGroupID) {
            for sub in ["SharedImages", "SharedText", SharedContentInbox.directoryName] {
                let url = group.appendingPathComponent(sub, isDirectory: true)
                r.bytesFreed += dirSize(at: url)
                remove(url)
            }
        }

        // 8. Application Support stores: installed-model registry, recovery
        //    breadcrumbs, diagnostics + crash artifacts, RAG queue, and the
        //    Knowledge Base index. Deleting the files alone is not enough —
        //    the in-memory singletons would rewrite them, and the registry
        //    used to re-list wiped models on the refresh below.
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for sub in ["Registry", "Recovery", "LocalAI", "KnowledgeBase", "WebActivity", "MCP"] {
            r.bytesFreed += dirSize(at: appSupport.appendingPathComponent(sub, isDirectory: true))
            remove(appSupport.appendingPathComponent(sub, isDirectory: true))
        }
        // Diagnostics: remove logs + crash artifacts but NOT `running.marker`,
        // which CrashReporter uses to detect an unclean exit for the rest of
        // this session. Deleting the whole directory would silently disable
        // crash/jetsam detection until the next launch.
        let diagnosticsDir = appSupport.appendingPathComponent("Diagnostics", isDirectory: true)
        if let contents = try? fm.contentsOfDirectory(
            at: diagnosticsDir, includingPropertiesForKeys: nil
        ) {
            for item in contents where item.lastPathComponent != "running.marker" {
                r.bytesFreed += dirSize(at: item)
                remove(item)
            }
        }
        InstalledModelRegistry.shared.removeAll()
        RecoveryManager.shared.reset()
        Diagnostics.shared.clear()
        CrashReporter.shared.clearCrashArtifacts()
        KnowledgeBaseService.shared.wipeFromDisk()

        // 9. Keychain credentials — HF token, web search API keys, Local API
        //    bearer key, Mac Bridge bearer tokens. These survive a file-only
        //    wipe unless cleared here.
        if HFTokenStore.shared.clear() { r.keychainItemsCleared += 1 }
        let webKeysBefore = ["brave.apiKey", "tavily.apiKey", "exa.apiKey", "localAPI.bearerKey"]
            .filter { KeychainStore.has(account: $0) }.count
        KeychainStore.deleteAll()
        LocalAPIManager.shared.clearCachedCredentialsForWipe()
        r.keychainItemsCleared += webKeysBefore
        let bridgeClients = BridgePairingStore.shared.clients().count
        BridgePairingStore.shared.deleteAll()
        BridgeManager.shared.refreshPairedClients()
        BridgeIdentity.shared.resetIdentity()
        r.keychainItemsCleared += bridgeClients + 1 + mcpCredentialsCleared

        // Refresh in-memory caches that mirror disk state
        ToolBridge.shared.lastImage = nil
        ToolBridge.shared.pendingWebSearchURL = nil
        ToolBridge.shared.pendingFileReadPrompt = nil
        AppBridge.shared.pendingSharedImage = nil
        AppBridge.shared.pendingSharedText = nil
        AppBridge.shared.pendingCode = nil
        ModelDownloadCenter.shared.removeAllNonCuratedModels()
        ModelDownloadCenter.shared.refreshAllStates()
        NotificationCenter.default.post(name: .appDidWipeAllData, object: nil)

        return r
    }

    /// Allocated size of a directory in bytes, or 0 on failure. Hidden entries
    /// count too: the Metal 4 engine's `.metal4-packed` cache is hidden and is
    /// removed with its model folder, so skipping it under-reports freed space.
    private static func dirSize(at url: URL) -> Int64 {
        (try? FileManager.default.allocatedSizeOfDirectoryIncludingHidden(at: url)) ?? 0
    }

    /// Allocated size of a file or directory in bytes, or 0 on failure.
    private static func itemSize(at url: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if isDir.boolValue {
            return dirSize(at: url)
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}
