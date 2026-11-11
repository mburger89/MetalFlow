import Foundation

/// Why a selection cannot become a group.
public enum GroupingRefusal: Error, Equatable, Sendable {
    /// Nothing is selected, or none of the IDs is a node of the flow.
    case nothingSelected
    /// This selected node's kind cannot be in a group (the first one, in flow order).
    case forbiddenNode(NodeID)
    /// Wires leave the selection from more than one inner node, but a group returns one value.
    case severalReturns
    /// The flow was valid and grouping would make it invalid, for the reason given.
    case breaksFlow(FlowError)
}

extension Flow {
    /// A notice for a person saying why `refusal` happened.
    public func notice(for refusal: GroupingRefusal) -> String {
        switch refusal {
        case .nothingSelected: return "Select the nodes to group first."
        case .forbiddenNode(let id):
            return "\(displayTitle(id)) can't go in a group: a group holds only Prompt (without candidates), Shell, Gate and MCP Tool steps, and other groups."
        case .severalReturns:
            return "A group returns one value: only one of the selected nodes may feed nodes outside it."
        case .breaksFlow(let error):
            return "Grouping these nodes would break the flow: \(message(for: error))"
        }
    }
}

/// What `Flow.grouping` produced.
public struct GroupingResult: Sendable {
    /// The flow with the selection replaced by one call node.
    public var flow: Flow
    /// The call node that replaced the selection.
    public var call: NodeID
    /// The group that was created.
    public var group: GroupID
}

extension Flow {
    /// Turns `selection` into a group and replaces it with one call node (Decisions 2, 3 and 6).
    ///
    /// - The group is named `name` ("Group N" by default) and its call node takes the group's name as its title.
    /// - Each distinct (outside source node, wire input name) pair coming in becomes a parameter named after the
    ///   input, deduped as `name-2`, `name-3`, ...; it targets every selected input that pair feeds.
    /// - The group returns the one selected node that feeds nodes outside; with none, the last selected node in
    ///   topological order.
    /// - The call node sits at `position`, by default the centre of the selected nodes' bounding box. It takes the
    ///   place of the first selected node in `nodes`, and wires leaving the selection leave the call instead.
    /// - Notes are left alone. Bindings in the selected nodes' `inputs` stay inside the body.
    ///
    /// If the flow validates now and the result would not (a session continued across the boundary, say), it refuses.
    public func grouping(_ selection: Set<NodeID>, callID: NodeID, name: String? = nil, position: Point? = nil)
        throws(GroupingRefusal) -> GroupingResult {
        let selected = nodes.filter { selection.contains($0.id) }
        guard !selected.isEmpty else { throw .nothingSelected }
        if let bad = selected.first(where: { !$0.canBeGrouped }) { throw .forbiddenNode(bad.id) }
        let inside = Set(selected.map(\.id))

        let outgoing = wires.filter { inside.contains($0.from) && !inside.contains($0.to) }
        let sources = Set(outgoing.map(\.from))
        if sources.count > 1 { throw .severalReturns }
        let returns = sources.first ?? Self.lastInTopologicalOrder(selected, wires: wires.filter { inside.contains($0.from) && inside.contains($0.to) })

        // Parameters: one per (outside source, input name) pair, in the order the wires appear.
        struct Pair: Hashable { var from: NodeID; var input: String }
        var parameters: [GroupParameter] = []
        var parameterName: [Pair: String] = [:]
        var incoming: [Wire] = []
        for w in wires where inside.contains(w.to) && !inside.contains(w.from) {
            let pair = Pair(from: w.from, input: w.input)
            if let existing = parameterName[pair] {
                let i = parameters.firstIndex { $0.name == existing }!
                parameters[i].targets.append(WireTarget(node: w.to, input: w.input))
                continue
            }
            var unique = w.input, n = 2
            while parameters.contains(where: { $0.name == unique }) { unique = "\(w.input)-\(n)"; n += 1 }
            parameterName[pair] = unique
            parameters.append(GroupParameter(name: unique, targets: [WireTarget(node: w.to, input: w.input)]))
            incoming.append(Wire(from: w.from, to: callID, input: unique))
        }

        let id = nextGroupID()
        let groupName = name ?? nextGroupName()
        let def = GroupDef(id: id, name: groupName, nodes: selected,
                           wires: wires.filter { inside.contains($0.from) && inside.contains($0.to) },
                           parameters: parameters, returns: returns)
        let centre = position ?? Self.centre(of: selected.map(\.position))
        let call = Node(id: callID, title: groupName, kind: .group(GroupCallConfig(group: id)), position: centre)

        var out = self
        let first = out.nodes.firstIndex { inside.contains($0.id) }!
        out.nodes.removeAll { inside.contains($0.id) }
        out.nodes.insert(call, at: first)
        out.wires = []
        var added = Set<Wire>()
        for w in wires {
            if inside.contains(w.to) { continue }
            if inside.contains(w.from) { out.wires.append(Wire(from: callID, to: w.to, input: w.input)) } else { out.wires.append(w) }
        }
        for w in incoming where added.insert(w).inserted { out.wires.append(w) }
        out.groups.append(def)

        if (try? self.prepared()) != nil {
            do { _ = try out.prepared() } catch { throw .breaksFlow(error) }
        }
        return GroupingResult(flow: out, call: callID, group: id)
    }

