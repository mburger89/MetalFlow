import Foundation
import MetalFlowCore
import MetalUI
import MetalUITesting
import Testing
@testable import MetalFlowKit

/// ⌘G, ⇧⌘G, the call node's card and inspector, and the palette's Groups section.
@MainActor
@Suite struct CanvasGroupTests {
    let repo = URL(fileURLWithPath: "/repo")

    /// issue → a → b → c → d, four shell steps in a row.
    static func chain() -> Flow {
        func shell(_ id: NodeID, _ title: String, _ command: String, _ x: Double) -> Node {
            Node(id: id, title: title, kind: .shell(ShellConfig(command: command)), position: Point(x: x, y: 100))
        }
        return Flow(
            name: "Chain",
            nodes: [
                Node(id: "issue", title: "Issue", kind: .flowInput(FlowInputConfig(name: "issue", source: .text)),
                     position: Point(x: 0, y: 100)),
                shell("a", "A", "echo {issue}", 260), shell("b", "B", "echo {a}", 520),
                shell("c", "C", "echo {b}", 780), shell("d", "D", "echo {c}", 1040),
            ],
            wires: [
                Wire(from: "issue", to: "a", input: "issue"), Wire(from: "a", to: "b", input: "a"),
                Wire(from: "b", to: "c", input: "b"), Wire(from: "c", to: "d", input: "c"),
            ])
    }

    func fixture(_ flow: Flow = chain()) async throws -> (AppModel, FakeEngineClient, FlowDraft, TestWindow) {
        let client = FakeEngineClient(restored: [], repos: [repo], gitRepoPaths: [])
        let model = AppModel(client: client, notifier: NoopNotifier())
        let window = try appWindow(model: model, size: metalFlowWindowSize)
        try await window.runUntilIdle()
        await model.waitUntilReady()
        model.screen = .studio
        try await window.runUntilIdle()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("groups-\(UUID().uuidString).flow")
        let draft = FlowDraft(flow: flow, location: .library(file: file))
        model.draft = draft
        try await window.runUntilIdle()
        return (model, client, draft, window)
    }

    func center(_ window: TestWindow, _ id: String) throws -> ScreenPoint {
        let f = try window.element(identifier: id).frame
        return ScreenPoint(x: f.origin.x + f.size.width / 2, y: f.origin.y + f.size.height / 2)
    }

    /// ⌘G (or ⇧⌘G) with the pointer over the canvas.
    func pressG(_ window: TestWindow, shift: Bool = false) async throws {
        window.hover(at: try center(window, "node.issue"))
        window.typeKey("g", modifierFlags: shift ? [.command, .shift] : .command)
        try await window.runUntilIdle()
    }

    func group(_ draft: FlowDraft, _ ids: Set<NodeID>) async throws {
        draft.canvasSelection = CanvasSelection(nodes: ids)
    }

    // MARK: ⌘G

    @Test func commandGMakesOneCallNodeRewiredAndSelected() async throws {
        let (_, _, draft, window) = try await fixture()
        let before = draft.fullFlow
        let undos = draft.undoStack.count
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b", "c"])
        try await pressG(window)

        let flow = draft.flow
        #expect(flow.nodes.map(\.id) == ["issue", "group1", "d"])
        let call = try #require(flow.node("group1"))
        #expect(call.kind == .group(GroupCallConfig(group: "group1")))
        #expect(call.title == "Group 1")
        let def = try #require(flow.group("group1"))
        #expect(def.nodes.map(\.id) == ["a", "b", "c"])
        #expect(def.returns == "c")
        #expect(def.parameters == [GroupParameter(name: "issue", targets: [WireTarget(node: "a", input: "issue")])])
        #expect(Set(flow.wires) == [Wire(from: "issue", to: "group1", input: "issue"), Wire(from: "group1", to: "d", input: "c")])
        #expect(draft.canvasSelection == CanvasSelection(nodes: ["group1"]))
        #expect(draft.undoStack.count == undos + 1, "one undo step")
        #expect(draft.plan != nil, "the grouped flow validates")
        // The call sits where the selection was: centred on the three nodes.
        let rect = draft.geometry.nodeRect(call)
        let first = try #require(before.node("a")), last = try #require(before.node("c"))
        #expect(abs(rect.x + rect.w / 2 - (first.position.x + last.position.x + 200) / 2) <= 1)

        draft.undo()
        #expect(draft.fullFlow == before)
        #expect(!draft.isDirty)
        draft.redo()
        #expect(draft.flow.nodes.map(\.id) == ["issue", "group1", "d"])
        draft.undo()
        #expect(draft.fullFlow == before)
    }

