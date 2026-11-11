import Foundation
import MetalFlowCore
import MetalUI
import MetalUITesting
import Testing
@testable import MetalFlowKit

/// Opening a group on the canvas and editing its body: the scope, the breadcrumb, parameters and the return node.
@MainActor
@Suite struct CanvasGroupEditingTests {
    let repo = URL(fileURLWithPath: "/repo")

    /// The chain from `CanvasGroupTests` with a and b grouped as `group1`, the canvas focused.
    func grouped() async throws -> (AppModel, FakeEngineClient, FlowDraft, TestWindow) {
        let client = FakeEngineClient(restored: [], repos: [repo], gitRepoPaths: [])
        let model = AppModel(client: client, notifier: NoopNotifier())
        let window = try appWindow(model: model, size: metalFlowWindowSize)
        try await window.runUntilIdle()
        await model.waitUntilReady()
        model.screen = .studio
        try await window.runUntilIdle()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("groups-\(UUID().uuidString).flow")
        let draft = FlowDraft(flow: CanvasGroupTests.chain(), location: .library(file: file))
        model.draft = draft
        try await window.runUntilIdle()
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        #expect(draft.groupSelection() == nil)
        try await window.runUntilIdle()
        return (model, client, draft, window)
    }

    func center(_ window: TestWindow, _ id: String) throws -> ScreenPoint {
        let f = try window.element(identifier: id).frame
        return ScreenPoint(x: f.origin.x + f.size.width / 2, y: f.origin.y + f.size.height / 2)
    }

    func key(_ window: TestWindow, _ key: KeyEquivalent, _ draft: FlowDraft) async throws {
        window.hover(at: try center(window, "canvas"))
        window.typeKey(key)
        try await window.runUntilIdle()
    }

    func open(_ draft: FlowDraft, _ window: TestWindow, _ id: NodeID = "group1") async throws {
        draft.openGroup(id)
        try await window.runUntilIdle()
    }

    // MARK: Opening

    @Test func doubleClickOpensTheBodyWithParameterAndReturnMarkers() async throws {
        let (_, _, draft, window) = try await grouped()
        window.doubleClick(at: try center(window, "node.group1"))
        try await window.runUntilIdle()
        #expect(draft.scope == ["group1"])
        #expect(draft.flow.nodes.map(\.id) == ["param:issue", "param:+", "a", "b"])
        #expect(draft.flow.name == "Group 1")
        #expect(draft.canvasSelection.isEmpty)
        _ = try window.element(identifier: "breadcrumb")
        #expect(try window.element(identifier: "breadcrumb.root").label == "Chain")
        _ = try window.element(identifier: "breadcrumb.group")
        _ = try window.element(identifier: "node.param:issue")
        #expect(try window.element(identifier: "node.param:issue.title").value == "issue")
        _ = try window.element(identifier: "node.b.return")
        #expect(throws: Error.self) { try window.element(identifier: "node.a.return") }
        #expect(try window.element(identifier: "inspector.group.uses").value == "Used 1 time in this flow")
        // The top-level nodes are gone from the canvas.
        #expect(throws: Error.self) { try window.element(identifier: "node.c") }
        // The parameter stand-in is wired to its target.
        #expect(draft.flow.wires.contains(Wire(from: "param:issue", to: "a", input: "issue")))
    }

    @Test func returnOpensTheSelectedCallAndIgnoresOtherNodes() async throws {
        let (_, _, draft, window) = try await grouped()
        window.click(at: try center(window, "node.c"))
        try await window.runUntilIdle()
        try await key(window, .return, draft)
        #expect(draft.scope.isEmpty)
        window.click(at: try center(window, "node.group1"))
        try await window.runUntilIdle()
        try await key(window, .return, draft)
        #expect(draft.scope == ["group1"])
        // Opening the open group again does nothing.
        #expect(!draft.openGroup("group1"))
    }

    @Test func breadcrumbAndEscapeGoBackUp() async throws {
        let (_, _, draft, window) = try await grouped()
        let top = draft.geometry
        try await open(draft, window)
        try window.click(window.element(identifier: "breadcrumb.root"))
        try await window.runUntilIdle()
        #expect(draft.scope.isEmpty)
        #expect(draft.flow.nodes.map(\.id) == ["issue", "group1", "c", "d"])
        #expect(draft.geometry == top, "the view it left is back")
        #expect(throws: Error.self) { try window.element(identifier: "breadcrumb") }

        try await open(draft, window)
        // Esc first clears the selection, then goes up.
        window.click(at: try center(window, "node.a"))
        try await window.runUntilIdle()
        #expect(draft.selection == "a")
        try await key(window, .escape, draft)
        #expect(draft.scope == ["group1"])
        #expect(draft.canvasSelection.isEmpty)
        try await key(window, .escape, draft)
        #expect(draft.scope.isEmpty)
        try await key(window, .escape, draft)
        #expect(draft.scope.isEmpty)
    }

