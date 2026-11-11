import Foundation
import MetalFlowCore

extension NodeID {
    /// The prefix of the stand-in nodes the canvas shows for a group's parameters. `:` is no identifier character,
    /// so no node of a flow can have such an ID.
    static let parameterPrefix = "param:"
    /// The stand-in whose out-port adds a parameter when it is wired.
    static let newParameter = NodeID(rawValue: "param:+")

    /// Whether this is a parameter stand-in, or the "+" one.
    var isParameterNode: Bool { rawValue.hasPrefix(Self.parameterPrefix) }
    /// The parameter name of a stand-in; nil for any other node and for the "+" one.
    var parameterName: String? {
        guard isParameterNode, self != Self.newParameter else { return nil }
        return String(rawValue.dropFirst(Self.parameterPrefix.count))
    }
}

extension Flow {
    /// The canvas view of the body of group `id`: a flow named like the group, whose nodes are a stand-in per
    /// parameter (in a column left of the body), the "+" stand-in, and the body nodes. A stand-in is wired to every
    /// target of its parameter. `groups` holds every group, but the shown one without nodes or wires, so the body is not
    /// counted twice by `callCount(of:)` and `ungrouping`. Notes are not part of a group. Unknown group: the flow itself.
    func scoped(to id: GroupID) -> Flow {
        guard let def = group(id) else { return self }
        let minX = def.nodes.map(\.position.x).min() ?? 0
        let minY = def.nodes.map(\.position.y).min() ?? 0
        var nodes: [Node] = []
        var wires: [Wire] = []
        for (i, p) in def.parameters.enumerated() {
            let stand = NodeID(rawValue: NodeID.parameterPrefix + p.name)
            nodes.append(Node(id: stand, title: p.name,
                              kind: .flowInput(FlowInputConfig(name: p.name, source: .text, binding: .fixed(""))),
                              position: Point(x: minX - 260, y: minY + Double(i) * 140)))
            wires += p.targets.map { Wire(from: stand, to: $0.node, input: $0.input) }
        }
        nodes.append(Node(id: .newParameter, title: "New parameter",
                          kind: .flowInput(FlowInputConfig(name: "+", source: .text, binding: .fixed(""))),
                          position: Point(x: minX - 260, y: minY + Double(def.parameters.count) * 140)))
        var out = self
        out.name = def.name
        out.nodes = nodes + def.nodes
        out.wires = wires + def.wires
        out.notes = []
        out.groups = groups.map { g in
            guard g.id == id else { return g }
            var empty = g
            empty.nodes = []
            empty.wires = []
            return empty
        }
        return out
    }

    /// The flow with the body of group `id` replaced by what `scoped` (an edited `scoped(to: id)`) holds.
    ///
    /// - Stand-in nodes are not body nodes: each existing one is a parameter, with the wires leaving it as its targets;
    ///   wires leaving the "+" stand-in each make a new parameter named after the input they feed.
    /// - The group's name, its `returns` (the node the first group in `scoped.groups` named; the last body node when that
    ///   one is gone) and the other groups come from `scoped`; so do groups added or removed there.
    /// - Calls whose title was the group's old name follow a rename, and calls lose the wires and bindings of
    ///   parameters that are gone.
    func settingScope(_ id: GroupID, to scoped: Flow) -> Flow {
        guard let old = group(id), let index = scoped.groups.firstIndex(where: { $0.id == id }) else { return self }
        let body = scoped.nodes.filter { !$0.id.isParameterNode }
        let ids = Set(body.map(\.id))

        var parameters: [GroupParameter] = []
        var taken = Set<String>()
        for node in scoped.nodes {
            guard let name = node.id.parameterName, taken.insert(name).inserted else { continue }
            let targets = scoped.wires.filter { $0.from == node.id && ids.contains($0.to) }
                .map { WireTarget(node: $0.to, input: $0.input) }
            parameters.append(GroupParameter(name: name, targets: targets))
        }
        for wire in scoped.wires where wire.from == NodeID.newParameter && ids.contains(wire.to) {
            var name = wire.input, n = 2
            while taken.contains(name) { name = "\(wire.input)-\(n)"; n += 1 }
            taken.insert(name)
            parameters.append(GroupParameter(name: name, targets: [WireTarget(node: wire.to, input: wire.input)]))
        }

        var def = old
        def.name = scoped.name
        def.nodes = body
        def.wires = scoped.wires.filter { ids.contains($0.from) && ids.contains($0.to) }
        def.parameters = parameters
        let wanted = scoped.groups[index].returns
        def.returns = ids.contains(wanted) ? wanted : (body.last?.id ?? old.returns)

        var out = self
        out.groups = scoped.groups
        out.groups[index] = def
        let gone = Set(old.parameters.map(\.name)).subtracting(parameters.map(\.name))
        let renamed = old.name != def.name
        func isCall(_ n: Node) -> Bool { if case .group(let c) = n.kind { c.group == id } else { false } }
        func fix(_ nodes: inout [Node], _ wires: inout [Wire]) {
            let calls = Set(nodes.filter(isCall).map(\.id))
            if renamed {
                for i in nodes.indices where isCall(nodes[i]) && nodes[i].title == old.name { nodes[i].title = def.name }
            }
            guard !gone.isEmpty else { return }
            wires.removeAll { calls.contains($0.to) && gone.contains($0.input) }
            for i in nodes.indices where calls.contains(nodes[i].id) {
                for name in gone { nodes[i].inputs[name] = nil }
            }
        }
        fix(&out.nodes, &out.wires)
        for i in out.groups.indices where out.groups[i].id != id {
            var nodes = out.groups[i].nodes, wires = out.groups[i].wires
            fix(&nodes, &wires)
            out.groups[i].nodes = nodes
            out.groups[i].wires = wires
        }
        return out
    }

    /// Whether group `a` is `b`, or calls it through its body or those of the groups it calls.
    func group(_ a: GroupID, reaches b: GroupID) -> Bool {
        var seen = Set<GroupID>()
        var stack = [a]
        while let g = stack.popLast() {
            if g == b { return true }
            guard seen.insert(g).inserted, let def = group(g) else { continue }
            for n in def.nodes { if case .group(let c) = n.kind { stack.append(c.group) } }
        }
        return false
    }
}
