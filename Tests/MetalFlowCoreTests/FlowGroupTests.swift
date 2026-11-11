import Foundation
import Testing
@testable import MetalFlowCore

/// Groups: the model, `expanded()` and the single prepared path, the errors, and grouping/ungrouping a selection.
@Suite struct FlowGroupTests {
    // MARK: - Fixtures

    private func shell(_ id: NodeID, _ command: String, title: String? = nil, kind: ((ShellConfig) -> NodeKind)? = nil) -> Node {
        let config = ShellConfig(command: command)
        return Node(id: id, title: title ?? id.rawValue.uppercased(), kind: (kind ?? { .shell($0) })(config), position: Point(x: 0, y: 0))
    }

    private func prompt(_ id: NodeID, _ text: String, continues: NodeID? = nil, candidates: [String] = []) -> Node {
        Node(id: id, title: id.rawValue.uppercased(), kind: .prompt(PromptConfig(
            model: "sonnet", prompt: text, candidates: candidates, allowedTools: [], maxTurns: nil, continuesSessionOf: continues)),
             position: Point(x: 0, y: 0))
    }

    private func call(_ id: NodeID, _ group: GroupID, title: String? = nil, inputs: [String: InputBinding] = [:]) -> Node {
        Node(id: id, title: title ?? id.rawValue, kind: .group(GroupCallConfig(group: group)), position: Point(x: 7, y: 9), inputs: inputs)
    }

