import Foundation
import Testing
import os
@testable import MetalFlowCore

private func object(_ pairs: [String: JSON]) -> JSON { .object(pairs) }

@Suite struct MCPArgumentsTests {
    private func filled(_ text: String, _ values: [String: String]) throws -> JSON {
        MCPArguments.fill(try MCPArguments.parse(text), with: values)
    }

    @Test func onlyAJSONObjectIsAccepted() {
        #expect(throws: MCPArguments.ParseError.notAnObject) { try MCPArguments.parse("[1]") }
        #expect(throws: MCPArguments.ParseError.notAnObject) { try MCPArguments.parse("\"x\"") }
        #expect(throws: MCPArguments.ParseError.notJSON) { try MCPArguments.parse("{oops") }
        #expect(throws: MCPArguments.ParseError.notJSON) { try MCPArguments.parse("") }
        #expect(throws: Never.self) { try MCPArguments.parse("{}") }
    }

    @Test func placeholdersAreFoundInStringValuesOnlyNotKeys() {
        let text = #"{"{key}":"a {x}","n":1,"list":["{y}",{"deep":"{x} {z}"}],"b":true}"#
        #expect(MCPArguments.placeholders(in: text).sorted() == ["x", "x", "y", "z"])
        #expect(MCPArguments.placeholders(in: "not json {x}").isEmpty)
    }

