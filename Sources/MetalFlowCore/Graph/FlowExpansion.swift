import Foundation

/// A flow with every group call inlined, and the plan for running it. This is the only thing a run, the launch
/// fields, `mflow` and the MCP server work from: `Flow.prepared()` is the one place a flow is expanded and validated.
public struct PreparedFlow: Hashable, Sendable {
    /// The expanded flow: no group calls, no group definitions. A run stores this.
    public let flow: Flow
    /// Its execution plan; every ID in it is an ID of `flow`.
    public let plan: FlowPlan

    /// The launch fields of the flow, in plan order, with the launch rules checked.
    public func launchFields(location: FlowLocation) throws(LaunchError) -> [LaunchField] {
        try flow.launchFields(plan: plan, location: location)
    }
}

extension Node {
    fileprivate var isGroupCall: Bool { if case .group = kind { true } else { false } }
}

extension Flow {
    /// Expands the flow and validates the result. Every caller that validates, plans, computes launch fields or
    /// launches a flow goes through here (directly, or through `validate()`/`launchFields(location:)`, which call it).
    /// Strict about a person's IDs: a node ID with a `.` is `invalidNodeID`, as it always was.
    public func prepared() throws(FlowError) -> PreparedFlow {
        try preparedExpansion(of: try expanded())
    }

    /// The plan of a flow a run stored, which is already an expansion: no group calls, and IDs such as `call.inner`.
    /// This is the way in for everything that re-validates `run.flow` (the engine, retry, follow-up, the run views).
    /// It accepts the dotted IDs of an expansion, so it is not for a flow a person wrote; `prepared()` is.
    public func executionPlan() throws(FlowError) -> FlowPlan {
        try preparedExpansion(of: try expansion()).plan
    }

    private func preparedExpansion(of flow: Flow) throws(FlowError) -> PreparedFlow {
        let plan = try flow.validateExpanded()
        try flow.checkGroupGates(plan)
        return PreparedFlow(flow: flow, plan: plan)
    }

    /// The flow with every group call replaced by a copy of the group's body, like a macro. A call `c` of group `g`
    /// becomes `g`'s nodes with IDs `c.<inner>` and titles "<call title> › <inner title>"; `g`'s wires are re-pointed
    /// to them; a wire into `c` becomes one wire per target of the parameter it feeds (a value in `c.inputs` becomes
    /// an `inputs` entry on each target); a wire out of `c` leaves `c.<returns>`. Nested calls expand to `c.d.x`.
    /// The result has no groups, and expanding it again changes nothing, as for any flow with no groups.
    /// Throws for a malformed group (see `FlowError`'s group cases) and for a call that is missing a parameter value.
    public func expanded() throws(FlowError) -> Flow {
        for n in nodes where !n.id.isValidIdentifier { throw .invalidNodeID(n.id) }
        return try expansion()
    }

    /// `expanded()` without the check of the nodes' own IDs, for a flow that already is an expansion.
    private func expansion() throws(FlowError) -> Flow {
        if groups.isEmpty && !nodes.contains(where: \.isGroupCall) { return self }
        try validateGroups()
        var out = self
        while let call = out.nodes.first(where: \.isGroupCall) {
            let prefix = call.id.rawValue + String(NodeID.expansionSeparator)
            out = try out.inlining(call: call.id, nodeID: { NodeID(rawValue: prefix + $0.rawValue) },
                                   title: { call.title + " › " + $0.title }, position: { _ in call.position })
        }
        out.groups = []
        return out
    }

    /// Checks every group definition.
    private func validateGroups() throws(FlowError) {
        var groupIDs = Set<GroupID>()
        for g in groups {
            if !NodeID(rawValue: g.id.rawValue).isValidIdentifier { throw .invalidGroupID(g.id) }
            if !groupIDs.insert(g.id).inserted { throw .duplicateGroup(g.id) }
            if g.nodes.isEmpty { throw .emptyGroup(g.id) }
            var ids = Set<NodeID>()
            for n in g.nodes {
                if !n.id.isValidIdentifier { throw .invalidNodeID(n.id) }
                if !ids.insert(n.id).inserted { throw .duplicateNode(n.id) }
                if !n.canBeGrouped { throw .forbiddenInGroup(g.id, n.id) }
            }
            for w in g.wires where !ids.contains(w.from) || !ids.contains(w.to) { throw .danglingWire(w) }
            if !ids.contains(g.returns) { throw .groupReturnNotInBody(g.id) }
            var names = Set<String>()
            for p in g.parameters {
                if !names.insert(p.name).inserted { throw .duplicateGroupParameter(g.id, p.name) }
                if p.targets.isEmpty { throw .groupParameterWithoutTargets(g.id, p.name) }
                if p.targets.contains(where: { !ids.contains($0.node) }) { throw .groupTargetNotInBody(g.id, p.name) }
            }
        }
        for g in groups {
            for n in g.nodes {
                if case .group(let c) = n.kind, !groupIDs.contains(c.group) { throw .unknownGroup(n.id, c.group) }
            }
        }
        for n in nodes {
            if case .group(let c) = n.kind, !groupIDs.contains(c.group) { throw .unknownGroup(n.id, c.group) }
        }
        // A group that reaches itself through calls would expand forever.
        enum Mark { case visiting, done }
        var marks: [GroupID: Mark] = [:]
        var path: [GroupID] = []
        func visit(_ id: GroupID) throws(FlowError) {
            if marks[id] == .done { return }
            if marks[id] == .visiting {
                let start = path.firstIndex(of: id) ?? 0
                throw .groupRecursion(Array(path[start...]) + [id])
            }
            marks[id] = .visiting
            path.append(id)
            for n in group(id)?.nodes ?? [] {
                if case .group(let c) = n.kind { try visit(c.group) }
            }
            path.removeLast()
            marks[id] = .done
        }
        for g in groups { try visit(g.id) }
    }

