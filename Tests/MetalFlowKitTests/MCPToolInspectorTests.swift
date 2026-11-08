import Foundation
import MetalFlowCore
import MetalUI
import MetalUITesting
import Testing
@testable import MetalFlowKit

@MainActor
@Suite struct MCPToolInspectorTests {
    func fixture() async throws -> (AppModel, FakeEngineClient, TestWindow) {
        let client = FakeEngineClient(restored: [], repos: [URL(fileURLWithPath: "/repo")])
        let model = AppModel(client: client, notifier: NoopNotifier())
        let window = try appWindow(model: model, size: metalFlowWindowSize)
        try await window.runUntilIdle()
        await model.waitUntilReady()
        model.screen = .studio
        try await window.runUntilIdle()
        return (model, client, window)
    }

    func press(_ id: String, in window: TestWindow) async throws {
        try window.click(window.element(identifier: id))
        try await window.runUntilIdle()
    }

    func type(_ text: String, into id: String, in window: TestWindow) async throws {
        try window.click(window.element(identifier: id))
        window.typeText(text)
        try await window.runUntilIdle()
    }

    func schema(required: [String], properties: [String: String]) -> JSON {
        .object(["type": .string("object"), "required": .array(required.map(JSON.string)),
                 "properties": .object(properties.mapValues { .object(["type": .string($0)]) })])
    }

    func config(_ draft: FlowDraft, _ id: NodeID = "mcp1") throws -> MCPToolConfig {
        try #require(draft.mcpConfig(id))
    }

    /// A draft with a fresh MCP Tool node selected.
    func withNode() async throws -> (AppModel, FakeEngineClient, TestWindow, FlowDraft) {
        let (model, client, window) = try await fixture()
        let draft = try #require(model.draft)
        try await press("palette.mcp", in: window)
        return (model, client, window, draft)
    }

    @Test func thePaletteAddsAnMCPToolNodeInTheStepsGroup() async throws {
        let (_, _, window, draft) = try await withNode()
        let added = try #require(draft.flow.node("mcp1"))
        #expect(added.title == "MCP Tool")
        #expect(added.kind == .mcpTool(MCPToolConfig(server: "", tool: "", arguments: "{}")))
        #expect(draft.selection == "mcp1" && draft.isDirty)
        _ = try window.element(identifier: "node.mcp1")
        #expect(PaletteKind.groups.first { $0.title == "STEPS" }?.items.contains(.mcpTool) == true)
        draft.undo()
        #expect(draft.flow.node("mcp1") == nil)
    }

    @Test func theCardShowsServerAndTool() async throws {
        let (_, _, window, draft) = try await withNode()
        var node = try #require(draft.flow.node("mcp1"))
        #expect(node.kindLabel == "MCP TOOL" && node.summary == "Choose a server and tool")
        try await type("tools", into: "inspector.mcp.server", in: window)
        try await type("echo", into: "inspector.mcp.tool", in: window)
        node = try #require(draft.flow.node("mcp1"))
        #expect(node.summary == "tools \u{00B7} echo")
    }