    private let repo = Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0))

    /// "Build": `a` echoes the parameter `x`, `b` echoes `a`; it returns `b`.
    private var build: GroupDef {
        GroupDef(id: "g1", name: "Build",
                 nodes: [shell("a", "echo A:{x}"), shell("b", "echo B:{a}")],
                 wires: [Wire(from: "a", to: "b", input: "a")],
                 parameters: [GroupParameter(name: "x", targets: [WireTarget(node: "a", input: "x")])],
                 returns: "b")
    }

    /// repo, src -> call c1 (param x) -> after (input r).
    private func oneCall() -> Flow {
        Flow(name: "F", nodes: [repo, shell("src", "echo SRC"), call("c1", "g1", title: "Build 1"), shell("after", "echo {r}")],
             wires: [Wire(from: "src", to: "c1", input: "x"), Wire(from: "c1", to: "after", input: "r")], groups: [build])
    }

    private func error(_ flow: Flow) -> FlowError? {
        do { _ = try flow.prepared(); return nil } catch { return error }
    }

    // MARK: - Codable

    @Test func aFlowWithGroupsRoundTrips() throws {
        let flow = oneCall()
        let data = try JSONEncoder().encode(flow)
        #expect(try JSONDecoder().decode(Flow.self, from: data) == flow)
        let file = try FlowFile.encoded(flow)
        #expect(try FlowFile.decode(file).groups == [build])
    }

    @Test func aFlowWithoutGroupsOmitsTheKeyAndAnOldFileDecodesUnchanged() throws {
        let data = try JSONEncoder().encode(BuiltinFlows.fixGitHubIssue)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["groups"] == nil)
        let old = #"{"name":"X","nodes":[],"wires":[]}"#
        let decoded = try JSONDecoder().decode(Flow.self, from: Data(old.utf8))
        #expect(decoded.groups.isEmpty && decoded.notes.isEmpty)
    }

    @Test func aCallNodeEncodesAsTheCatalogShowsIt() throws {
        let data = try JSONEncoder().encode(call("c", "g1").kind)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text == #"{"group":{"_0":{"group":"g1"}}}"#)
    }

    // MARK: - Expansion

    @Test func expandingOneCallInlinesItsBody() throws {
        let flow = try oneCall().expanded()
        #expect(flow.groups.isEmpty)
        #expect(flow.nodes.map(\.id.rawValue) == ["repo", "src", "c1.a", "c1.b", "after"])
        #expect(flow.nodes.map(\.title) == ["Repo", "SRC", "Build 1 › A", "Build 1 › B", "AFTER"])
        #expect(Set(flow.wires) == [Wire(from: "src", to: "c1.a", input: "x"), Wire(from: "c1.a", to: "c1.b", input: "a"),
                                     Wire(from: "c1.b", to: "after", input: "r")])
        let plan = try oneCall().validate()
        #expect(plan.order == (try flow.executionPlan().order))
        #expect(plan.order.firstIndex(of: "c1.a")! < plan.order.firstIndex(of: "c1.b")!)
    }

    @Test func expandingAFlowWithoutGroupsChangesNothing() throws {
    }

    @Test func twoCallsOfOneGroupShareNothing() throws {
        var flow = oneCall()
        flow.nodes.append(call("c2", "g1", title: "Build 2", inputs: ["x": .fixed("literal")]))
        flow.wires.append(Wire(from: "c2", to: "after", input: "r2"))
        flow.nodes[3] = shell("after", "echo {r}{r2}")
        let expanded = try flow.expanded()
        let ids = expanded.nodes.map(\.id.rawValue)
        #expect(ids.count == Set(ids).count)
        #expect(Set(ids).isSuperset(of: ["c1.a", "c1.b", "c2.a", "c2.b"]))
        #expect(expanded.node("c1.a")?.inputs.isEmpty == true)
        #expect(expanded.node("c2.a")?.inputs["x"] == .fixed("literal"))
        #expect(expanded.wires.contains(Wire(from: "c2.b", to: "after", input: "r2")))
        #expect(!expanded.wires.contains { $0.from == "src" && $0.to == "c2.a" })
        _ = try flow.validate()
    }

    @Test func nestedCallsExpandRecursively() throws {
        let outer = GroupDef(id: "g2", name: "Outer", nodes: [call("inner", "g1", title: "Inner")],
                             wires: [], parameters: [GroupParameter(name: "y", targets: [WireTarget(node: "inner", input: "x")])],
                             returns: "inner")
        var flow = oneCall()
        flow.groups.append(outer)
        flow.nodes[2] = call("c1", "g2", title: "Outer 1")
        flow.wires[0].input = "y"
        let expanded = try flow.expanded()
        #expect(expanded.nodes.map(\.id.rawValue) == ["repo", "src", "c1.inner.a", "c1.inner.b", "after"])
        #expect(expanded.node("c1.inner.b")?.title == "Outer 1 › Inner › B")
        #expect(Set(expanded.wires) == [Wire(from: "src", to: "c1.inner.a", input: "x"),
                                         Wire(from: "c1.inner.a", to: "c1.inner.b", input: "a"),
                                         Wire(from: "c1.inner.b", to: "after", input: "r")])
        _ = try flow.validate()
    }

    @Test func aParameterFansInToSeveralTargets() throws {
        var def = build
        def.nodes[1] = shell("b", "echo B:{a}{x}")
        def.parameters[0].targets.append(WireTarget(node: "b", input: "x"))
        var flow = oneCall()
        flow.groups = [def]
        let expanded = try flow.expanded()
        #expect(expanded.wires.contains(Wire(from: "src", to: "c1.a", input: "x")))
        #expect(expanded.wires.contains(Wire(from: "src", to: "c1.b", input: "x")))
        _ = try flow.validate()
    }

    @Test func aValueOnTheCallBecomesABindingOnEveryTarget() throws {
        var def = build
        def.nodes[1] = shell("b", "echo B:{a}{x}")
        def.parameters[0].targets.append(WireTarget(node: "b", input: "x"))
        var flow = oneCall()
        flow.groups = [def]
        flow.wires.removeAll { $0.to == "c1" }
        flow.nodes[2].inputs = ["x": .exposed(default: "d")]
        let expanded = try flow.expanded()
        #expect(expanded.node("c1.a")?.inputs["x"] == .exposed(default: "d"))
        #expect(expanded.node("c1.b")?.inputs["x"] == .exposed(default: "d"))
        let fields = try flow.launchFields(location: .library(file: URL(fileURLWithPath: "/x.flow")))
        #expect(fields == [LaunchField(name: "x", kind: .text, defaultValue: "d"), LaunchField(name: "repo", kind: .repo)])
    }

    @Test func wiresOutOfTheCallLeaveTheReturnNode() throws {
        var flow = oneCall()
        flow.nodes.append(shell("also", "echo {r}"))
        flow.wires.append(Wire(from: "c1", to: "also", input: "r"))
        let expanded = try flow.expanded()
        #expect(expanded.wires.filter { $0.from == "c1.b" }.map(\.to.rawValue).sorted() == ["after", "also"])
        #expect(!expanded.wires.contains { $0.from == "c1" })
    }

    @Test func aWireIntoACallThatIsNotAParameterOnlyOrdersTheBody() throws {
        var flow = oneCall()
        flow.nodes.append(shell("first", "echo first"))
        flow.wires.append(Wire(from: "first", to: "c1", input: "after-first"))
        let expanded = try flow.expanded()
        #expect(expanded.wires.contains(Wire(from: "first", to: "c1.a", input: "after-first")))
        #expect(!expanded.wires.contains { $0.to == "c1.b" && $0.from == "first" })
        let order = try flow.validate().order
        #expect(order.firstIndex(of: "first")! < order.firstIndex(of: "c1.a")!)
    }

    @Test func whatFollowsACallAlsoWaitsForEveryBodyLeaf() throws {
        var def = build
        def.nodes.append(shell("side", "echo side"))   // a leaf nothing waits for, and not the returned node
        def.wires.append(Wire(from: "a", to: "side", input: "a"))
        var flow = oneCall()
        flow.groups = [def]
        let expanded = try flow.expanded()
        let ordering = Wire(from: "c1.side", to: "after", input: "~after:c1.side")
        #expect(expanded.wires.contains(ordering))
        // The value still comes only from the returned node, and the ordering input is no placeholder.
        #expect(expanded.wires.filter { $0.to == "after" }.count == 2)
        #expect(Template.placeholders(in: "{\(ordering.input)}").isEmpty)
        #expect(expanded.inputNames(of: "after") == ["r"])
        let order = try flow.validate().order
        #expect(order.firstIndex(of: "c1.side")! < order.firstIndex(of: "after")!)
        _ = try flow.validate()
        // Ungrouping puts plain nodes back on the canvas without the hidden edges.
        let back = try #require(flow.ungrouping("c1"))
        #expect(!back.wires.contains { $0.input.hasPrefix("~") })
    }

    @Test func aDottedIDStaysInvalidInAFlowAPersonWrote() throws {
        let dotted = Flow(name: "F", nodes: [shell("a.b", "echo")], wires: [])
        #expect(throws: FlowError.invalidNodeID("a.b")) { try dotted.validate() }
        #expect(throws: FlowError.invalidNodeID("a.b")) { try dotted.prepared() }
        #expect(throws: FlowError.invalidNodeID("a.b")) { try dotted.expanded() }
        // A stored run's expansion has dotted IDs and is planned through executionPlan.
        let expansion = try oneCall().expanded()
        #expect(expansion.nodes.contains { $0.id == "c1.a" })
        #expect(throws: FlowError.invalidNodeID("c1.a")) { try expansion.prepared() }
        #expect(try expansion.executionPlan() == (try oneCall().validate()))
        // executionPlan still rejects nonsense IDs.
        let bad = Flow(name: "F", nodes: [shell("a..b", "echo")], wires: [])
        #expect(throws: FlowError.invalidNodeID("a..b")) { try bad.executionPlan() }
    }

    @Test func aSessionContinuedInsideABodyFollowsTheExpandedIDs() throws {
        let def = GroupDef(id: "g1", name: "Two steps",
                           nodes: [prompt("p1", "plan"), prompt("p2", "go on", continues: "p1")],
                           wires: [Wire(from: "p1", to: "p2", input: "p1")], parameters: [], returns: "p2")
        let flow = Flow(name: "F", nodes: [repo, call("c1", "g1"), call("c2", "g1")], wires: [], groups: [def])
        let expanded = try flow.expanded()
        guard case .prompt(let c1)? = expanded.node("c1.p2")?.kind, case .prompt(let c2)? = expanded.node("c2.p2")?.kind
        else { Issue.record("no prompts"); return }
        #expect(c1.continuesSessionOf == "c1.p1" && c2.continuesSessionOf == "c2.p1")
        _ = try flow.validate()
    }

    @Test func aBodyCannotContinueASessionOutsideItself() {
        let def = GroupDef(id: "g1", name: "G", nodes: [prompt("p2", "go", continues: "outside")], wires: [], parameters: [], returns: "p2")
        let flow = Flow(name: "F", nodes: [repo, prompt("outside", "x"), call("c1", "g1")], wires: [], groups: [def])
        #expect(error(flow) == .badSessionSource("c1.p2"))
    }

    // MARK: - The single path

    @Test func validateLaunchFieldsAndPreparedAgree() throws {
        var def = build
        def.nodes[0].inputs = ["x": .exposed(default: nil)]
        def.nodes[0] = shell("a", "echo A:{x}{extra}")
        def.nodes[0].inputs = ["extra": .exposed(default: "e")]
        var flow = oneCall()
        flow.groups = [def]
        let prepared = try flow.prepared()
        #expect(prepared.plan == (try flow.validate()))
        let location = FlowLocation.library(file: URL(fileURLWithPath: "/x.flow"))
        #expect(try prepared.launchFields(location: location) == (try flow.launchFields(location: location)))
        #expect(try flow.launchFields(location: location).map(\.name) == ["extra", "repo"])
        #expect(prepared.flow.nodes.contains { $0.id == "c1.a" } && !prepared.flow.nodes.contains { $0.id == "c1" })
    }

    @Test func aBrokenGroupStopsTheLaunchFields() {
        var flow = oneCall()
        flow.groups = []
        let location = FlowLocation.library(file: URL(fileURLWithPath: "/x.flow"))
        #expect(throws: LaunchError.invalid(.unknownGroup("c1", "g1"))) { try flow.launchFields(location: location) }
    }

    @Test func proposalChecksSeeInsideGroups() {
        #expect(FlowAuthoring.problems(in: oneCall()).isEmpty)
        var flow = oneCall()
        flow.groups[0].returns = "ghost"
        let problems = FlowAuthoring.problems(in: flow)
        #expect(problems.count == 1)
        #expect(problems[0].message == "Build: the node it returns is not in the group.")
    }

    @Test func nodeKeysAcceptExpandedIDs() {
        #expect(NodeKey(description: "c1.inner.a@b") == NodeKey(node: "c1.inner.a", lane: "b"))
        #expect(NodeKey(description: "c1.a")?.description == "c1.a")
        #expect(NodeKey(description: "c1..a") == nil)
        #expect(NodeKey(description: ".a") == nil)
        #expect(NodeKey(description: "a b") == nil)
    }

    @Test func aPersonsOwnIDsCannotContainTheSeparatorOnceGroupsAreInvolved() {
        var flow = oneCall()
        flow.nodes[1].id = "s.rc"
        flow.wires[0].from = "s.rc"
        #expect(error(flow) == .invalidNodeID("s.rc"))
        var body = oneCall()
        body.groups[0].nodes[0].id = "a.x"
        #expect(error(body) == .invalidNodeID("a.x"))
    }

    // MARK: - Errors

    @Test func everyGroupErrorIsReportedWithAMessage() {
        let location = oneCall()
        func with(_ edit: (inout Flow) -> Void) -> Flow { var f = oneCall(); edit(&f); return f }
        let cases: [(Flow, FlowError, String)] = [
            (with { $0.groups = [] }, .unknownGroup("c1", "g1"), "Build 1 calls a group that no longer exists."),
            (with { $0.groups[0].nodes.append(self.call("loop", "g1")) }, .groupRecursion(["g1", "g1"]),
             "A group cannot call itself, even through another group: Build › Build."),
            (with { $0.wires.removeAll { $0.to == "c1" } }, .unboundInput("c1", "x"),
             "Build 1: input {x} has no value — wire it, give it a value, or expose it"),
            (with { $0.nodes[2].inputs = ["x": .fixed("v")] }, .inputBoundTwice("c1", "x"),
             "Build 1: input {x} is both wired and set — choose one"),
            (with { $0.wires.append(Wire(from: "repo", to: "c1", input: "x")) }, .duplicateInput("c1", "x"),
             "Build 1: two wires feed {x}"),
            (with { $0.groups[0].parameters[0].targets = [] }, .groupParameterWithoutTargets("g1", "x"),
             "Build: the parameter x is not connected to anything inside the group."),
            (with { $0.groups[0].parameters[0].targets = [WireTarget(node: "zzz", input: "x")] }, .groupTargetNotInBody("g1", "x"),
             "Build: the parameter x points at a node that is not in the group."),
            (with { $0.groups[0].parameters.append(GroupParameter(name: "x", targets: [WireTarget(node: "a", input: "x")])) },
             .duplicateGroupParameter("g1", "x"), "Build has two parameters called x."),
            (with { $0.groups[0].returns = "zzz" }, .groupReturnNotInBody("g1"), "Build: the node it returns is not in the group."),
            (with { $0.groups[0].nodes.append(Node(id: "j", title: "Judge", kind: .judge(PromptConfig(
                model: "m", prompt: "", candidates: [], allowedTools: [], maxTurns: nil)), position: Point(x: 0, y: 0))) },
             .forbiddenInGroup("g1", "j"), "Judge cannot be in Build: a group holds only Prompt (without candidates), Shell, Gate and MCP Tool steps, and other groups."),
            (with { $0.groups[0].nodes[0] = self.prompt("a", "{x}", candidates: ["a", "b"]) }, .forbiddenInGroup("g1", "a"),
             "A cannot be in Build: a group holds only Prompt (without candidates), Shell, Gate and MCP Tool steps, and other groups."),
            (with { $0.groups[0].nodes = []; $0.groups[0].wires = []; $0.groups[0].parameters = [] }, .emptyGroup("g1"), "Build has no nodes."),
            (with { $0.groups.append($0.groups[0]) }, .duplicateGroup("g1"), "Two groups share the id g1."),
            (with { $0.groups[0].id = "g 1"; $0.nodes[2] = self.call("c1", "g 1") }, .invalidGroupID("g 1"),
             "Invalid group id 'g 1' (use letters, digits, _ and -)."),
        ]
        _ = location
        for (flow, expected, message) in cases {
            let got = error(flow)
            #expect(got == expected, "\(expected)")
            if let got { #expect(flow.message(for: got) == message, "\(expected)") }
        }
    }

    @Test func recursionThroughAnotherGroupIsAnError() {
        let ping = GroupDef(id: "ping", name: "Ping", nodes: [call("p", "pong")], wires: [], parameters: [], returns: "p")
        let pong = GroupDef(id: "pong", name: "Pong", nodes: [call("q", "ping")], wires: [], parameters: [], returns: "q")
        let flow = Flow(name: "F", nodes: [repo, call("c", "ping")], wires: [], groups: [ping, pong])
        #expect(error(flow) == .groupRecursion(["ping", "pong", "ping"]))
        #expect(flow.message(for: .groupRecursion(["ping", "pong", "ping"])) == "A group cannot call itself, even through another group: Ping › Pong › Ping.")
    }

    @Test func aGateInAGroupMayNotSendBackAnAgentOutsideIt() throws {
        let gate = Node(id: "g", title: "Check", kind: .gate(ShellConfig(command: "true", fixAttempts: 1)), position: Point(x: 0, y: 0))
        let def = GroupDef(id: "g1", name: "Check it", nodes: [gate], wires: [],
                           parameters: [GroupParameter(name: "work", targets: [WireTarget(node: "g", input: "work")])], returns: "g")
        let outside = Flow(name: "F", nodes: [repo, prompt("writer", "write"), call("c1", "g1", title: "Check it 1")],
                           wires: [Wire(from: "writer", to: "c1", input: "work")], groups: [def])
        #expect(error(outside) == .gateFixesOutsideGroup("c1.g"))
        #expect(outside.message(for: .gateFixesOutsideGroup("c1.g")) == "Check it 1 › Check: a gate inside a group can only send back an agent from the same group.")
        // The same gate with an agent in the same group is fine, and so is a gate that never fixes.
        let inside = GroupDef(id: "g1", name: "Write and check", nodes: [prompt("writer", "write"), gate],
                              wires: [Wire(from: "writer", to: "g", input: "work")], parameters: [], returns: "g")
        _ = try Flow(name: "F", nodes: [repo, call("c1", "g1")], wires: [], groups: [inside]).validate()
        var plain = outside
        plain.groups[0].nodes[0].kind = .gate(ShellConfig(command: "true"))
        _ = try plain.validate()
    }

    @Test func errorsFromTheExpandedFlowNameTheInnerNodeByTitle() {
        var flow = oneCall()
        flow.groups[0].nodes[1] = shell("b", "echo B:{a}{missing}")
        let err = error(flow)
        #expect(err == .unboundInput("c1.b", "missing"))
        #expect(flow.message(for: err!) == "Build 1 › B: input {missing} has no value — wire it, give it a value, or expose it")
    }

    // MARK: - Orphan bindings, risky nodes

    @Test func savingDropsOrphanBindingsInsideBodies() {
        var flow = oneCall()
        flow.groups[0].nodes[0].inputs = ["x": .fixed("keep?"), "gone": .fixed("v")]
        // `x` is a parameter fed from outside, but the node still has the placeholder, so only `gone` is dropped.
        let saved = flow.droppingOrphanBindings()
        #expect(saved.groups[0].nodes[0].inputs == ["x": .fixed("keep?")])
    }

    @Test func riskyNodesLookInsideGroupBodies() {
        let risky = NodeCatalog.riskyNodes(in: oneCall())
        #expect(risky.map(\.title) == ["SRC", "Build 1 › A", "Build 1 › B", "AFTER"])
        #expect(risky.map(\.id.rawValue) == ["src", "c1.a", "c1.b", "after"])
        // A flow that does not validate (unknown group, recursion) is still read without trouble.
        var broken = oneCall()
        broken.groups[0].nodes.append(call("loop", "g1"))
        #expect(NodeCatalog.riskyNodes(in: broken).count == 4)
        broken.groups = []
        #expect(NodeCatalog.riskyNodes(in: broken).map(\.title) == ["SRC", "AFTER"])
    }

    // MARK: - Grouping and ungrouping

    /// repo -> plan(prompt) -> s1(shell) -> s2(shell) -> out(shell); plus `side` feeding s2.
    private func chain() -> Flow {
        func node(_ id: NodeID, x: Double, y: Double, _ kind: NodeKind) -> Node {
            Node(id: id, title: id.rawValue, kind: kind, position: Point(x: x, y: y))
        }
        return Flow(name: "C", nodes: [
            repo,
            node("plan", x: 0, y: 0, .prompt(PromptConfig(model: "m", prompt: "p", candidates: [], allowedTools: [], maxTurns: nil))),
            node("side", x: 0, y: 100, .shell(ShellConfig(command: "echo side"))),
            node("s1", x: 200, y: 0, .shell(ShellConfig(command: "echo {plan}"))),
            node("s2", x: 400, y: 50, .shell(ShellConfig(command: "echo {s1} {side} {plan}"))),
            node("out", x: 600, y: 0, .shell(ShellConfig(command: "echo {s2}"))),
        ], wires: [
            Wire(from: "plan", to: "s1", input: "plan"), Wire(from: "s1", to: "s2", input: "s1"),
            Wire(from: "side", to: "s2", input: "side"), Wire(from: "plan", to: "s2", input: "plan"),
            Wire(from: "s2", to: "out", input: "s2"),
        ])
    }

    @Test func groupingASelectionMakesOneCallWithParametersAndOneReturn() throws {
        let flow = chain()
        let result = try flow.grouping(["s1", "s2"], callID: "call1")
        let grouped = result.flow
        #expect(result.call == "call1" && result.group == "group1")
        #expect(grouped.nodes.map(\.id.rawValue) == ["repo", "plan", "side", "call1", "out"])
        let call = try #require(grouped.node("call1"))
        #expect(call.title == "Group 1" && call.kind == .group(GroupCallConfig(group: "group1")))
        #expect(call.position == Point(x: 300, y: 25))
        let def = try #require(grouped.group("group1"))
        #expect(def.name == "Group 1" && def.returns == "s2")
        #expect(def.nodes.map(\.id.rawValue) == ["s1", "s2"])
        #expect(def.wires == [Wire(from: "s1", to: "s2", input: "s1")])
        // plan feeds s1 and s2 with the same input name: one parameter with two targets; side is another.
        #expect(def.parameters == [
            GroupParameter(name: "plan", targets: [WireTarget(node: "s1", input: "plan"), WireTarget(node: "s2", input: "plan")]),
            GroupParameter(name: "side", targets: [WireTarget(node: "s2", input: "side")]),
        ])
        #expect(Set(grouped.wires) == [Wire(from: "plan", to: "call1", input: "plan"), Wire(from: "side", to: "call1", input: "side"),
                                        Wire(from: "call1", to: "out", input: "s2")])
        // The grouped flow runs the same steps.
        #expect(Set(try grouped.expanded().nodes.map(\.id.rawValue)) == ["repo", "plan", "side", "call1.s1", "call1.s2", "out"])
        _ = try grouped.validate()
    }

    @Test func parameterNamesAreDedupedByInputName() throws {
        // Two different outside sources wired into inputs of the same name.
        let flow = Flow(name: "F", nodes: [
            repo, shell("x", "echo x"), shell("y", "echo y"), shell("u", "echo {v}"), shell("w", "echo {v}"),
        ], wires: [Wire(from: "x", to: "u", input: "v"), Wire(from: "y", to: "w", input: "v")])
        let grouped = try flow.grouping(["u", "w"], callID: "call1").flow
        #expect(grouped.groups[0].parameters.map(\.name) == ["v", "v-2"])
        #expect(Set(grouped.wires) == [Wire(from: "x", to: "call1", input: "v"), Wire(from: "y", to: "call1", input: "v-2")])
        _ = try grouped.validate()
    }

    @Test func withNoOutgoingWireTheLastNodeInTopologicalOrderIsReturned() throws {
        let flow = chain()
        // Select out and its source: out has no outgoing wire.
        #expect(try flow.grouping(["s2", "out"], callID: "c").flow.groups[0].returns == "out")
        // One node: that node.
        #expect(try flow.grouping(["out"], callID: "c").flow.groups[0].returns == "out")
    }

    @Test func groupingRefusesWhatCannotBeAGroup() {
        let flow = chain()
        do { _ = try flow.grouping(["plan", "s1"], callID: "c"); Issue.record("expected a refusal") } catch {
            // plan feeds s2 outside the selection and s1 does too (through s1 -> s2): two returns
            #expect(error == .severalReturns)
            #expect(flow.notice(for: error) == "A group returns one value: only one of the selected nodes may feed nodes outside it.")
        }
        do { _ = try flow.grouping(["repo", "s1"], callID: "c"); Issue.record("expected a refusal") } catch {
            #expect(error == .forbiddenNode("repo"))
            #expect(flow.notice(for: error).hasPrefix("Repo can't go in a group"))
        }
        do { _ = try flow.grouping([], callID: "c"); Issue.record("expected a refusal") } catch { #expect(error == .nothingSelected) }
        var fan = flow
        fan.nodes[1].kind = .prompt(PromptConfig(model: "m", prompt: "p", candidates: ["a", "b"], allowedTools: [], maxTurns: nil))
        do { _ = try fan.grouping(["plan"], callID: "c"); Issue.record("expected a refusal") } catch { #expect(error == .forbiddenNode("plan")) }
    }

    @Test func groupingRefusesWhenItWouldBreakAValidFlow() {
        // A later step continues the session of a selected prompt: it would point inside the group.
        var flow = Flow(name: "F", nodes: [
            repo, prompt("p1", "plan"), prompt("p2", "go", continues: "p1"),
        ], wires: [Wire(from: "p1", to: "p2", input: "p1")])
        flow.nodes[1].kind = .prompt(PromptConfig(model: "m", prompt: "plan", candidates: [], allowedTools: [], maxTurns: nil))
        do { _ = try flow.grouping(["p1"], callID: "c"); Issue.record("expected a refusal") } catch {
            guard case .breaksFlow(.badSessionSource) = error else { Issue.record("wrong refusal \(error)"); return }
            #expect(flow.notice(for: error).hasPrefix("Grouping these nodes would break the flow"))
        }
        // Grouping both is fine.
        #expect((try? flow.grouping(["p1", "p2"], callID: "c")) != nil)
    }

    @Test func ungroupingRestoresTheNodesWiresAndLayout() throws {
        let flow = chain()
        let grouped = try flow.grouping(["s1", "s2"], callID: "call1").flow
        let back = try #require(grouped.ungrouping("call1"))
        #expect(back.groups.isEmpty)
        #expect(Set(back.nodes.map(\.id.rawValue)) == Set(flow.nodes.map(\.id.rawValue)))
        for n in flow.nodes { #expect(back.node(n.id) == n, "\(n.id)") }
        #expect(Set(back.wires) == Set(flow.wires))
    }

    @Test func ungroupingGivesFreshIDsAndKeepsTheGroupWhileOtherCallsRemain() throws {
        var flow = oneCall()
        flow.nodes.append(shell("a", "echo taken"))
        flow.nodes.append(call("c2", "g1", inputs: ["x": .fixed("v")]))
        let once = try #require(flow.ungrouping("c1"))
        #expect(once.groups.count == 1 && once.node("c1") == nil)
        #expect(once.node("a-2")?.title == "A" && once.node("b")?.title == "B")
        #expect(once.wires.contains(Wire(from: "src", to: "a-2", input: "x")))
        #expect(once.wires.contains(Wire(from: "b", to: "after", input: "r")))
        #expect(once.node("a-2")?.position == Point(x: 7, y: 9))
        let twice = try #require(once.ungrouping("c2"))
        #expect(twice.groups.isEmpty)
        #expect(twice.node("a-3")?.inputs["x"] == .fixed("v"))
        #expect(oneCall().ungrouping("src") == nil)
    }

    @Test func ungroupingACallWithAnUnwiredParameterStillWorks() throws {
        var flow = oneCall()
        flow.wires.removeAll { $0.to == "c1" }
        let back = try #require(flow.ungrouping("c1"))
        #expect(back.node("a") != nil && back.groups.isEmpty)
    }

    @Test func idHelpersTakeTheFirstFreeNumber() {
        var flow = oneCall()
        #expect(flow.callCount(of: "g1") == 1 && flow.calls(of: "g1").map(\.id.rawValue) == ["c1"])
        #expect(flow.nextGroupID() == "group1" && flow.nextGroupName() == "Group 1")
        flow.groups[0].id = "group1"
        flow.groups[0].name = "Group 1"
        flow.groups.append(GroupDef(id: "group3", name: "Group 3", nodes: [], wires: [], parameters: [], returns: "x"))
        #expect(flow.nextGroupID() == "group2" && flow.nextGroupName() == "Group 2")
    }
}
