import Foundation
import UIKit
import UniformTypeIdentifiers
import SwiftUI

// MARK: - LocalModelImportService
// Imports an MLX, Core ML, or GGUF model from the Files app (iCloud Drive, on-device,
// AirDrop staging, etc.) into the app's HFModels directory, then registers it
// with ModelDownloadCenter so the user can pick it from the assistant menu.
// Also scans the app's own Files-shared Documents folder so models the user
// copied directly into Files (e.g. "On My iPhone / OnDevice LLM") are staged
// in place via same-volume moves and registered immediately.
//
// Accepted inputs:
//   • A directory (MLX layout — config.json + safetensors, or GGUF folder)
//   • A standalone .gguf file or split .gguf shard set
//   • A single .mlpackage / .mlmodel file

struct AppFilesScanResult: Equatable, Sendable {
    struct DiscoveredModel: Equatable, Sendable {
        let repoID: String
        let displayName: String
        let directory: URL
    }

    var discovered: [DiscoveredModel] = []
    var incompleteItems: [String] = []
}

@MainActor
final class LocalModelImportService: ObservableObject {

    static let shared = LocalModelImportService()

    private init() {}

    struct StagedEntry: Equatable, Sendable {
        let repoID: String
        let displayName: String
        let directory: URL
        let isGGUF: Bool
    }

    struct StageResult: Equatable, Sendable {
        var staged: [StagedEntry] = []
        var incompleteItems: [String] = []
    }

    /// Top-level app-owned folders inside Documents/ that must never be
    /// mistaken for a user-dropped model directory.
    private nonisolated static let reservedDocumentFolders: Set<String> = [
        "hfmodels",
        "llmmodels",
        "ggufmodels",
        "fastvlmmodels",
        "voicemodels",
        "whispermodels",
        "huggingface",
        "inbox",
        "conversations",
        "knowledgebase",
    ]

    nonisolated static func sanitizeModelName(_ rawName: String) -> String {
        let sanitized = rawName
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: "..", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return sanitized.isEmpty ? "model" : sanitized
    }

    /// Returns the UTType list the document picker should accept.
    static var acceptedTypes: [UTType] {
        var types: [UTType] = [.folder, .item]
        if let mlmodel = UTType("com.apple.coreml.model") { types.append(mlmodel) }
        if let mlpkg   = UTType("com.apple.coreml.mlpackage") { types.append(mlpkg) }
        // NOTE: .zip is intentionally NOT advertised — extraction isn't
        // implemented on iOS, so offering it let users pick a zip and watch it
        // "import" then fail. Re-add only when unzip() actually extracts.
        return types
    }

    /// Imports a URL chosen from the document picker.
    /// On success, registers the model with ModelDownloadCenter and returns
    /// the registered repo identifier.
    func importModel(from url: URL) async throws -> String {
        // The document picker hands us a security-scoped URL — must call
        // startAccessingSecurityScopedResource before reading.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        // Destination under Documents/HFModels/local_<name>
        // Only a file has an extension to strip. A folder named
        // "Llama-3.2-1B-Instruct" would otherwise become "Llama-3".
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let rawName = (isDir.boolValue ? url : url.deletingPathExtension()).lastPathComponent
        let cleaned = Self.sanitizeModelName(rawName)

        // Reject a single split-GGUF shard up front before copying multi-GB bytes.
        if !isDir.boolValue,
           let splitShard = LocalModelFileValidator.ggufSplitInfo(for: url.lastPathComponent) {
            throw NSError(domain: "LocalImport", code: -2, userInfo: [
                NSLocalizedDescriptionKey:
                    "“\(cleaned)” is shard \(splitShard.shardIndex) of \(splitShard.shardCount) in a split GGUF. Place all \(splitShard.shardCount) shards in one folder and import the folder."
            ])
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let hfModelsRoot = docs.appendingPathComponent("HFModels", isDirectory: true)

        // Don't silently clobber an existing import that happens to share
        // the folder name — append a numeric suffix instead
        // (local_foo, local_foo-2, local_foo-3, …).
        guard let target = Self.uniqueDestination(for: cleaned, under: hfModelsRoot) else {
            throw NSError(domain: "LocalImport", code: -4, userInfo: [
                NSLocalizedDescriptionKey: "Invalid model folder name."
            ])
        }
        let folderName = target.folderName
        let dest = target.url

        // The document picker (asCopy) has already written its own copy into
        // this app's temporary folder. Moving that copy into place avoids a
        // second multi-GB copy and leaves nothing behind in tmp.
        let ownsSource: Bool = {
            let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
            return url.resolvingSymlinksInPath().path.hasPrefix(tmp.hasSuffix("/") ? tmp : tmp + "/")
        }()

        // Free-space gate before copying: importing a multi-GB folder with
        // no room used to fail halfway with an opaque copy error. A move
        // needs no extra room.
        let importBytes: Int64 = ownsSource ? 0 : {
            var srcIsDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &srcIsDir)
            if srcIsDir.boolValue {
                return (try? FileManager.default.allocatedSizeOfDirectory(at: url)) ?? 0
            }
            return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
        }()
        if importBytes > 0, let free = HFModelDownloadManager.freeDiskBytes(),
           free < importBytes + 200_000_000 {
            throw NSError(domain: "LocalImport", code: -3, userInfo: [
                NSLocalizedDescriptionKey:
                    "Not enough disk space to import “\(cleaned)”. Need ~\((importBytes + 200_000_000).formattedBytes) free, only \(free.formattedBytes) available."
            ])
        }

        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)

