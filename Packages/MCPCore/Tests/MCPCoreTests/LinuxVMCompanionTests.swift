import Foundation
import Testing
@testable import MCPCore

@Suite("Linux VM companion")
struct LinuxVMCompanionTests {
    private let endpoint = URL(string: "http://127.0.0.1:7740/mcp")!

    private func client(id: String, header: String = "Bearer secret") -> LinuxVMCompanionClient {
        LinuxVMCompanionClient(
            endpointURL: endpoint,
            allowInsecureLANHTTP: true,
            pinnedFingerprint: nil,
            sessionConfiguration: MockURLProtocol.makeSessionConfiguration(id: id),
            authHeaderProvider: { ["Authorization": header] }
        )
    }

    private static func reply(_ request: URLRequest, _ code: Int, _ body: String, _ headers: [String: String] = [:]) -> (HTTPURLResponse, [Data]) {
        (HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!, [Data(body.utf8)])
    }

    /// Runs against a real vzrmcp server, only when `VZRMCP_TEST_URL` and
    /// `VZRMCP_TEST_TOKEN` are set. It starts and stops that server's VM.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VZRMCP_TEST_URL"] != nil), .timeLimit(.minutes(3)))
    func previewsARealServer() async throws {
        let environment = ProcessInfo.processInfo.environment
        let url = try #require(URL(string: environment["VZRMCP_TEST_URL"] ?? ""))
        let auth: MCPAuthHeaderProvider = { ["Authorization": "Bearer \(environment["VZRMCP_TEST_TOKEN"] ?? "")"] }
        let mcp = MCPClient(
            configuration: MCPClientConfiguration(endpointURL: url, allowInsecureLANHTTP: true),
            authHeaderProvider: auth)
        let vm = LinuxVMCompanionClient(
            endpointURL: url, allowInsecureLANHTTP: true, pinnedFingerprint: nil, authHeaderProvider: auth)
        _ = try await mcp.connect()
        #expect(LinuxVMTool.serverHostsVM(toolNames: try await mcp.listTools().map(\.name)))
        try await vm.validate()

        _ = try await mcp.callTool(name: "vm_start")
        var status = try await vm.status()
        while status.state != .running {
            try await Task.sleep(for: .seconds(1))
            status = try await vm.status()
        }
        _ = try await mcp.callTool(name: "vm_exec", arguments: .object(["command": .string("echo preview-check")]))
        #expect(try await vm.status().history.last?.output.contains("preview-check") == true)

        // The VM's network can still be coming up just after it started.
        for _ in 0..<10 {
            let opened = try await mcp.callTool(
                name: "browser_open", arguments: .object(["url": .string("https://example.com")]))
            if opened.isError != true { break }
            try await Task.sleep(for: .seconds(1))
        }
        let script = "(() => { document.title = 'Check'; document.onclick = () => { document.title = 'Tapped' } })()"
        _ = try await mcp.callTool(name: "browser_eval", arguments: .object(["script": .string(script)]))
        guard case .image(let jpeg, let etag) = try await vm.frame(width: 640, etag: nil) else {
            Issue.record("No frame"); return
        }
        #expect(jpeg.starts(with: [0xFF, 0xD8]))
        #expect(try await vm.frame(width: 640, etag: etag) == .notModified)

        let grant = try await vm.requestControl()
        try await vm.send(.tap(x: 500, y: 500), token: grant.token)
        try await Task.sleep(for: .seconds(1))
        #expect(try await vm.status().pageTitle == "Tapped")
        await #expect(throws: LinuxVMCompanionClient.Failure.denied) {
            try await vm.send(.reload, token: "wrong")
        }

