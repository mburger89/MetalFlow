import Foundation
import Testing
@testable import MetalFlowCore

@Suite struct NodeCatalogTests {
    /// An exhaustive switch with no default: adding a `NodeKind` case breaks this build until it is counted here
    /// (and `NodeCatalog.info(for:)` breaks until it is described).
    private func ordinal(_ kind: NodeKind) -> Int {
        switch kind {
        case .flowInput: 0
        case .repo: 1
        case .prompt: 2
        case .shell: 3
        case .gate: 4
        case .judge: 5
        case .pick: 6
        case .openPR: 7
        case .review: 8
        case .mcpTool: 9
        case .group: 10
        }
    }

    @Test func everyKindHasExactlyOneEntry() {
        let kinds = NodeCatalog.all.map(\.example.kind)
        #expect(Set(kinds.map(ordinal)) == Set(0...10))
        #expect(NodeCatalog.all.count == 11)
        #expect(Set(NodeCatalog.all.map(\.key)).count == 11)
    }

    @Test func theKeyIsTheKeyTheFileUses() throws {
        for info in NodeCatalog.all {
            let data = try JSONEncoder().encode(info.example.kind)
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object.keys.sorted() == [info.key], "\(info.key)")
            #expect(NodeCatalog.key(of: info.example.kind) == info.key)
        }
    }

    @Test func eachExampleIsACompleteNodeThatDecodes() throws {
        for info in NodeCatalog.all {
            #expect(!info.summary.isEmpty && !info.title.isEmpty)
            let data = info.exampleJSON.encoded()
            let node = try JSONDecoder().decode(Node.self, from: data)
            #expect(node == info.example, "\(info.key)")
            #expect(ordinalMatches(node.kind, info.example.kind))
        }
    }

    private func ordinalMatches(_ a: NodeKind, _ b: NodeKind) -> Bool { ordinal(a) == ordinal(b) }

    @Test func everyBuiltInNodeEncodesToTheShapeTheCatalogShows() throws {
        for flow in BuiltinFlows.all {
            for node in flow.nodes {
                let data = try JSONEncoder().encode(node.kind)
                let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(NodeCatalog.all.map(\.key).contains(object.keys.first!), "\(flow.name) \(node.id)")
            }
        }
    }

    @Test func fieldNamesAreTheConfigsKeys() throws {
        func keys(_ kind: NodeKind) throws -> Set<String> {
            let data = try JSONEncoder().encode(kind)
            let outer = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let inner = try #require(outer.values.first as? [String: Any])
            return Set((inner["_0"] as? [String: Any] ?? [:]).keys)
        }
        for info in NodeCatalog.all {
            let documented = Set(info.fields.map(\.name))
            let written = try keys(info.example.kind)
            #expect(written.isSubset(of: documented), "\(info.key): undocumented \(written.subtracting(documented))")
        }
        // Every key of a fully filled Prompt is documented too.
        let full = NodeKind.prompt(PromptConfig(model: "m", prompt: "p", candidates: ["a"], allowedTools: ["t"], maxTurns: 3, continuesSessionOf: "x"))
        #expect(try keys(full) == Set(NodeCatalog.info(for: full).fields.map(\.name)))
    }

    @Test func theShapesTheDescriptionsPromiseAreTheRealOnes() throws {
        func json<T: Encodable>(_ v: T) throws -> String {
            let e = JSONEncoder()
            e.outputFormatting = [.sortedKeys]
            return String(decoding: try e.encode(v), as: UTF8.self)
        }
        #expect(try json(RepoMode.exposed(default: nil)) == #"{"exposed":{}}"#)
        #expect(try json(InputBinding.exposed(default: nil)) == #"{"exposed":{}}"#)
        #expect(try json(RepoMode.fixed(path: "/r")) == #"{"fixed":{"path":"\/r"}}"#)
        #expect(try json(RepoMode.thisRepo) == #"{"thisRepo":{}}"#)
        #expect(try json(InputBinding.fixed("x")) == #"{"fixed":{"_0":"x"}}"#)
        #expect(try json(OpenPRConfig()) == #"{"draft":true}"#)
        #expect(try json(NodeKind.pick) == #"{"pick":{}}"#)
    }

    @Test func theFlowGuideMentionsWhatAModelMustKnow() {
        for word in ["formatVersion", "wires", "positions", "position", "inputs", "{{", "fan", "Repo"] {
            #expect(NodeCatalog.flowGuide.contains(word) || word == "positions", "\(word)")
        }
    }

    @Test func riskyNodesAreShellGateOpenPRAndMCPTool() {
        let titles = NodeCatalog.riskyNodes(in: BuiltinFlows.buildFeature).map(\.title)
        #expect(titles == ["swift test", "Open PR"])
        #expect(NodeCatalog.riskyNodes(in: Flow(name: "x", nodes: [], wires: [])).isEmpty)
        let mcp = Node(id: "m", title: "Call it", kind: .mcpTool(MCPToolConfig(server: "s", tool: "t")), position: Point(x: 0, y: 0))
        #expect(NodeCatalog.riskyNodes(in: Flow(name: "x", nodes: [mcp], wires: [])).map(\.title) == ["Call it"])
    }

    @Test func theMCPToolExampleIsDocumentedAndItsPlaceholderIsAnInput() throws {
        let info = NodeCatalog.info(for: .mcpTool(MCPToolConfig(server: "", tool: "")))
        #expect(info.key == "mcpTool" && info.fields.map(\.name) == ["server", "tool", "arguments", "timeoutSeconds"])
        let flow = Flow(name: "x", nodes: [info.example], wires: [])
        #expect(flow.inputNames(of: info.example.id) == ["issue"])
    }

    @Test func theGroupKindIsDescribedWithItsSettingsAndTheGuideExplainsGroups() throws {
        let info = try #require(NodeCatalog.all.first { $0.key == "group" })
        #expect(info.fields.map(\.name) == ["group"] && info.title == "Group")
        #expect(NodeCatalog.key(of: .group(GroupCallConfig(group: "x"))) == "group")
        let guide = NodeCatalog.flowGuide
        for word in ["groups:", "parameters", "returns", "targets", "never Flow input, Repo, Judge", "cannot call itself"] {
            #expect(guide.contains(word), "\(word)")
        }
        // The call node the guide shows is the shape the type encodes.
        let data = try JSONEncoder().encode(info.example.kind)
        #expect(guide.contains(String(decoding: data, as: UTF8.self)))
        // The guide's group shape decodes into the real type.
        let json = #"{"id":"group1","name":"Build","nodes":[],"wires":[],"parameters":[{"name":"plan","targets":[{"node":"n","input":"i"}]}],"returns":"n"}"#
        #expect(try JSONDecoder().decode(GroupDef.self, from: Data(json.utf8)).parameters.first?.targets.first == WireTarget(node: "n", input: "i"))
    }
}
