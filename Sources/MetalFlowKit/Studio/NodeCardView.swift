import MetalFlowCore
import MetalUI

/// What a node card shows beyond the node itself.
struct NodeOverlay: Equatable {
    /// The status line.
    var text: String
    /// Its colour.
    var color: Color
}

extension Node {
    /// The small caps label above the title.
    var kindLabel: String {
        if id.isParameterNode { return "PARAMETER" }
        return switch kind {
        case .flowInput: "FLOW INPUT"
        case .repo: "CONTEXT"
        case .prompt(let c): c.candidates.count > 1 ? "PROMPT · FAN-OUT" : "PROMPT"
        case .shell: "SHELL"
        case .gate: "GATE"
        case .judge: "JUDGE"
        case .pick: "YOU PICK"
        case .openPR: "OPEN PR"
        case .review: "REVIEW"
        case .mcpTool: "MCP TOOL"
        case .group: "GROUP"
        }
    }

    /// The kind's accent, as in the mockup.
    var kindColor: Color {
        if id.isParameterNode { return Palette.muted }
        return switch kind {
        case .flowInput, .repo: Color(Hsla.rgb(0x8b93a1))
        case .prompt: Palette.accent
        case .shell, .gate, .review, .mcpTool: Color(Hsla.rgb(0x4fd1a5))
        case .judge: Palette.warn
        case .pick: Color(Hsla.rgb(0xd2a8ff))
        case .openPR: Palette.ok
        case .group: Palette.accent
        }
    }

    /// A line or two about what the node does.
    var summary: String { summary(group: nil) }

    /// `summary`, with the group a call node calls (nil when unknown): its name and how many steps it holds.
    func summary(group: GroupDef?) -> String {
        if id == .newParameter { return "Wire from here to add a parameter" }
        if id.isParameterNode { return "The value the caller passes in" }
        return switch kind {
        case .flowInput(let c): c.source == .githubIssue ? "gh issue view {\(c.name)}" : "Text you type: {\(c.name)}"
        case .repo: "The run's worktree"
        case .prompt(let c):
            c.candidates.count > 1 ? "×\(c.candidates.count): \(c.candidates.joined(separator: ", "))" : c.model
        case .shell(let c), .gate(let c): c.command
        case .judge(let c): c.model
        case .pick: "Merge the chosen branch back"
        case .openPR(let c): c.draft ? "Draft pull request" : "Pull request"
        case .review(let c): c.agent.model
        case .mcpTool(let c):
            c.server.isEmpty && c.tool.isEmpty ? "Choose a server and tool" : "\(c.server) \u{00B7} \(c.tool)"
        case .group(let c):
            if let group { "\(group.name) \u{00B7} \(group.nodes.count) \(group.nodes.count == 1 ? "step" : "steps")" } else { c.group.rawValue }
        }
    }
}

extension Node {
    /// Whether the node has a value the user fills in at launch.
    var hasExposedInput: Bool { hasExposedInput(group: nil) }

    /// `hasExposedInput`, for a call node given the group it calls: the placeholders of a call are the group's parameters.
    func hasExposedInput(group: GroupDef?) -> Bool {
        if id.isParameterNode { return false }
        // Only bindings of placeholders the node still has count; one left behind by an edit is stale.
        let names = Set(Flow(name: "", nodes: [self], wires: [], groups: group.map { [$0] } ?? []).inputNames(of: id))
        for (name, binding) in inputs where names.contains(name) {
            if case .exposed = binding { return true }
        }
        switch kind {
        case .flowInput(let c): if case .exposed = c.binding { return true }
        case .repo(let c): if case .exposed = c.mode { return true }
        default: break
        }
        return false
    }
}

extension NodeOverlay {
    /// The nodes whose state is per lane: those of the run's own flow, or, if that flow does not validate,
    /// those with lane-keyed states in the run.
    static func laneScoped(_ run: Run) -> Set<NodeID> {
        if let plan = try? run.flow.executionPlan() { return plan.laneScoped }
        return Set(run.nodes.keys.filter { $0.lane != nil }.map(\.node))
    }

    /// The overlay of `node` in `run`. A lane-scoped node reads "A ✓ B ✓ C ✕", one lane per candidate;
    /// any other node shows its state as the run detail words it.
    @MainActor
    static func make(node: Node, run: Run, laneScoped: Bool) -> NodeOverlay {
        if laneScoped, !run.lanes.isEmpty {
            let states = run.lanes.map { lane in run.nodes[NodeKey(node: node.id, lane: lane.id)]?.state ?? .waiting }
            let text = zip(run.lanes, states).map { "\($0.id.uppercased()) \(NodeStateStyle($1).symbol)" }.joined(separator: " ")
            return NodeOverlay(text: text, color: aggregateColor(states))
        }
        let key = NodeKey(node: node.id)
        let state = run.nodes[key]?.state ?? .waiting
        let style = NodeStateStyle(state, fix: run.fixProgress(key))
        return NodeOverlay(text: style.text, color: style.color)
    }

