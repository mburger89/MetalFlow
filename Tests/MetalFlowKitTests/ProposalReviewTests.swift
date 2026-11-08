import Foundation
import MetalFlowCore
import MetalUI
import MetalUITesting
import Testing
@testable import MetalFlowKit

@MainActor
@Suite struct ProposalReviewTests {
    let repo = URL(fileURLWithPath: "/repo")

    func proposal(_ slug: String = "tidy", name: String = "Tidy up", client: String? = "claude-code",
                  summary: String = "Tidies the repo") -> Proposal {
        Proposal(slug: slug, flowName: name, summary: summary, client: client, proposedAt: Date(timeIntervalSince1970: 1_000),
                 file: URL(fileURLWithPath: "/proposed/\(slug).flow"))
    }

    /// A flow with a Shell and an Open-PR-free body: Repo plus one shell node.
    func shellFlow(name: String = "Tidy up") -> Flow {
        Flow(name: name, nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "clean", title: "Clean up", kind: .shell(ShellConfig(command: "echo clean")), position: Point(x: 240, y: 0)),
        ], wires: [])
    }

    func safeFlow() -> Flow {
        Flow(name: "Plan only", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "plan", title: "Plan", kind: .prompt(PromptConfig(model: "opus", prompt: "Plan {repo}", candidates: [], allowedTools: ["Read"], maxTurns: nil)),
                 position: Point(x: 240, y: 0)),
        ], wires: [Wire(from: "repo", to: "plan", input: "repo")])
    }

    func fixture(proposals: [(Proposal, Flow)], pause: @escaping @Sendable () async -> Void = {})
        async throws -> (AppModel, FakeEngineClient, TestWindow) {
        let client = FakeEngineClient(repos: [repo])
        client.proposalBox.items = proposals.map(\.0)
        for (p, flow) in proposals { client.files.flows[p.file] = flow }
        let model = AppModel(client: client, notifier: NoopNotifier(), pause: pause)
        let window = try appWindow(model: model)
        try await window.runUntilIdle()
        await model.waitUntilReady()
        return (model, client, window)
    }

    func press(_ id: String, in window: TestWindow) async throws {
        try window.click(window.element(identifier: id))
        try await window.runUntilIdle()
    }

    /// Presses Approve or Reject and waits for it to finish. The write runs on a detached task, so `runUntilIdle` alone
    /// returns before the model has applied the result; the last step is the proposals refresh, after the notice.
    func resolve(_ id: String, notice word: String, in window: TestWindow, model: AppModel) async throws {
        try window.click(window.element(identifier: id))
        try await window.runUntil { model.notice?.text.contains(word) == true && model.proposals.isEmpty }
    }

    func text(_ id: String, in window: TestWindow) throws -> String {
        try window.element(identifier: id).value ?? ""
    }

    @Test func aProposalIsListedInTheProposedGroupOfTheOpenFlowPanel() async throws {
        let (model, _, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.showOpenFlow()
        try await window.runUntilIdle()
        _ = try window.element(identifier: "openFlow.proposed")
        _ = try window.element(identifier: "openFlow.proposed.tidy")
    }

    @Test func noProposalsMeansNoGroup() async throws {
        let (model, _, window) = try await fixture(proposals: [])
        model.showOpenFlow()
        try await window.runUntilIdle()
        #expect((try? window.element(identifier: "openFlow.proposed")) == nil)
    }

    @Test func aProposalWrittenWhileTheAppIsOpenAppearsAfterThePoll() async throws {
        let (ticks, tick) = AsyncStream.makeStream(of: Void.self)
        let (model, client, window) = try await fixture(proposals: [], pause: { for await _ in ticks { return } })
        #expect(model.proposals.isEmpty)
        client.proposalBox.items = [proposal()]
        tick.yield()
        await waitUntil("the proposal to be polled") { model.proposals.count == 1 }
        #expect(model.notice?.text.contains("proposed the flow") == true)
        model.showOpenFlow()
        try await window.runUntilIdle()
        _ = try window.element(identifier: "openFlow.proposed.tidy")
    }

    @Test func openingAProposalShowsTheBannerAndTheWarning() async throws {
        let (model, _, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.showOpenFlow()
        try await window.runUntilIdle()
        try await press("openFlow.proposed.tidy", in: window)
        #expect(model.screen == .studio && model.draft?.proposal?.slug == "tidy")
        #expect(try text("studio.proposal.banner", in: window) == "Proposed by claude-code: Tidies the repo")
        #expect(try text("studio.proposal.warning", in: window)
                == "Read before approving: Clean up. These nodes run commands on your machine or act outside it.")
        _ = try window.element(identifier: "studio.proposal.approve")
        _ = try window.element(identifier: "studio.proposal.reject")
    }

    @Test func aFlowWithoutRiskyNodesHasNoWarning() async throws {
        let (model, _, window) = try await fixture(proposals: [(proposal("plan", name: "Plan only", client: nil, summary: ""), safeFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        #expect(try text("studio.proposal.banner", in: window) == "Proposed by an MCP client")
        #expect((try? window.element(identifier: "studio.proposal.warning")) == nil)
    }

    @Test func theWarningFollowsEditsToTheFlow() async throws {
        let (model, _, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        model.draft?.deleteNode("clean")
        try await window.runUntilIdle()
        #expect((try? window.element(identifier: "studio.proposal.warning")) == nil)
    }

    @Test func approveSavesTheFlowToTheLibraryAndRemovesTheProposal() async throws {
        let (model, client, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        try await resolve("studio.proposal.approve", notice: "Approved", in: window, model: model)
        let approved = client.proposalBox.approved
        #expect(approved.count == 1 && approved[0].proposal.slug == "tidy")
        #expect(approved[0].url == client.catalog.library.appendingPathComponent("tidy-up.flow"))
        #expect(model.proposals.isEmpty)
        #expect(model.draft?.proposal == nil && model.draft?.url == approved[0].url)
        #expect((try? window.element(identifier: "studio.proposal.banner")) == nil)
        #expect(model.notice?.text.contains("Approved") == true)
    }

    @Test func editingThenApprovingSavesTheEdits() async throws {
        let (model, client, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        model.draft?.edit("title") { flow in flow.nodes[1].title = "Edited step" }
        model.draft?.edit("name") { $0.name = "Tidy renamed" }
        try await resolve("studio.proposal.approve", notice: "Approved", in: window, model: model)
        let approved = try #require(client.proposalBox.approved.first)
        #expect(approved.flow.name == "Tidy renamed" && approved.flow.nodes[1].title == "Edited step")
        #expect(approved.url.lastPathComponent == "tidy-renamed.flow")
    }

    @Test func rejectRemovesTheProposalAndSavesNothing() async throws {
        let (model, client, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        try await resolve("studio.proposal.reject", notice: "Rejected", in: window, model: model)
        #expect(client.proposalBox.rejected.map(\.slug) == ["tidy"])
        #expect(client.proposalBox.approved.isEmpty && client.files.saved.isEmpty)
        #expect(model.proposals.isEmpty)
        #expect(model.draft?.proposal == nil)
        #expect((try? window.element(identifier: "studio.proposal.banner")) == nil)
    }

    @Test func approveIsRefusedWhileTheFlowHasErrors() async throws {
        let (model, client, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        // A shell command with a placeholder nothing feeds is invalid.
        model.draft?.edit("command") { $0.nodes[1].kind = .shell(ShellConfig(command: "echo {nothing}")) }
        #expect(await model.approveProposal() == false)
        #expect(client.proposalBox.approved.isEmpty && model.proposals.count == 1)
        #expect(model.notice?.text.contains("before approving") == true)
    }

    @Test func aProposalWithdrawnWhileOpenLosesItsBanner() async throws {
        let (model, client, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        client.proposalBox.items = []
        await model.refreshProposals()
        try await window.runUntilIdle()
        #expect(model.draft?.proposal == nil)
        #expect((try? window.element(identifier: "studio.proposal.banner")) == nil)
    }

    @Test func savingAProposalApprovesIt() async throws {
        let (model, client, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.openProposal(model.proposals[0])
        try await window.runUntilIdle()
        #expect(await model.saveDraft())
        #expect(client.proposalBox.approved.count == 1)
    }

    @Test func openingAProposalOverUnsavedEditsAsksFirst() async throws {
        let (model, _, window) = try await fixture(proposals: [(proposal(), shellFlow())])
        model.screen = .studio
        try await window.runUntilIdle()
        model.draft?.edit("name") { $0.name = "Edited" }
        model.openProposal(model.proposals[0])
        #expect(model.pendingAction == .openProposal("tidy"))
        await model.resolvePending(.openProposal("tidy"), .discard)
        #expect(model.draft?.proposal?.slug == "tidy")
    }
}
