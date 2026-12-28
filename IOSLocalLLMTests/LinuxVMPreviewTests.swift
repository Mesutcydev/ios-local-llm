import MCPCore
import XCTest
@testable import IOSLocalLLM

@MainActor
final class LinuxVMPreviewTests: XCTestCase {
    private let server = MCPServerConfig(name: "VM", urlString: "https://vm.example.com/mcp")

    private func controller(allowed: Bool = true) -> LinuxVMPreviewController {
        LinuxVMPreviewController(
            makeClient: { _ in nil },
            allowedServer: { [server] _ in allowed ? server : nil },
            isConnected: { _ in true }
        )
    }

    func testStepNamesTheActionAndNeverTheTypedText() throws {
        let run = try XCTUnwrap(LinuxVMStep(id: UUID(), tool: "vm_exec", args: ["command": "  ls -la \n"]))
        XCTAssertEqual(run.kind, .run)
        XCTAssertEqual(run.detail, "ls -la")

        let typing = try XCTUnwrap(LinuxVMStep(
            id: UUID(), tool: "browser_type", args: ["selector": "#password", "text": "hunter2"]))
        XCTAssertEqual(typing.detail, "")
        XCTAssertFalse(String(describing: typing).contains("hunter2"))

        XCTAssertNil(LinuxVMStep(id: UUID(), tool: "web_search", args: ["query": "swift"]))
    }

    func testCardFollowsTheToolUntilThePersonPicksAFace() {
        let preview = controller()
        let first = UUID()
        preview.begin(id: first, serverID: server.id, tool: "vm_exec", args: ["command": "ls"], startsTurn: true)
        XCTAssertEqual(preview.face, .terminal)
        XCTAssertEqual(preview.step?.id, first)

        preview.begin(id: UUID(), serverID: server.id, tool: "browser_open", args: ["url": "http://localhost"], startsTurn: false)
        XCTAssertEqual(preview.face, .screen)
        preview.finish(id: first)   // a late finish must not clear the newer step
        XCTAssertNotNil(preview.step)

        preview.show(.terminal)
        preview.begin(id: UUID(), serverID: server.id, tool: "browser_click", args: [:], startsTurn: false)
        XCTAssertEqual(preview.face, .terminal)
        preview.begin(id: UUID(), serverID: server.id, tool: "browser_click", args: [:], startsTurn: true)
        XCTAssertEqual(preview.face, .screen)
    }

    func testClosingTheCardLastsUntilTheNextMessage() {
        let preview = controller()
        preview.begin(id: UUID(), serverID: server.id, tool: "vm_exec", args: [:], startsTurn: true)
        preview.dismiss()
        XCTAssertNil(preview.step)
        preview.begin(id: UUID(), serverID: server.id, tool: "vm_exec", args: [:], startsTurn: false)
        XCTAssertNil(preview.step)
        preview.begin(id: UUID(), serverID: server.id, tool: "vm_exec", args: [:], startsTurn: true)
        XCTAssertNotNil(preview.step)
    }

    func testNothingShowsWhenThePreviewIsTurnedOff() {
        let preview = controller(allowed: false)
        preview.begin(id: UUID(), serverID: server.id, tool: "vm_exec", args: [:], startsTurn: true)
        XCTAssertNil(preview.step)
    }

    func testPollingSlowsDownWhenNothingRuns() {
        func delay(_ running: Bool, _ controlling: Bool, _ idle: TimeInterval) -> Duration {
            LinuxVMPreviewController.pollDelay(isRunning: running, isControlling: controlling, sinceActivity: idle)
        }
        XCTAssertLessThan(delay(false, true, 0), delay(true, false, 0))
        XCTAssertLessThan(delay(true, false, 0), delay(false, false, 0))
        XCTAssertLessThan(delay(false, false, 0), delay(false, false, 120))
    }

    func testServersSavedBeforeThePreviewKeepItOn() throws {
        var saved = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(server)) as? [String: Any])
        saved["showsLivePreview"] = nil
        let old = try JSONDecoder().decode(MCPServerConfig.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertTrue(old.showsLivePreview)
    }

    func testDecodeRejectsNonJPEGData() async {
        // Minimal 1x1 PNG header/bytes must be rejected because only UTType.jpeg is permitted.
        let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let decodedPNG = await LinuxVMPreviewController.decode(pngSignature, maxPixel: 640)
        XCTAssertNil(decodedPNG)

        let decodedGarbage = await LinuxVMPreviewController.decode(Data("not an image".utf8), maxPixel: 640)
        XCTAssertNil(decodedGarbage)
    }

    func testRecheckServerAccessClosesWhenServerIsRemoved() {
        var allowed = true
        let preview = LinuxVMPreviewController(
            makeClient: { _ in nil },
            allowedServer: { [server] _ in allowed ? server : nil },
            isConnected: { _ in true }
        )
        preview.begin(id: UUID(), serverID: server.id, tool: "vm_exec", args: ["command": "ls"], startsTurn: true)
        XCTAssertNotNil(preview.step)

        allowed = false
        preview.recheckServerAccess()
        XCTAssertNil(preview.step)
        XCTAssertNil(preview.status)
        XCTAssertNil(preview.frame)
        XCTAssertFalse(preview.isPresented)
    }
}