        _ = try await mcp.callTool(name: "vm_stop")
        #expect(try await vm.status().state != .running)
        await mcp.disconnect()
    }

    @Test func classifiesOnlyTheVMFamily() {
        #expect(LinuxVMTool.surface(for: "vm_exec") == .terminal)
        #expect(LinuxVMTool.surface(for: "browser_open") == .screen)
        #expect(LinuxVMTool.surface(for: "vm_start") == .machine)
        #expect(LinuxVMTool.surface(for: "phone_tap") == nil)
        // Playwright MCP also has browser_click, but no vm_status.
        #expect(!LinuxVMTool.serverHostsVM(toolNames: ["browser_click", "browser_type"]))
        #expect(LinuxVMTool.serverHostsVM(toolNames: ["vm_status", "browser_click"]))
    }

    @Test func companionStaysOnTheServersOrigin() {
        func base(_ s: String) -> String { LinuxVMCompanionClient.companionBase(for: URL(string: s)!).absoluteString }
        #expect(base("https://mac.local:7740/mcp") == "https://mac.local:7740/api/v1/vm")
        #expect(base("https://mac.local:7740/mcp/?token=x#y") == "https://mac.local:7740/api/v1/vm")
        #expect(base("https://example.com/proxy/mcp") == "https://example.com/proxy/api/v1/vm")
        #expect(base("http://10.0.0.2:7740") == "http://10.0.0.2:7740/api/v1/vm")
    }

    @Test func parsesTheServersStatus() throws {
        let json = #"""
        {"ok":true,"runtime":{"available":true},"machine":{"state":"running","detail":"Up","cpus":2,"memory_mb":2048,
        "browser_url":"https://example.com/","browser_title":" Example Domain ","screen_available":true,"screen_rev":1766400000123,
        "history":[{"at":1766400000.5,"source":"mcp","command":"uname -a","exit_code":0,"duration_ms":41,"timed_out":false,"ok":true,"output":"Linux"},
                   {"at":1766400001.5,"source":"browser","command":"open example.com","exit_code":null,"duration_ms":900,"ok":true,"output":""}]}}
        """#
        let status = try #require(LinuxVMStatus(data: Data(json.utf8)))
        #expect(status.state == .running && status.hasScreen && !status.isBusy)
        #expect(status.pageTitle == "Example Domain")
        #expect(status.screenRevision == 1_766_400_000_123)
        #expect(status.history.map(\.command) == ["uname -a", "open example.com"])
        #expect(status.history[0].exitCode == 0 && status.history[1].exitCode == nil)
    }

    @Test func statusSurvivesMissingAndHostileValues() throws {
        let blank = try #require(LinuxVMStatus(data: Data(#"{"machine":{"state":"warming_up","cpus":1e300,"browser_url":"about:blank"}}"#.utf8)))
        #expect(blank.state == .unknown && blank.cpus == 0 && blank.pageURL.isEmpty && !blank.hasScreen)
        #expect(LinuxVMStatus(data: Data(#"{"error":"nope"}"#.utf8)) == nil)
        #expect(LinuxVMStatus(data: Data("<html>".utf8)) == nil)
    }

    @Test func framesUseAuthAndETags() async throws {
        let id = UUID().uuidString
        defer { MockURLProtocol.unregister(id: id) }
        MockURLProtocol.register(id: id) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            #expect(request.url?.path == "/api/v1/vm/screen")
            #expect(request.url?.query == "w=640&format=jpeg")
            return request.value(forHTTPHeaderField: "If-None-Match") == "\"a\""
                ? Self.reply(request, 304, "")
                : Self.reply(request, 200, "JPEG", ["ETag": "\"a\"", "Content-Type": "image/jpeg"])
        }
        let client = client(id: id)
        #expect(try await client.frame(width: 640, etag: nil) == .image(Data("JPEG".utf8), etag: "\"a\""))
        #expect(try await client.frame(width: 640, etag: "\"a\"") == .notModified)
    }

    @Test func mapsRefusals() async throws {
        for (code, failure) in [(401, LinuxVMCompanionClient.Failure.denied), (403, .denied), (404, .unsupported), (429, .badResponse)] {
            let id = UUID().uuidString
            defer { MockURLProtocol.unregister(id: id) }
            MockURLProtocol.register(id: id) { Self.reply($0, code, "{}") }
            await #expect(throws: failure) { try await client(id: id).status() }
        }
        // No screen yet is a normal state, not a failure.
        let id = UUID().uuidString
        defer { MockURLProtocol.unregister(id: id) }
        MockURLProtocol.register(id: id) { Self.reply($0, 404, "{}") }
        #expect(try await client(id: id).frame(width: 640, etag: nil) == .none)
    }

    @Test func controlTokenIsBoundedAndExpires() async throws {
        let id = UUID().uuidString
        defer { MockURLProtocol.unregister(id: id) }
        MockURLProtocol.register(id: id) { request in
            let body = String(decoding: MockURLProtocol.readBody(from: request), as: UTF8.self)
            if request.url!.path.hasSuffix("/control") {
                return Self.reply(request, 200, #"{"ok":true,"token":"t1","expires_in":99999}"#)
            }
            #expect(request.httpMethod == "POST")
            return body.contains(#""token":"t1""#) && body.contains(#""action":"tap""#)
                ? Self.reply(request, 200, #"{"ok":true}"#)
                : Self.reply(request, 200, #"{"error":"Control token is missing or expired."}"#)
        }
        let client = client(id: id)
        let now = Date()
        let grant = try await client.requestControl(now: now)
        #expect(grant.expiresAt == now.addingTimeInterval(120))
        try await client.send(.tap(x: 1500, y: -4), token: grant.token)
        await #expect(throws: LinuxVMCompanionClient.Failure.denied) { try await client.send(.back, token: "old") }
    }

    @Test func publicPlainHTTPIsBlocked() async {
        let client = LinuxVMCompanionClient(
            endpointURL: URL(string: "http://8.8.8.8/mcp")!, allowInsecureLANHTTP: true,
            pinnedFingerprint: nil, authHeaderProvider: { [:] }
        )
        await #expect(throws: LinuxVMCompanionClient.Failure.self) { try await client.validate() }
    }

    @Test func statusClampsMemoryAndHistoryAndFrameRejectsNonJPEG() async throws {
        let entries = (0..<150).map { i in
            #"{"at":\#(i),"command":"cmd_\#(i)","output":"ok","exit_code":0,"duration_ms":1,"ok":true}"#
        }.joined(separator: ",")
        let json = #"{"machine":{"state":"running","cpus":99999,"memory_mb":9999999999999,"history":[\#(entries)]}}"#
        let status = try #require(LinuxVMStatus(data: Data(json.utf8)))
        #expect(status.memoryMB == LinuxVMStatus.maxMemoryMB)
        #expect(status.cpus == 1_024)
        #expect(status.history.count == LinuxVMStatus.maxHistoryEntries)
        #expect(status.history.first?.command == "cmd_50")
        #expect(status.history.last?.command == "cmd_149")

        let id = UUID().uuidString
        defer { MockURLProtocol.unregister(id: id) }
        MockURLProtocol.register(id: id) { request in
            Self.reply(request, 200, "PNGDATA", ["Content-Type": "image/png"])
        }
        await #expect(throws: LinuxVMCompanionClient.Failure.badResponse) {
            _ = try await client(id: id).frame(width: 640, etag: nil)
        }
    }
}
