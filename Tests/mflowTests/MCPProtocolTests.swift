import Foundation
import MetalFlowCore
import Testing
@testable import mflow

private struct Boom: Error, LocalizedError { var errorDescription: String? { "no run X" } }

private func echoTool() -> MCPTool {
    MCPTool(
        name: "echo", description: "Echoes.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "text": .object(["type": .string("string")]),
                "count": .object(["type": .string("integer")]),
                "tags": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                "extra": .object(["type": .string("object")]),
            ]),
            "required": .array([.string("text")]),
        ]),
        annotations: .object(["readOnlyHint": .bool(true)]),
        handler: { args in ToolResult(text: args["text"]?.stringValue ?? "", structured: .object(["ok": .bool(true)])) })
}

private func failingTool() -> MCPTool {
    MCPTool(name: "fail", description: "Fails.", inputSchema: .object(["type": .string("object")]),
            handler: { _ in throw Boom() })
}

private func server() -> MCPServer {
    MCPServer(name: "metalflow", version: "1.2.3", tools: [echoTool(), failingTool()])
}

private func send(_ s: MCPServer, _ json: String) async throws -> JSON? {
    guard let data = await s.handle(Data(json.utf8)) else { return nil }
    return try JSON.parse(data)
}

@Suite struct MCPProtocolTests {
    @Test func initializeEchoesASupportedVersion() async throws {
        let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#))
        #expect(r["id"] == .int(1))
        let result = try #require(r["result"])
        #expect(result["protocolVersion"] == .string("2024-11-05"))
        #expect(result["capabilities"]?["tools"]?["listChanged"] == .bool(false))
        #expect(result["capabilities"]?.objectValue?.keys.sorted() == ["tools"])
        #expect(result["serverInfo"]?["name"] == .string("metalflow"))
        #expect(result["serverInfo"]?["version"] == .string("1.2.3"))
    }

    @Test func initializeFallsBackToTheLatestVersion() async throws {
        let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#))
        #expect(r["result"]?["protocolVersion"] == .string("2025-06-18"))
        let newer = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2030-01-01"}}"#))
        #expect(newer["result"]?["protocolVersion"] == .string("2025-06-18"))
    }

    @Test func stringAndNumberIdsAreEchoedExactly() async throws {
        let s = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":"abc-1","method":"ping"}"#))
        #expect(s["id"] == .string("abc-1") && s["result"] == .object([:]))
        let n = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":42,"method":"ping"}"#))
        #expect(n["id"] == .int(42))
        #expect(n["jsonrpc"] == .string("2.0"))
    }

    @Test func unknownMethodIsMinus32601() async throws {
        let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#))
        #expect(r["error"]?["code"] == .int(-32601))
        #expect(r["id"] == .int(3))
    }

    @Test func badJSONIsMinus32700WithNullId() async throws {
        let r = try #require(try await send(server(), "{not json"))
        #expect(r["error"]?["code"] == .int(-32700))
        #expect(r["id"] == .null)
    }

    @Test func aNonObjectIsAnInvalidRequest() async throws {
        let r = try #require(try await send(server(), "[1,2]"))
        #expect(r["error"]?["code"] == .int(-32600))
    }

    @Test func notificationsGetNoReply() async throws {
        #expect(try await send(server(), #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect(try await send(server(), #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#) == nil)
        #expect(try await send(server(), #"{"jsonrpc":"2.0","method":"no/such"}"#) == nil)
        #expect(try await send(server(), #"{"jsonrpc":"2.0","id":1,"result":{}}"#) == nil)
    }

    @Test func toolsListShape() async throws {
        let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#))
        let tools = try #require(r["result"]?["tools"]?.arrayValue)
        #expect(tools.compactMap { $0["name"]?.stringValue } == ["echo", "fail"])
        #expect(tools[0]["description"] == .string("Echoes."))
        #expect(tools[0]["inputSchema"]?["type"] == .string("object"))
        #expect(tools[0]["annotations"]?["readOnlyHint"] == .bool(true))
        #expect(tools[0]["outputSchema"] == nil)
    }

    @Test func toolCallReturnsTextAndStructuredContent() async throws {
        let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi","count":3,"tags":["a"]}}}"#))
        let result = try #require(r["result"])
        #expect(result["isError"] == .bool(false))
        #expect(result["content"]?.arrayValue?.first?["type"] == .string("text"))
        #expect(result["content"]?.arrayValue?.first?["text"] == .string("hi"))
        #expect(result["structuredContent"]?["ok"] == .bool(true))
    }

    @Test func argumentChecksAreMinus32602() async throws {
        let cases = [
            #"{"name":"echo","arguments":{}}"#,
            #"{"name":"echo"}"#,
            #"{"name":"echo","arguments":{"text":5}}"#,
            #"{"name":"echo","arguments":{"text":"x","count":"3"}}"#,
            #"{"name":"echo","arguments":{"text":"x","count":1.5}}"#,
            #"{"name":"echo","arguments":{"text":"x","tags":["a",2]}}"#,
            #"{"name":"echo","arguments":{"text":"x","extra":[]}}"#,
            #"{"name":"nope","arguments":{}}"#,
            #"{"arguments":{}}"#,
            #"{"name":"echo","arguments":"x"}"#,
        ]
        for params in cases {
            let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":\#(params)}"#))
            #expect(r["error"]?["code"] == .int(-32602), "\(params)")
        }
    }

    @Test func aWholeNumberWrittenAsFloatIsAnInteger() async throws {
        let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"text":"x","count":3.0}}}"#))
        #expect(r["result"]?["isError"] == .bool(false))
    }

    @Test func aHandlerErrorIsAToolErrorNotAProtocolError() async throws {
        let r = try #require(try await send(server(), #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"fail"}}"#))
        #expect(r["error"] == nil)
        #expect(r["result"]?["isError"] == .bool(true))
        #expect(r["result"]?["content"]?.arrayValue?.first?["text"] == .string("no run X"))
    }

    @Test func responsesAreSingleLine() async throws {
        let data = try #require(await server().handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"text":"a\nb"}}}"#.utf8)))
        #expect(!data.contains(UInt8(ascii: "\n")))
    }
}

@Suite struct LineFramingTests {
    @Test func splitsLinesAcrossChunksAndDropsBlankOnes() {
        var framing = LineFraming()
        #expect(framing.append(Data("{\"a\":1}\n{\"b\"".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}"])
        #expect(framing.append(Data(":2}\r\n\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{\"b\":2}"])
        #expect(framing.finish() == nil)
    }

    @Test func finishReturnsAnUnterminatedLastMessage() {
        var framing = LineFraming()
        _ = framing.append(Data("{\"a\":1}".utf8))
        #expect(framing.finish().map { String(decoding: $0, as: UTF8.self) } == "{\"a\":1}")
        #expect(LineFraming.frame(Data("x".utf8)) == Data("x\n".utf8))
    }
}