    @Test func aValueWithQuotesAndBracesCannotBreakTheJSONOrAddKeys() throws {
        let nasty = #"he said "hi", \ and {"admin": true}, }"#
        let result = try filled(#"{"text":"say: {v}"}"#, ["v": nasty])
        #expect(result == object(["text": .string("say: " + nasty)]))
        let alone = try filled(#"{"text":"{v}"}"#, ["v": #"x","admin":"true"#])
        #expect(alone == object(["text": .string(#"x","admin":"true"#)]))
    }

    @Test func aStringThatIsExactlyOnePlaceholderTakesTheValuesJSONType() throws {
        let result = try filled(#"{"n":"{n}","f":"{f}","b":"{b}","o":"{o}","a":"{a}","s":"{s}","nul":"{nul}","mixed":"n={n}"}"#, [
            "n": "42", "f": "1.5", "b": "true", "o": #"{"k":[1,2]}"#, "a": "[1,\"x\"]", "s": "\"quoted\"", "nul": "null",
        ])
        #expect(result["n"] == .int(42))
        #expect(result["f"] == .double(1.5))
        #expect(result["b"] == .bool(true))
        #expect(result["o"] == object(["k": .array([.int(1), .int(2)])]))
        #expect(result["a"] == .array([.int(1), .string("x")]))
        // A JSON string or null stays the text it was.
        #expect(result["s"] == .string("\"quoted\""))
        #expect(result["nul"] == .string("null"))
        #expect(result["mixed"] == .string("n=42"))
    }

    @Test func plainTextAndLeadingZerosStayText() throws {
        let result = try filled(#"{"a":"{a}","b":"{b}"}"#, ["a": "hello world", "b": "007"])
        #expect(result["a"] == .string("hello world") && result["b"] == .string("007"))
    }

    @Test func doubledBracesWriteALiteralBraceAndUnknownNamesStay() throws {
        let result = try filled(#"{"a":"{{x}","b":"{{n}}","c":"{unknown}","d":"{{","e":"{x}"}"#, ["x": "X", "n": "5"])
        #expect(result["a"] == .string("{x}"))
        #expect(result["b"] == .string("{n}}"))
        #expect(result["c"] == .string("{unknown}"))
        #expect(result["d"] == .string("{"))
        #expect(result["e"] == .string("X"))
    }

    @Test func keysAndNonStringValuesAreLeftAlone() throws {
        let result = try filled(#"{"{x}":"v","n":1,"nested":{"m":["{x}",2]}}"#, ["x": "Y"])
        #expect(result == object(["{x}": .string("v"), "n": .int(1), "nested": object(["m": .array([.string("Y"), .int(2)])])]))
    }
}

@Suite struct MCPToolNodeModelTests {
    private func node(_ config: MCPToolConfig) -> Node {
        Node(id: "m", title: "M", kind: .mcpTool(config), position: Point(x: 0, y: 0))
    }

    @Test func roundTripsAndOmitsAnUnsetTimeout() throws {
        let n = node(MCPToolConfig(server: "gh", tool: "get", arguments: #"{"a":"{x}"}"#))
        let data = try JSONEncoder().encode(n)
        #expect(try JSONDecoder().decode(Node.self, from: data) == n)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""mcpTool""#) && !text.contains("timeoutSeconds"))
        let withTimeout = node(MCPToolConfig(server: "gh", tool: "get", timeoutSeconds: 5))
        #expect(try JSONDecoder().decode(Node.self, from: JSONEncoder().encode(withTimeout)) == withTimeout)
    }

    @Test func missingArgumentsDecodeAsAnEmptyObject() throws {
        let json = #"{"id":"m","title":"M","position":{"x":0,"y":0},"kind":{"mcpTool":{"_0":{"server":"s","tool":"t"}}}}"#
        let decoded = try JSONDecoder().decode(Node.self, from: Data(json.utf8))
        #expect(decoded.kind == .mcpTool(MCPToolConfig(server: "s", tool: "t", arguments: "{}")))
    }

    @Test func existingFlowFilesAreUnchanged() throws {
        for flow in BuiltinFlows.all {
            let data = try FlowFile.encoded(flow)
            #expect(try FlowFile.decode(data) == flow)
            #expect(!String(decoding: data, as: UTF8.self).contains("mcpTool"))
        }
    }

    private func flow(arguments: String, wired: Bool = false) -> Flow {
        var nodes = [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "q", title: "Q", kind: .flowInput(FlowInputConfig(name: "q", source: .text)), position: Point(x: 0, y: 0)),
            node(MCPToolConfig(server: "s", tool: "t", arguments: arguments)),
        ]
        nodes[2].id = "m"
        return Flow(name: "f", nodes: nodes, wires: wired ? [Wire(from: "q", to: "m", input: "x")] : [])
    }

    @Test func validationRejectsArgumentsThatAreNotAnObject() {
        #expect(throws: FlowError.badMCPArguments("m")) { try flow(arguments: "[1]").validate() }
        #expect(throws: FlowError.badMCPArguments("m")) { try flow(arguments: "nope").validate() }
        #expect(throws: Never.self) { try flow(arguments: "{}").validate() }
    }

    @Test func placeholdersInArgumentsNeedASourceLikeAPromptDoes() throws {
        let unwired = flow(arguments: #"{"a":"{x}"}"#)
        #expect(unwired.inputNames(of: "m") == ["x"])
        #expect(throws: FlowError.unboundInput("m", "x")) { try unwired.validate() }
        _ = try flow(arguments: #"{"a":"{x}"}"#, wired: true).validate()
        // A placeholder in a key is not an input.
        #expect(flow(arguments: #"{"{x}":"a"}"#).inputNames(of: "m").isEmpty)
        #expect(unwired.message(for: .badMCPArguments("m")).contains("JSON object"))
    }
}

// MARK: - The engine

/// Answers MCP Tool calls from a script and records them.
final class FakeMCP: MCPToolCaller, @unchecked Sendable {
    struct Call: Sendable { var server: MCPServerConfig; var tool: String; var arguments: JSON; var timeout: Int; var directory: URL? }
    private let state = OSAllocatedUnfairLock(initialState: (calls: [Call](), cancelled: false))
    var handler: @Sendable (Call) async throws -> MCPToolResult = { _ in MCPToolResult(items: [.text("ok")]) }
    var calls: [Call] { state.withLock { $0.calls } }
    var sawCancellation: Bool { state.withLock { $0.cancelled } }

    func call(server: MCPServerConfig, tool: String, arguments: JSON, timeoutSeconds: Int, directory: URL?) async throws -> MCPToolResult {
        let call = Call(server: server, tool: tool, arguments: arguments, timeout: timeoutSeconds, directory: directory)
        state.withLock { $0.calls.append(call) }
        do { return try await handler(call) } catch {
            if error is CancellationError { state.withLock { $0.cancelled = true } }
            throw error
        }
    }
    func listTools(server: MCPServerConfig, timeoutSeconds: Int, directory: URL?) async throws -> [MCPToolInfo] { [] }
}

@Suite struct RunEngineMCPToolTests {
    typealias Harness = RunEngineTests.Harness

    static let server = MCPServerConfig(name: "tools", transport: .stdio(command: "x", args: [], env: [:]))

    private func engine(_ h: Harness, _ mcp: any MCPToolCaller, servers: [String: MCPServerConfig] = ["tools": server]) -> RunEngine {
        let runner = RoutingRunner(gh: h.gh, hooks: h.hooks)
        return RunEngine(store: h.store, runner: runner, agent: h.agent, issues: GitHubIssues(runner: runner),
                         mcp: mcp, mcpServers: { _ in MCPServerCatalog(servers: servers) })
    }

    private func flow(arguments: String = #"{"text":"{q}","n":"{count}"}"#, config: MCPToolConfig? = nil) -> Flow {
        Flow(name: "mcp", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "q", title: "Q", kind: .flowInput(FlowInputConfig(name: "q", source: .text)), position: Point(x: 0, y: 0)),
            Node(id: "count", title: "Count", kind: .flowInput(FlowInputConfig(name: "count", source: .text)), position: Point(x: 0, y: 0)),
            Node(id: "m", title: "Call", kind: .mcpTool(config ?? MCPToolConfig(server: "tools", tool: "echo", arguments: arguments)), position: Point(x: 0, y: 0)),
        ], wires: [Wire(from: "q", to: "m", input: "q"), Wire(from: "count", to: "m", input: "count")])
    }

    private func start(_ h: Harness, _ engine: RunEngine, _ flow: Flow, q: String = "hello") async throws -> Run {
        let id = try await engine.launch(flow: flow, location: .builtin, values: ["q": q, "count": "3", "repo": h.repo.url.path])
        for await run in engine.updates where run.id == id && run.status != .running { return run }
        fatalError("updates ended")
    }

    private let key = NodeKey(node: "m")

    @Test func successGivesTheTextAsOutputAndLogsTheSubstitutedArguments() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        mcp.handler = { _ in MCPToolResult(items: [.text("one"), .text("two")], structured: .object(["k": .int(1)])) }
        let run = try await start(h, engine(h, mcp), flow(), q: #"say "hi""#)
        let node = try #require(run.nodes[key])
        #expect(node.state == .succeeded)
        #expect(node.output == "one\n\ntwo\n\n```json\n{\n  \"k\" : 1\n}\n```")
        #expect(node.costUSD == 0)
        let call = try #require(mcp.calls.first)
        #expect(call.tool == "echo" && call.server == Self.server && call.timeout == 120)
        #expect(call.directory?.path == h.repo.url.path)
        #expect(call.arguments == .object(["text": .string(#"say "hi""#), "n": .int(3)]))
        #expect(node.log.contains { $0.contains("tools · echo") && $0.contains("\"n\":3") })
        #expect(h.agent.requests.isEmpty)
    }

    @Test func anErrorResultFailsTheNodeWithItsText() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        mcp.handler = { _ in MCPToolResult(items: [.text("no such issue")], isError: true) }
        let run = try await start(h, engine(h, mcp), flow())
        #expect(run.nodes[key]?.state == .failed("no such issue"))
        #expect(run.nodes[key]?.output == "no such issue")
    }

    @Test func aProtocolErrorFailsTheNode() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        mcp.handler = { _ in throw MCPError.rpc(code: -32602, message: "bad params") }
        let run = try await start(h, engine(h, mcp), flow())
        #expect(run.nodes[key]?.state == .failed("MCP error -32602: bad params"))
    }

    @Test func anUnknownServerFailsWithTheDocumentedMessageAndNeverCalls() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        let run = try await start(h, engine(h, mcp, servers: [:]), flow())
        #expect(run.nodes[key]?.state == .failed("No MCP server named tools in .mcp.json or ~/.claude.json"))
        #expect(mcp.calls.isEmpty)
    }

    @Test func badArgumentsAreRefusedAtLaunch() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        let bad = flow(config: MCPToolConfig(server: "tools", tool: "echo", arguments: "[1]"))
        await #expect(throws: RunEngineError.self) {
            _ = try await engine(h, mcp).launch(flow: bad, location: .builtin, values: ["q": "x", "count": "1", "repo": h.repo.url.path])
        }
        #expect(mcp.calls.isEmpty)
    }