    @Test func nestedGroupsGiveABreadcrumbPerLevel() async throws {
        let (_, _, draft, window) = try await grouped()
        // group1 and c become group2.
        draft.canvasSelection = CanvasSelection(nodes: ["group1", "c"])
        #expect(draft.groupSelection() == nil)
        try await window.runUntilIdle()
        #expect(draft.flow.group("group2")?.nodes.map(\.id) == ["group1", "c"])
        let inner = try #require(draft.flow.group("group2")?.nodes.first { $0.id == "group1" })
        #expect(inner.kind == .group(GroupCallConfig(group: "group1")))
        let outer = try #require(draft.flow.nodes.first { if case .group(let c) = $0.kind { c.group == "group2" } else { false } })
        #expect(draft.plan != nil, "nested groups validate")
        try await open(draft, window, outer.id)
        #expect(draft.scope == ["group2"])
        // group2 holds a call of group1: group1 may be called here; group2 may not call itself.
        #expect(draft.callableGroups.map(\.id) == ["group1"])
        try await open(draft, window, "group1")
        #expect(draft.scope == ["group2", "group1"])
        #expect(draft.callableGroups.isEmpty, "group1 and the group that calls it are no choice inside group1")
        #expect(try window.element(identifier: "breadcrumb.1").label == "Group 2")
        try window.click(window.element(identifier: "breadcrumb.1"))
        try await window.runUntilIdle()
        #expect(draft.scope == ["group2"])
        draft.closeScope(toDepth: 0)
        #expect(draft.scope.isEmpty)
    }

    // MARK: Editing

    @Test func editingABodyNodeChangesWhatBothCallsRun() async throws {
        let (_, _, draft, window) = try await grouped()
        let second = try #require(draft.addGroupCall("group1"))
        draft.connect(from: "issue", to: second)
        let before = draft.fullFlow
        let undos = draft.undoStack.count
        try await open(draft, window)
        draft.selection = "b"
        draft.editShell("b") { $0.command = "echo changed {a}" }
        try await window.runUntilIdle()
        #expect(draft.undoStack.count == undos + 1, "one undo step")
        #expect(draft.isDirty)
        draft.closeScope()
        let expanded = try draft.fullFlow.expanded()
        for id in [NodeID(rawValue: "group1.b"), NodeID(rawValue: second.rawValue + ".b")] {
            #expect(expanded.node(id)?.kind == .shell(ShellConfig(command: "echo changed {a}")), "\(id.rawValue)")
        }
        #expect(draft.flow.calls(of: "group1").count == 2)
        // Undo works from the top level and from inside, and brings the draft back to clean.
        try await open(draft, window)
        draft.undo()
        #expect(draft.scope == ["group1"], "the group is still there")
        #expect(draft.flow.node("b")?.kind == .shell(ShellConfig(command: "echo {a}")))
        #expect(draft.fullFlow == before)
        draft.redo()
        #expect(draft.flow.node("b")?.kind == .shell(ShellConfig(command: "echo changed {a}")))
    }

    @Test func undoPastTheGroupLeavesIt() async throws {
        let (_, _, draft, window) = try await grouped()
        try await open(draft, window)
        draft.undo()
        #expect(draft.scope.isEmpty)
        #expect(draft.flow.groups.isEmpty)
        #expect(draft.flow.nodes.map(\.id) == ["issue", "a", "b", "c", "d"])
        draft.redo()
        #expect(draft.scope.isEmpty, "redo does not reopen it")
        #expect(draft.flow.group("group1") != nil)
    }

