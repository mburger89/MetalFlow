import Foundation
import Testing
import MetalFlowCore
@testable import mflow

/// Records every call and returns canned results.
private final class FakeBackend: MCPBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }
    private func record(_ s: String) { lock.withLock { _calls.append(s) } }

    static let run = RunSnapshot(
        id: "R1", title: "Fix #7", status: "needs_you", statusText: "needs you", flow: "Fix", repo: "/repo",
        createdAt: "2026-01-01T00:00:00Z", nodes: [NodeSnapshot(key: "pick", kind: "pick", state: "needs_you", needsYou: "pick a winner", costUSD: 0.5)],
        lanes: [LaneSnapshot(id: "a", gatePassed: true, reviewPassed: nil)], recommendation: "a", totalCostUSD: 0.5,
        summary: ["R1  needs you  Fix #7"])
    var diffText = "diff --git a b"
    var pickResult = ActionResult(message: "merged as abc", run: FakeBackend.run)
    var waitSettled = true

    func listFlows() async throws -> [FlowSummary] {
        record("listFlows")
        return [FlowSummary(name: "Fix", location: "built-in", needsRepo: true, inputs: [FlowInputSummary(name: "issue", label: "issue", required: true)])]
    }
    func listRuns(status: String?) async throws -> [RunSnapshot] { record("listRuns \(status ?? "-")"); return [Self.run] }
    func getRun(_ runID: String) async throws -> RunSnapshot {
        record("getRun \(runID)")
        if runID == "missing" { throw CommandFailure(message: "no run missing") }
        return Self.run
    }
    func launch(flow: String, repo: String?, inputs: [String: String]) async throws -> ActionResult {
        record("launch \(flow) \(repo ?? "-") \(inputs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
        return ActionResult(message: "started run R1", run: Self.run)
    }
    func answer(_ runID: String, node: String, reply: String, allowTools: [String]) async throws -> ActionResult {
        record("answer \(runID) \(node) \(reply) \(allowTools)"); return ActionResult(message: "answered", run: Self.run)
    }
    func followUp(_ runID: String, node: String, message: String) async throws -> ActionResult {
        record("followUp \(runID) \(node) \(message)"); return ActionResult(message: "sent", run: Self.run)
    }
    func resume(_ runID: String) async throws -> ActionResult { record("resume \(runID)"); return ActionResult(message: "resumed", run: Self.run) }
    func pick(_ runID: String, lane: String) async throws -> ActionResult { record("pick \(runID) \(lane)"); return pickResult }
    func keepBranch(_ runID: String, lane: String, name: String) async throws -> ActionResult {
        record("keepBranch \(runID) \(lane) \(name)"); return ActionResult(message: "kept branch \(name)", run: Self.run)
    }
    func discard(_ runID: String) async throws -> ActionResult { record("discard \(runID)"); return ActionResult(message: "discarded", run: nil) }
    func cancel(_ runID: String) async throws -> ActionResult {
        record("cancel \(runID)")
        throw CommandFailure(message: "run \(runID) is not running in this server, so it cannot be cancelled here")
    }
    func retry(_ runID: String, node: String) async throws -> ActionResult { record("retry \(runID) \(node)"); return ActionResult(message: "retrying", run: Self.run) }
    var outputs: [String: String] = ["plan": String(repeating: "abcdefghij", count: 6)]
    func nodeOutput(_ runID: String, node: String) async throws -> String {
        record("nodeOutput \(runID) \(node)")
        guard let text = outputs[node] else { throw CommandFailure(message: "run \(runID) has no node '\(node)'") }
        return text
    }
    func diff(_ runID: String, lane: String) async throws -> String { record("diff \(runID) \(lane)"); return diffText }
    var proposals: [ProposalSummary] = []
    func flowFile(_ flow: String) async throws -> (name: String, json: String) {
        record("flowFile \(flow)")
        if flow == "missing" { throw CommandFailure(message: "no flow named 'missing' (and no such file)") }
        return ("Fix", #"{"formatVersion":1,"flow":{"name":"Fix"}}"#)
    }
    func propose(_ flow: Flow, summary: String, client: String?) async throws -> ProposalSummary {
        record("propose \(flow.name) | \(summary) | \(client ?? "-")")
        return ProposalSummary(name: flow.name, slug: "x", summary: summary, client: client, proposedAt: "2026-01-01T00:00:00Z", path: "/p/x.flow",
                               riskyNodes: NodeCatalog.riskyNodes(in: flow).map(\.title))
    }
    func listProposals() async throws -> [ProposalSummary] { record("listProposals"); return proposals }
    func withdrawProposal(_ name: String) async throws -> String {
        record("withdraw \(name)")
        if name == "missing" { throw CommandFailure(message: "no proposal named 'missing'") }
        return "withdrew the proposal '\(name)'"
    }
    func wait(_ runID: String, timeoutSeconds: Int) async throws -> WaitResult {
        record("wait \(runID) \(timeoutSeconds)"); return WaitResult(run: Self.run, settled: waitSettled)
    }
}

private func call(_ backend: FakeBackend, _ tool: String, _ arguments: String = "{}", client: String? = nil) async throws -> JSON {
    let name = ClientName()
    name.value = client
    let server = MCPServer(name: "t", version: "1", tools: metalFlowTools(backend: backend, clientName: { name.value }), client: name, errorText: toolErrorText)
    let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"#
    let data = try #require(await server.handle(Data(request.utf8)))
    let response = try JSON.parse(data)
    if let error = response["error"] { Issue.record("protocol error \(error)") }
    return try #require(response["result"])
}

private func text(_ result: JSON) -> String { result["content"]?.arrayValue?.first?["text"]?.stringValue ?? "" }

@Suite struct MCPToolTests {
    @Test func everyToolFromThePlanIsListedWithDescriptions() {
        let tools = metalFlowTools(backend: FakeBackend())
        #expect(tools.map(\.name) == ["list_flows", "list_runs", "get_run", "get_node_output", "launch_run", "answer", "follow_up", "resume_run", "pick",
                                      "keep_branch", "discard_run", "cancel_run", "retry_node", "get_diff", "wait_for_run",
                                      "list_node_types", "get_flow", "validate_flow", "propose_flow", "list_proposals", "withdraw_proposal"])
        for tool in tools {
            #expect(tool.description.count > 40, "\(tool.name)")
            for (name, prop) in tool.inputSchema["properties"]?.objectValue ?? [:] {
                #expect(prop["description"]?.stringValue?.isEmpty == false, "\(tool.name).\(name) needs a description")
            }
        }
        func hint(_ n: String, _ key: String) -> Bool? {
            if case .bool(let b)? = tools.first { $0.name == n }?.annotations?[key] { return b } else { return nil }
        }
        for n in ["list_flows", "list_runs", "get_run", "get_diff", "wait_for_run", "list_node_types", "get_flow", "validate_flow", "list_proposals"] { #expect(hint(n, "readOnlyHint") == true, "\(n)") }
        for n in ["discard_run", "cancel_run", "pick", "withdraw_proposal"] { #expect(hint(n, "destructiveHint") == true, "\(n)") }
    }

    @Test func listFlowsReturnsTextAndStructuredFlows() async throws {
        let r = try await call(FakeBackend(), "list_flows")
        #expect(text(r).contains("Fix  [built-in]  needs repo  inputs: issue*"))
        let flow = try #require(r["structuredContent"]?["flows"]?.arrayValue?.first)
        #expect(flow["name"] == .string("Fix") && flow["needs_repo"] == .bool(true))
        #expect(flow["inputs"]?.arrayValue?.first?["required"] == .bool(true))
    }

    @Test func listRunsPassesTheStatusFilter() async throws {
        let b = FakeBackend()
        let r = try await call(b, "list_runs", #"{"status":"needs_you"}"#)
        #expect(b.calls == ["listRuns needs_you"])
        #expect(text(r) == "R1  needs you  Fix #7")
        #expect(r["structuredContent"]?["runs"]?.arrayValue?.count == 1)
        let bad = try await call(b, "list_runs", #"{"status":"weird"}"#)
        #expect(bad["isError"] == .bool(true))
    }

    @Test func getRunShowsTheSummaryAndTheSnapshot() async throws {
        let r = try await call(FakeBackend(), "get_run", #"{"run_id":"R1"}"#)
        #expect(text(r) == "R1  needs you  Fix #7")
        let s = try #require(r["structuredContent"])
        #expect(s["id"] == .string("R1") && s["status"] == .string("needs_you") && s["running_elsewhere"] == .bool(false))
        #expect(s["nodes"]?.arrayValue?.first?["needs_you"] == .string("pick a winner"))
        #expect(s["lanes"]?.arrayValue?.first?["gate_passed"] == .bool(true))
        #expect(s["lanes"]?.arrayValue?.first?["review_passed"] == nil)
        #expect(s["total_cost_usd"] == .double(0.5))
    }

    @Test func getRunDescriptionsPointToGetNodeOutputAndTheQuestion() {
        let tools = metalFlowTools(backend: FakeBackend())
        for name in ["get_run", "wait_for_run"] {
            let d = tools.first { $0.name == name }?.description ?? ""
            #expect(d.contains("get_node_output") && d.contains("question") && d.contains("answer"), "\(name)")
        }
    }

    @Test func snapshotsCarryOutputAndQuestionAndTheTextShowsThem() {
        let long = String(repeating: "x", count: 600)
        let nodes: [NodeKey: NodeRun] = [
            NodeKey(node: "hello"): NodeRun(state: .succeeded, output: "exit 0\nhello"),
            NodeKey(node: "ask"): NodeRun(state: .needsYou(.question("Which branch?\nSecond line"))),
            NodeKey(node: "deny"): NodeRun(state: .needsYou(.deniedTools(["Bash(git push:*)", "Write"]))),
            NodeKey(node: "big"): NodeRun(state: .succeeded, output: long),
        ]
        let flow = Flow(name: "F", nodes: ["hello", "ask", "deny", "big"].map {
            Node(id: NodeID(rawValue: $0), title: $0, kind: .shell(ShellConfig(command: "x")), position: Point(x: 0, y: 0))
        }, wires: [])
        let run = Run(id: RunID(rawValue: "R9"), flow: flow, title: "T", repo: URL(fileURLWithPath: "/repo"), baseBranch: "main",
                      branch: "b", worktree: URL(fileURLWithPath: "/wt"), status: .needsYou, nodes: nodes)
        let snapshot = RunSnapshot(run, runningElsewhere: false)
        let byKey = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.key, $0) })
        #expect(byKey["hello"]?.outputPreview == "exit 0\nhello" && byKey["hello"]?.outputChars == 12 && byKey["hello"]?.question == nil)
        #expect(byKey["big"]?.outputPreview?.count == 500 && byKey["big"]?.outputChars == 600)
        #expect(byKey["ask"]?.question == "Which branch?\nSecond line" && byKey["ask"]?.outputPreview == nil)
        #expect(byKey["deny"]?.question == "Needs approval for Bash(git push:*), Write")
        let text = snapshot.summary.joined(separator: "\n")
        #expect(text.contains("  hello succeeded\n    output (12 characters):\n      exit 0\n      hello"))
        #expect(text.contains("  ask needs you: question: Which branch?\n    question:\n      Which branch?\n      Second line") || text.contains("    question:\n      Which branch?\n      Second line"))
        #expect(text.contains("first 500 of 600 characters; get_node_output reads the rest"))
    }

    @Test func getNodeOutputPagesTheText() async throws {
        let b = FakeBackend()
        let whole = try await call(b, "get_node_output", #"{"run_id":"R1","node":"plan"}"#)
        #expect(text(whole).count == 60 && whole["structuredContent"]?["total_chars"] == .int(60) && whole["structuredContent"]?["next_offset"] == .null)
        let first = try await call(b, "get_node_output", #"{"run_id":"R1","node":"plan","max_chars":25}"#)
        #expect(text(first) == "abcdefghijabcdefghijabcde" && first["structuredContent"]?["next_offset"] == .int(25))
        let last = try await call(b, "get_node_output", #"{"run_id":"R1","node":"plan","offset":50,"max_chars":25}"#)
        #expect(text(last) == "abcdefghij" && last["structuredContent"]?["next_offset"] == .null)
        let clamped = try await call(b, "get_node_output", #"{"run_id":"R1","node":"plan","max_chars":0}"#)
        #expect(text(clamped) == "a" && clamped["structuredContent"]?["next_offset"] == .int(1))
        let past = try await call(b, "get_node_output", #"{"run_id":"R1","node":"plan","offset":999}"#)
        #expect(text(past) == "(no output)" && past["structuredContent"]?["next_offset"] == .null)
        #expect(try await call(b, "get_node_output", #"{"run_id":"R1","node":"nope"}"#)["isError"] == .bool(true))
        #expect(outputPage("x", offset: nil, maxChars: 10_000_000).text == "x")
        #expect(outputPage(String(repeating: "é", count: 120_000), offset: nil, maxChars: 10_000_000).next == 100_000)
    }

    @Test func aDomainFailureIsAToolError() async throws {
        let r = try await call(FakeBackend(), "get_run", #"{"run_id":"missing"}"#)
        #expect(r["isError"] == .bool(true) && text(r) == "no run missing")
    }

    @Test func launchMapsFlowRepoAndInputs() async throws {
        let b = FakeBackend()
        let r = try await call(b, "launch_run", #"{"flow":"Fix GitHub issue","repo":"/r","inputs":{"issue":"7"}}"#)
        #expect(b.calls == ["launch Fix GitHub issue /r [\"issue=7\"]"])
        #expect(text(r).hasPrefix("started run R1\n"))
        #expect(r["structuredContent"]?["message"] == .string("started run R1"))
        _ = try await call(b, "launch_run", #"{"flow":"x"}"#)
        #expect(b.calls.last == "launch x - []")
        let bad = try await call(b, "launch_run", #"{"flow":"x","inputs":{"n":3}}"#)
        #expect(bad["isError"] == .bool(true))
    }

    @Test func runActionsMapTheirArguments() async throws {
        let b = FakeBackend()
        _ = try await call(b, "answer", #"{"run_id":"R1","node":"plan","reply":"yes","allow_tools":["Bash"]}"#)
        _ = try await call(b, "answer", #"{"run_id":"R1","node":"plan","reply":"no"}"#)
        _ = try await call(b, "follow_up", #"{"run_id":"R1","node":"implement@a","message":"more"}"#)
        _ = try await call(b, "resume_run", #"{"run_id":"R1"}"#)
        _ = try await call(b, "keep_branch", #"{"run_id":"R1","lane":"b","name":"keep-b"}"#)
        _ = try await call(b, "discard_run", #"{"run_id":"R1"}"#)
        _ = try await call(b, "retry_node", #"{"run_id":"R1","node":"gate@a"}"#)
        #expect(b.calls == ["answer R1 plan yes [\"Bash\"]", "answer R1 plan no []", "followUp R1 implement@a more", "resume R1",
                            "keepBranch R1 b keep-b", "discard R1", "retry R1 gate@a"])
    }

    @Test func discardWithoutARunStillReports() async throws {
        let r = try await call(FakeBackend(), "discard_run", #"{"run_id":"R1"}"#)
        #expect(text(r) == "discarded" && r["isError"] == .bool(false))
    }

    @Test func pickReportsAMergeAndAFailedMerge() async throws {
        let b = FakeBackend()
        let ok = try await call(b, "pick", #"{"run_id":"R1","lane":"a"}"#)
        #expect(ok["isError"] == .bool(false) && text(ok).hasPrefix("merged as abc"))
        b.pickResult = ActionResult(message: "not merged: conflicts in a.txt", run: FakeBackend.run, isError: true)
        let bad = try await call(b, "pick", #"{"run_id":"R1","lane":"a"}"#)
        #expect(bad["isError"] == .bool(true) && text(bad).contains("conflicts in a.txt"))
    }

    @Test func waitClampsTheTimeout() async throws {
        let b = FakeBackend()
        _ = try await call(b, "wait_for_run", #"{"run_id":"R1"}"#)
        _ = try await call(b, "wait_for_run", #"{"run_id":"R1","timeout_seconds":0}"#)
        _ = try await call(b, "wait_for_run", #"{"run_id":"R1","timeout_seconds":-5}"#)
        _ = try await call(b, "wait_for_run", #"{"run_id":"R1","timeout_seconds":5000}"#)
        _ = try await call(b, "wait_for_run", #"{"run_id":"R1","timeout_seconds":30}"#)
        #expect(b.calls == ["wait R1 120", "wait R1 1", "wait R1 1", "wait R1 600", "wait R1 30"])
    }

    @Test func waitReportsSettledOrNot() async throws {
        let b = FakeBackend()
        let settled = try await call(b, "wait_for_run", #"{"run_id":"R1"}"#)
        #expect(settled["structuredContent"]?["settled"] == .bool(true) && text(settled).hasPrefix("settled\n"))
        b.waitSettled = false
        let waiting = try await call(b, "wait_for_run", #"{"run_id":"R1","timeout_seconds":2}"#)
        #expect(waiting["structuredContent"]?["settled"] == .bool(false) && text(waiting).contains("still running after 2 s"))
    }

    @Test func cancelOfARunNotDrivenHereIsAToolError() async throws {
        let r = try await call(FakeBackend(), "cancel_run", #"{"run_id":"R1"}"#)
        #expect(r["isError"] == .bool(true) && text(r).contains("not running in this server"))
    }

    @Test func diffIsReturnedAndLongOnesAreTruncated() async throws {
        let b = FakeBackend()
        let small = try await call(b, "get_diff", #"{"run_id":"R1","lane":"a"}"#)
        #expect(text(small) == "diff --git a b" && small["structuredContent"]?["truncated"] == .bool(false))
        b.diffText = String(repeating: "é", count: 150_000)  // 300 000 bytes
        let big = try await call(b, "get_diff", #"{"run_id":"R1","lane":"a"}"#)
        #expect(big["structuredContent"]?["truncated"] == .bool(true))
        #expect(big["structuredContent"]?["diff"]?.stringValue?.utf8.count == 200_000)
        #expect(text(big).hasSuffix("[diff truncated at 200 KB]"))
        b.diffText = ""
        #expect(text(try await call(b, "get_diff", #"{"run_id":"R1","lane":"a"}"#)) == "(no changes)")
    }

    // MARK: Flow authoring

    private var goodFlow: String {
        String(decoding: (try? FlowFile.encoded(BuiltinFlows.fixGitHubIssue)) ?? Data(), as: UTF8.self)
    }

    private func flowArgument(_ flow: String) -> String {
        let escaped = JSON.string(flow).encoded()
        return #"{"flow_json":\#(String(decoding: escaped, as: UTF8.self)),"summary":"Fixes issues"}"#
    }

    @Test func listNodeTypesDescribesEveryKindAndTheFlowFormat() async throws {
        let r = try await call(FakeBackend(), "list_node_types")
        let content = text(r)
        for info in NodeCatalog.all {
            #expect(content.contains("kind key: \(info.key))"), "\(info.key)")
        }
        #expect(content.contains("FLOW FORMAT") && content.contains("formatVersion"))
        let types = try #require(r["structuredContent"]?["node_types"]?.arrayValue)
        #expect(types.count == NodeCatalog.all.count)
        let prompt = try #require(types.first { $0["key"] == .string("prompt") })
        #expect(prompt["example_node"]?["kind"]?["prompt"]?["_0"]?["model"] == .string("opus"))
        #expect(prompt["fields"]?.arrayValue?.contains { $0["name"] == .string("candidates") && $0["required"] == .bool(true) } == true)
        #expect(r["structuredContent"]?["flow_guide"]?.stringValue?.contains("wires") == true)
    }

    @Test func getFlowReturnsTheFileJSON() async throws {
        let b = FakeBackend()
        let r = try await call(b, "get_flow", #"{"flow":"Fix"}"#)
        #expect(text(r).contains("formatVersion") && r["structuredContent"]?["name"] == .string("Fix"))
        #expect(b.calls == ["flowFile Fix"])
        #expect(try await call(b, "get_flow", #"{"flow":"missing"}"#)["isError"] == .bool(true))
    }

    @Test func validateAcceptsAnObjectOrAString() async throws {
        let b = FakeBackend()
        let object = try await call(b, "validate_flow", #"{"flow_json":\#(goodFlow)}"#)
        #expect(object["structuredContent"]?["ok"] == .bool(true) && text(object).hasPrefix("ok:"))
        let string = try await call(b, "validate_flow", flowArgument(goodFlow))
        #expect(string["structuredContent"]?["ok"] == .bool(true))
        #expect(b.calls.isEmpty)
    }

    @Test func validateReportsProblemsWithTheNode() async throws {
        var flow = BuiltinFlows.fixGitHubIssue
        flow.wires.removeAll { $0.to == "gate" }
        let json = String(decoding: try FlowFile.encoded(flow), as: UTF8.self)
        let r = try await call(FakeBackend(), "validate_flow", #"{"flow_json":\#(json)}"#)
        #expect(r["isError"] == .bool(false) && r["structuredContent"]?["ok"] == .bool(false))
        // removing the wire into the gate leaves the judge without a fan-out upstream
        let problem = try #require(r["structuredContent"]?["problems"]?.arrayValue?.first)
        #expect(problem["node"]?.stringValue != nil && problem["message"]?.stringValue?.isEmpty == false)
        #expect(text(r).hasPrefix("not valid:\n- ["))
    }

    /// repo, a Shell step, and a call of a one-node group that is fed by it.
    private func groupFlow(returns: NodeID = "inner") -> Flow {
        let body = GroupDef(
            id: "group1", name: "Build",
            nodes: [Node(id: "inner", title: "Compile", kind: .shell(ShellConfig(command: "make {src}")), position: Point(x: 0, y: 0))],
            wires: [], parameters: [GroupParameter(name: "src", targets: [WireTarget(node: "inner", input: "src")])], returns: returns)
        return Flow(name: "Grouped", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "fetch", title: "Fetch", kind: .shell(ShellConfig(command: "echo src")), position: Point(x: 0, y: 0)),
            Node(id: "call", title: "Build it", kind: .group(GroupCallConfig(group: "group1")), position: Point(x: 0, y: 0)),
        ], wires: [Wire(from: "fetch", to: "call", input: "src")], groups: [body])
    }

    private func groupJSON(_ flow: Flow) -> String { String(decoding: (try? FlowFile.encoded(flow)) ?? Data(), as: UTF8.self) }

    @Test func validateAcceptsAFlowWithAGroup() async throws {
        let r = try await call(FakeBackend(), "validate_flow", #"{"flow_json":\#(groupJSON(groupFlow()))}"#)
        #expect(r["structuredContent"]?["ok"] == .bool(true), "\(text(r))")
    }

    @Test func validateReportsAGroupProblemInTheGroupsOwnWords() async throws {
        let r = try await call(FakeBackend(), "validate_flow", #"{"flow_json":\#(groupJSON(groupFlow(returns: "nowhere")))}"#)
        #expect(r["structuredContent"]?["ok"] == .bool(false))
        #expect(text(r) == "not valid:\n- Build: the node it returns is not in the group.")
        // A step inside the group that lacks a value is named "<call title> › <step title>".
        var flow = groupFlow()
        flow.wires = []
        let missing = try await call(FakeBackend(), "validate_flow", #"{"flow_json":\#(groupJSON(flow))}"#)
        #expect(text(missing).contains("Build it: input {src} has no value"))
        flow = groupFlow()
        flow.groups[0].nodes[0].kind = .shell(ShellConfig(command: "make {src} {other}"))
        let inner = try await call(FakeBackend(), "validate_flow", #"{"flow_json":\#(groupJSON(flow))}"#)
        #expect(text(inner).contains("Build it › Compile: input {other} has no value"))
        #expect(inner["structuredContent"]?["problems"]?.arrayValue?.first?["node"] == .string("call.inner"))
    }

    @Test func listNodeTypesDescribesGroups() async throws {
        let r = try await call(FakeBackend(), "list_node_types")
        let content = text(r)
        #expect(content.contains("## Group  (kind key: group)"))
        #expect(content.contains("groups: optional list of group definitions") && content.contains("returns"))
        #expect(content.contains(#"{"group":{"_0":{"group":"group1"}}}"#))
    }

    @Test func proposeNamesRiskyStepsInsideAGroup() async throws {
        let b = FakeBackend()
        let r = try await call(b, "propose_flow", #"{"flow_json":\#(groupJSON(groupFlow())),"summary":"Builds"}"#)
        #expect(r["structuredContent"]?["risky_nodes"]?.arrayValue == [.string("Fetch"), .string("Build it › Compile")])
        #expect(text(r).contains("Build it › Compile"))
    }

    @Test func validateNamesThePathOfADecodingError() async throws {
        let r = try await call(FakeBackend(), "validate_flow", #"{"flow_json":{"name":"X","nodes":[{"id":"a","title":"A","kind":{"shell":{"_0":{}}},"position":{"x":0,"y":0}}],"wires":[]}}"#)
        #expect(r["structuredContent"]?["ok"] == .bool(false))
        #expect(text(r).contains("nodes[0].kind.shell._0"))
    }

    @Test func proposeRefusesAnInvalidFlowAndNeverCallsTheBackend() async throws {
        let b = FakeBackend()
        let r = try await call(b, "propose_flow", #"{"flow_json":{"name":"X","nodes":[],"wires":[{"from":"a","to":"b","input":"x"}]},"summary":"s"}"#)
        #expect(r["isError"] == .bool(true) && text(r).hasPrefix("not proposed"))
        #expect(b.calls.isEmpty)
    }

    @Test func proposeStoresAValidFlowWithTheClientNameAndWarnsAboutRiskyNodes() async throws {
        let b = FakeBackend()
        let r = try await call(b, "propose_flow", #"{"flow_json":\#(goodFlow),"summary":"Fixes issues"}"#, client: "claude-code")
        #expect(b.calls == ["propose Fix GitHub issue | Fixes issues | claude-code"])
        #expect(r["isError"] == .bool(false))
        #expect(text(r).contains("cannot run yet") && text(r).contains("swift test"))
        #expect(r["structuredContent"]?["risky_nodes"]?.arrayValue == [.string("swift test")])
        #expect(r["structuredContent"]?["client"] == .string("claude-code"))
    }

    @Test func listAndWithdrawProposals() async throws {
        let b = FakeBackend()
        #expect(text(try await call(b, "list_proposals")) == "no pending proposals")
        b.proposals = [ProposalSummary(name: "Mine", slug: "mine", summary: "does x", client: "c", proposedAt: "t", path: "/p", riskyNodes: [])]
        let r = try await call(b, "list_proposals")
        #expect(text(r) == "Mine  proposed by c: does x")
        #expect(r["structuredContent"]?["proposals"]?.arrayValue?.count == 1)
        #expect(text(try await call(b, "withdraw_proposal", #"{"name":"Mine"}"#)) == "withdrew the proposal 'Mine'")
        #expect(try await call(b, "withdraw_proposal", #"{"name":"missing"}"#)["isError"] == .bool(true))
    }

    @Test func theWorkflowIsSpelledOutInTheDescriptions() {
        let tools = metalFlowTools(backend: FakeBackend())
        for name in ["list_node_types", "validate_flow", "propose_flow"] {
            let d = tools.first { $0.name == name }?.description ?? ""
            #expect(d.contains("list_node_types") && d.contains("validate_flow") && d.contains("propose_flow") && d.contains("approves"), "\(name)")
        }
    }
}