    @Test func theConfiguredTimeoutIsPassedOn() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        _ = try await start(h, engine(h, mcp), flow(config: MCPToolConfig(server: "tools", tool: "echo", arguments: "{}", timeoutSeconds: 7)))
        #expect(mcp.calls.first?.timeout == 7)
    }

    @Test func aCallThatNeverAnswersTimesOutThroughTheRealCaller() async throws {
        let h = try Harness()
        let transport = FakeTransport.standard()
        transport.replies["tools/call"] = { _ in nil }
        let caller = LiveMCPToolCaller { _, _ in transport }
        let run = try await start(h, engine(h, caller), flow(config: MCPToolConfig(server: "tools", tool: "echo", arguments: "{}", timeoutSeconds: 1)))
        #expect(run.nodes[key]?.state == .failed("The MCP server did not answer within 1 s"))
        #expect(transport.closed)
    }

    @Test func cancellingTheRunCancelsTheCall() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        mcp.handler = { _ in try await Task.sleep(for: .seconds(600)); return MCPToolResult(items: []) }
        let engine = engine(h, mcp)
        let id = try await engine.launch(flow: flow(), location: .builtin, values: ["q": "x", "count": "1", "repo": h.repo.url.path])
        await waitUntil("the call to start") { mcp.calls.count == 1 }
        await engine.cancel(id)
        await waitUntil("the call to see the cancellation") { mcp.sawCancellation }
        let run = try #require(await engine.run(id))
        #expect(run.status == .cancelled)
    }

    @Test func retryRunsTheCallAgain() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        mcp.handler = { _ in MCPToolResult(items: [.text("boom")], isError: true) }
        let engine = engine(h, mcp)
        let run = try await start(h, engine, flow())
        #expect(run.nodes[key]?.state.isFailed == true)
        mcp.handler = { _ in MCPToolResult(items: [.text("fine")]) }
        try await engine.retry(run.id, node: key)
        await waitUntil("the retry to succeed") { await engine.run(run.id)?.nodes[self.key]?.state == .succeeded }
        #expect(await engine.run(run.id)?.nodes[key]?.output == "fine")
        #expect(mcp.calls.count == 2)
    }

    @Test func insideLanesItRunsOncePerLaneWithThatLanesValues() async throws {
        let h = try Harness()
        let mcp = FakeMCP()
        mcp.handler = { call in MCPToolResult(items: [.text("saw " + (call.arguments["impl"]?.stringValue ?? "?"))]) }
        var flow = h.flow()
        flow.nodes.append(Node(id: "mcp", title: "MCP", kind: .mcpTool(MCPToolConfig(
            server: "tools", tool: "echo", arguments: #"{"impl":"{impl}"}"#)), position: Point(x: 0, y: 0)))
        flow.wires.append(Wire(from: "gate", to: "mcp", input: "impl"))
        flow.wires.append(Wire(from: "mcp", to: "judge", input: "mcp"))
        let engine = engine(h, mcp)
        let id = try await engine.launch(flow: flow, location: .builtin, values: ["issue": "7", "repo": h.repo.url.path])
        for await run in engine.updates where run.id == id && run.status != .running { _ = run; break }
        await engine.waitForPass(id)
        let run = try #require(await engine.run(id))
        for lane in ["a", "b", "c"] {
            let node = try #require(run.nodes[NodeKey(node: "mcp", lane: LaneID(lane))])
            #expect(node.state == .succeeded, "lane \(lane)")
            #expect(node.output?.hasPrefix("saw exit ") == true)
        }
        #expect(mcp.calls.count == 3)
        // The judge got every lane's output, since the node sits inside the lanes.
        #expect(!h.agent.requests.isEmpty)
    }
}
