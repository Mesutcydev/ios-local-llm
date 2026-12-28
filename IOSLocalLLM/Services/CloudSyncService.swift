import Foundation
import CloudKit
import Combine

// MARK: - CloudSyncService
// Best-effort iCloud sync for conversation history using the user's private
// CloudKit database. Off by default — user opts in via Settings.
//
// Records:
//   • Type: "Conversation"
//   • Fields: id (string), title (string), createdAt (date), updatedAt (date),
//             jsonPayload (CKAsset, UTF-8 JSON), legacy jsonBlob (string read fallback)
//
// On sync: pull all records, merge by updatedAt (last-write-wins), then push
// local changes. Tiny payload so even slow connections finish quickly.

@MainActor
final class CloudSyncService: ObservableObject {

    static let shared = CloudSyncService()

    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var isSyncing = false
    @Published private(set) var lastError: String?

    private lazy var container = CKContainer(identifier: "iCloud.com.codelens")
    private var privateDB: CKDatabase { container.privateCloudDatabase }

    private let availability: (() async -> Bool)?
    private let synchronize: (() async throws -> Void)?
    private let isEnabled: () -> Bool
    private var syncTask: Task<Void, Never>?

    init(availability: (() async -> Bool)? = nil,
         synchronize: (() async throws -> Void)? = nil,
         isEnabled: @escaping () -> Bool = { AppSettings.shared.iCloudSyncEnabled }) {
        self.availability = availability
        self.synchronize = synchronize
        self.isEnabled = isEnabled
    }

    // MARK: - Availability

    /// True when the user is signed into iCloud AND has the app's container access.
    func iCloudAvailable() async -> Bool {
        let status = try? await container.accountStatus()
        return status == .available
    }

    // MARK: - Sync

