import Foundation

/// When each catalogued model came out, and which entries are versions of one
/// model. The Models screen sorts, groups and folds older models from this.
///
/// Add a line for every model you add to a catalog; a unit test fails without
/// one. Use the maker's release date, or the creation date of the maker's
/// Hugging Face repository. A conversion keeps the original model's date.
enum ModelReleaseCatalog {
    /// (yyyy-MM-dd, catalog IDs that are versions of the same model), newest first.
    static let releases: [(date: String, ids: [String])] = [
        ("2026-12-17", ["pack-of-pups-q2k-gguf", "pack-of-pups-q2k-dflash2-gguf"]),
        ("2026-12-03", ["qwen4-35b-a3b-iq1-gguf", "qwen4-35b-a3b-iq1-dflash2-gguf",
                        "qwen4-35b-a3b-iq2-gguf", "qwen4-35b-a3b-iq2-dflash2-gguf",
                        "qwen4-35b-a3b-iq3-gguf",
                        "qwen4-35b-a3b-gguf", "qwen4-35b-a3b-dflash2-gguf",
                        "qwen4-35b-a3b-q8-gguf",
                        "qwen4-35b-a3b-nvfp4-gguf", "qwen4-35b-a3b-nvfp4-dflash2-gguf",
                        "qwen4-35b-a3b-nvfp4-fast-gguf",
                        "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf"]),
        ("2026-11-24", ["bonsai-2.5-27b-ternary-gguf"]),
        ("2026-11-18", ["minicpm5-15b-a2.5b-gguf"]),
        ("2026-10-28", ["paradee-8m"]),
        ("2026-10-23", ["lfm3-1.7b-gguf", "lfm3-1.7b-dflash2-gguf"]),
        ("2026-10-21", ["lfm3-omni-2b-gguf"]),
        ("2026-10-19", ["LiquidAI/LFM3-VL-2B-GGUF", "LiquidAI/LFM3-VL-2B-DFlash2-GGUF"]),
        ("2026-09-08", ["lfm3-audio-2b-gguf"]),
        ("2026-09-06", ["zoo-minicpm5-2b"]),
        ("2026-07-21", ["zoo-nanbeige42-3b"]),
        ("2026-07-04", ["bonsai-27b-1bit", "bonsai-27b-ternary"]),
        ("2026-06-21", ["ornith-1.0-9b-4bit"]),
        ("2026-06-03", ["mlx-community/gemma-4-12B-it-4bit"]),
        ("2026-05-21", ["zoo-minicpm5-1b"]),
        ("2026-05-06", ["supertonic-3"]),
        ("2026-04-14", ["bonsai-1.7b-1bit", "bonsai-1.7b-ternary"]),
        ("2026-04-13", ["bonsai-8b-1bit", "bonsai-8b-ternary"]),
        ("2026-04-13", ["bonsai-4b-1bit", "bonsai-4b-ternary"]),
        ("2026-02-28", ["zoo-qwen35-0.8b"]),
        ("2026-02-28", ["zoo-qwen35-2b"]),
        ("2026-02-19", ["tts.kitten.mini.0_8", "tts.kitten.micro.0_8", "tts.kitten.nano.0_8.int8"]),
        ("2026-02-10", ["zoo-nanbeige41-3b"]),
        ("2025-10-21", ["mlx-community/Qwen3-VL-2B-Instruct-4bit"]),
        ("2025-10-15", ["mlx-community/Qwen3-VL-4B-Instruct-4bit"]),
        ("2025-10-07", ["zoo-granite-4.0-h-1b"]),
        ("2025-08-06", ["qwen3-4b-2507", "qwen3-4b-2507-8bit"]),
        ("2025-08-06", ["qwen3-4b-thinking-2507"]),
        ("2025-04-28", ["qwen3-8b"]),
        ("2025-04-28", ["qwen3-4b"]),
        ("2025-04-28", ["qwen3-1.7b"]),
        ("2025-04-28", ["qwen3-0.6b"]),
        ("2025-04-28", ["zoo-qwen3-4b-official-ios"]),
        ("2025-04-28", ["zoo-qwen3-1.7b-official-ios-gpu"]),
        ("2025-04-28", ["zoo-qwen3-0.6b-official-ios"]),
        ("2025-03-12", ["ggml-org/gemma-3-4b-it-GGUF"]),
        ("2025-02-20", ["ggml-org/SmolVLM2-500M-Video-Instruct-GGUF"]),
        ("2024-12-26", ["kokoro-82m"]),
        ("2024-11-06", ["zoo-qwen25-coder-0.5b"]),
        ("2024-10-01", ["whisper-large-v3-turbo"]),
        ("2024-09-25", ["llama-3.2-3b"]),
        ("2024-09-25", ["llama-3.2-1b"]),
        ("2024-09-18", ["qwen2.5-7b"]),
        ("2024-09-18", ["qwen2.5-1.5b"]),
        ("2024-09-18", ["qwen2.5-0.5b"]),
        ("2024-09-18", ["qwen2.5-coder-1.5b"]),
        ("2024-09-18", ["zoo-qwen25-coder-1.5b"]),
        ("2024-09-18", ["zoo-qwen25-math-1.5b"]),
        ("2024-09-18", ["zoo-qwen25-1.5b-instruct"]),
        ("2024-09-18", ["zoo-qwen25-0.5b-instruct"]),
        ("2024-08-20", ["phi-3.5-mini"]),
        ("2024-07-31", ["gemma-2-2b"]),
        ("2023-11-30", ["segmind/Segmind-Vega"]),
        ("2023-11-28", ["stabilityai/sdxl-turbo"]),
        ("2023-11-28", ["stabilityai/sd-turbo"]),
        ("2023-10-19", ["segmind/SSD-1B"]),
        ("2023-08-26", ["Lykon/dreamshaper-8"]),
        ("2022-12-07", ["stabilityai/stable-diffusion-2-1-base"]),
        ("2022-10-20", ["stable-diffusion-v1-5/stable-diffusion-v1-5"]),
        ("2022-09-21", ["whisper-small-multi", "whisper-base-multi", "whisper-base-en"]),
    ]

