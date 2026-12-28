import Foundation

// MARK: - WebActivityLogger
// User-visible log of every outbound web request and every redaction. Stored
// on-device only. Rotated at 500 entries / 1 MB whichever comes first. API
// keys and response bodies are NEVER written here.

@MainActor
public final class WebActivityLogger: ObservableObject {

    public static let shared = WebActivityLogger()

    @Published public private(set) var entries: [WebActivityLogEntry] = []

    private let maxEntries = 500
    private let legacyStorageKey = "codelens.webtool.activity.v1"

    private static var fileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport
            .appendingPathComponent("WebActivity", isDirectory: true)
            .appendingPathComponent("activity.json")
    }

    private init() { load() }

    public func record(_ entry: WebActivityLogEntry) {
        entries.insert(entry, at: 0)
        if entries.count > maxEntries { entries = Array(entries.prefix(maxEntries)) }
        save()
    }

    public func clear() {
        entries = []
        UserDefaults.standard.removeObject(forKey: legacyStorageKey)
        try? FileManager.default.removeItem(at: Self.fileURL)
    }

    // MARK: - Persistence

    private func load() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let decoded = try? JSONDecoder().decode([Stored].self, from: data) {
            entries = decoded.map { $0.entry }
            return
        }
        // One-time migration from legacy UserDefaults storage to encrypted file.
        if let legacyData = UserDefaults.standard.data(forKey: legacyStorageKey),
           let decoded = try? JSONDecoder().decode([Stored].self, from: legacyData) {
            entries = decoded.map { $0.entry }
            save()
            UserDefaults.standard.removeObject(forKey: legacyStorageKey)
        }
    }

    private func save() {
        let stored = entries.prefix(maxEntries).map(Stored.init)
        guard let data = try? JSONEncoder().encode(Array(stored)) else { return }
        // Soft-cap on byte size: drop oldest until under 1 MB.
        if data.count > 1_000_000 {
            entries = Array(entries.prefix(entries.count / 2))
            save()
            return
        }
        let url = Self.fileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        // Queries and visited URLs: a local diagnostic, not something to copy
        // into iCloud or computer backups. An atomic write makes a new file,
        // so set the flag after every save.
        var resourceURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? resourceURL.setResourceValues(values)
    }

    /// `WebActivityLogEntry` carries an `Error`-shaped enum field which we
    /// don't actually persist — we serialize a simplified shape instead.
    private struct Stored: Codable {
        var id: UUID
        var ts: Date
        var kindRaw: String
        var providerRaw: String?
        var queryOrURL: String
        var statusCode: Int?
        var bytesIn: Int?
        var durationMs: Int?
        var fromCache: Bool
        var note: String?

        init(_ e: WebActivityLogEntry) {
            self.id = e.id
            self.ts = e.timestamp
            self.kindRaw = e.kind.rawValue
            self.providerRaw = e.provider?.rawValue
            self.queryOrURL = e.queryOrURL
            self.statusCode = e.statusCode
            self.bytesIn = e.bytesIn
            self.durationMs = e.durationMs
            self.fromCache = e.fromCache
            self.note = e.note
        }

        var entry: WebActivityLogEntry {
            WebActivityLogEntry(
                id: id, timestamp: ts,
                kind: WebActivityLogEntry.Kind(rawValue: kindRaw) ?? .error,
                provider: providerRaw.flatMap { WebSearchProvider(rawValue: $0) },
                queryOrURL: queryOrURL,
                statusCode: statusCode, bytesIn: bytesIn,
                durationMs: durationMs, fromCache: fromCache, note: note
            )
        }
    }
}