        // Branch on input type
        if url.pathExtension.lowercased() == "zip" {
            // Unzip into dest
            try await unzip(url, to: dest)
        } else {
            // A multi-GB GGUF copy can take minutes. FileManager.copyItem is
            // synchronous; running it on this @MainActor service froze the UI
            // and made the app appear dead throughout the import.
            let source = url
            let destination = dest
            let sourceIsDirectory = isDir.boolValue
            try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                func place(_ from: URL, at to: URL) throws {
                    if ownsSource, (try? fm.moveItem(at: from, to: to)) != nil { return }
                    try fm.copyItem(at: from, to: to)
                }
                if sourceIsDirectory {
                    do {
                        try place(source, at: destination)
                    } catch {
                        // A copy that fails partway leaves a half folder that
                        // no screen lists; remove it like the file branch does.
                        try? fm.removeItem(at: destination)
                        throw error
                    }
                } else {
                    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                    do {
                        try place(
                            source,
                            at: destination.appendingPathComponent(source.lastPathComponent)
                        )
                    } catch {
                        try? fm.removeItem(at: destination)
                        throw error
                    }
                }
            }.value
        }

        // Users often share a model as a folder that contains the actual
        // model directory one level down (e.g. AirDrop / zip re-wrapping adds
        // an enclosing folder). Hoist the real model root up so config.json /
        // the GGUF pair sit where the loader and the readiness check expect.
        normalizeModelLayout(at: dest)

        // Imported weights are user-restorable from their original source —
        // keep them out of iCloud backups like every downloaded model. Apply
        // AFTER `normalizeModelLayout` because hoisting replaces `dest`'s inode.
        FileManager.excludeFromBackup(hfModelsRoot)
        FileManager.excludeFromBackup(dest)

        let repoID = "local/\(folderName)"

        // Persist the repoID so ModelDownloadCenter.scanCustomDownloads
        // recovers the SAME id on the next launch instead of deriving a
        // different one from the folder name (the folder→repoID split is
        // lossy). Without this the imported model came back under a mismatched
        // id after a restart.
        let sidecar = dest.appendingPathComponent(".repoID")
        try? repoID.data(using: .utf8)?.write(to: sidecar, options: [.atomic])

        let downloader = HFModelDownloadManager(
            repoID: repoID, destination: dest
        )
        downloader.checkIfReady()

        // Fail loudly when the folder doesn't actually contain a usable model.
        // Previously import always reported success and registered the entry
        // even when no weights were recognized — so the user saw "Imported"
        // but the model never appeared in Installed (which filters on
        // `isReady`). Roll back the copied bytes so a half-recognized folder
        // doesn't linger as dead weight.
        guard downloader.state == .ready else {
            let splitShard = LocalModelFileValidator.ggufSplitInfo(for: url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            let message: String
            if let splitShard {
                message = "“\(cleaned)” is shard \(splitShard.shardIndex) of \(splitShard.shardCount) in a split GGUF. Place all \(splitShard.shardCount) shards in one folder and import the folder."
            } else {
                message = "Couldn't find a usable model in “\(cleaned)”. Import an MLX folder containing config.json plus .safetensors weights, a standalone text .gguf, a folder with all split .gguf shards, or a vision GGUF paired with its mmproj-*.gguf file."
            }
            throw NSError(domain: "LocalImport", code: -2, userInfo: [
                NSLocalizedDescriptionKey: message
            ])
        }

        // The ready check reads only each GGUF's magic bytes, so a shard cut
        // off mid-copy would pass and fail later at load. Compare every GGUF's
        // tensor table against its real length.
        let ggufFiles = ((try? FileManager.default.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "gguf" }
        if let truncated = ggufFiles.first(where: { !LlamaCppVLM.ggufFileIsComplete($0) }) {
            try? FileManager.default.removeItem(at: dest)
            throw NSError(domain: "LocalImport", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "“\(truncated.lastPathComponent)” is incomplete: the file ends before its model data does. Copy it again and re-import."
            ])
        }

        // Detect the real category from the files on disk (config.json's
        // architecture / file layout) instead of assuming .assistant — that
        // assumption hid imported VLMs from the vision picker.
        let category = LocalModelRegistry.category(in: dest)

        let runtime: ModelRuntime? = (
            LocalModelFileValidator.hasValidGGUFTextModel(in: dest)
                || LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dest)
        ) ? .llamaCpp : nil

        ModelDownloadCenter.shared.registerCustom(
            repoID: repoID,
            displayName: cleaned,
            subtitle: "local · imported from Files",
            category: category,
            sizeLabel: dirSize(at: dest).formattedBytes,
            docURL: nil,
            downloader: downloader,
            runtime: runtime
        )

        ToastCenter.shared.success("Imported \(cleaned)",
                                    detail: "Available in the model picker.")
        return repoID
    }

    // MARK: - Scan app Files folder

    /// Scans the app's Files-shared `Documents/` directory (plus `HFModels/`,
    /// `GGUFModels/`, and `LLMModels/`) for models the user copied in via the
    /// Files app or Finder File Sharing, stages loose `.gguf` files and
    /// top-level model folders into `Documents/HFModels/local_<name>/` using
    /// same-volume moves (no extra disk space), and registers every discovered
    /// model with `ModelDownloadCenter` and `InstalledModelRegistry`.
    func scanAppFilesFolder() async -> AppFilesScanResult {
        let docs = ModelStoragePaths.documents
        let center = ModelDownloadCenter.shared

        let readyBeforeIDs = Set(center.models.filter(\.isReady).map(\.id))
        let readyBeforePaths = Set(
            center.models.compactMap {
                $0.isReady ? $0.downloader?.destination.standardizedFileURL.path : nil
            }
        )

        // Stage loose GGUFs and user-dropped model folders off MainActor so
        // directory enumeration and GGUF header checks never stall the UI.
        let stageResult = await Task.detached(priority: .userInitiated) {
            Self.stageDroppedModels(in: docs)
        }.value

        var discovered: [AppFilesScanResult.DiscoveredModel] = []
        var seenPaths = readyBeforePaths

        for entry in stageResult.staged {
            let downloader = HFModelDownloadManager(
                repoID: entry.repoID,
                destination: entry.directory
            )
            downloader.checkIfReady()
            guard downloader.state == .ready else { continue }

            let category = LocalModelRegistry.category(in: entry.directory)
            let runtime: ModelRuntime? = entry.isGGUF ? .llamaCpp : nil
            let bytes = await Task.detached(priority: .utility) {
                (try? FileManager.default.allocatedSizeOfDirectory(at: entry.directory)) ?? 0
            }.value

            center.registerCustom(
                repoID: entry.repoID,
                displayName: entry.displayName,
                subtitle: "local · imported from Files",
                category: category,
                sizeLabel: bytes > 0 ? bytes.formattedBytes : "—",
                docURL: nil,
                downloader: downloader,
                runtime: runtime
            )

            let path = entry.directory.standardizedFileURL.path
            if seenPaths.insert(path).inserted {
                discovered.append(.init(
                    repoID: entry.repoID,
                    displayName: entry.displayName,
                    directory: entry.directory
                ))
            }
        }

        // Re-check curated catalog entries and scan HFModels / GGUFModels /
        // LLMModels for folders copied directly into those roots.
        for model in center.models { model.checkIfReady() }
        let incompleteInRoots = center.scanCustomDownloads(verifyGGUFCompleteness: true)
        InstalledModelRegistry.shared.reconcileWithDisk()
        center.refreshAllStates()

        for model in center.models where model.isReady {
            guard !readyBeforeIDs.contains(model.id) else { continue }
            let dest = model.downloader?.destination ?? docs
            let path = dest.standardizedFileURL.path
            guard seenPaths.insert(path).inserted else { continue }
            discovered.append(.init(
                repoID: model.sourceRepoID.isEmpty ? model.id : model.sourceRepoID,
                displayName: model.displayName,
                directory: dest
            ))
        }

        var incomplete = stageResult.incompleteItems
        for item in incompleteInRoots where !incomplete.contains(item) {
            incomplete.append(item)
        }

        return AppFilesScanResult(discovered: discovered, incompleteItems: incomplete)
    }

    /// Pure filesystem staging pass for models the user copied into
    /// `documentsDirectory` (or loose `.gguf` files dropped directly into
    /// `HFModels/`, `GGUFModels/`, or `LLMModels/`). Never deletes user files
    /// when a file or folder is incomplete or unrecognized — incomplete items
    /// are left untouched and reported in `incompleteItems`.
    nonisolated static func stageDroppedModels(
        in documentsDirectory: URL,
        isGGUFComplete: (URL) -> Bool = { LlamaCppVLM.ggufFileIsComplete($0) }
    ) -> StageResult {
        let fm = FileManager.default
        let hfModelsRoot = documentsDirectory.appendingPathComponent("HFModels", isDirectory: true)
        let ggufModelsRoot = documentsDirectory.appendingPathComponent("GGUFModels", isDirectory: true)
        let llmModelsRoot = documentsDirectory.appendingPathComponent("LLMModels", isDirectory: true)

        var result = StageResult()

        // 1. Stage loose `.gguf` files (single models, split shard sets, and
        //    companion mmproj/dflash files) from Documents/ and model roots.
        for scanRoot in [documentsDirectory, hfModelsRoot, ggufModelsRoot, llmModelsRoot] {
            stageLooseGGUFFiles(
                in: scanRoot,
                hfModelsRoot: hfModelsRoot,
                isGGUFComplete: isGGUFComplete,
                into: &result,
                fm: fm
            )
        }

        // 2. Stage user-dropped model folders directly in Documents/ root.
        guard let rootEntries = try? fm.contentsOfDirectory(
            at: documentsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else {
            return result
        }

        let sortedDirs = rootEntries
            .filter { entry in
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else {
                    return false
                }
                return !reservedDocumentFolders.contains(entry.lastPathComponent.lowercased())
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        for dir in sortedDirs {
            guard let modelRoot = findModelRoot(under: dir, maxDepth: 2) else {
                if hasIncompleteSplitGGUF(in: dir)
                    || hasIncompleteGGUFFile(in: dir, isGGUFComplete: isGGUFComplete) {
                    appendUnique(dir.lastPathComponent, to: &result.incompleteItems)
                }
                continue
            }

            guard isReadyModelRoot(modelRoot) else {
                if hasIncompleteSplitGGUF(in: modelRoot)
                    || hasIncompleteGGUFFile(in: modelRoot, isGGUFComplete: isGGUFComplete)
                    || hasMissingSafetensorShards(in: modelRoot) {
                    appendUnique(dir.lastPathComponent, to: &result.incompleteItems)
                }
                continue
            }

            guard allGGUFFilesComplete(in: modelRoot, isGGUFComplete: isGGUFComplete) else {
                appendUnique(dir.lastPathComponent, to: &result.incompleteItems)
                continue
            }

            let cleaned = sanitizeModelName(dir.lastPathComponent)
            guard let target = uniqueDestination(for: cleaned, under: hfModelsRoot) else { continue }
            do {
                try fm.createDirectory(at: hfModelsRoot, withIntermediateDirectories: true)
                try fm.moveItem(at: dir, to: target.url)
            } catch {
                print("[LocalImport] Failed to stage folder \(dir.lastPathComponent): \(error)")
                continue
            }

            normalizeModelLayout(at: target.url)
            FileManager.excludeFromBackup(hfModelsRoot)
            FileManager.excludeFromBackup(target.url)

            let repoID = "local/\(target.folderName)"
            let sidecar = target.url.appendingPathComponent(".repoID")
            try? repoID.data(using: .utf8)?.write(to: sidecar, options: [.atomic])

            let isGGUF = LocalModelFileValidator.hasValidGGUFTextModel(in: target.url)
                || LocalModelFileValidator.hasCompleteGGUFVLMPair(in: target.url)
            result.staged.append(StagedEntry(
                repoID: repoID,
                displayName: cleaned,
                directory: target.url,
                isGGUF: isGGUF
            ))
        }

        return result
    }

    private nonisolated static func stageLooseGGUFFiles(
        in scanRoot: URL,
        hfModelsRoot: URL,
        isGGUFComplete: (URL) -> Bool,
        into result: inout StageResult,
        fm: FileManager
    ) {
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: scanRoot.path, isDirectory: &rootIsDir), rootIsDir.boolValue,
              let entries = try? fm.contentsOfDirectory(
                at: scanRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: .skipsHiddenFiles
              ) else {
            return
        }

        let ggufFiles = entries
            .filter { url in
                let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                return isRegular && url.pathExtension.lowercased() == "gguf"
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        guard !ggufFiles.isEmpty else { return }

        struct SplitGroup {
            let prefix: String
            let shardCount: Int
            var shards: [Int: URL] = [:]
        }

        var splitGroups: [String: SplitGroup] = [:]
        var projectors: [URL] = []
        var drafters: [URL] = []
        var standaloneLLMs: [URL] = []

        for file in ggufFiles {
            let name = file.lastPathComponent
            if let info = LocalModelFileValidator.ggufSplitInfo(for: name) {
                let key = "\(info.prefix.lowercased())|\(info.shardCount)"
                var group = splitGroups[key] ?? SplitGroup(prefix: info.prefix, shardCount: info.shardCount)
                group.shards[info.shardIndex] = file
                splitGroups[key] = group
            } else if LocalModelFileValidator.isGGUFProjectorName(name) {
                projectors.append(file)
            } else if LocalModelFileValidator.isDFlashDrafterName(name) {
                drafters.append(file)
            } else if !LocalModelFileValidator.isAuxiliaryGGUFName(name) {
                standaloneLLMs.append(file)
            }
        }

        let completeSplitKeys = splitGroups.keys.sorted().filter { key in
            guard let group = splitGroups[key],
                  let shard1 = group.shards[1],
                  group.shards.count == group.shardCount else { return false }
            let ordered = (1...group.shardCount).compactMap { group.shards[$0] }
            guard ordered.count == group.shardCount,
                  LocalModelFileValidator.isValidStandaloneGGUFLLM(shard1),
                  ordered.allSatisfy(isGGUFComplete) else { return false }
            return true
        }
        let validStandaloneLLMs = standaloneLLMs.filter {
            LocalModelFileValidator.isValidStandaloneGGUFLLM($0) && isGGUFComplete($0)
        }
        let totalLooseLLMs = completeSplitKeys.count + validStandaloneLLMs.count
        var consumedCompanions = Set<URL>()

        // Stage split GGUF shard sets first.
        for key in splitGroups.keys.sorted() {
            guard let group = splitGroups[key] else { continue }
            guard completeSplitKeys.contains(key) else {
                appendUnique(group.prefix, to: &result.incompleteItems)
                continue
            }
            let orderedShards = (1...group.shardCount).compactMap { group.shards[$0] }
            let cleaned = sanitizeModelName(group.prefix)
            guard let target = uniqueDestination(for: cleaned, under: hfModelsRoot) else { continue }
            var filesToMove = orderedShards
            var stagedCompanions: [URL] = []
            if let projector = matchingCompanion(
                from: projectors,
                excluding: consumedCompanions,
                forModelStem: group.prefix,
                totalLooseLLMs: totalLooseLLMs,
                isGGUFComplete: isGGUFComplete
            ) {
                filesToMove.append(projector)
                stagedCompanions.append(projector)
            }
            if let drafter = matchingCompanion(
                from: drafters,
                excluding: consumedCompanions,
                forModelStem: group.prefix,
                totalLooseLLMs: totalLooseLLMs,
                isGGUFComplete: isGGUFComplete
            ) {
                filesToMove.append(drafter)
                stagedCompanions.append(drafter)
            }

            if moveFilesIntoStagedFolder(
                filesToMove,
                destination: target.url,
                hfModelsRoot: hfModelsRoot,
                folderName: target.folderName,
                displayName: cleaned,
                into: &result,
                fm: fm
            ) {
                consumedCompanions.formUnion(stagedCompanions)
            }
        }

        // Stage standalone `.gguf` LLM files.
        for file in standaloneLLMs {
            guard LocalModelFileValidator.isValidGGUFFile(file) else {
                appendUnique(file.lastPathComponent, to: &result.incompleteItems)
                continue
            }
            guard LocalModelFileValidator.isValidStandaloneGGUFLLM(file) else {
                continue
            }
            guard isGGUFComplete(file) else {
                appendUnique(file.lastPathComponent, to: &result.incompleteItems)
                continue
            }

            let stem = file.deletingPathExtension().lastPathComponent
            let cleaned = sanitizeModelName(stem)
            guard let target = uniqueDestination(for: cleaned, under: hfModelsRoot) else { continue }

            var filesToMove = [file]
            var stagedCompanions: [URL] = []
            if let projector = matchingCompanion(
                from: projectors,
                excluding: consumedCompanions,
                forModelStem: stem,
                totalLooseLLMs: totalLooseLLMs,
                isGGUFComplete: isGGUFComplete
            ) {
                filesToMove.append(projector)
                stagedCompanions.append(projector)
            }
            if let drafter = matchingCompanion(
                from: drafters,
                excluding: consumedCompanions,
                forModelStem: stem,
                totalLooseLLMs: totalLooseLLMs,
                isGGUFComplete: isGGUFComplete
            ) {
                filesToMove.append(drafter)
                stagedCompanions.append(drafter)
            }

            if moveFilesIntoStagedFolder(
                filesToMove,
                destination: target.url,
                hfModelsRoot: hfModelsRoot,
                folderName: target.folderName,
                displayName: cleaned,
                into: &result,
                fm: fm
            ) {
                consumedCompanions.formUnion(stagedCompanions)
            }
        }
    }

    private nonisolated static func moveFilesIntoStagedFolder(
        _ files: [URL],
        destination: URL,
        hfModelsRoot: URL,
        folderName: String,
        displayName: String,
        into result: inout StageResult,
        fm: FileManager
    ) -> Bool {
        var moved: [(from: URL, to: URL)] = []
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            for file in files {
                let targetFile = destination.appendingPathComponent(file.lastPathComponent)
                try fm.moveItem(at: file, to: targetFile)
                moved.append((from: file, to: targetFile))
            }
        } catch {
            // Roll back any already-moved files so user data is never split or lost.
            for pair in moved.reversed() {
                try? fm.moveItem(at: pair.to, to: pair.from)
            }
            try? fm.removeItem(at: destination)
            print("[LocalImport] Failed to stage loose GGUF \(displayName): \(error)")
            return false
        }

        FileManager.excludeFromBackup(hfModelsRoot)
        FileManager.excludeFromBackup(destination)

        let repoID = "local/\(folderName)"
        let sidecar = destination.appendingPathComponent(".repoID")
        try? repoID.data(using: .utf8)?.write(to: sidecar, options: [.atomic])

        result.staged.append(StagedEntry(
            repoID: repoID,
            displayName: displayName,
            directory: destination,
            isGGUF: true
        ))
        return true
    }

    private nonisolated static func matchingCompanion(
        from candidates: [URL],
        excluding consumed: Set<URL>,
        forModelStem stem: String,
        totalLooseLLMs: Int,
        isGGUFComplete: (URL) -> Bool
    ) -> URL? {
        let available = candidates.filter {
            !consumed.contains($0)
                && LocalModelFileValidator.isValidGGUFFile($0)
                && isGGUFComplete($0)
        }
        guard !available.isEmpty else { return nil }
        if totalLooseLLMs == 1 && available.count == 1 {
            return available[0]
        }
        let stemTokens = meaningfulModelTokens(stem)
        guard !stemTokens.isEmpty else { return nil }
        let scored = available.compactMap { url -> (url: URL, overlap: Int)? in
            let tokens = meaningfulModelTokens(url.deletingPathExtension().lastPathComponent)
            let overlap = stemTokens.intersection(tokens).count
            return overlap > 0 ? (url, overlap) : nil
        }.sorted { lhs, rhs in
            lhs.overlap != rhs.overlap
                ? lhs.overlap > rhs.overlap
                : lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }
        guard let best = scored.first else { return nil }
        if best.overlap >= 2 || (best.overlap == 1 && scored.count == 1) {
            return best.url
        }
        return nil
    }

    private nonisolated static func meaningfulModelTokens(_ name: String) -> Set<String> {
        let ignored: Set<String> = [
            "gguf", "mmproj", "dflash", "dflash2", "model", "instruct", "chat", "it",
            "f16", "f32", "bf16", "fp16", "q4", "q5", "q6", "q8", "k", "m", "s", "l",
            "q4_k_m", "q4_k_s", "q4_0", "q5_k_m", "q5_k_s", "q6_k", "q8_0", "iq4", "xs",
        ]
        let tokens = name.lowercased()
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
            .map(String.init)
            .filter { $0.count >= 2 && !ignored.contains($0) }
        return Set(tokens)
    }

    private nonisolated static func uniqueDestination(
        for cleaned: String,
        under hfModelsRoot: URL
    ) -> (folderName: String, url: URL)? {
        var folderName = "local_\(cleaned)"
        var dest = hfModelsRoot.appendingPathComponent(folderName)
        var suffix = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            folderName = "local_\(cleaned)-\(suffix)"
            dest = hfModelsRoot.appendingPathComponent(folderName)
            suffix += 1
        }
        guard ModelStoragePaths.isInside(root: hfModelsRoot, dest) else { return nil }
        return (folderName, dest)
    }

    private nonisolated static func isReadyModelRoot(_ dir: URL) -> Bool {
        guard LocalModelFileValidator.validateModelRoot(dir).isSupported else { return false }
        let fm = FileManager.default
        let isGGUF = LocalModelFileValidator.hasValidGGUFTextModel(in: dir)
            || LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir)
        if !isGGUF, fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) {
            let hasTokenizer = fm.fileExists(atPath: dir.appendingPathComponent("tokenizer.json").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("tokenizer_config.json").path)
            if !hasTokenizer { return false }
        }
        return true
    }

    nonisolated static func allGGUFFilesComplete(
        in dir: URL,
        isGGUFComplete: (URL) -> Bool = { LlamaCppVLM.ggufFileIsComplete($0) }
    ) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return true }
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "gguf" else { continue }
            let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            if isRegular, !isGGUFComplete(url) {
                return false
            }
        }
        return true
    }

    private nonisolated static func hasIncompleteGGUFFile(
        in dir: URL,
        isGGUFComplete: (URL) -> Bool
    ) -> Bool {
        !allGGUFFilesComplete(in: dir, isGGUFComplete: isGGUFComplete)
    }

    private nonisolated static func hasIncompleteSplitGGUF(in dir: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "gguf",
                  let split = LocalModelFileValidator.ggufSplitInfo(for: url.lastPathComponent) else {
                continue
            }
            let shards = LocalModelFileValidator.ggufSplitShards(for: url)
            if shards.count != split.shardCount || !shards.allSatisfy(LocalModelFileValidator.isValidGGUFFile) {
                return true
            }
        }
        return false
    }

    private nonisolated static func hasMissingSafetensorShards(in dir: URL) -> Bool {
        let indexURL = dir.appendingPathComponent("model.safetensors.index.json")
        guard let data = try? Data(contentsOf: indexURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let weightMap = json["weight_map"] as? [String: String] else {
            return false
        }
        let shards = Set(weightMap.values)
        return !shards.isEmpty && !shards.allSatisfy { shard in
            LocalModelFileValidator.isNonEmptyFile(dir.appendingPathComponent(shard))
        }
    }

    private nonisolated static func appendUnique(_ value: String, to list: inout [String]) {
        if !list.contains(value) { list.append(value) }
    }

    // MARK: - Helpers

    private func dirSize(at url: URL) -> Int64 {
        (try? FileManager.default.allocatedSizeOfDirectory(at: url)) ?? 0
    }

    /// If `dest` isn't itself a model root but contains one nested up to two
    /// levels down, replaces `dest`'s contents with that nested root so the
    /// model files sit at the top level.
    private nonisolated static func normalizeModelLayout(at dest: URL) {
        let fm = FileManager.default
        if isModelRoot(dest) { return }
        guard let found = findModelRoot(under: dest, maxDepth: 2), found != dest else { return }

        // Move the discovered root aside, then swap it in for `dest`.
        let tmp = dest.deletingLastPathComponent()
            .appendingPathComponent("__import_tmp_\(dest.lastPathComponent)")
        try? fm.removeItem(at: tmp)
        do {
            try fm.moveItem(at: found, to: tmp)
            try fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
        } catch {
            // `tmp` may hold the only copy of the imported model once `dest`
            // was removed — restore it instead of deleting it.
            if !fm.fileExists(atPath: dest.path), fm.fileExists(atPath: tmp.path) {
                try? fm.moveItem(at: tmp, to: dest)
            }
            print("[LocalImport] normalizeModelLayout failed: \(error)")
        }
    }

    private func normalizeModelLayout(at dest: URL) {
        Self.normalizeModelLayout(at: dest)
    }

    /// A directory is a model root if it holds an MLX `config.json`, a
    /// standalone text GGUF, or a complete GGUF VLM pair. Mirrors
    /// HFModelDownloadManager's readiness check.
    private nonisolated static func isModelRoot(_ dir: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) { return true }
        return hasGGUFPair(in: dir)
            || LocalModelFileValidator.hasValidGGUFTextModel(in: dir)
    }

    private nonisolated static func findModelRoot(under root: URL, maxDepth: Int) -> URL? {
        if isModelRoot(root) { return root }
        guard maxDepth > 0 else { return nil }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else { return nil }
        for entry in entries {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue {
                if let found = findModelRoot(under: entry, maxDepth: maxDepth - 1) {
                    return found
                }
            }
        }
        return nil
    }

    private nonisolated static func hasGGUFPair(in dir: URL) -> Bool {
        LocalModelFileValidator.hasCompleteGGUFVLMPair(in: dir)
    }

    /// Unzip via Foundation's Process bridge isn't available on iOS, so we use
    /// NSFileCoordinator + the system "Archive Utility" style approach via the
    /// `Compression` framework. For .zip with a simple flat structure this
    /// works; complex zips should be pre-extracted on macOS.
    private func unzip(_ archive: URL, to dest: URL) async throws {
        // iOS doesn't expose a simple zip API without a third-party lib.
        // Throw WITHOUT creating the destination — the old code mkdir'd `dest`
        // first and then threw, orphaning an empty folder. (Also unreachable
        // now that .zip is no longer an accepted type.)
        throw NSError(domain: "LocalImport", code: -1, userInfo: [
            NSLocalizedDescriptionKey:
                "Zip imports aren't supported on iOS yet. Please extract on macOS first, then re-import the folder."
        ])
    }
}