    @Test func dirtyStateAndSaveWorkFromInsideAGroup() async throws {
        let (model, client, draft, window) = try await grouped()
        #expect(await model.saveDraft())
        #expect(!draft.isDirty)
        try await open(draft, window)
        draft.editShell("a") { $0.command = "echo hi {issue}" }
        #expect(draft.isDirty)
        // Saving writes the whole flow, not the open body.
        #expect(await model.saveDraft())
        let saved = try #require(client.files.saved.last)
        #expect(saved.flow.nodes.map(\.id) == ["issue", "group1", "c", "d"])
        #expect(saved.flow.group("group1")?.nodes.first?.kind == .shell(ShellConfig(command: "echo hi {issue}")))
        #expect(!saved.flow.nodes.contains { $0.id.isParameterNode })
        #expect(saved.flow.groups.flatMap(\.nodes).allSatisfy { !$0.id.isParameterNode })
        #expect(!draft.isDirty)
        #expect(draft.scope == ["group1"])
        draft.undo()
        #expect(draft.isDirty, "undo past the save is an edit again")
        draft.redo()
        #expect(!draft.isDirty)
    }

    @Test func parametersAreAddedByWiringFromThePlusAndRemovedWithTheirNode() async throws {
        let (_, _, draft, window) = try await grouped()
        try await open(draft, window)
        draft.editShell("b") { $0.command = "echo {a} {extra}" }
        draft.connect(from: .newParameter, to: "b")
        try await window.runUntilIdle()
        let def = try #require(draft.currentGroup)
        #expect(def.parameters.map(\.name) == ["issue", "extra"])
        #expect(def.parameters[1].targets == [WireTarget(node: "b", input: "extra")])
        _ = try window.element(identifier: "node.param:extra")
        #expect(draft.flow.nodes.map(\.id) == ["param:issue", "param:extra", "param:+", "a", "b"])
        // The call lacks the new value until it is wired.
        draft.closeScope()
        #expect(draft.plan == nil)
        draft.connect(from: "issue", to: "group1")
        #expect(draft.flow.inputs(of: "group1").map(\.input).sorted() == ["extra", "issue"])
        #expect(draft.plan != nil)

        try await open(draft, window)
        draft.selection = "param:extra"
        draft.deleteSelection()
        #expect(draft.currentGroup?.parameters.map(\.name) == ["issue"])
        draft.closeScope()
        #expect(draft.flow.inputs(of: "group1").map(\.input) == ["issue"], "the call lost the wire of the removed parameter")
        // The + stand-in is not a node to delete.
        try await open(draft, window)
        draft.selection = .newParameter
        draft.deleteSelection()
        #expect(draft.flow.node(.newParameter) != nil)
        // A wire into a stand-in is refused.
        let before = draft.fullFlow
        draft.connect(from: "a", to: "param:issue")
        #expect(draft.fullFlow == before)
    }