    /// The overlay of a call node: its group's steps are nodes of the run with IDs `<call>.<inner>`, and the call shows
    /// the worst of their states, or how many are done. Nil before any of them has a state.
    @MainActor
    static func makeCall(node: Node, run: Run) -> NodeOverlay? {
        let prefix = node.id.rawValue + String(NodeID.expansionSeparator)
        let states = run.nodes.filter { $0.key.node.rawValue.hasPrefix(prefix) }
        guard !states.isEmpty else { return nil }
        func first(where test: (NodeState) -> Bool) -> (key: NodeKey, state: NodeState)? {
            states.first { test($0.value.state) }.map { ($0.key, $0.value.state) }
        }
        let worst = first { if case .failed = $0 { true } else { false } }
            ?? first { if case .needsYou = $0 { true } else { false } }
            ?? first { $0 == .running }
        if let worst {
            let style = NodeStateStyle(worst.state, fix: run.fixProgress(worst.key))
            return NodeOverlay(text: style.text, color: style.color)
        }
        let done = states.values.filter { $0.state == .succeeded }.count
        if done == states.count { let style = NodeStateStyle(.succeeded, fix: nil); return NodeOverlay(text: style.text, color: style.color) }
        return NodeOverlay(text: "\(done)/\(states.count) done", color: Tone.muted.color)
    }

    private static func aggregateColor(_ states: [NodeState]) -> Color {
        if states.contains(where: { if case .failed = $0 { true } else { false } }) { return Tone.bad.color }
        if states.contains(where: { if case .needsYou = $0 { true } else { false } }) { return Tone.warn.color }
        if states.contains(.running) { return Tone.accent.color }
        if states.allSatisfy({ $0 == .succeeded }) { return Tone.ok.color }
        return Tone.muted.color
    }
}

extension NodeCardView {
    /// Counts a `content` run in debug builds (tests); nothing in release.
    @MainActor static func countBody() {
        #if DEBUG
        bodyCount += 1
        #endif
    }
}

/// One node on the canvas, drawn at its position for the zoom but not the pan: the canvas offsets all the cards by the
/// pan together, and an `.equatable()` card whose node, zoom, selection and overlay are unchanged is not rebuilt for it.
struct NodeCardView: Component, @MainActor Equatable {
    let node: Node
    let zoom: Double
    let selected: Bool
    let overlay: NodeOverlay?
    /// The group a call node calls.
    var group: GroupDef?
    /// Whether the node is what the open group returns.
    var returns = false

    /// How many times a card's `content` has run, for the test that a pan leaves the cards alone.
    @MainActor static var bodyCount = 0

    var content: some ElementGroup {
        let _ = Self.countBody()
        let z = zoom
        let rect = CanvasGeometry().nodeRect(node)
        let origin = (x: Pixels(Float(rect.x * z)), y: Pixels(Float(rect.y * z)))
        let isCall = group != nil
        let w = Pixels(Float(rect.w * z)), h = Pixels(Float(rect.h * z)), radius = Pixels(Float(10 * z))
        ZStack(alignment: .topLeading) {
            // A call holds several nodes: two cards peek out behind it.
            if isCall {
                ForEach([2, 1], id: \.self) { layer in
                    Color(Hsla.rgb(0x181b21)).frame(width: w, height: h)
                        .roundedBorder(Color(Hsla.rgb(0x262a31)), radius: radius, width: Pixels(1))
                        .offset(x: Pixels(Float(Double(layer) * 5 * z)), y: Pixels(Float(Double(layer) * 5 * z)))
                        .allowsHitTesting(false)
                }
            }
            VStack(alignment: .leading, spacing: Pixels(Float(4 * z))) {
                Text(verbatim: node.kindLabel).font(size: 10.5 * z).foregroundColor(node.kindColor)
                Text(verbatim: node.title).font(size: 14 * z).foregroundColor(Palette.text)
                    .accessibilityIdentifier("node.\(node.id.rawValue).title")
                    .lineLimit(1)
                Text(verbatim: node.summary(group: group)).font(size: 12 * z).foregroundColor(Palette.body).lineLimit(2)
                    .accessibilityIdentifier("node.\(node.id.rawValue).summary")
                if let group, !group.parameters.isEmpty {
                    Text(verbatim: "in: " + group.parameters.map(\.name).joined(separator: ", "))
                        .font(size: 11 * z).foregroundColor(Palette.muted).lineLimit(1)
                        .accessibilityIdentifier("node.\(node.id.rawValue).parameters")
                }
                Spacer()
                if returns {
                    Text(verbatim: "\u{21B3} Return").font(size: 10 * z).foregroundColor(Palette.ok)
                        .accessibilityIdentifier("node.\(node.id.rawValue).return")
                        .lineLimit(1)
                }
                if node.hasExposedInput(group: group) {
                    Text(verbatim: "\u{21E2} launch").font(size: 10 * z).foregroundColor(Palette.accent)
                        .accessibilityIdentifier("node.\(node.id.rawValue).exposed")
                        .lineLimit(1)
                }
                if let overlay {
                    Text(verbatim: overlay.text).font(size: 12 * z).foregroundColor(overlay.color)
                        .accessibilityIdentifier("node.\(node.id.rawValue).status")
                        .lineLimit(1)
                }
            }
            .padding(Edges(all: Pixels(Float(10 * z))))
            .frame(width: w, height: h, alignment: .topLeading)
            .background(Color(Hsla.rgb(0x181b21)))
            .roundedBorder(selected ? Palette.accent : Color(Hsla.rgb(0x262a31)), radius: radius,
                           width: Pixels(selected ? 2 : 1))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("node.\(node.id.rawValue)")
        }
        .offset(x: origin.x, y: origin.y)
    }
}