    @Test func commandGFocusesTheNewTitleFromSeveralNodes() async throws {
        let (_, _, draft, window) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        try await pressG(window)
        window.typeText("X")
        try await window.runUntilIdle()
        #expect(draft.flow.node("group1")?.title.contains("X") == true, "the title field has the keys")
    }

    @Test func commandGAllowsOneNodeAndFocusesTheNewTitle() async throws {
        let (_, _, draft, window) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["b"])
        try await window.runUntilIdle()
        try await pressG(window)
        #expect(draft.flow.node("group1") != nil)
        #expect(draft.flow.node("b") == nil)
        #expect(draft.flow.group("group1")?.returns == "b")
        // The inspector shows the title field and typing goes into it.
        _ = try window.element(identifier: "inspector.title")
        window.typeText("X")
        try await window.runUntilIdle()
        #expect(draft.flow.node("group1")?.title.contains("X") == true, "the title field has the keys")
        #expect(draft.titleFocusRequest == nil)
    }

    @Test func eachRefusalShowsItsNoticeAndChangesNothing() async throws {
        let (model, _, draft, window) = try await fixture()
        let before = draft.fullFlow
        let undos = draft.undoStack.count

        // Nothing selected.
        draft.clearSelection()
        try await pressG(window)
        #expect(model.notice?.text == before.notice(for: .nothingSelected))

        // A kind that cannot be in a group.
        model.notice = nil
        draft.canvasSelection = CanvasSelection(nodes: ["issue", "a"])
        try await pressG(window)
        #expect(model.notice?.text == before.notice(for: .forbiddenNode("issue")))
        #expect(model.notice?.text.contains("can't go in a group") == true)

        // Two selected nodes feed nodes outside.
        model.notice = nil
        draft.connect(from: "a", to: "d", input: "a")
        let wired = draft.fullFlow
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        let afterConnect = draft.undoStack.count
        try await pressG(window)
        #expect(model.notice?.text == "A group returns one value: only one of the selected nodes may feed nodes outside it.")
        #expect(draft.fullFlow == wired)
        #expect(draft.undoStack.count == afterConnect)
        #expect(draft.canvasSelection.nodes == ["a", "b"], "the selection stays")
        #expect(undos + 1 == afterConnect)
    }

    @Test func commandGIsRefusedWhenItWouldBreakTheFlow() async throws {
        // c continues the session of a, so a group around c alone would split the conversation.
        var flow = Self.chain()
        flow.nodes[1].kind = .prompt(PromptConfig(model: "sonnet", prompt: "go {issue}", candidates: [], allowedTools: [], maxTurns: nil))
        flow.nodes[3].kind = .prompt(PromptConfig(model: "sonnet", prompt: "again {b}", candidates: [], allowedTools: [], maxTurns: nil,
                                                  continuesSessionOf: "a"))
        let (model, _, draft, window) = try await fixture(flow)
        #expect(draft.plan != nil)
        draft.canvasSelection = CanvasSelection(nodes: ["c"])
        try await pressG(window)
        #expect(model.notice?.text.hasPrefix("Grouping these nodes would break the flow") == true)
        #expect(draft.fullFlow == flow)
    }

    @Test func commandGDoesNothingWhileATextFieldHasFocus() async throws {
        let (_, _, draft, window) = try await fixture()
        let field = try window.element(identifier: "studio.name")
        window.click(at: ScreenPoint(x: field.frame.origin.x + field.frame.size.width - 4,
                                     y: field.frame.origin.y + field.frame.size.height / 2))
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        window.hover(at: try center(window, "node.issue"))
        window.typeKey("g", modifierFlags: .command)
        try await window.runUntilIdle()
        #expect(draft.flow.groups.isEmpty)
        #expect(draft.flow.nodes.count == 5)
    }

    // MARK: ⇧⌘G

    @Test func shiftCommandGRestoresAnEquivalentGraph() async throws {
        let (_, _, draft, window) = try await fixture()
        let before = draft.fullFlow
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b", "c"])
        try await pressG(window)
        let undos = draft.undoStack.count
        #expect(draft.selection == "group1")
        // The title field took focus when the call was made; a click on the card puts the keys back on the canvas.
        window.click(at: try center(window, "node.group1"))
        try await window.runUntilIdle()
        try await pressG(window, shift: true)

        let flow = draft.flow
        #expect(flow.groups.isEmpty, "no call is left, so the definition goes")
        #expect(flow.nodes.map(\.id) == ["issue", "a", "b", "c", "d"])
        #expect(Set(flow.wires) == Set(before.wires))
        for id: NodeID in ["a", "b", "c"] { #expect(flow.node(id)?.kind == before.node(id)?.kind) }
        #expect(draft.canvasSelection.nodes == ["a", "b", "c"])
        #expect(draft.undoStack.count == undos + 1, "one undo step")
        draft.undo()
        #expect(draft.flow.nodes.map(\.id) == ["issue", "group1", "d"])
    }

    @Test func shiftCommandGKeepsTheGroupWhileAnotherCallUsesIt() async throws {
        let (_, _, draft, window) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        try await pressG(window)
        let second = try #require(draft.addGroupCall("group1"))
        try await window.runUntilIdle()
        window.click(at: try center(window, "node.\(second.rawValue)"))
        try await window.runUntilIdle()
        #expect(draft.selection == second)
        try await pressG(window, shift: true)
        #expect(draft.flow.group("group1") != nil)
        #expect(draft.flow.calls(of: "group1").count == 1)
        // With nothing but a plain node selected, ⇧⌘G does nothing.
        draft.selection = "d"
        let before = draft.fullFlow
        try await pressG(window, shift: true)
        #expect(draft.fullFlow == before)
    }

    // MARK: Card and inspector

    @Test func theCallCardShowsTheGroupAndItsParameters() async throws {
        let (_, _, draft, window) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b", "c"])
        try await pressG(window)
        #expect(try window.element(identifier: "node.group1.title").value == "Group 1")
        #expect(try window.element(identifier: "node.group1.summary").value == "Group 1 \u{00B7} 3 steps")
        #expect(try window.element(identifier: "node.group1.parameters").value == "in: issue")
        let call = try #require(draft.flow.node("group1"))
        #expect(call.kindLabel == "GROUP")
        #expect(!call.hasExposedInput(group: draft.flow.group("group1")))
    }

    @Test func aCallExposesTheGroupsParametersAtLaunch() async throws {
        let (_, _, draft, _) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        draft.groupSelection()
        let def = try #require(draft.flow.group("group1"))
        // Unwire the parameter and expose it on the call itself.
        draft.setInputMode("group1", "issue", .exposed)
        let call = try #require(draft.flow.node("group1"))
        #expect(draft.flow.inputNames(of: "group1") == ["issue"])
        #expect(call.hasExposedInput(group: def))
        #expect(!call.hasExposedInput, "without the group the call has no inputs to look at")
    }

    @Test func theInspectorOfACallListsItsParametersAndHasOpenAndUngroup() async throws {
        let (_, _, draft, window) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["b", "c"])
        try await pressG(window)
        #expect(try window.element(identifier: "inspector.group.name").value == "Group 1 \u{00B7} 2 steps")
        #expect(try window.element(identifier: "inspector.input.a.source").value == "A")
        _ = try window.element(identifier: "inspector.group.open")
        try window.click(window.element(identifier: "inspector.group.ungroup"))
        try await window.runUntilIdle()
        #expect(draft.flow.groups.isEmpty)
        #expect(draft.flow.nodes.map(\.id) == ["issue", "a", "b", "c", "d"])
    }

    @Test func wiringIntoACallFeedsTheFirstFreeParameter() async throws {
        var flow = Self.chain()
        flow.nodes[2].kind = .shell(ShellConfig(command: "echo {a} {issue}"))
        flow.wires.append(Wire(from: "issue", to: "b", input: "issue"))
        let (_, _, draft, _) = try await fixture(flow)
        draft.canvasSelection = CanvasSelection(nodes: ["b"])
        draft.groupSelection()
        #expect(draft.flow.group("group1")?.parameters.map(\.name) == ["a", "issue"])
        draft.edit("unwire") { $0.wires.removeAll { $0.to == "group1" && $0.input == "issue" } }
        // a is wired, issue is not: a new wire lands on issue.
        draft.connect(from: "issue", to: "group1")
        #expect(Set(draft.flow.inputs(of: "group1").map(\.input)) == ["a", "issue"])
        // Both are fed now: another wire has nowhere to go.
        let before = draft.fullFlow
        draft.connect(from: "issue", to: "group1")
        #expect(draft.fullFlow == before)
    }

    // MARK: Palette

    @Test func theGroupsSectionAddsASecondCall() async throws {
        let (_, _, draft, window) = try await fixture()
        #expect(!draft.visiblePaletteGroups.contains { $0.title == "GROUPS" }, "none before the first group")
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        try await pressG(window)
        #expect(draft.visiblePaletteGroups.last { $0.title != "NOTES" }?.title == "GROUPS")
        let row = try window.element(identifier: "palette.group.group1")
        let undos = draft.undoStack.count
        try window.click(row)
        try await window.runUntilIdle()
        let calls = draft.flow.calls(of: "group1")
        #expect(calls.map(\.id) == ["group1", "group2"])
        #expect(calls[1].title == "Group 1")
        #expect(draft.selection == "group2")
        #expect(draft.undoStack.count == undos + 1)
        #expect(draft.flow.groups.count == 1, "one definition, two calls")
        _ = try window.element(identifier: "node.group2")
        // The Find field filters the section like the others.
        draft.paletteFilter = "group"
        #expect(draft.visiblePaletteGroups.flatMap(\.items) == [.group("group1", "Group 1")])
    }

    @Test func saveAndReopenKeepTheGroup() async throws {
        let (model, client, draft, window) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        try await pressG(window)
        #expect(draft.isDirty)
        #expect(await model.saveDraft())
        let saved = try #require(client.files.saved.last)
        #expect(saved.flow.groups.count == 1)
        #expect(saved.flow.node("group1") != nil)
        #expect(!draft.isDirty)
        // The file holds the group: encoding and decoding gives it back.
        let data = try JSONEncoder().encode(saved.flow)
        #expect(try JSONDecoder().decode(Flow.self, from: data) == saved.flow)
        // Reopen it.
        client.files.flows[saved.url] = saved.flow
        let reopened = FlowDraft(flow: try client.loadFlow(saved.url), location: .library(file: saved.url))
        #expect(reopened.flow.group("group1")?.nodes.map(\.id) == ["a", "b"])
        #expect(reopened.plan != nil)
        #expect(!reopened.isDirty)
    }

    @Test func nodesInAnOpenRunShowTheirCallsAsOneAggregate() async throws {
        let (_, _, draft, window) = try await fixture()
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        try await pressG(window)
        var run = makeRun()
        run.flow = try draft.fullFlow.expanded()
        run.nodes = [
            NodeKey(node: "group1.a"): NodeRun(state: .succeeded),
            NodeKey(node: "group1.b"): NodeRun(state: .running),
        ]
        let call = try #require(draft.flow.node("group1")), plain = try #require(draft.flow.node("d"))
        let overlay = try #require(NodeOverlay.makeCall(node: call, run: run))
        #expect(overlay.text == NodeStateStyle(.running).text)
        run.nodes[NodeKey(node: "group1.b")] = NodeRun(state: .succeeded)
        #expect(NodeOverlay.makeCall(node: call, run: run)?.text == NodeStateStyle(.succeeded).text)
        run.nodes[NodeKey(node: "group1.b")] = NodeRun(state: .waiting)
        #expect(NodeOverlay.makeCall(node: call, run: run)?.text == "1/2 done")
        #expect(NodeOverlay.makeCall(node: plain, run: run) == nil)
    }
}
