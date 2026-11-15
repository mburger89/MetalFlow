import Foundation
import Testing
@testable import MetalFlowCore

@Suite struct RunEngineUnattendedTests {
    typealias Harness = RunEngineTests.Harness

    private let laneB = NodeKey(node: "implement", lane: "b")
    private let pick = NodeKey(node: "pick")

    private func result(_ text: String) -> [AgentEvent] {
        [.started(sessionID: "sb"), .finished(AgentResult(
            sessionID: "sb", text: text, isError: false, deniedTools: [], costUSD: 0, turns: 1))]
    }

    /// Lane b asks a question on its first turn.
    private func askFirst(_ h: Harness) {
        h.agent.script({ $0.prompt.contains("Fix this GitHub issue") && $0.workingDirectory.lastPathComponent == "b" },
                       events: result("hmm\nQUESTION: Keep the API?"))
    }

    /// A resumed session finishes and leaves the file the gate checks.
    private func resumeFinishes(_ h: Harness) {
        h.agent.script({ $0.resumeSessionID == "sb" }, effect: { r in
            try "ok".write(to: r.workingDirectory.appendingPathComponent("ok.txt"), atomically: true, encoding: .utf8)
        }, events: result("done"))
    }

    private func launch(_ h: Harness, _ policy: UnattendedPolicy?, flow: Flow? = nil) async throws -> RunID {
        try await h.engine.launch(flow: flow ?? h.flow(), location: .builtin,
                                  values: ["issue": "7", "repo": h.repo.url.path], unattended: policy)
    }

    private func isOver(_ run: Run?) -> Bool {
        switch run?.status {
        case .merged?, .failed?, .completed?, .prOpened?: true
        default: false
        }
    }

    private func over(_ h: Harness, _ id: RunID) async -> Run {
        await waitUntil("the run to end") { await isOver(h.engine.run(id)) }
        await h.engine.waitUntilSettled(id)
        return await h.engine.run(id)!
    }

    @Test func autoAnswersAQuestionAndCarriesOn() async throws {
        let h = try Harness()
        askFirst(h)
        resumeFinishes(h)
        let id = try await launch(h, .auto)
        let run = await over(h, id)
        let resumed = h.agent.requests.filter { $0.resumeSessionID == "sb" }
        #expect(resumed.map(\.prompt) == [UnattendedPolicy.autoReply])
        #expect(run.nodes[laneB]?.autoReplies == 1)
        #expect(run.nodes[laneB]?.state == .succeeded)
        #expect(run.nodes[laneB]?.log.contains("Unattended: answered automatically") == true)
        #expect(run.status == .merged("b"))
        #expect(run.unattended == .auto)
    }

    @Test func autoGivesUpAfterTheCap() async throws {
        let h = try Harness()
        askFirst(h)
        h.agent.script({ $0.resumeSessionID == "sb" }, events: result("still unsure\nQUESTION: Keep the API?"))
        let id = try await launch(h, .auto)
        let run = await over(h, id)
        #expect(h.agent.requests.filter { $0.resumeSessionID == "sb" }.count == UnattendedPolicy.maxAutoReplies)
        #expect(run.nodes[laneB]?.autoReplies == UnattendedPolicy.maxAutoReplies)
        #expect(run.nodes[laneB]?.state == .failed("Asked a question while unattended: Keep the API?"))
        guard case .failed = run.status else { Issue.record("expected a failed run, got \(run.status)"); return }
    }

    @Test func failFailsTheNodeAndTheRun() async throws {
        let h = try Harness()
        askFirst(h)
        let id = try await launch(h, .fail)
        let run = await over(h, id)
        #expect(run.nodes[laneB]?.state == .failed("Asked a question while unattended: Keep the API?"))
        #expect(h.agent.requests.filter { $0.resumeSessionID == "sb" }.isEmpty)
        guard case .failed = run.status else { Issue.record("expected a failed run, got \(run.status)"); return }
        #expect(run.needsYou.isEmpty)
    }

    @Test func parkAndNilWaitAsBefore() async throws {
        for policy in [UnattendedPolicy.park, nil] {
            let h = try Harness()
            askFirst(h)
            let id = try await launch(h, policy)
            let run = await h.settled(id)
            await h.engine.waitForPass(id)
            #expect(run.status == .needsYou)
            #expect(run.nodes[laneB]?.state == .needsYou(.question("Keep the API?")))
            #expect(run.nodes[laneB]?.autoReplies == 0)
            #expect(run.unattended == policy)
        }
    }

    @Test func autoPicksTheRecommendedLane() async throws {
        let h = try Harness()
        let id = try await launch(h, .auto)
        let run = await over(h, id)
        #expect(run.status == .merged("b"))
        #expect(run.nodes[pick]?.state == .succeeded)
    }

    @Test func autoFailsThePickWhenEveryGateFailed() async throws {
        let h = try Harness()
        var flow = h.flow()
        let i = try #require(flow.nodes.firstIndex { $0.id == "gate" })
        flow.nodes[i].kind = .gate(ShellConfig(command: "false"))
        let id = try await launch(h, .auto, flow: flow)
        let run = await over(h, id)
        #expect(run.nodes[pick]?.state == .failed("No candidate passed its checks; a person must pick"))
        #expect(run.status == .failed("No candidate passed its checks; a person must pick"))
    }

    @Test func autoFailsThePickWithoutARecommendation() async throws {
        let h = try Harness()
        h.agent.script({ $0.prompt.contains("judging candidate") }, events: result("No clear winner."))
        let id = try await launch(h, .auto)
        let run = await over(h, id)
        #expect(run.nodes[pick]?.state == .failed("No recommended candidate; a person must pick"))
        guard case .failed = run.status else { Issue.record("expected a failed run, got \(run.status)"); return }
    }

    @Test func failFailsThePick() async throws {
        let h = try Harness()
        let id = try await launch(h, .fail)
        let run = await over(h, id)
        #expect(run.nodes[pick]?.state == .failed("A candidate must be picked while unattended"))
        #expect(run.status == .failed("A candidate must be picked while unattended"))
    }

    @Test func parkLeavesThePickWaiting() async throws {
        let h = try Harness()
        let id = try await launch(h, .park)
        let run = await h.settled(id)
        #expect(run.status == .needsYou)
        #expect(run.nodes[pick]?.state == .needsYou(.pickWinner(recommended: "b", allGatesFailed: false)))
    }

    @Test func aRunSavedBeforeTheseFieldsStillDecodes() throws {
        var run = Run(flow: BuiltinFlows.fixGitHubIssue, title: "t", repo: URL(fileURLWithPath: "/r"), baseBranch: "main",
                      branch: "b", worktree: URL(fileURLWithPath: "/w"))
        run.nodes[NodeKey(node: "plan")] = NodeRun(state: .succeeded)
        let data = try JSONEncoder().encode(run)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("unattended") && !text.contains("autoReplies"))
        let decoded = try JSONDecoder().decode(Run.self, from: data)
        #expect(decoded.unattended == nil)
        #expect(decoded.nodes[NodeKey(node: "plan")]?.autoReplies == 0)

        var withPolicy = run
        withPolicy.unattended = .auto
        withPolicy.nodes[NodeKey(node: "plan")]?.autoReplies = 2
        let again = try JSONDecoder().decode(Run.self, from: JSONEncoder().encode(withPolicy))
        #expect(again.unattended == .auto)
        #expect(again.nodes[NodeKey(node: "plan")]?.autoReplies == 2)
    }
}
