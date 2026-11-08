import Foundation
import Testing
@testable import MetalFlowCore

@Suite struct FlowProposalsTests {
    private func store() throws -> RunStore {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mflow-prop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return RunStore(root: root)
    }

    private func flow(_ name: String, command: String = "echo hi") -> Flow {
        Flow(name: name, nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "run", title: "Run", kind: .shell(ShellConfig(command: command)), position: Point(x: 240, y: 0)),
        ], wires: [])
    }

    @Test func proposeWritesTheFlowAndASidecar() throws {
        let s = try store()
        let p = try s.proposals.propose(flow("Do it"), summary: "does it", client: "claude-code")
        #expect(p.slug == "do-it" && p.client == "claude-code")
        #expect(FileManager.default.fileExists(atPath: s.root.appendingPathComponent("proposed/do-it.flow").path))
        #expect(FileManager.default.fileExists(atPath: s.root.appendingPathComponent("proposed/do-it.proposal.json").path))
        let listed = s.proposals.list()
        #expect(listed.map(\.flowName) == ["Do it"] && listed[0].summary == "does it")
        #expect(try FlowFile.load(from: p.file).name == "Do it")
    }

    @Test func proposingTheSameNameReplacesIt() throws {
        let s = try store()
        try s.proposals.propose(flow("Do it", command: "echo 1"), summary: "v1", client: nil)
        let second = try s.proposals.propose(flow("Do it", command: "echo 2"), summary: "v2", client: "c")
        #expect(second.slug == "do-it")
        let listed = s.proposals.list()
        #expect(listed.count == 1 && listed[0].summary == "v2" && listed[0].client == "c")
        let loaded = try FlowFile.load(from: listed[0].file)
        #expect(loaded.nodes.contains { $0.kind == .shell(ShellConfig(command: "echo 2")) })
    }

    @Test func namesWithTheSameSlugKeepApart() throws {
        let s = try store()
        try s.proposals.propose(flow("Do it"), summary: "a", client: nil)
        let other = try s.proposals.propose(flow("do-it"), summary: "b", client: nil)
        #expect(other.slug == "do-it-2" && s.proposals.list().count == 2)
    }

    @Test func listIsNewestFirstAndFindByNameOrSlug() throws {
        let s = try store()
        try s.proposals.propose(flow("Old"), summary: "", client: nil, now: Date(timeIntervalSince1970: 1_000))
        try s.proposals.propose(flow("New"), summary: "", client: nil, now: Date(timeIntervalSince1970: 2_000))
        #expect(s.proposals.list().map(\.flowName) == ["New", "Old"])
        #expect(s.proposals.find("Old")?.slug == "old" && s.proposals.find("new")?.flowName == "New")
        #expect(s.proposals.find("nope") == nil)
    }

    @Test func removeDeletesBothFiles() throws {
        let s = try store()
        let p = try s.proposals.propose(flow("Do it"), summary: "", client: nil)
        try s.proposals.remove(p)
        #expect(s.proposals.list().isEmpty)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: s.proposals.directory.path))?.isEmpty == true)
    }

    @Test func approveSavesToTheLibraryWithoutOverwritingAndDeletesTheProposal() throws {
        let s = try store()
        let p = try s.proposals.propose(flow("Do it"), summary: "", client: nil)
        var edited = flow("Do it")
        edited.nodes[1].title = "Edited"
        let file = try s.proposals.approve(p, flow: edited, library: s.flowsDirectory)
        #expect(file.lastPathComponent == "do-it.flow")
        #expect(try FlowFile.load(from: file).nodes[1].title == "Edited")
        #expect(s.proposals.list().isEmpty)
        let p2 = try s.proposals.propose(flow("Do it"), summary: "", client: nil)
        let second = try s.proposals.approve(p2, flow: flow("Do it"), library: s.flowsDirectory)
        #expect(second.lastPathComponent == "do-it-2.flow")
        #expect(FlowCatalog.entries(library: s.flowsDirectory, repos: []).filter { $0.name == "Do it" }.count == 2)
    }

    @Test func aProposalIsNeverInTheCatalog() throws {
        let s = try store()
        try s.proposals.propose(flow("Secret plan"), summary: "", client: nil)
        let entries = FlowCatalog.entries(library: s.flowsDirectory, repos: [])
        #expect(!entries.contains { $0.name == "Secret plan" })
        #expect(entries.count == BuiltinFlows.all.count)
    }
}

@Suite struct FlowAuthoringTests {
    private func data(_ s: String) -> Data { Data(s.utf8) }

    @Test func decodesAWholeFileOrABareFlow() throws {
        let bare = #"{"name":"X","nodes":[{"id":"repo","title":"Repo","kind":{"repo":{"_0":{"mode":{"exposed":{}}}}},"position":{"x":0,"y":0}}],"wires":[]}"#
        let a = FlowAuthoring.decode(data(bare))
        #expect(a.flow?.name == "X" && a.problems.isEmpty)
        let wrapped = #"{"formatVersion":1,"flow":\#(bare)}"#
        #expect(FlowAuthoring.decode(data(wrapped)).flow?.name == "X")
        let noVersion = #"{"flow":\#(bare)}"#
        #expect(FlowAuthoring.decode(data(noVersion)).flow?.name == "X")
        #expect(FlowAuthoring.decode(data(#"{"formatVersion":9,"flow":\#(bare)}"#)).problems.first?.message.contains("version 9") == true)
    }

    @Test func decodingErrorsNameThePath() {
        let bad = #"{"name":"X","nodes":[{"id":"a","title":"A","kind":{"shell":{"_0":{}}},"position":{"x":0,"y":0}}],"wires":[]}"#
        let r = FlowAuthoring.decode(data(bad))
        #expect(r.flow == nil)
        let message = r.problems.first?.message ?? ""
        #expect(message.contains("nodes[0].kind.shell._0") && message.contains("command"), "\(message)")
        #expect(FlowAuthoring.decode(data("{oops")).problems.first?.message.contains("not valid JSON") == true)
    }

    @Test func problemsNameTheNode() {
        let loose = Flow(name: "X", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "go", title: "Go", kind: .shell(ShellConfig(command: "echo {thing}")), position: Point(x: 0, y: 0)),
        ], wires: [])
        let problems = FlowAuthoring.problems(in: loose)
        #expect(problems == [FlowProblem(node: "go", message: "Go: input {thing} has no value — wire it, give it a value, or expose it")])
        #expect(FlowAuthoring.problems(in: BuiltinFlows.fixGitHubIssue).isEmpty)
    }

    @Test func aFlowNeedingThisRepoIsRefusedForTheLibrary() {
        var flow = BuiltinFlows.fixGitHubIssue
        let i = flow.nodes.firstIndex { $0.id == "repo" }!
        flow.nodes[i].kind = .repo(RepoConfig(mode: .thisRepo))
        #expect(!FlowAuthoring.problems(in: flow).isEmpty)
    }

    @Test func noRepoNodeIsAProblem() {
        #expect(!FlowAuthoring.problems(in: Flow(name: "X", nodes: [], wires: [])).isEmpty)
    }
}