    /// Replaces call node `callID` with its group's body as ordinary nodes (Decision 7).
    ///
    /// The body nodes keep their own titles and get their group IDs, or `<id>-2`, `<id>-3`, ... when the flow has
    /// the ID already. They keep their layout relative to each other, centred on the call's position. Wires and
    /// parameter values are rewired as in an expansion, one level deep: calls inside the body stay calls. The group's
    /// definition is removed when nothing calls it any more. Nil when `callID` is not a call of a known group.
    public func ungrouping(_ callID: NodeID) -> Flow? {
        guard let call = node(callID), case .group(let config) = call.kind, let def = group(config.group) else { return nil }
        var taken = Set(nodes.map(\.id))
        taken.remove(callID)
        var newID: [NodeID: NodeID] = [:]
        for n in def.nodes {
            var candidate = n.id, k = 2
            while taken.contains(candidate) { candidate = NodeID(rawValue: "\(n.id.rawValue)-\(k)"); k += 1 }
            taken.insert(candidate)
            newID[n.id] = candidate
        }
        let bodyCentre = Self.centre(of: def.nodes.map(\.position))
        guard var out = try? inlining(
            call: callID, nodeID: { newID[$0] ?? $0 }, title: { $0.title },
            position: { n in Point(x: n.position.x - bodyCentre.x + call.position.x, y: n.position.y - bodyCentre.y + call.position.y) },
            requireParameters: false, orderLeaves: false)
        else { return nil }
        if out.callCount(of: def.id) == 0 { out.groups.removeAll { $0.id == def.id } }
        return out
    }

    private static func centre(of points: [Point]) -> Point {
        guard let first = points.first else { return Point(x: 0, y: 0) }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points { minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y) }
        return Point(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
    }

    /// The last of `nodes` in topological order of `wires`, ties broken by their order in `nodes`.
    private static func lastInTopologicalOrder(_ nodes: [Node], wires: [Wire]) -> NodeID {
        var indegree: [NodeID: Int] = [:]
        for n in nodes { indegree[n.id] = 0 }
        for w in wires { indegree[w.to, default: 0] += 1 }
        var remaining = nodes.map(\.id)
        var last = remaining[remaining.count - 1]
        while let i = remaining.firstIndex(where: { indegree[$0] == 0 }) {
            let id = remaining.remove(at: i)
            last = id
            for w in wires where w.from == id { indegree[w.to, default: 0] -= 1 }
        }
        return last
    }
}
