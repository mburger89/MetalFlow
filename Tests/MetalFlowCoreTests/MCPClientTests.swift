import Foundation
import Testing
@testable import MetalFlowCore

// MARK: - Config loading

private func tempDir() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mcp-config-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct MCPServerConfigTests {
    private func setup(mcpJSON: String? = nil, claudeJSON: String? = nil) throws -> (repo: URL, home: URL) {
        let root = try tempDir()
        let repo = root.appendingPathComponent("repo"), home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        if let mcpJSON { try mcpJSON.write(to: repo.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8) }
        if let claudeJSON { try claudeJSON.write(to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8) }
        return (URL(fileURLWithPath: repo.resolvingSymlinksInPath().path), home)
    }

    @Test func readsTheProjectFileAndTheUsersFile() throws {
        let (repo, home) = try setup(
            mcpJSON: #"{"mcpServers":{"proj":{"command":"node","args":["a.js"],"env":{"K":"v"}}}}"#,
            claudeJSON: #"{"mcpServers":{"user":{"type":"http","url":"https://example.com/mcp","headers":{"Authorization":"Bearer x"}}}}"#)
        let catalog = MCPServerCatalog.load(repo: repo, home: home, environment: [:])
        #expect(catalog.names == ["proj", "user"])
        #expect(catalog.servers["proj"]?.transport == .stdio(command: "node", args: ["a.js"], env: ["K": "v"]))
        #expect(catalog.servers["user"]?.transport == .http(url: URL(string: "https://example.com/mcp")!, headers: ["Authorization": "Bearer x"]))
    }

    @Test func projectEntriesInTheUsersFileWinOverTheProjectFileWhichWinsOverUserWide() throws {
        let (repo, home) = try setup(
            mcpJSON: #"{"mcpServers":{"a":{"command":"proj-a"},"b":{"command":"proj-b"}}}"#,
            claudeJSON: "{}")
        // Add the project-level entry for this repo's path.
        let claude = """
        {"mcpServers":{"a":{"command":"user-a"},"b":{"command":"user-b"},"c":{"command":"user-c"}},
         "projects":{"/somewhere/else":{"mcpServers":{"c":{"command":"other"}}},
                     "\(repo.path)":{"mcpServers":{"b":{"command":"local-b"}}}}}
        """
        try claude.write(to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        let catalog = MCPServerCatalog.load(repo: repo, home: home, environment: [:])
        func command(_ name: String) -> String? {
            if case .stdio(let c, _, _)? = catalog.servers[name]?.transport { return c } else { return nil }
        }
        #expect(command("a") == "proj-a")
        #expect(command("b") == "local-b")
        #expect(command("c") == "user-c")
    }

    @Test func expandsEnvironmentVariablesWithDefaults() throws {
        let (repo, home) = try setup(mcpJSON: #"""
        {"mcpServers":{"s":{"command":"${BIN}","args":["--key","${KEY}","${MISSING:-fallback}"],"env":{"TOKEN":"t-${KEY}"}},
                       "h":{"type":"http","url":"https://${HOST}/mcp","headers":{"X":"${KEY}"}}}}
        """#)
        let catalog = MCPServerCatalog.load(repo: repo, home: home, environment: ["BIN": "npx", "KEY": "k1", "HOST": "h.example"])
        #expect(catalog.servers["s"]?.transport == .stdio(command: "npx", args: ["--key", "k1", "fallback"], env: ["TOKEN": "t-k1"]))
        #expect(catalog.servers["h"]?.transport == .http(url: URL(string: "https://h.example/mcp")!, headers: ["X": "k1"]))
    }

    @Test func sseAndUnknownTypesAreMarkedUnsupportedAndMissingTypeWithCommandIsStdio() throws {
        let (repo, home) = try setup(mcpJSON: #"""
        {"mcpServers":{"old":{"type":"sse","url":"https://x/sse"},"odd":{"type":"carrier-pigeon"},"plain":{"command":"x"}}}
        """#)
        let catalog = MCPServerCatalog.load(repo: repo, home: home, environment: [:])
        if case .unsupported(let message)? = catalog.servers["old"]?.transport { #expect(message.contains("SSE")) } else { Issue.record("sse") }
        if case .unsupported? = catalog.servers["odd"]?.transport {} else { Issue.record("odd") }
        #expect(catalog.servers["plain"]?.transport == .stdio(command: "x", args: [], env: [:]))
    }

    @Test func unknownServerNamesTheFilesAndMissingFilesAreFine() throws {
        let (repo, home) = try setup()
        let catalog = MCPServerCatalog.load(repo: repo, home: home, environment: [:])
        #expect(catalog.servers.isEmpty && catalog.problems.isEmpty)
        #expect(throws: MCPError.unknownServer("nope", problems: [])) { try catalog.server(named: "nope") }
        #expect(MCPError.unknownServer("nope", problems: []).localizedDescription == "No MCP server named nope in .mcp.json or ~/.claude.json")
    }

    @Test func aBrokenFileIsReportedNotThrown() throws {
        let (repo, home) = try setup(mcpJSON: "{not json")
        let catalog = MCPServerCatalog.load(repo: repo, home: home, environment: [:])
        #expect(catalog.problems == [".mcp.json is not a JSON object"])
    }
}

// MARK: - Client over an in-process transport

/// Answers like a small server and records what the client sent.
final class FakeTransport: MCPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [JSON] = []
    private var _closed = false
    private var _version: String?
    /// Replies by method; a nil reply never answers.
    var replies: [String: @Sendable (JSON) -> JSON?] = [:]

    var sent: [JSON] { lock.withLock { _sent } }
    var closed: Bool { lock.withLock { _closed } }
    var version: String? { lock.withLock { _version } }
    var methods: [String] { sent.compactMap { $0["method"]?.stringValue } }

    func start() async throws {}
    func negotiated(protocolVersion: String) async { lock.withLock { _version = protocolVersion } }
    func notify(_ message: JSON) async throws { lock.withLock { _sent.append(message) } }
    func close() async { lock.withLock { _closed = true } }

    func request(_ message: JSON, id: Int) async throws -> JSON {
        lock.withLock { _sent.append(message) }
        let method = message["method"]?.stringValue ?? ""
        guard let reply = replies[method] else {
            return .object(["jsonrpc": .string("2.0"), "id": .int(id), "error": .object(["code": .int(-32601), "message": .string("no \(method)")])])
        }
        guard let result = reply(message) else {
            // Never answers: waits until cancelled.
            try await Task.sleep(for: .seconds(600))
            throw CancellationError()
        }
        return .object(["jsonrpc": .string("2.0"), "id": .int(id), "result": result])
    }

    static func standard() -> FakeTransport {
        let t = FakeTransport()
        t.replies["initialize"] = { _ in .object(["protocolVersion": .string("2025-06-18"), "capabilities": .object([:])]) }
        t.replies["tools/list"] = { message in
            if message["params"]?["cursor"]?.stringValue == "p2" {
                return .object(["tools": .array([.object(["name": .string("two")])])])
            }
            return .object(["tools": .array([.object([
                "name": .string("one"), "description": .string("First"),
                "inputSchema": .object(["type": .string("object")]),
            ])]), "nextCursor": .string("p2")])
        }
        t.replies["tools/call"] = { message in
            let text = message["params"]?["arguments"]?["text"]?.stringValue ?? ""
            return .object(["content": .array([.object(["type": .string("text"), "text": .string("got " + text)])])])
        }
        return t
    }
}

@Suite struct MCPClientTests {
    @Test func handshakeThenCallSendsTheRightMessagesInOrder() async throws {
        let transport = FakeTransport.standard()
        let client = MCPClient(transport: transport)
        try await client.start()
        let result = try await client.callTool(name: "echo", arguments: .object(["text": .string("hi")]))
        #expect(result.outputText == "got hi" && !result.isError)
        #expect(transport.methods == ["initialize", "notifications/initialized", "tools/call"])
        let initialize = transport.sent[0]
        #expect(initialize["params"]?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(initialize["params"]?["clientInfo"]?["name"]?.stringValue == "MetalFlow")
        #expect(transport.version == "2025-06-18")
        let call = transport.sent[2]
        #expect(call["params"]?["name"]?.stringValue == "echo")
        #expect(call["id"] == .int(2))
    }

    @Test func listToolsFollowsPagination() async throws {
        let client = MCPClient(transport: FakeTransport.standard())
        try await client.start()
        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["one", "two"])
        #expect(tools[0].description == "First")
    }

    @Test func aJSONRPCErrorBecomesAnMCPError() async throws {
        let transport = FakeTransport.standard()
        transport.replies["tools/call"] = nil
        let client = MCPClient(transport: transport)
        try await client.start()
        await #expect(throws: MCPError.rpc(code: -32601, message: "no tools/call")) {
            _ = try await client.callTool(name: "x", arguments: .object([:]))
        }
    }

    @Test func resultsAreFormattedForTheNodeOutput() {
        let result = MCPToolResult(json: .object([
            "content": .array([
                .object(["type": .string("text"), "text": .string("one")]),
                .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string(String(repeating: "A", count: 16_384))]),
                .object(["type": .string("text"), "text": .string("two")]),
            ]),
            "structuredContent": .object(["n": .int(1)]),
        ]))
        #expect(result.outputText == "one\n\n[image, image/png, 12 KB]\n\ntwo\n\n```json\n{\n  \"n\" : 1\n}\n```")
        #expect(MCPToolResult(json: .object(["isError": .bool(true), "content": .array([])])).isError)
    }

    @Test func theSkeletonHasTheRequiredPropertiesOnly() {
        let tool = MCPToolInfo(name: "t", inputSchema: JSON.from(
            ["type": "object", "required": ["q", "n", "flag"],
             "properties": ["q": ["type": "string"], "n": ["type": "integer"], "flag": ["type": "boolean"], "opt": ["type": "string"]]] as [String: AnyEncodable]))
        #expect(tool.argumentSkeleton() == "{\n  \"flag\" : false,\n  \"n\" : 0,\n  \"q\" : \"\"\n}")
    }

    @Test func aTimeoutCancelsTheCallAndClosesTheTransport() async throws {
        let transport = FakeTransport.standard()
        transport.replies["tools/call"] = { _ in nil }
        let caller = LiveMCPToolCaller { _, _ in transport }
        let started = ContinuousClock.now
        await #expect(throws: MCPError.timedOut(seconds: 1)) {
            _ = try await caller.call(server: MCPServerConfig(name: "s", transport: .unsupported("")), tool: "t",
                                      arguments: .object([:]), timeoutSeconds: 1, directory: nil)
        }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(transport.closed)
        #expect(transport.methods.contains("notifications/cancelled"))
    }

    @Test func cancellingTheTaskSendsCancelledAndClosesTheTransport() async throws {
        let transport = FakeTransport.standard()
        transport.replies["tools/call"] = { _ in nil }
        let caller = LiveMCPToolCaller { _, _ in transport }
        let task = Task {
            try await caller.call(server: MCPServerConfig(name: "s", transport: .unsupported("")), tool: "t",
                                  arguments: .object([:]), timeoutSeconds: 120, directory: nil)
        }
        await waitUntil("the call to be sent") { transport.methods.contains("tools/call") }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(transport.closed)
        let cancelled = transport.sent.first { $0["method"]?.stringValue == "notifications/cancelled" }
        #expect(cancelled?["params"]?["requestId"] == .int(2))
    }

    @Test func anUnsupportedServerFailsWithItsMessage() async throws {
        let caller = LiveMCPToolCaller()
        await #expect(throws: MCPError.unsupported("nope")) {
            _ = try await caller.listTools(server: MCPServerConfig(name: "s", transport: .unsupported("nope")), timeoutSeconds: 5, directory: nil)
        }
    }
}

/// A small `Encodable` for building schemas in tests.
struct AnyEncodable: Encodable, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    private let encode: @Sendable (Encoder) throws -> Void
    init(stringLiteral value: String) { encode = { var c = $0.singleValueContainer(); try c.encode(value) } }
    init(arrayLiteral elements: AnyEncodable...) { encode = { var c = $0.unkeyedContainer(); for e in elements { try c.encode(e) } } }
    init(dictionaryLiteral elements: (String, AnyEncodable)...) {
        encode = { var c = $0.container(keyedBy: DynamicKey.self); for (k, v) in elements { try c.encode(v, forKey: DynamicKey(k)) } }
    }
    func encode(to encoder: Encoder) throws { try encode(encoder) }
    private struct DynamicKey: CodingKey {
        var stringValue: String; var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

// MARK: - Stdio against a script

private func fixtureScript() throws -> URL {
    try #require(Bundle.module.url(forResource: "fake_mcp_server", withExtension: "py", subdirectory: "Fixtures"))
}

private func stdioServer(mode: String = "normal", pidfile: URL? = nil) throws -> MCPServerConfig {
    var env = ["FAKE_MCP_MODE": mode]
    if let pidfile { env["FAKE_MCP_PIDFILE"] = pidfile.path }
    return MCPServerConfig(name: "fake", transport: .stdio(command: "python3", args: [try fixtureScript().path], env: env))
}

@Suite struct StdioMCPTests {
    @Test func listsAndCallsToolsOnARealChildProcess() async throws {
        let caller = LiveMCPToolCaller()
        let server = try stdioServer()
        let tools = try await caller.listTools(server: server, timeoutSeconds: 30, directory: nil)
        #expect(tools.map(\.name) == ["echo", "fail"])
        let result = try await caller.call(server: server, tool: "echo", arguments: .object(["text": .string("hi")]), timeoutSeconds: 30, directory: nil)
        #expect(result.outputText == "echo: hi")
        let failed = try await caller.call(server: server, tool: "fail", arguments: .object([:]), timeoutSeconds: 30, directory: nil)
        #expect(failed.isError && failed.outputText == "it broke")
    }

    @Test func aTimeoutKillsTheChild() async throws {
        let pidfile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mcp-pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidfile) }
        let caller = LiveMCPToolCaller()
        await #expect(throws: MCPError.timedOut(seconds: 1)) {
            _ = try await caller.call(server: try stdioServer(mode: "hang", pidfile: pidfile), tool: "echo", arguments: .object([:]), timeoutSeconds: 1, directory: nil)
        }
        let pid = try #require(Int32(try String(contentsOf: pidfile, encoding: .utf8)))
        #expect(await pollUntil(timeout: .seconds(10)) { kill(pid, 0) != 0 })
    }

    @Test func cancellingKillsTheChild() async throws {
        let pidfile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mcp-pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidfile) }
        let caller = LiveMCPToolCaller()
        let server = try stdioServer(mode: "hang", pidfile: pidfile)
        let task = Task { try await caller.call(server: server, tool: "echo", arguments: .object([:]), timeoutSeconds: 120, directory: nil) }
        await waitUntil("the server to start") { FileManager.default.fileExists(atPath: pidfile.path) && ((try? String(contentsOf: pidfile, encoding: .utf8)) ?? "") != "" }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let pid = try #require(Int32(try String(contentsOf: pidfile, encoding: .utf8)))
        #expect(await pollUntil(timeout: .seconds(10)) { kill(pid, 0) != 0 })
    }

    @Test func aServerThatDiesReportsItsStderr() async throws {
        let caller = LiveMCPToolCaller()
        do {
            _ = try await caller.call(server: try stdioServer(mode: "die"), tool: "echo", arguments: .object([:]), timeoutSeconds: 30, directory: nil)
            Issue.record("expected a failure")
        } catch let error as MCPError {
            #expect(error.localizedDescription.contains("boom: cannot continue"))
        }
    }

    @Test func aMissingExecutableFailsToLaunch() async throws {
        let caller = LiveMCPToolCaller()
        let server = MCPServerConfig(name: "x", transport: .stdio(command: "definitely-not-a-program-xyz", args: [], env: [:]))
        do {
            _ = try await caller.listTools(server: server, timeoutSeconds: 10, directory: nil)
            Issue.record("expected a failure")
        } catch let error as MCPError {
            #expect(error.localizedDescription.contains("definitely-not-a-program-xyz"))
        }
    }
}

// MARK: - HTTP against a URLProtocol stub

final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply { var status = 200; var headers: [String: String] = [:]; var body = "" }
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest, JSON?) -> Reply)?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []
    private static let lock = NSLock()

    static func reset(_ handler: @escaping @Sendable (URLRequest, JSON?) -> Reply) {
        lock.withLock { Self.handler = handler; requests = []; bodies = [] }
    }
    static var recorded: [(URLRequest, JSON?)] {
        lock.withLock { zip(requests, bodies).map { ($0, try? JSON.parse($1)) } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
        }
        let handler = Self.lock.withLock { () -> (@Sendable (URLRequest, JSON?) -> Reply)? in
            Self.requests.append(request); Self.bodies.append(body)
            return Self.handler
        }
        let reply = handler?(request, try? JSON.parse(body)) ?? Reply(status: 500)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct HTTPMCPTests {
    private func transport(headers: [String: String] = [:]) -> HTTPMCPTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return HTTPMCPTransport(url: URL(string: "https://mcp.example/mcp")!, headers: headers, configuration: configuration)
    }

    private func server(_ request: URLRequest, body: JSON?) -> StubProtocol.Reply {
        let method = body?["method"]?.stringValue
        let id = body?["id"] ?? .null
        func json(_ result: JSON) -> String { String(decoding: JSON.object(["jsonrpc": .string("2.0"), "id": id, "result": result]).encoded(), as: UTF8.self) }
        switch method {
        case "initialize":
            return .init(headers: ["Content-Type": "application/json", "Mcp-Session-Id": "sess-1"],
                         body: json(.object(["protocolVersion": .string("2025-06-18")])))
        case "notifications/initialized":
            return .init(status: 202)
        case "tools/list":
            // As an event stream, with a notification before the answer.
            let note = #"{"jsonrpc":"2.0","method":"notifications/message","params":{}}"#
            return .init(headers: ["Content-Type": "text/event-stream"],
                         body: "event: message\ndata: \(note)\n\nevent: message\ndata: \(json(.object(["tools": .array([.object(["name": .string("t1")])])])))\n\n")
        case "tools/call":
            return .init(headers: ["Content-Type": "application/json"],
                         body: json(.object(["content": .array([.object(["type": .string("text"), "text": .string("http ok")])])])))
        default:
            return .init(status: 202)
        }
    }

    @Test func callsAToolOverJSONRepliesAndRepeatsTheSessionHeader() async throws {
        StubProtocol.reset { request, body in self.server(request, body: body) }
        let client = MCPClient(transport: transport(headers: ["Authorization": "Bearer abc"]))
        try await client.start()
        let result = try await client.callTool(name: "t", arguments: .object([:]))
        #expect(result.outputText == "http ok")
        await client.close()
        let recorded = StubProtocol.recorded
        let methods = recorded.map { $0.0.httpMethod ?? "" }
        #expect(methods == ["POST", "POST", "POST", "DELETE"])
        #expect(recorded[0].0.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
        #expect(recorded[0].0.value(forHTTPHeaderField: "Authorization") == "Bearer abc")
        #expect(recorded[0].0.value(forHTTPHeaderField: "Accept") == "application/json, text/event-stream")
        for (request, _) in recorded.dropFirst() {
            #expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "sess-1")
        }
        #expect(recorded[2].0.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-06-18")
    }

    @Test func readsAnswersFromAnEventStream() async throws {
        StubProtocol.reset { request, body in self.server(request, body: body) }
        let client = MCPClient(transport: transport())
        try await client.start()
        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["t1"])
    }

    @Test func authFailuresExplainThatOAuthIsNotSupported() async throws {
        StubProtocol.reset { _, _ in .init(status: 401, body: "unauthorized") }
        let client = MCPClient(transport: transport())
        do {
            try await client.start()
            Issue.record("expected a failure")
        } catch let error as MCPError {
            #expect(error == .http(status: 401, detail: "unauthorized"))
            #expect(error.localizedDescription.contains("OAuth"))
        }
    }
}