    /// The start of the `input` name on a wire that only orders execution (a body leaf into whatever follows its call).
    /// It begins with `~`, which no placeholder can (`[A-Za-z_]...`), and ends with the leaf's ID, so it can never
    /// be a real input and never repeats on one target.
    static let leafOrderingPrefix = "~after:"

    /// Replaces one call node with a copy of its group's body, one level deep (calls inside the body stay calls).
    /// `nodeID` names each body node in the result, `title` and `position` set its title and position. Nodes and
    /// wires keep their order; the body takes the call's place in `nodes`. `requireParameters` false lets a call with
    /// a parameter that has no value through (ungrouping a half-wired call). `orderLeaves` false leaves out the
    /// ordering edges that make whatever follows the call wait for every body node (see `leafOrderingPrefix`).
    func inlining(call callID: NodeID, nodeID: (NodeID) -> NodeID, title: (Node) -> String,
                  position: (Node) -> Point, requireParameters: Bool = true, orderLeaves: Bool = true) throws(FlowError) -> Flow {
        guard let call = node(callID), case .group(let config) = call.kind, let index = nodes.firstIndex(where: { $0.id == callID })
        else { return self }
        guard let def = group(config.group) else { throw .unknownGroup(callID, config.group) }

        var wired = Set<String>()
        for w in wires where w.to == callID {
            if !wired.insert(w.input).inserted { throw .duplicateInput(callID, w.input) }
        }
        for p in def.parameters {
            let isBound = call.inputs[p.name] != nil
            if wired.contains(p.name) && isBound { throw .inputBoundTwice(callID, p.name) }
            if requireParameters && !wired.contains(p.name) && !isBound { throw .unboundInput(callID, p.name) }
        }

        var body: [Node] = def.nodes.map { n in
            var copy = n
            copy.id = nodeID(n.id)
            copy.title = title(n)
            copy.position = position(n)
            switch n.kind {
            case .prompt(var c):
                if let source = c.continuesSessionOf { c.continuesSessionOf = nodeID(source); copy.kind = .prompt(c) }
            default: break
            }
            return copy
        }
        for p in def.parameters {
            guard let binding = call.inputs[p.name] else { continue }
            for t in p.targets {
                guard let i = body.firstIndex(where: { $0.id == nodeID(t.node) }) else { continue }
                if body[i].inputs[t.input] != nil { throw .inputBoundTwice(body[i].id, t.input) }
                body[i].inputs[t.input] = binding
            }
        }

        let hasInbound = Set(def.wires.map(\.to))
        let roots = def.nodes.map(\.id).filter { !hasInbound.contains($0) }
        let returned = nodeID(def.returns)
        let hasOutbound = Set(def.wires.map(\.from))
        let leaves = orderLeaves ? def.nodes.map(\.id).filter { !hasOutbound.contains($0) && $0 != def.returns } : []
        var out = self
        out.nodes.replaceSubrange(index...index, with: body)
        out.wires = []
        for w in wires {
            let from = w.from == callID ? returned : w.from
            guard w.to == callID else {
                out.wires.append(Wire(from: from, to: w.to, input: w.input))
                // A call finishes as a whole: what follows it also waits for every body step that nothing else waits for.
                if w.from == callID {
                    for leaf in leaves {
                        let order = Wire(from: nodeID(leaf), to: w.to, input: Self.leafOrderingPrefix + nodeID(leaf).rawValue)
                        if !out.wires.contains(order) { out.wires.append(order) }
                    }
                }
                continue
            }
            if let p = def.parameters.first(where: { $0.name == w.input }) {
                for t in p.targets { out.wires.append(Wire(from: from, to: nodeID(t.node), input: t.input)) }
            } else {
                // Not a parameter: the wire only orders execution, so the whole body waits for it.
                for r in roots { out.wires.append(Wire(from: from, to: nodeID(r), input: w.input)) }
            }
        }
        for w in def.wires { out.wires.append(Wire(from: nodeID(w.from), to: nodeID(w.to), input: w.input)) }
        return out
    }

    /// A gate that is part of a group may only send back an agent from the same group (the one that wrote what it
    /// checks), because the fix reruns everything between the two. `plan` is the plan of this expanded flow.
    fileprivate func checkGroupGates(_ plan: FlowPlan) throws(FlowError) {
        let separator = NodeID.expansionSeparator
        for id in plan.order {
            guard case .gate(let config)? = node(id)?.kind, config.fixAttempts > 0,
                  let cut = id.rawValue.lastIndex(of: separator) else { continue }
            let prefix = String(id.rawValue[...cut])
            let inLane = plan.laneScoped.contains(id)
            var seen: Set<NodeID> = [id]
            var queue = [id]
            var head = 0
            search: while head < queue.count {
                let current = queue[head]
                head += 1
                for wire in inputs(of: current) where plan.laneScoped.contains(wire.from) == inLane && seen.insert(wire.from).inserted {
                    if case .prompt? = node(wire.from)?.kind {
                        if !wire.from.rawValue.hasPrefix(prefix) { throw .gateFixesOutsideGroup(id) }
                        break search
                    }
                    queue.append(wire.from)
                }
            }
        }
    }
}