    /// Full bidirectional sync. Safe to call repeatedly.
    func syncNow() async {
        guard !isSyncing, isEnabled() else { return }
        isSyncing = true
        lastError = nil

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isSyncing = false
                self.syncTask = nil
            }
            await self.performSync()
        }
        syncTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Cancels any active sync and waits for it to finish before a privacy wipe
    /// removes remote records so an in-flight `save` cannot resurrect deleted data.
    func cancelAndWaitForWipe() async {
        guard let task = syncTask else { return }
        task.cancel()
        await task.value
    }

    private func performSync() async {
        let available: Bool
        if let availability { available = await availability() }
        else { available = await iCloudAvailable() }
        guard isEnabled(), !Task.isCancelled else { return }
        guard available else {
            lastError = "iCloud not available — sign in via Settings."
            return
        }
        do {
            if let synchronize { try await synchronize() }
            else { try await pullThenPush() }
            try checkEnabled()
            lastSyncAt = .now
            ToastCenter.shared.success("iCloud sync complete")
        } catch is CancellationError {
            // Disabling sync is a user choice, not a service failure.
        } catch {
            lastError = error.localizedDescription
            ToastCenter.shared.error("iCloud sync failed", detail: error.localizedDescription)
        }
    }

    private func checkEnabled() throws {
        try Task.checkCancellation()
        guard isEnabled() else { throw CancellationError() }
    }

    /// Fetch all pages before applying any local merge or remote writes.
    static func collectPages<Item, Cursor>(
        fetch: (Cursor?) async throws -> ([Item], Cursor?)
    ) async throws -> [Item] {
        var cursor: Cursor?
        var items: [Item] = []
        repeat {
            try Task.checkCancellation()
            let page = try await fetch(cursor)
            items.append(contentsOf: page.0)
            cursor = page.1
        } while cursor != nil
        return items
    }

    /// Deletes every conversation this app stored in the user's private
    /// iCloud database. The full-data wipe calls it so that turning sync back
    /// on cannot bring wiped chats back.
    func deleteAllRemoteConversations() async throws {
        guard await iCloudAvailable() else { throw CKError(.notAuthenticated) }
        let query = CKQuery(recordType: "Conversation", predicate: NSPredicate(value: true))
        query.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
        var ids: [CKRecord.ID] = []
        var page: (matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?)
        do {
            page = try await privateDB.records(matching: query, desiredKeys: [], resultsLimit: 200)
        } catch let ckError as CKError where ckError.code == .unknownItem {
            // Record type has never been created in this private database.
            return
        }
        while true {
            ids += page.matchResults.map { $0.0 }
            guard let cursor = page.queryCursor else { break }
            page = try await privateDB.records(continuingMatchFrom: cursor, desiredKeys: [], resultsLimit: 200)
        }
        for start in stride(from: 0, to: ids.count, by: 200) {
            let batch = Array(ids[start..<min(start + 200, ids.count)])
            let result = try await privateDB.modifyRecords(saving: [], deleting: batch, atomically: false)
            for (_, outcome) in result.deleteResults {
                do {
                    try outcome.get()
                } catch let ckError as CKError where ckError.code == .unknownItem {
                    continue
                }
            }
        }
    }

    // MARK: - Record payload helpers

    /// Decodes a `StoredConversation` from a `CKRecord`, preferring the
    /// `CKAsset` field (`jsonPayload`) and falling back to the legacy inline
    /// `String` field (`jsonBlob`) written by earlier builds.
    static func decodeConversation(from record: CKRecord) -> StoredConversation? {
        let data: Data?
        if let asset = (record["jsonPayload"] as? CKAsset) ?? (record["jsonBlob"] as? CKAsset),
           let fileURL = asset.fileURL {
            data = try? Data(contentsOf: fileURL)
        } else if let blob = record["jsonBlob"] as? String {
            data = blob.data(using: .utf8)
        } else {
            data = nil
        }
        guard let payload = data else { return nil }
        return try? makeISO8601Decoder().decode(StoredConversation.self, from: payload)
    }

    /// Encodes a `StoredConversation` into a temporary file suitable for a
    /// `CKAsset`. Callers must delete the returned URL after CloudKit saves it.
    static func writeConversationAssetFile(_ conv: StoredConversation) throws -> URL {
        let data = try makeISO8601Encoder().encode(conv)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloudsync-\(conv.id.uuidString)-\(UUID().uuidString).json")
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        return url
    }

    /// ISO8601 JSON encoder that preserves fractional seconds so LWW timestamp
    /// comparisons match in-memory `Date` and `CKRecord["updatedAt"]` precision.
    static func makeISO8601Encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }

    /// ISO8601 JSON decoder accepting both fractional-second timestamps and
    /// legacy whole-second ISO8601 strings written by earlier app versions.
    static func makeISO8601Decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: string) {
                return date
            }
            let whole = ISO8601DateFormatter()
            whole.formatOptions = [.withInternetDateTime]
            if let date = whole.date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date string"
            )
        }
        return decoder
    }

    // MARK: - Internals

    private func pullThenPush() async throws {
        let query = CKQuery(recordType: "Conversation",
                            predicate: NSPredicate(value: true))
        query.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]

        let records: [CKRecord]
        do {
            records = try await Self.collectPages { (cursor: CKQueryOperation.Cursor?) in
                try self.checkEnabled()
                let page: (matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?)
                if let cursor {
                    page = try await self.privateDB.records(continuingMatchFrom: cursor, resultsLimit: 500)
                } else {
                    page = try await self.privateDB.records(matching: query, resultsLimit: 500)
                }
                // A missing/failed record must not be mistaken for an absent
                // conversation and overwritten during push.
                return (try page.matchResults.map { try $0.1.get() }, page.queryCursor)
            }
        } catch let ckError as CKError where ckError.code == .unknownItem {
            records = []
        }
        try checkEnabled()
        var remoteByID: [String: (record: CKRecord, conv: StoredConversation)] = [:]
        var skippedMalformed = 0
        for record in records {
            guard let conv = Self.decodeConversation(from: record) else {
                skippedMalformed += 1
                Diagnostics.shared.warning(
                    "cloud sync skipped malformed remote conversation record",
                    category: "cloudSync"
                )
                continue
            }
            remoteByID[conv.id.uuidString] = (record, conv)
        }

        // Finish network deletions before snapshotting local state: the user
        // may edit or delete conversations while CloudKit is suspended.
        let store = ConversationStore.shared
        var deleteFailures = 0
        for (id, remote) in remoteByID {
            try checkEnabled()
            // Deletion propagation: if we deleted this conversation locally and
            // NO device has edited it since (remote.updatedAt <= the deletion
            // time), honour the delete — remove it from CloudKit and DON'T
            // resurrect it into the local set. Without this, every sync pulled
            // the still-present remote record straight back (the "deleted chats
            // come back" bug). A remote edit newer than our tombstone wins
            // under last-write-wins, so a genuine re-edit elsewhere still
            // revives the conversation.
            if let deletedAt = CloudSyncTombstones.deletionDate(id),
               remote.conv.updatedAt <= deletedAt {
                do {
                    _ = try await privateDB.deleteRecord(withID: remote.record.recordID)
                    CloudSyncTombstones.clear(id)
                } catch let ckError as CKError where ckError.code == .unknownItem {
                    CloudSyncTombstones.clear(id)
                } catch {
                    deleteFailures += 1
                    Diagnostics.shared.warning(
                        "cloud tombstone delete failed",
                        category: "cloudSync"
                    )
                }
                continue
            }
        }
        // Prune aged tombstones whose remote copies no longer exist so
        // UserDefaults does not grow unboundedly.
        CloudSyncTombstones.pruneOlderThan(days: 30)

        try checkEnabled()
        var localByID = Dictionary(uniqueKeysWithValues:
            store.conversations.map { ($0.id.uuidString, $0) })
        for (id, remote) in remoteByID {
            if let deletedAt = CloudSyncTombstones.deletionDate(id), remote.conv.updatedAt <= deletedAt {
                continue
            }
            // Remote is live (or was re-edited after our delete) — clear any
            // stale tombstone so it can sync normally again, then merge.
            CloudSyncTombstones.clear(id)
            if let local = localByID[id] {
                if remote.conv.updatedAt > local.updatedAt {
                    localByID[id] = remote.conv
                }
            } else {
                localByID[id] = remote.conv
            }
        }

        // Apply merged set back to local store
        try checkEnabled()
        store.replaceAll(with: Array(localByID.values))

        // Push: every local conversation that's newer than (or missing from) remote
        var pushFailures = 0
        let pushTotal = localByID.count
        for snapshot in localByID.values {
            try checkEnabled()
            // Use the current local version after each preceding network wait.
            guard let conv = store.conversations.first(where: { $0.id == snapshot.id }) else { continue }
            let recordID = CKRecord.ID(recordName: conv.id.uuidString)
            let existing = remoteByID[conv.id.uuidString]?.record
            if let existing, let rUpdated = existing["updatedAt"] as? Date,
               rUpdated >= conv.updatedAt { continue }

            let record = existing ?? CKRecord(recordType: "Conversation", recordID: recordID)
            record["title"] = conv.title as CKRecordValue
            record["createdAt"] = conv.createdAt as CKRecordValue
            record["updatedAt"] = conv.updatedAt as CKRecordValue
            let assetURL: URL
            do {
                assetURL = try Self.writeConversationAssetFile(conv)
            } catch {
                pushFailures += 1
                Diagnostics.shared.error(
                    "cloud payload encode failed",
                    category: "cloudSync"
                )
                continue
            }
            defer { try? FileManager.default.removeItem(at: assetURL) }
            record["jsonPayload"] = CKAsset(fileURL: assetURL)
            record["jsonBlob"] = nil
            do {
                _ = try await privateDB.save(record)
            } catch {
                pushFailures += 1
                Diagnostics.shared.error(
                    "cloud push failed",
                    category: "cloudSync"
                )
            }
        }
        if deleteFailures > 0 { throw CloudSyncError.partialDelete(failed: deleteFailures) }
        if pushFailures > 0 {
            throw CloudSyncError.partialPush(failed: pushFailures, total: pushTotal)
        }
        if skippedMalformed > 0 {
            throw CloudSyncError.skippedRemoteRecords(count: skippedMalformed)
        }
    }
}

