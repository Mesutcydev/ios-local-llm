import Foundation
import Testing
@testable import MCPCore

@Suite("MCP JSON & SSE & Protocol Models")
struct MCPCoreModelTests {
    @Test func jsonValuePreservesIntDoubleAndBoolFidelity() throws {
        let raw = Data(#"{"flag":true,"count":42,"ratio":3.5,"neg":-7,"text":"hi","empty":null}"#.utf8)
        let decoded = try MCPJSONValue.decodeJSON(data: raw)
        #expect(decoded["flag"] == .bool(true))
        #expect(decoded["count"] == .int(42))
        #expect(decoded["ratio"] == .double(3.5))
        #expect(decoded["neg"] == .int(-7))
        #expect(decoded["text"] == .string("hi"))
        #expect(decoded["empty"] == .null)
        #expect(decoded.intField("count") == 42)
        #expect(decoded.doubleField("ratio") == 3.5)
        #expect(decoded.intField("ratio") == nil)
    }

    @Test func jsonValueCanonicalEncodingIsSortedAndDeterministic() throws {
        let a = MCPJSONValue.object(["b": .int(2), "a": .int(1)])
        let b = MCPJSONValue.object(["a": .int(1), "b": .int(2)])
        #expect(a.canonicalJSONString() == #"{"a":1,"b":2}"#)
        #expect(a.canonicalJSONString() == b.canonicalJSONString())
    }

    @Test func jsonRPCDecodesSingleAndBatchMessages() throws {
        let single = Data(#"{"jsonrpc":"2.0","id":7,"result":{"ok":true}}"#.utf8)
        let decodedSingle = try JSONRPCMessage.decodePayload(single)
        #expect(decodedSingle.count == 1)
        if case .response(let resp) = decodedSingle[0] {
            #expect(resp.id == .int(7))
            #expect(resp.result?["ok"] == .bool(true))
        } else {
            Issue.record("Expected response")
        }

        let batch = Data(#"""
            [
                {"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t1","progress":1,"total":2}},
                {"jsonrpc":"2.0","id":"req-1","method":"ping"},
                {"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Not found"}}
            ]
            """#.utf8)
        let decodedBatch = try JSONRPCMessage.decodePayload(batch)
        #expect(decodedBatch.count == 3)
        if case .notification(let n) = decodedBatch[0] {
            #expect(n.method == "notifications/progress")
        } else {
            Issue.record("Expected notification")
        }
        if case .request(let r) = decodedBatch[1] {
            #expect(r.id == .string("req-1"))
            #expect(r.method == "ping")
        } else {
            Issue.record("Expected request")
        }
        if case .response(let errResp) = decodedBatch[2] {
            #expect(errResp.error?.code == -32601)
        } else {
            Issue.record("Expected error response")
        }
    }

    @Test func sseParserHandlesArbitraryChunksCRLFAndMultilineData() throws {
        var parser = SSEParser()
        let stream = ": keepalive\r\nid: evt-1\r\nevent: message\r\ndata: line1\r\ndata: line2\r\nretry: 2500\r\n\r\ndata: second\n\n"
        var events: [SSEEvent] = []
        for byte in stream.utf8 {
            if let event = try parser.feed(byte: byte) {
                events.append(event)
            }
        }
        events.append(contentsOf: try parser.finish())
        #expect(events.count == 2)
        #expect(events[0].id == "evt-1")
        #expect(events[0].event == "message")
        #expect(events[0].data == "line1\nline2")
        #expect(events[0].retry == 2500)
        #expect(events[1].id == "evt-1")
        #expect(events[1].data == "second")
    }

    @Test func sseParserEnforcesMaxEventBytes() throws {
        var parser = SSEParser(maxEventBytes: 16)
        #expect(throws: SSEParserError.eventTooLarge(limitBytes: 16)) {
            _ = try parser.feed(Data("data: 12345678901234567890\n\n".utf8))
        }
    }

    @Test func resourceTemplateExtractsAndExpandsVariables() {
        let template = MCPResourceTemplate(uriTemplate: "repo://{owner}/{repo}/file/{path}", name: "File")
        #expect(template.variableNames == ["owner", "repo", "path"])
        let expanded = template.expanding(values: ["owner": "apple", "repo": "swift", "path": "README.md"])
        #expect(expanded == "repo://apple/swift/file/README.md")
    }

    @Test func contentBlockPreservesUnknownTypeSafely() throws {
        let data = Data(#"{"type":"future_widget","foo":"bar"}"#.utf8)
        let block = try JSONDecoder().decode(MCPContentBlock.self, from: data)
        #expect(block.renderedText.contains("future_widget"))
    }

    @Test func jsonValueIntValueDoesNotTrapOnInt64MaxPlusOneDouble() throws {
        let raw = Data(#"{"huge":9223372036854775808}"#.utf8)
        let decoded = try MCPJSONValue.decodeJSON(data: raw)
        #expect(decoded.intField("huge") == nil)
        #expect(MCPJSONValue.double(9223372036854775808.0).intValue == nil)
        #expect(MCPJSONValue.int(Int64.max).intValue == Int64.max)
    }

    @Test func jsonRPCRejectsNullIDRequestAndBothResultAndError() {
        let nullIDReq = Data(#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONRPCMessage.decodePayload(nullIDReq)
        }
        let bothResp = Data(#"{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-32600,"message":"bad"}}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONRPCMessage.decodePayload(bothResp)
        }
        let nullResultResp = Data(#"{"jsonrpc":"2.0","id":1,"result":null}"#.utf8)
        let decoded = try? JSONRPCMessage.decodePayload(nullResultResp)
        if case .response(let r) = decoded?.first {
            #expect(r.result == .null)
            #expect(r.error == nil)
        } else {
            Issue.record("Expected valid response with null result")
        }
    }

    @Test func sseParserStripsBOMAndDiscardsTruncatedEOFEvent() throws {
        var parser = SSEParser()
        var bomChunk = Data([0xEF, 0xBB, 0xBF])
        bomChunk.append(Data("event: endpoint\ndata: /messages\n\n".utf8))
        let events = try parser.feed(bomChunk)
        #expect(events.count == 1)
        #expect(events[0].event == "endpoint")
        #expect(events[0].data == "/messages")

        _ = try parser.feed(Data("data: incomplete".utf8))
        let trailing = try parser.finish()
        #expect(trailing.isEmpty)

        // Priming metadata captured even without data line; strict ASCII digits for retry
        var metaParser = SSEParser()
        _ = try metaParser.feed(Data("id: p1\nretry: 3500\n\nretry: +100\n\n".utf8))
        #expect(metaParser.lastID == "p1")
        #expect(metaParser.lastRetry == 3500)
    }

    @Test func resourceTemplateRFC6570OperatorsAndSlashEncoding() {
        let queryTpl = MCPResourceTemplate(uriTemplate: "https://example.com/items/{id}{?filter,limit}", name: "Items")
        #expect(queryTpl.variableNames == ["id", "filter", "limit"])
        #expect(queryTpl.expanding(values: ["id": "../etc/passwd", "filter": "a&b", "limit": "10"]) ==
            "https://example.com/items/..%2Fetc%2Fpasswd?filter=a%26b&limit=10")

        let reservedTpl = MCPResourceTemplate(uriTemplate: "repo://{owner}/{+path}", name: "Repo")
        #expect(reservedTpl.expanding(values: ["owner": "me", "path": "dir/file.swift"]) ==
            "repo://me/dir/file.swift")
    }

    @Test func jsonRPCRejectsOversizedBatch() throws {
        let validItems = (0..<JSONRPCMessage.maxBatchSize).map { i in
            #"{"jsonrpc":"2.0","id":\#(i),"method":"ping"}"#
        }.joined(separator: ",")
        let validBatch = try JSONRPCMessage.decodePayload(Data("[\(validItems)]".utf8))
        #expect(validBatch.count == JSONRPCMessage.maxBatchSize)

        let oversizedItems = (0..<(JSONRPCMessage.maxBatchSize + 1)).map { i in
            #"{"jsonrpc":"2.0","id":\#(i),"method":"ping"}"#
        }.joined(separator: ",")
        #expect(throws: JSONRPCError.self) {
            _ = try JSONRPCMessage.decodePayload(Data("[\(oversizedItems)]".utf8))
        }
    }
}