    @Test func aWiredParameterCanFeedSeveralInputs() async throws {
        let (_, _, draft, window) = try await grouped()
        try await open(draft, window)
        draft.editShell("b") { $0.command = "echo {a} {issue}" }
        draft.connect(from: "param:issue", to: "b")
        #expect(draft.currentGroup?.parameters == [
            GroupParameter(name: "issue", targets: [WireTarget(node: "a", input: "issue"), WireTarget(node: "b", input: "issue")])])
        draft.closeScope()
        #expect(draft.plan != nil)
    }

    @Test func returnThisValueSetsTheReturnedNode() async throws {
        let (_, _, draft, window) = try await grouped()
        try await open(draft, window)
        window.click(at: try center(window, "node.a"))
        try await window.runUntilIdle()
        try window.click(window.element(identifier: "inspector.group.return"))
        try await window.runUntilIdle()
        #expect(draft.currentGroup?.returns == "a")
        _ = try window.element(identifier: "node.a.return")
        _ = try window.element(identifier: "inspector.group.returns")
        #expect(throws: Error.self) { try window.element(identifier: "inspector.group.return") }
        draft.closeScope()
        let expanded = try draft.fullFlow.expanded()
        #expect(expanded.wires.contains { $0.from == "group1.a" && $0.to == "c" })
        // Deleting the returned node falls back to the last one left.
        try await open(draft, window)
        draft.deleteNode("a")
        #expect(draft.currentGroup?.returns == "b")
    }

    @Test func renamingThroughTheBreadcrumbRenamesTheGroupAndItsCalls() async throws {
        let (_, _, draft, window) = try await grouped()
        let second = try #require(draft.addGroupCall("group1"))
        draft.editNode(second, "title") { $0.title = "Mine" }
        try await open(draft, window)
        let field = try window.element(identifier: "breadcrumb.group")
        window.click(at: ScreenPoint(x: field.frame.origin.x + field.frame.size.width - 4,
                                     y: field.frame.origin.y + field.frame.size.height / 2))
        window.typeText("X")
        try await window.runUntilIdle()
        #expect(draft.currentGroup?.name == "Group 1X")
        #expect(draft.flow.name == "Group 1X")
        draft.closeScope()
        #expect(draft.flow.node("group1")?.title == "Group 1X", "a call named like the group follows it")
        #expect(draft.flow.node(second)?.title == "Mine", "a call with its own name keeps it")
        // The toolbar still names the flow.
        #expect(draft.fullFlow.name == "Chain")
    }

    @Test func theFlowNameFieldStaysTheFlowsInsideAGroup() async throws {
        let (_, _, draft, window) = try await grouped()
        try await open(draft, window)
        #expect(try window.element(identifier: "studio.name").value == "Chain")
    }

    @Test func groupingInsideAGroupNestsIt() async throws {
        let (_, _, draft, window) = try await grouped()
        try await open(draft, window)
        draft.canvasSelection = CanvasSelection(nodes: ["a", "b"])
        #expect(draft.groupSelection() == nil)
        let def = try #require(draft.fullFlow.group("group1"))
        #expect(def.nodes.map(\.id) == ["group1"], "the body is one call of group2")
        #expect(def.returns == "group1")
        #expect(def.parameters == [GroupParameter(name: "issue", targets: [WireTarget(node: "group1", input: "issue")])])
        #expect(draft.fullFlow.group("group2")?.nodes.map(\.id) == ["a", "b"])
        #expect(draft.plan != nil)
        // The parameter stand-in cannot be grouped.
        draft.canvasSelection = CanvasSelection(nodes: ["param:issue", "group1"])
        #expect(draft.groupSelection()?.contains("can't go in a group") == true)
        // Ungrouping the inner call gives the nodes back, and the body returns the inlined node.
        draft.selection = "group1"
        #expect(draft.ungroupSelection())
        #expect(draft.currentGroup?.nodes.map(\.id) == ["a", "b"])
        #expect(draft.currentGroup?.returns == "b")
        #expect(draft.fullFlow.group("group2") == nil)
        #expect(draft.plan != nil)
    }

    // MARK: Palette

    @Test func theBodyPaletteHidesKindsAGroupCannotHold() async throws {
        let (_, _, draft, window) = try await grouped()
        _ = try window.element(identifier: "palette.repo")
        _ = try window.element(identifier: "palette.note")
        try await open(draft, window)
        let entries = draft.visiblePaletteGroups.flatMap(\.items)
        #expect(entries == [.node(.prompt), .node(.shell), .node(.mcpTool), .node(.gate)])
        for hidden in ["repo", "input", "judge", "pick", "openpr", "review", "note"] {
            #expect(throws: Error.self) { try window.element(identifier: "palette.\(hidden)") }
        }
        _ = try window.element(identifier: "palette.shell")
        // A click adds a node to the body, one undo step, and not to the flow's top level.
        try window.click(window.element(identifier: "palette.shell"))
        try await window.runUntilIdle()
        #expect(draft.currentGroup?.nodes.map(\.id) == ["a", "b", "shell1"])
        draft.closeScope()
        #expect(draft.flow.nodes.map(\.id) == ["issue", "group1", "c", "d"])
        // The Tab search follows the same rules.
        try await open(draft, window)
        draft.openNodeSearch()
        draft.setNodeSearchQuery("pick")
        #expect(draft.nodeSearchMatches.isEmpty)
        // N adds no note in a body.
        draft.closeNodeSearch()
        try await key(window, "n", draft)
        #expect(draft.flow.notes.isEmpty)
    }

    // MARK: Errors and runs

    @Test func validationErrorsNameTheCallAndInnerNodes() async throws {
        let (_, _, draft, window) = try await grouped()
        try await open(draft, window)
        draft.editShell("b") { $0.command = "echo {a} {nope}" }
        let inside = try #require(StudioBody.problem(draft, launchError: nil))
        draft.closeScope()
        let top = try #require(StudioBody.problem(draft, launchError: nil))
        #expect(inside == top, "the banner reads the whole flow wherever the canvas is")
        #expect(top.contains("Group 1 \u{203A} B"), "\(top)")
        #expect(!top.contains("group1.b"))
    }

    @Test func runStepsOfOneCallStayAdjacentAndNamedByGroupAndStep() async throws {
        let (_, _, draft, _) = try await grouped()
        var run = makeRun()
        run.flow = try draft.fullFlow.expanded()
        let titles = StepsSection.rows(run).map(\.title)
        let a = try #require(titles.firstIndex(of: "Group 1 \u{203A} A")), b = try #require(titles.firstIndex(of: "Group 1 \u{203A} B"))
        #expect(b == a + 1, "\(titles)")
    }
}