    @Test func inspectorEditsAreSaved() async throws {
        let (_, _, window, draft) = try await withNode()
        try await type("github", into: "inspector.mcp.server", in: window)
        try await type("get_issue", into: "inspector.mcp.tool", in: window)
        try await type("45", into: "inspector.mcp.timeout", in: window)
        var c = try config(draft)
        #expect(c.server == "github" && c.tool == "get_issue" && c.timeoutSeconds == 45)
        // The arguments editor starts with "{}"; selecting all and replacing keeps what is typed.
        draft.editMCPTool("mcp1", "mcpArguments") { $0.arguments = "" }
        try await window.runUntilIdle()
        try await type(#"{"issue":"{num}"}"#, into: "inspector.mcp.arguments", in: window)
        c = try config(draft)
        #expect(c.arguments == #"{"issue":"{num}"}"#)
        // The placeholder becomes an input row.
        #expect(draft.flow.inputNames(of: "mcp1") == ["num"])
        _ = try window.element(identifier: "inspector.input.num")
        #expect((try? window.element(identifier: "inspector.mcp.argumentsError")) == nil)
    }

    @Test func argumentsThatAreNotAnObjectShowAnInlineError() async throws {
        let (_, _, window, draft) = try await withNode()
        draft.editMCPTool("mcp1", "mcpArguments") { $0.arguments = "[1]" }
        try await window.runUntilIdle()
        _ = try window.element(identifier: "inspector.mcp.argumentsError")
        #expect(draft.validation.isFailure)
    }

    @Test func loadToolsListsThemAndPickingOneFillsToolAndSkeleton() async throws {
        let (_, client, window, draft) = try await withNode()
        client.mcpBox.tools = [
            MCPToolInfo(name: "search", description: "Search", inputSchema: schema(required: ["query", "limit"], properties: ["query": "string", "limit": "integer", "extra": "string"])),
            MCPToolInfo(name: "ping"),
        ]
        try await type("tools", into: "inspector.mcp.server", in: window)
        try await press("inspector.mcp.load", in: window)
        await waitUntil("the tools to load") { draft.mcpTools["mcp1"] != nil && draft.mcpTools["mcp1"] != .loading }
        try await window.runUntilIdle()
        #expect(client.mcpBox.requests == ["tools@-"])
        guard case .loaded(let tools)? = draft.mcpTools["mcp1"] else { Issue.record("not loaded"); return }
        #expect(tools.map(\.name) == ["search", "ping"])
        _ = try window.element(identifier: "inspector.mcp.pick.ping")
        try await press("inspector.mcp.pick.search", in: window)
        let c = try config(draft)
        #expect(c.tool == "search")
        #expect(c.arguments == "{\n  \"limit\" : 0,\n  \"query\" : \"\"\n}")
        // Picking is one undo step.
        draft.undo()
        #expect(try config(draft).tool == "" && (try config(draft)).arguments == "{}")
    }

    @Test func pickingTheSameToolAgainKeepsTheArgumentsTheUserWrote() async throws {
        let (_, client, window, draft) = try await withNode()
        client.mcpBox.tools = [MCPToolInfo(name: "ping", inputSchema: schema(required: ["host"], properties: ["host": "string"]))]
        try await type("tools", into: "inspector.mcp.server", in: window)
        try await press("inspector.mcp.load", in: window)
        await waitUntil("the tools to load") { if case .loaded? = draft.mcpTools["mcp1"] { true } else { false } }
        try await window.runUntilIdle()
        try await press("inspector.mcp.pick.ping", in: window)
        draft.editMCPTool("mcp1", "mcpArguments") { $0.arguments = #"{"host":"example.com"}"# }
        try await press("inspector.mcp.pick.ping", in: window)
        #expect(try config(draft).arguments == #"{"host":"example.com"}"#)
    }

    @Test func loadingToolsNeedsAServerAndShowsFailuresInline() async throws {
        let (_, client, window, draft) = try await withNode()
        try await press("inspector.mcp.load", in: window)
        #expect(draft.mcpTools["mcp1"] == .failed("Choose a server first."))
        _ = try window.element(identifier: "inspector.mcp.error")
        client.mcpBox.error = MCPError.unknownServer("nope", problems: [])
        try await type("nope", into: "inspector.mcp.server", in: window)
        try await press("inspector.mcp.load", in: window)
        await waitUntil("the failure") { if case .failed(let m)? = draft.mcpTools["mcp1"] { m.contains("No MCP server named nope") } else { false } }
        try await window.runUntilIdle()
        _ = try window.element(identifier: "inspector.mcp.error")
        // Changing the server drops the stale answer.
        try await type("x", into: "inspector.mcp.server", in: window)
        #expect(draft.mcpTools["mcp1"] == nil)
    }

    @Test func theServerPickerOffersTheConfiguredServers() async throws {
        let (model, client, window) = try await fixture()
        client.mcpBox.names = ["alpha", "beta"]
        let draft = try #require(model.draft)
        try await press("palette.mcp", in: window)
        await waitUntil("the names to load") { draft.mcpServerNames == ["alpha", "beta"] }
        try await window.runUntilIdle()
        _ = try window.element(identifier: "inspector.mcp.serverPicker")
    }

    @Test func theProposalWarningListsMCPToolNodes() {
        var flow = BuiltinFlows.fixGitHubIssue
        flow.nodes.append(Node(id: "mcp1", title: "Call out", kind: .mcpTool(MCPToolConfig(server: "s", tool: "t")), position: Point(x: 0, y: 0)))
        let warning = AppModel.proposalWarning(for: flow)
        #expect(warning?.contains("Call out") == true)
    }
}

private extension Result {
    var isFailure: Bool { if case .failure = self { true } else { false } }
}
