import XCTest
@testable import IOSLocalLLM

/// Host- and runtime-specific fit verdicts for models above the process ceiling.
///
/// On a Mac, llama.cpp streams oversized GGUFs from storage, so the macOnly
/// Qwen4-35B-A3B Q4_K_M / Q8_0 tier must be `.tight`, not `.over`. Every other
/// runtime holds its weights resident and keeps the hard `.over` verdict, and
/// iOS keeps it for GGUF too (Jetsam). Uses the pure verdict so both hosts are
/// covered whichever platform runs the suite.
final class MemoryAdvisorFitProbeTests: XCTestCase {

    /// Catalyst process ceiling measured on a 16 GB Mac mini.
    private let macCeiling: Int64 = 13_060_000_000

    func testOnlyGGUFStreamsPastTheCeilingOnMac() {
        for bytes: Int64 in [30_000_000_000, 46_000_000_000] {
            XCTAssertEqual(MemoryAdvisor.fit(footprint: bytes, available: macCeiling, runtime: .llamaCpp, isMacHost: true), .tight)
            XCTAssertEqual(MemoryAdvisor.fit(footprint: bytes, available: macCeiling, runtime: .mlx, isMacHost: true), .over)
            XCTAssertEqual(MemoryAdvisor.fit(footprint: bytes, available: macCeiling, runtime: nil, isMacHost: true), .over)
            XCTAssertEqual(MemoryAdvisor.fit(footprint: bytes, available: macCeiling, runtime: .llamaCpp, isMacHost: false), .over)
        }
        // Small streamed presets keep their comfortable verdict.
        XCTAssertEqual(MemoryAdvisor.fit(footprint: 2_600_000_000, available: macCeiling, runtime: .llamaCpp, isMacHost: true), .fits)
    }
}
