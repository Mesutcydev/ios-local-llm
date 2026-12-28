import XCTest
@testable import IOSLocalLLM

@MainActor
final class ModelReleaseCatalogTests: XCTestCase {
    private typealias Catalog = ModelReleaseCatalog

    /// A model without a date sinks to the bottom of every "newest first" list.
    func testEveryCatalogModelHasAReleaseDate() {
        let ids = AssistantModelCatalog.presets.map(\.id)
            + ImageGenerationService.catalog.map(\.id)
            + CoreAIZooCatalog.downloadableTextModels.map(\.id)
            + VoiceCatalogStore.shared.entries().filter(\.isDownloadEnabled).compactMap(\.legacyDownloadID)
        XCTAssertGreaterThan(ids.count, 40)
        XCTAssertEqual(ids.filter { Catalog.date(for: $0) == nil }, [])
    }

    private struct Model { let id: String; let size: Int64 }

    private func arrange(
        _ ids: [String], by sort: Catalog.Sort, minimum: Int = 0, now: String
    ) throws -> (current: [[String]], earlier: [[String]]) {
        let result = Catalog.arrange(
            ids.enumerated().map { Model(id: $1, size: Int64($0)) },
            by: sort, id: \.id, size: \.size, name: \.id, minimum: minimum,
            now: try Date(now + "T00:00:00Z", strategy: .iso8601)
        )
        return (result.current.map { $0.models.map(\.id) }, result.earlier.map { $0.models.map(\.id) })
    }

    func testNewestComesFirstAndOldModelsAreFolded() throws {
        let ids = ["gemma-2-2b", "stabilityai/sd-turbo", "phi-3.5-mini"]
        // Gemma 2: 2024-07-31, Phi 3.5: 2024-08-20, SD-Turbo: 2023-11-28
        let result = try arrange(ids, by: .newest, now: "2024-12-31")
        XCTAssertEqual(result.current, [["phi-3.5-mini"], ["gemma-2-2b"]])
        XCTAssertEqual(result.earlier, [["stabilityai/sd-turbo"]])

        let kept = try arrange(ids, by: .newest, minimum: 3, now: "2030-01-01")
        XCTAssertEqual(kept.current.count, 3)
        XCTAssertEqual(kept.earlier, [])
    }

    func testVersionsShareOneRowLedByTheBestFit() throws {
        let versions = ["whisper-base-multi", "whisper-small-multi"]
        let result = try arrange(versions + ["phi-3.5-mini"], by: .bestFit, minimum: 5, now: "2026-01-01")
        XCTAssertEqual(result.current, [versions, ["phi-3.5-mini"]])
        XCTAssertEqual(try arrange(["phi-3.5-mini"] + versions, by: .name, minimum: 5, now: "2026-01-01").current.count, 2)
    }

    func testSizesAreReadInEveryRegion() {
        XCTAssertEqual(ModelsManagerView.parseSizeToBytes("~1.39 GB"), 1_390_000_000)
        XCTAssertEqual(ModelsManagerView.parseSizeToBytes("1,39 GB"), 1_390_000_000)
        XCTAssertEqual(ModelsManagerView.parseSizeToBytes("82 MB"), 82_000_000)
    }

    func testNewLastsNinetyDays() throws {
        let release = try XCTUnwrap(Catalog.date(for: "phi-3.5-mini"))
        XCTAssertTrue(Catalog.isNew("phi-3.5-mini", now: release.addingTimeInterval(89 * 86_400)))
        XCTAssertFalse(Catalog.isNew("phi-3.5-mini", now: release.addingTimeInterval(91 * 86_400)))
        XCTAssertFalse(Catalog.isNew("no-such-model"))
        XCTAssertEqual(Catalog.label(for: "phi-3.5-mini", locale: Locale(identifier: "en_US")), "Aug 2024")
    }
}
