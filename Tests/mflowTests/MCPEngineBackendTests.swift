import Foundation
import Testing
import MetalFlowCore
@testable import mflow

private struct NoAgent: AgentSession {
    func run(_ r: AgentRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: CommandFailure(message: "no agent in this test")) }
    }
}

private final class Env: Sendable {
    let root: URL
    let repo: URL
    let store: RunStore
    let backend: EngineBackend

    init() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mflow-mcp-\(UUID().uuidString)").resolvingSymlinksInPath()
        let repo = root.appendingPathComponent("repo")
        self.root = root
        self.repo = repo
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo.path] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
        }
        try git("init", "-b", "main")
        try git("config", "user.name", "T")
        try git("config", "user.email", "t@example.com")
        try git("config", "commit.gpgsign", "false")
        try "hi\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try git("add", "-A")
        try git("commit", "-m", "initial")

        let store = RunStore(root: root.appendingPathComponent("store"))
        self.store = store
        let runner = ProcessRunner(resolver: ExecutableResolver())
        let engine = RunEngine(store: store, runner: runner, agent: NoAgent(), issues: GitHubIssues(runner: runner), maxSessions: 2)
        _ = try await engine.restore()
        backend = EngineBackend(engine: engine, store: store, runner: runner)

        let flow = Flow(name: "Tiny", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "hello", title: "Hello", kind: .shell(ShellConfig(command: "echo hello")), position: Point(x: 0, y: 0)),
        ], wires: [])
        try FlowFile.save(flow, to: store.flowsDirectory.appendingPathComponent("tiny.flow"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

@Suite struct MCPEngineBackendTests {
    @Test func launchesATinyFlowWaitsForItAndShowsIt() async throws {
        let env = try await Env()
        let flows = try await env.backend.listFlows()
        let tiny = try #require(flows.first { $0.name == "Tiny" })
        #expect(tiny.location == "library" && tiny.needsRepo)

        let started = try await env.backend.launch(flow: "tiny", repo: env.repo.path, inputs: [:])
        let id = try #require(started.run?.id)
        let waited = try await env.backend.wait(id, timeoutSeconds: 30)
        #expect(waited.settled)
        #expect(waited.run.status == "completed", "\(waited.run.statusText)")
        #expect(waited.run.nodes.contains { $0.key == "hello" && $0.state == "succeeded" })

        let shown = try await env.backend.getRun(id)
        #expect(shown.id == id && shown.status == "completed" && !shown.runningElsewhere)
        let listed = try await env.backend.listRuns(status: "completed")
        #expect(listed.map(\.id) == [id])
        #expect(try await env.backend.listRuns(status: "failed").isEmpty)
        await env.backend.shutdown()
    }

    @Test func aShellNodesOutputIsInThePreviewAndGetNodeOutput() async throws {
        let env = try await Env()
        let started = try await env.backend.launch(flow: "tiny", repo: env.repo.path, inputs: [:])
        let id = try #require(started.run?.id)
        let waited = try await env.backend.wait(id, timeoutSeconds: 30)
        #expect(waited.settled)
        let hello = try #require(waited.run.nodes.first { $0.key == "hello" })
        #expect(hello.outputPreview?.contains("hello") == true && hello.outputChars == hello.outputPreview?.count)
        #expect(waited.run.summary.joined(separator: "\n").contains("output ("))
        let full = try await env.backend.nodeOutput(id, node: "hello")
        #expect(full == hello.outputPreview)
        let tools = metalFlowTools(backend: env.backend)
        let tool = try #require(tools.first { $0.name == "get_node_output" })
        let result = try await tool.handler(["run_id": .string(id), "node": .string("hello")])
        #expect(result.structured?["text"]?.stringValue == full && result.structured?["next_offset"] == .null)
        await #expect(throws: (any Error).self) { _ = try await env.backend.nodeOutput(id, node: "nope") }
        await env.backend.shutdown()
    }

    @Test func aFlowThatNeedsARepoFailsWithoutOne() async throws {
        let env = try await Env()
        await #expect(throws: (any Error).self) { _ = try await env.backend.launch(flow: "tiny", repo: nil, inputs: [:]) }
    }

    @Test func aFlowWithAGroupLaunchesAsItsExpansionAndShowsItsSteps() async throws {
        let env = try await Env()
        let body = GroupDef(
            id: "group1", name: "Greet",
            nodes: [Node(id: "say", title: "Say", kind: .shell(ShellConfig(command: "echo hi {who}")), position: Point(x: 0, y: 0))],
            wires: [], parameters: [GroupParameter(name: "who", targets: [WireTarget(node: "say", input: "who")])], returns: "say")
        let flow = Flow(name: "Grouped", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "g", title: "Greeting", kind: .group(GroupCallConfig(group: "group1")), position: Point(x: 0, y: 0),
                 inputs: ["who": .exposed(default: nil)]),
        ], wires: [], groups: [body])
        try FlowFile.save(flow, to: env.store.flowsDirectory.appendingPathComponent("grouped.flow"))

        // The listing computes the launch fields through the expansion: the group's parameter is asked for at launch.
        let listed = try #require(try await env.backend.listFlows().first { $0.name == "Grouped" })
        #expect(listed.problem == nil, "\(listed.problem ?? "")")
        #expect(listed.inputs.map(\.name) == ["who", "repo"], "\(listed.inputs)")

        let started = try await env.backend.launch(flow: "grouped", repo: env.repo.path, inputs: ["who": "there"])
        let id = try #require(started.run?.id)
        let waited = try await env.backend.wait(id, timeoutSeconds: 30)
        #expect(waited.run.status == "completed", "\(waited.run.statusText)")
        let step = try #require(waited.run.nodes.first { $0.key == "g.say" })
        #expect(step.state == "succeeded" && step.kind == "shell")
        #expect(try await env.backend.nodeOutput(id, node: "g.say").contains("hi there"))
    }

    @Test func cancelOfAFinishedRunAndUnknownRunsAreErrors() async throws {
        let env = try await Env()
        let started = try await env.backend.launch(flow: "tiny", repo: env.repo.path, inputs: [:])
        let id = try #require(started.run?.id)
        _ = try await env.backend.wait(id, timeoutSeconds: 30)
        await #expect(throws: (any Error).self) { _ = try await env.backend.cancel(id) }
        await #expect(throws: (any Error).self) { _ = try await env.backend.getRun(UUID().uuidString) }
        await #expect(throws: (any Error).self) { _ = try await env.backend.getRun("not-an-id") }
    }

    @Test func waitTimesOutOnARunThatNeedsNoOne() async throws {
        let env = try await Env()
        let slow = Flow(name: "Slow", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "nap", title: "Nap", kind: .shell(ShellConfig(command: "sleep 30")), position: Point(x: 0, y: 0)),
        ], wires: [])
        try FlowFile.save(slow, to: env.store.flowsDirectory.appendingPathComponent("slow.flow"))
        let started = try await env.backend.launch(flow: "slow", repo: env.repo.path, inputs: [:])
        let id = try #require(started.run?.id)
        let waited = try await env.backend.wait(id, timeoutSeconds: 1)
        #expect(!waited.settled && waited.run.status == "running")
        let cancelled = try await env.backend.cancel(id)
        #expect(cancelled.run?.status == "cancelled")
        await env.backend.shutdown()
    }

    @Test func proposalsAreStoredListedWithdrawnAndNeverLaunchable() async throws {
        let env = try await Env()
        let flow = Flow(name: "Proposed one", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "go", title: "Go", kind: .shell(ShellConfig(command: "echo")), position: Point(x: 0, y: 0)),
        ], wires: [])
        let p = try await env.backend.propose(flow, summary: "why", client: "claude-code")
        #expect(p.riskyNodes == ["Go"] && p.client == "claude-code")
        #expect(try await env.backend.listProposals().map(\.name) == ["Proposed one"])
        #expect(!(try await env.backend.listFlows()).contains { $0.name == "Proposed one" })
        await #expect(throws: (any Error).self) { _ = try await env.backend.launch(flow: "Proposed one", repo: env.repo.path, inputs: [:]) }
        _ = try await env.backend.withdrawProposal("Proposed one")
        #expect(try await env.backend.listProposals().isEmpty)
        let (name, json) = try await env.backend.flowFile("Build a feature")
        #expect(name == "Build a feature" && json.contains("\"formatVersion\" : 1"))
    }
}
