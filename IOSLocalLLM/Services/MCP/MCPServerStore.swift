import Foundation

/// Persists non-secret MCP server configurations and privacy acceptance state
/// in `Application Support/MCP/servers.json` (excluded from backup).
struct MCPServerStore {
    struct PersistedState: Codable, Equatable {
        var settings: MCPSettings = MCPSettings()
        var servers: [MCPServerConfig] = []
    }

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.fileURL = appSupport
                .appendingPathComponent("MCP", isDirectory: true)
                .appendingPathComponent("servers.json")
        }
    }

    func load() -> PersistedState {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return PersistedState()
        }
        return decoded
    }

    func save(_ state: PersistedState) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        var resourceURL = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? resourceURL.setResourceValues(values)
    }

    func deleteFromDisk() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
