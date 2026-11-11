import Foundation
import Testing
@testable import MetalFlowCore

/// A flow with a group runs through the engine as ordinary steps.
@Suite struct FlowGroupRunTests {
    typealias Harness = RunEngineTests.Harness

    private func shell(_ id: NodeID, _ command: String) -> Node {
        Node(id: id, title: id.rawValue.uppercased(), kind: .shell(ShellConfig(command: command)), position: Point(x: 0, y: 0))
    }

    /// repo, src -> [Build: a -> b] called twice -> after.
    private func flow() -> Flow {
        let build = GroupDef(
            id: "g1", name: "Build", nodes: [shell("a", "echo A:{x}"), shell("b", "echo B:{a}")],
            wires: [Wire(from: "a", to: "b", input: "a")],
            parameters: [GroupParameter(name: "x", targets: [WireTarget(node: "a", input: "x")])], returns: "b")
        func call(_ id: NodeID, _ title: String) -> Node {
            Node(id: id, title: title, kind: .group(GroupCallConfig(group: "g1")), position: Point(x: 0, y: 0))
        }
        return Flow(name: "Grouped", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .thisRepo)), position: Point(x: 0, y: 0)),
            shell("src", "echo SRC"), call("c1", "First"), call("c2", "Second"), shell("after", "echo GOT:{r1}:{r2}"),
        ], wires: [
            Wire(from: "src", to: "c1", input: "x"), Wire(from: "c1", to: "c2", input: "x"),
            Wire(from: "c1", to: "after", input: "r1"), Wire(from: "c2", to: "after", input: "r2"),
        ], groups: [build])
    }

    @Test func aGroupRunsAsItsBodyAndTheNextStepGetsTheReturnValue() async throws {
        let h = try Harness()
        let id = try await h.engine.launch(flow: flow(), location: h.repoLocation, values: ["repo": h.repo.url.path])
        let run = await h.settled(id)
        #expect(run.status == .completed)
        // The run stores the expansion: no call nodes, no groups.
        #expect(run.flow.groups.isEmpty)
        #expect(run.flow.nodes.map(\.id.rawValue) == ["repo", "src", "c1.a", "c1.b", "c2.a", "c2.b", "after"])
        for key in ["c1.a", "c1.b", "c2.a", "c2.b"] { #expect(run.nodes[NodeKey(node: NodeID(rawValue: key))]?.state == .succeeded, "\(key)") }
        let first = try #require(run.nodes[NodeKey(node: "c1.b")]?.output)
        #expect(first.contains("B:exit 0") && first.contains("A:exit 0") && first.contains("SRC"))
        // The second call got the first call's return value as its parameter.
        let secondA = try #require(run.nodes[NodeKey(node: "c2.a")]?.output)
        #expect(secondA.contains("B:exit 0"))
        let after = try #require(run.nodes[NodeKey(node: "after")]?.output)
        let second = try #require(run.nodes[NodeKey(node: "c2.b")]?.output)
        #expect(after.contains("GOT:") && after.contains(first.components(separatedBy: "\n").last!) && second.contains("B:"))
        #expect(run.flow.node("c2.b")?.title == "Second › B")
    }

    @Test func whatFollowsAGroupStartsOnlyAfterEveryBodyStepIsDone() async throws {
        let h = try Harness()
        // fast is returned; slow is a second leaf that takes a second and leaves a file behind.
        let body = GroupDef(
            id: "g1", name: "Two leaves",
            nodes: [shell("fast", "echo FAST"), shell("slow", "sleep 1; echo done > slow.txt")],
            wires: [], parameters: [], returns: "fast")
        let flow = Flow(name: "Leaves", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .thisRepo)), position: Point(x: 0, y: 0)),
            shell("after", "test -f slow.txt && echo SAW-SLOW:{r}"),
            Node(id: "c1", title: "Two", kind: .group(GroupCallConfig(group: "g1")), position: Point(x: 0, y: 0)),
        ], wires: [Wire(from: "c1", to: "after", input: "r")], groups: [body])
        let id = try await h.engine.launch(flow: flow, location: h.repoLocation, values: ["repo": h.repo.url.path])
        let run = await h.settled(id)
        #expect(run.status == .completed)
        let slowEnded = try #require(run.nodes[NodeKey(node: "c1.slow")]?.endedAt)
        let afterStarted = try #require(run.nodes[NodeKey(node: "after")]?.startedAt)
        #expect(afterStarted >= slowEnded)
        let output = try #require(run.nodes[NodeKey(node: "after")]?.output)
        #expect(output.contains("SAW-SLOW:") && output.contains("FAST"))
    }

    @Test func aFailedStepInsideAGroupCanBeRetried() async throws {
        let h = try Harness()
        let check = GroupDef(id: "g1", name: "Check", nodes: [Node(id: "a", title: "A", kind: .gate(ShellConfig(command: "test -f ok.txt")), position: Point(x: 0, y: 0))], wires: [], parameters: [], returns: "a")
        let flow = Flow(name: "Retry", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .thisRepo)), position: Point(x: 0, y: 0)),
            Node(id: "c1", title: "Check 1", kind: .group(GroupCallConfig(group: "g1")), position: Point(x: 0, y: 0)),
            shell("after", "echo {r}"),
        ], wires: [Wire(from: "c1", to: "after", input: "r")], groups: [check])
        let id = try await h.engine.launch(flow: flow, location: h.repoLocation, values: ["repo": h.repo.url.path])
        let failed = await h.settled(id)
        await h.engine.waitForPass(id)
        #expect(failed.nodes[NodeKey(node: "c1.a")]?.state.isFailed == true)
        // Reloaded from disk, the run still has the expansion and the step is found by its expanded key.
        let stored = try #require(h.store.load(id))
        #expect(stored.flow.node("c1.a")?.title == "Check 1 › A" && stored.flow.groups.isEmpty)
        try "ok".write(to: failed.worktree.appendingPathComponent("ok.txt"), atomically: true, encoding: .utf8)
        try await h.engine.retry(id, node: NodeKey(node: "c1.a"))
        await waitUntil("the retry to finish") { await h.engine.run(id)?.status == .completed }
        let run = try #require(await h.engine.run(id))
        #expect(run.nodes[NodeKey(node: "after")]?.state == .succeeded)
    }

    @Test func launchRefusesABrokenGroup() async throws {
        let h = try Harness()
        var broken = flow()
        broken.groups[0].returns = "nowhere"
        await #expect(throws: RunEngineError.launch(.invalid(.groupReturnNotInBody("g1")))) {
            _ = try await h.engine.launch(flow: broken, location: h.repoLocation, values: ["repo": h.repo.url.path])
        }
    }
}