// MARK: - DocumentPickerWrapper
// SwiftUI bridge around UIDocumentPickerViewController.

/// Distinguishes folder imports (split GGUFs, MLX directories, GGUF + mmproj
/// pairs) from single-file imports (`.gguf`). iOS only enables folder selection
/// ("Open") when `forOpeningContentTypes` is `[.folder]` with `asCopy: false`.
enum LocalModelImportMode: String, Identifiable {
    case folder
    case file
    var id: String { rawValue }
}

struct LocalModelDocumentPicker: UIViewControllerRepresentable {

    var mode: LocalModelImportMode = .folder
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = mode == .folder ? [.folder] : [.item]
        // `asCopy: false` is required by UIKit to pick folders and also avoids
        // forcing a multi-GB copy into `tmp` before our disk-space preflight.
        // `LocalModelImportService.importModel(from:)` holds the security-scoped
        // access across the entire off-main copy.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types,
            asCopy: false
        )
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController,
                                 context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void
        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                             didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { onCancel(); return }
            onPick(url)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

// MARK: - LocalModelExportPicker
// Hands an installed model directory to the system document picker. The picker
// performs the copy directly to the user's chosen Files location, so the app
// does not create a second multi-gigabyte staging copy inside its sandbox.

struct LocalModelExportPicker: UIViewControllerRepresentable {

    let modelDirectory: URL
    let onComplete: () -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forExporting: [modelDirectory],
            asCopy: true
        )
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onComplete: () -> Void
        let onCancel: () -> Void

        init(onComplete: @escaping () -> Void, onCancel: @escaping () -> Void) {
            self.onComplete = onComplete
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            onComplete()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
