import Foundation

// MARK: - LocalModelFileValidator

enum LocalModelFileValidator {
    struct ValidationResult: Equatable {
        var isSupported: Bool
        var failures: [String]

        static let supported = ValidationResult(isSupported: true, failures: [])
    }

    static func validateModelRoot(_ dir: URL) -> ValidationResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir),
              isDir.boolValue else {
            return .init(isSupported: false, failures: ["Directory does not exist."])
        }

        if hasCompleteGGUFVLMPair(in: dir) || hasValidGGUFTextModel(in: dir) {
            return .supported
        }

        guard let files = recursiveFiles(in: dir) else {
            return .init(isSupported: false, failures: ["Could not enumerate model directory."])
        }

        let names = Set(files.map(\.lastPathComponent))
        let hasConfig = names.contains("config.json") || names.contains("model_index.json")
        let hasTokenizer = names.contains("tokenizer.json")
            || names.contains("tokenizer_config.json")
            || names.contains("vocab.json")
        let weightFiles = files.filter { isRecognizedWeightFile($0.lastPathComponent) }
        guard hasConfig || hasTokenizer else {
            return .init(isSupported: false, failures: ["Missing config.json or tokenizer companion file."])
        }
        guard !weightFiles.isEmpty else {
            return .init(isSupported: false, failures: ["Missing model weights."])
        }
        let emptyWeights = weightFiles.filter { !isNonEmptyFile($0) }
        guard emptyWeights.isEmpty else {
            return .init(
                isSupported: false,
                failures: emptyWeights.map { "\($0.lastPathComponent) is empty." }
            )
        }
        if let shardFailure = validateSafetensorShards(in: dir, files: files) {
            return .init(isSupported: false, failures: [shardFailure])
        }
        return .supported
    }

    /// True when `dir` holds a model the MLX/safetensors **text** loader can
    /// actually load. Stricter than `validateModelRoot` on purpose: the
    /// swift-transformers `Hub.loadConfig` path hard-requires `tokenizer.json`
    /// and throws `configurationMissing("tokenizer.json")` without it — even
    /// when `config.json`, `tokenizer_config.json`, and weights are all present.
    /// `validateModelRoot` deliberately accepts a `tokenizer_config.json` /
    /// `vocab.json` companion as "has a tokenizer", so a snapshot missing only
    /// `tokenizer.json` passed as usable and was then loaded as a LOCAL
    /// directory (giving the loader no chance to fetch the missing file) — the
    /// "Qwen3-4B failed to load: Required configuration file missing:
    /// tokenizer.json" regression. GGUF models embed their tokenizer, so
    /// they're exempt. Callers that resolve a *pre-staged* MLX text model must
    /// use this, not the generic validator, so a tokenizer-less dir is rejected
    /// and the loader falls back to the repo-id config (HubApi then re-fetches
    /// only the missing file).
    static func isUsableMLXTextModelDirectory(_ dir: URL) -> Bool {
        guard validateModelRoot(dir).isSupported else { return false }
        if hasValidGGUFTextModel(in: dir) { return true }  // GGUF embeds its tokenizer
        guard let files = recursiveFiles(in: dir) else { return false }
        let names = Set(files.map { $0.lastPathComponent.lowercased() })
        return names.contains("tokenizer.json")
    }

    static func hasCompleteGGUFVLMPair(in dir: URL) -> Bool {
        ggufLLM(in: dir) != nil && ggufProjector(in: dir) != nil
    }

    /// True when `name` names a multimodal projector GGUF (`mmproj-*.gguf` or
    /// `*-mmproj-*.gguf`).
    static func isGGUFProjectorName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix("mmproj") { return true }
        return ggufNameTokens(lower).contains("mmproj")
    }

    /// True when `name` identifies a non-standalone companion GGUF that cannot
    /// load as a chat LLM on its own (multimodal projectors, speculative
    /// decoding drafters that require a target context, or standalone imatrix
    /// files).
    static func isAuxiliaryGGUFName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if isGGUFProjectorName(lower) || lower == "imatrix.gguf" { return true }
        let tokens = ggufNameTokens(lower)
        // Calibration files start or end with `imatrix` (e.g. `imatrix.gguf`,
        // `imatrix_unsloth.gguf_file.gguf`, `Qwen4-35B-A3B-imatrix.gguf`),
        // whereas `Model-imatrix-Q4_K_M.gguf` is a normal imatrix-quantized LLM.
        if tokens.first == "imatrix" || tokens.last == "imatrix" { return true }
        let auxiliaryTokens: Set<String> = [
            "dspark", "dflash", "dflash2", "eagle3", "lilicorr", "mtp",
        ]
        if tokens.contains(where: auxiliaryTokens.contains) { return true }
        if containsTokenSequence(tokens, ["eagle", "3"])
            || containsTokenSequence(tokens, ["gemma4", "assistant"])
            || containsTokenSequence(tokens, ["gemma", "4", "assistant"]) {
            return true
        }
        return false
    }

    /// Soft deprioritization for companion-like names (`draft`, `drafter`,
    /// `lora`, `adapter`) when a folder or repo also ships a primary LLM GGUF.
    static func isDeprioritizedGGUFName(_ name: String) -> Bool {
        let tokens = ggufNameTokens(name.lowercased())
        let deprioritized: Set<String> = ["draft", "drafter", "lora", "adapter"]
        return tokens.contains(where: deprioritized.contains)
    }

    /// True for llama.cpp GGUF architectures that cannot create a standalone
    /// context without a target model (`ctx_other`) or are vision projectors.
    static func isNonStandaloneGGUFArchitecture(_ architecture: String) -> Bool {
        switch architecture.lowercased() {
        case "dflash", "eagle3", "gemma4-assistant", "clip":
            return true
        default:
            return false
        }
    }

    /// True for GGUF `general.type` values that are not standalone models.
    static func isNonStandaloneGGUFType(_ type: String) -> Bool {
        switch type.lowercased() {
        case "adapter", "imatrix":
            return true
        default:
            return false
        }
    }

    private static func ggufNameTokens(_ name: String) -> [String] {
        let stem = name.hasSuffix(".gguf") ? String(name.dropLast(5)) : name
        return stem
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
            .map(String.init)
    }

    private static func containsTokenSequence(_ tokens: [String], _ sequence: [String]) -> Bool {
        guard !sequence.isEmpty, tokens.count >= sequence.count else { return false }
        for start in 0...(tokens.count - sequence.count) {
            if Array(tokens[start..<(start + sequence.count)]) == sequence {
                return true
            }
        }
        return false
    }

    /// First valid standalone LLM-weights GGUF (excluding projectors and
    /// non-standalone companion/draft GGUFs) anywhere under `dir`, or nil.
    /// Single source of truth for the GGUF load path: the readiness probe
    /// (`hasCompleteGGUFVLMPair`, `hasValidGGUFTextModel`) and the loaders
    /// route through this, so a repo whose weights sit in a subfolder — or
    /// ship alongside a speculative drafter such as DSpark — always resolves
    /// the real LLM. When supplied, `allowedFiles` restricts resolution to
    /// exact package paths.
    static func ggufLLM(in dir: URL, allowedFiles: [String]? = nil) -> URL? {
        firstValidGGUF(
            in: dir,
            allowedFiles: allowedFiles,
            where: { allowedFiles != nil ? !isGGUFProjectorName($0) : !isAuxiliaryGGUFName($0) },
            validator: isValidStandaloneGGUFLLM
        )
    }

    /// True when `name` names a DFlash / DFlash2 speculative drafter GGUF.
    static func isDFlashDrafterName(_ name: String) -> Bool {
        let tokens = ggufNameTokens(name.lowercased())
        return tokens.contains("dflash") || tokens.contains("dflash2")
    }

    /// True when `url` is a valid GGUF file carrying DFlash metadata (or a
    /// magic-only test stub whose filename identifies a DFlash drafter).
    static func isValidDFlashDrafterGGUF(_ url: URL) -> Bool {
        guard isValidGGUFFile(url) else { return false }
        if let meta = ggufHeaderMetadata(at: url), let arch = meta.architecture {
            return arch.lowercased() == "dflash"
        }
        return isDFlashDrafterName(url.lastPathComponent)
    }

    /// First valid DFlash / DFlash2 speculative drafter GGUF under `dir`, or nil.
    /// Curated presets pass explicit relative paths in `allowedFiles`; user-imported
    /// folders pass `nil` to discover drop-in drafters by filename and header.
    static func ggufDFlashDrafter(in dir: URL, allowedFiles: [String]? = nil) -> URL? {
        if let allowedFiles {
            return allowedFiles.compactMap { path -> URL? in
                guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
                let url = dir.appendingPathComponent(path)
                guard url.pathExtension.lowercased() == "gguf" else { return nil }
                return url
            }.first(where: isValidDFlashDrafterGGUF)
        }
        guard let files = recursiveFiles(in: dir) else { return nil }
        return files
            .filter { url in
                url.pathExtension.lowercased() == "gguf"
                    && isDFlashDrafterName(url.lastPathComponent)
            }
            .sorted { lhs, rhs in
                let lhsRank = ggufQuantizationRank(lhs.lastPathComponent)
                let rhsRank = ggufQuantizationRank(rhs.lastPathComponent)
                return lhsRank != rhsRank
                    ? lhsRank < rhsRank
                    : lhs.lastPathComponent < rhs.lastPathComponent
            }
            .first(where: isValidDFlashDrafterGGUF)
    }

    /// First valid vision-projector GGUF (`mmproj-*.gguf` or `*-mmproj-*.gguf`)
    /// under `dir`, or nil.
    static func ggufProjector(in dir: URL, allowedFiles: [String]? = nil) -> URL? {
        firstValidGGUF(
            in: dir,
            allowedFiles: allowedFiles,
            where: isGGUFProjectorName,
            validator: isValidGGUFFile
        )
    }

    /// Shared recursive, case-insensitive GGUF finder. `nameMatches` receives
    /// the lowercased filename. A folder can hold several quantizations of
    /// one model; directory order is unspecified, so candidates are ranked
    /// (primary before draft-like names, 4-bit first, then by name) to load
    /// the same file every time. Curated packages instead resolve their
    /// explicit paths in catalog order.
    private static func firstValidGGUF(
        in dir: URL,
        allowedFiles: [String]?,
        where nameMatches: (String) -> Bool,
        validator: (URL) -> Bool
    ) -> URL? {
        // Curated packages specify exact relative paths. Never substitute an
        // imported or older quantization when the selected file is missing.
        if let allowedFiles {
            return allowedFiles.compactMap { path -> URL? in
                guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
                let url = dir.appendingPathComponent(path)
                guard url.pathExtension.lowercased() == "gguf",
                      nameMatches(url.lastPathComponent.lowercased()) else { return nil }
                return url
            }.first(where: validator)
        }
        guard let files = recursiveFiles(in: dir) else { return nil }
        return files
            .filter { url in
                url.pathExtension.lowercased() == "gguf"
                    && nameMatches(url.lastPathComponent.lowercased())
            }
            .sorted { lhs, rhs in
                let lhsDepri = isDeprioritizedGGUFName(lhs.lastPathComponent)
                let rhsDepri = isDeprioritizedGGUFName(rhs.lastPathComponent)
                if lhsDepri != rhsDepri { return !lhsDepri }
                let lhsRank = ggufQuantizationRank(lhs.lastPathComponent)
                let rhsRank = ggufQuantizationRank(rhs.lastPathComponent)
                return lhsRank != rhsRank
                    ? lhsRank < rhsRank
                    : lhs.lastPathComponent < rhs.lastPathComponent
            }
            .first(where: validator)
    }

    /// Quantizations in the order a phone should prefer them: 4-bit keeps
    /// quality while fitting the per-app memory limit.
    private static let ggufQuantizationPreference = [
        "q4_k_m", "q4_0", "q4_k_s", "q5_k_m", "q5_k_s", "q6_k", "q8_0",
    ]

    /// The preferred-quantization tag in `name`, if it carries one.
    static func ggufQuantizationTag(_ name: String) -> String? {
        let lower = name.lowercased()
        return ggufQuantizationPreference.first(where: lower.contains)
    }

    /// Lower is better; names without a known tag rank last.
    static func ggufQuantizationRank(_ name: String) -> Int {
        ggufQuantizationTag(name).flatMap(ggufQuantizationPreference.firstIndex(of:))
            ?? ggufQuantizationPreference.count
    }

    static func hasValidGGUFTextModel(in dir: URL) -> Bool {
        ggufLLM(in: dir) != nil
    }

    /// Parsed `-00001-of-00003.gguf` shard coordinates for multi-file GGUFs
    /// (such as Qwen4-35B-A3B). Single-file GGUFs return nil.
    struct GGUFSplitInfo: Equatable {
        let prefix: String
        let shardIndex: Int
        let shardCount: Int
        let digitWidth: Int
        let suffix: String
    }

    static func ggufSplitInfo(for filename: String) -> GGUFSplitInfo? {
        guard let regex = try? NSRegularExpression(
            pattern: #"^(.*)-(\d{5})-of-(\d{5})(\.gguf)$"#,
            options: [.caseInsensitive]
        ) else { return nil }
        let range = NSRange(filename.startIndex..., in: filename)
        guard let match = regex.firstMatch(in: filename, range: range),
              match.numberOfRanges == 5,
              let prefixRange = Range(match.range(at: 1), in: filename),
              let indexRange = Range(match.range(at: 2), in: filename),
              let countRange = Range(match.range(at: 3), in: filename),
              let suffixRange = Range(match.range(at: 4), in: filename),
              let shardIndex = Int(filename[indexRange]),
              let shardCount = Int(filename[countRange]),
              shardIndex >= 1, shardCount >= 1, shardIndex <= shardCount else {
            return nil
        }
        return GGUFSplitInfo(
            prefix: String(filename[prefixRange]),
            shardIndex: shardIndex,
            shardCount: shardCount,
            digitWidth: filename[indexRange].count,
            suffix: String(filename[suffixRange])
        )
    }

    /// All on-disk shard URLs belonging to `url`. Returns `[url]` for
    /// single-file GGUFs, and shards `1...N` in order for split GGUFs so
    /// memory admission and disk sizing account for every shard (not only the
    /// small 00001 metadata shard).
    static func ggufSplitShards(for url: URL) -> [URL] {
        guard let split = ggufSplitInfo(for: url.lastPathComponent) else {
            return [url]
        }
        let parent = url.deletingLastPathComponent()
        return (1...split.shardCount).map { idx in
            let indexStr = String(format: "%0*d", split.digitWidth, idx)
            let countStr = String(format: "%0*d", split.digitWidth, split.shardCount)
            return parent.appendingPathComponent("\(split.prefix)-\(indexStr)-of-\(countStr)\(split.suffix)")
        }
    }

    /// True when `url` is a valid GGUF file that can run as a standalone LLM
    /// (not a projector, speculative drafter, MTP sidecar, LoRA adapter, or
    /// imatrix file). For split GGUFs (`-00001-of-0000N.gguf`), only shard 1
    /// is a valid load entry point and every shard 1...N must exist and carry
    /// a valid GGUF header.
    static func isValidStandaloneGGUFLLM(_ url: URL) -> Bool {
        guard isValidGGUFFile(url),
              !isAuxiliaryGGUFName(url.lastPathComponent) else { return false }
        if let split = ggufSplitInfo(for: url.lastPathComponent) {
            guard split.shardIndex == 1 else { return false }
            let shards = ggufSplitShards(for: url)
            guard shards.allSatisfy(isValidGGUFFile) else { return false }
        }
        if let meta = ggufHeaderMetadata(at: url) {
            if let arch = meta.architecture, isNonStandaloneGGUFArchitecture(arch) {
                return false
            }
            if let type = meta.type, isNonStandaloneGGUFType(type) {
                return false
            }
        }
        return true
    }

    struct GGUFHeaderMetadata: Equatable {
        let architecture: String?
        let type: String?
    }

    /// Lightweight pure-Foundation GGUF v2/v3 header scan for
    /// `general.architecture` and `general.type`. Returns `nil` for minimal
    /// magic-only stubs or malformed headers so callers fall back to filename
    /// checks without failing on test fixtures.
    static func ggufHeaderMetadata(at url: URL) -> GGUFHeaderMetadata? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_536), data.count >= 24 else { return nil }
        guard data[0] == 0x47, data[1] == 0x47, data[2] == 0x55, data[3] == 0x46 else { return nil }

        func readUInt32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset <= data.count - 4 else { return nil }
            return UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }
        func readUInt64(_ offset: Int) -> UInt64? {
            guard let lo = readUInt32(offset), let hi = readUInt32(offset + 4) else { return nil }
            return UInt64(lo) | (UInt64(hi) << 32)
        }
        func readString(_ offset: inout Int) -> String? {
            guard let rawLen = readUInt64(offset), rawLen <= UInt64(data.count) else { return nil }
            let len = Int(rawLen)
            offset += 8
            guard offset <= data.count - len else { return nil }
            let str = String(decoding: data[offset..<(offset + len)], as: UTF8.self)
            offset += len
            return str
        }
        func scalarByteWidth(_ valueType: UInt32) -> Int? {
            switch valueType {
            case 0, 1, 7: return 1      // UINT8, INT8, BOOL
            case 2, 3: return 2         // UINT16, INT16
            case 4, 5, 6: return 4      // UINT32, INT32, FLOAT32
            case 10, 11, 12: return 8   // UINT64, INT64, FLOAT64
            default: return nil
            }
        }
        func skipValue(type valueType: UInt32, offset: inout Int) -> Bool {
            if let width = scalarByteWidth(valueType) {
                guard offset <= data.count - width else { return false }
                offset += width
                return true
            }
            if valueType == 8 { // STRING
                return readString(&offset) != nil
            }
            if valueType == 9 { // ARRAY
                guard let elemType = readUInt32(offset),
                      let rawCount = readUInt64(offset + 4) else { return false }
                offset += 12
                if let width = scalarByteWidth(elemType) {
                    let (bytes, overflow) = rawCount.multipliedReportingOverflow(by: UInt64(width))
                    guard !overflow, bytes <= UInt64(data.count - offset) else { return false }
                    offset += Int(bytes)
                    return true
                }
                guard rawCount <= 256 else { return false }
                for _ in 0..<Int(rawCount) {
                    guard skipValue(type: elemType, offset: &offset) else { return false }
                }
                return true
            }
            return false
        }

        guard let version = readUInt32(4), version == 2 || version == 3,
              let kvCount = readUInt64(16) else { return nil }

        var offset = 24
        var architecture: String?
        var type: String?
        let limit = Int(min(kvCount, 256))
        for _ in 0..<limit {
            guard let key = readString(&offset),
                  let valueType = readUInt32(offset) else { break }
            offset += 4
            if key == "general.architecture", valueType == 8 {
                guard let value = readString(&offset) else { break }
                architecture = value
            } else if key == "general.type", valueType == 8 {
                guard let value = readString(&offset) else { break }
                type = value
            } else {
                guard skipValue(type: valueType, offset: &offset) else { break }
            }
            if architecture != nil && type != nil { break }
        }
        guard architecture != nil || type != nil else { return nil }
        return GGUFHeaderMetadata(architecture: architecture, type: type)
    }

    static func isValidGGUFFile(_ url: URL) -> Bool {
        guard isNonEmptyFile(url),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        return data == Data([0x47, 0x47, 0x55, 0x46]) // "GGUF"
    }

    static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return false }
        return size.int64Value > 0
    }

    private static func recursiveFiles(in dir: URL) -> [URL]? {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                files.append(url)
            }
        }
        return files
    }

    private static func isRecognizedWeightFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".safetensors")
            || lower.hasSuffix(".npz")
            || lower.hasSuffix(".bin")
    }

    private static func validateSafetensorShards(in dir: URL, files: [URL]) -> String? {
        guard let indexURL = files.first(where: { $0.lastPathComponent == "model.safetensors.index.json" }) else {
            return nil
        }
        guard let required = requiredSafetensorShards(indexURL: indexURL), !required.isEmpty else {
            return nil
        }
        let present = Set(files.map(\.lastPathComponent))
        let missing = required.subtracting(present)
        if missing.isEmpty { return nil }
        return "Missing safetensor shard(s): \(missing.sorted().joined(separator: ", "))."
    }

    private static func requiredSafetensorShards(indexURL: URL) -> Set<String>? {
        guard
            let data = try? Data(contentsOf: indexURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let weightMap = json["weight_map"] as? [String: String]
        else { return nil }
        return Set(weightMap.values)
    }
}