// MARK: - Errors

enum CloudSyncError: LocalizedError {
    case partialPush(failed: Int, total: Int)
    case invalidEncodedPayload
    case invalidRemotePayload
    case partialDelete(failed: Int)
    case skippedRemoteRecords(count: Int)

    var errorDescription: String? {
        switch self {
        case .partialPush(let failed, let total):
            return "iCloud sync incomplete — \(failed) of \(total) conversations failed to upload."
        case .partialDelete(let failed):
            return "iCloud sync incomplete — \(failed) deletions could not be uploaded. Retry sync."
        case .invalidRemotePayload:
            return "iCloud contains an unreadable conversation. No conversations were merged or uploaded."
        case .invalidEncodedPayload:
            return "Conversation payload couldn't be encoded as UTF-8."
        case .skippedRemoteRecords(let count):
            let noun = count == 1 ? "conversation was" : "conversations were"
            return "iCloud sync completed, but \(count) unreadable remote \(noun) skipped."
        }
    }
}

// MARK: - Deletion tombstones

/// Records conversations the user deleted locally so the next iCloud sync can
/// propagate the deletion to CloudKit instead of pulling the still-present
/// remote record back (sync "resurrection"). Backed by UserDefaults (a tiny
/// `[idString: epochSeconds]` map) — thread-safe and cheap, so the
/// non-`@MainActor` `ConversationStore` can stamp deletions inline.
enum CloudSyncTombstones {
    private static let key = "cloudSync.deletedConversationIDs"

    private static func all() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
    }

    /// Every conversation id currently marked as deleted.
    static var markedIDs: [UUID] { all().keys.compactMap { UUID(uuidString: $0) } }

    /// Stamp a conversation as deleted at the current time.
    static func mark(_ id: UUID) {
        var t = all()
        t[id.uuidString] = Date().timeIntervalSince1970
        UserDefaults.standard.set(t, forKey: key)
    }

    /// Forget a tombstone (e.g. a newer remote edit legitimately revived it).
    static func clear(_ idString: String) {
        var t = all()
        guard t.removeValue(forKey: idString) != nil else { return }
        UserDefaults.standard.set(t, forKey: key)
    }

    static func deletionDate(_ idString: String) -> Date? {
        all()[idString].map { Date(timeIntervalSince1970: $0) }
    }

    /// Drop tombstones older than `days` so the set can't grow unbounded.
    static func pruneOlderThan(days: Int) {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        let t = all()
        let kept = t.filter { $0.value >= cutoff }
        if kept.count != t.count {
            UserDefaults.standard.set(kept, forKey: key)
        }
    }
}