    private static let index: [String: (date: Date, family: String)] = {
        let format = Date.ISO8601FormatStyle().year().month().day()
        var index: [String: (date: Date, family: String)] = [:]
        for release in releases {
            guard let date = try? format.parse(release.date) else { continue }
            for id in release.ids { index[id] = (date, release.ids[0]) }
        }
        return index
    }()

    private static let day: TimeInterval = 86_400

    static func date(for id: String) -> Date? { index[id]?.date }

    /// Orders newest first; unknown dates go last.
    static func isNewer(_ id: String, than other: String) -> Bool {
        (date(for: id) ?? .distantPast) > (date(for: other) ?? .distantPast)
    }

    /// Out for less than three months.
    static func isNew(_ id: String, now: Date = Date()) -> Bool {
        date(for: id).map { now.timeIntervalSince($0) < 90 * day } ?? false
    }

    /// Out for more than a year.
    static func isEarlier(_ id: String, now: Date = Date()) -> Bool {
        date(for: id).map { now.timeIntervalSince($0) > 365 * day } ?? false
    }

    /// "Dec 2026"
    static func label(for id: String, locale: Locale) -> String? {
        date(for: id)?.formatted(
            Date.FormatStyle(locale: locale, timeZone: .gmt).month(.abbreviated).year()
        )
    }

    // MARK: Arranging a section

    enum Sort: String, CaseIterable, Identifiable {
        case newest, bestFit, smallest, name
        var id: String { rawValue }

        var title: String {
            switch self {
            case .newest: "Newest first"
            case .bestFit: "Best for this device"
            case .smallest: "Smallest first"
            case .name: "Name"
            }
        }

        var symbol: String {
            switch self {
            case .newest: "calendar"
            case .bestFit: "checkmark.seal"
            case .smallest: "internaldrive"
            case .name: "textformat"
            }
        }
    }

    /// The versions of one model. The first is the one to show.
    struct Group<Model>: Identifiable {
        let id: String
        let models: [Model]
        var lead: Model { models[0] }
    }

    /// Groups versions, sorts the groups, and splits off models older than a
    /// year. `ranked` is best-for-this-device first, which decides the version
    /// that leads a group. At least `minimum` models stay in view, so a list
    /// of only older models never looks empty.
    static func arrange<Model>(
        _ ranked: [Model],
        by sort: Sort,
        id: (Model) -> String,
        size: (Model) -> Int64,
        name: (Model) -> String,
        minimum: Int = 3,
        now: Date = Date()
    ) -> (current: [Group<Model>], earlier: [Group<Model>]) {
        var order: [String] = []
        var members: [String: [Model]] = [:]
        for model in ranked {
            let family = index[id(model)]?.family ?? id(model)
            if members[family] == nil { order.append(family) }
            members[family, default: []].append(model)
        }
        let groups = order.map { Group(id: $0, models: members[$0] ?? []) }

        // `sorted` is stable, so ties keep the best-for-this-device order.
        let newest = groups.sorted { isNewer($0.id, than: $1.id) }
        let kept = Set(newest.prefix(minimum).map(\.id))
        let sorted: [Group<Model>] = switch sort {
        case .newest: newest
        case .bestFit: groups
        case .smallest: groups.sorted { size($0.lead) < size($1.lead) }
        case .name: groups.sorted { name($0.lead).localizedStandardCompare(name($1.lead)) == .orderedAscending }
        }
        func isFolded(_ group: Group<Model>) -> Bool {
            isEarlier(group.id, now: now) && !kept.contains(group.id)
        }
        return (sorted.filter { !isFolded($0) }, sorted.filter(isFolded))
    }
}
