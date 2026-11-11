import Foundation

/// Reasons a flow is not runnable.
public enum FlowError: Error, Equatable, Sendable {
    /// A node ID is empty or has characters outside `[A-Za-z0-9_-]`.
    case invalidNodeID(NodeID)
    /// The flow contains a cycle through these nodes.
    case cycle([NodeID])
    /// A wire references a node that does not exist.
    case danglingWire(Wire)
    /// Two nodes share this ID.
    case duplicateNode(NodeID)
    /// Two wires feed the same placeholder of one node.
    case duplicateInput(NodeID, String)
    /// A fan-out node sits downstream of another fan-out.
    case nestedFanOut(NodeID)
    /// The flow has more than one fan-out node; this is the second.
    case multipleFanOuts(NodeID)
    /// A judge node has no fan-out upstream of it.
    case judgeWithoutFanOut(NodeID)
    /// A placeholder has no wire and no binding.
    case unboundInput(NodeID, String)
    /// A placeholder has both a wire and a binding.
    case inputBoundTwice(NodeID, String)
    /// An Open PR node has no You pick node upstream of it.
    case openPRWithoutPick(NodeID)
    /// The flow has more than one Open PR node; this is the second.
    case multipleOpenPRs(NodeID)
    /// A Review node is not between a step with several candidates and the judge.
    case reviewOutsideCandidates(NodeID)
    /// The flow has more than one Review node; this is the second.
    case multipleReviews(NodeID)
    /// A gate is not upstream of the Review, or an agent step sits between a gate and the Review.
    case reviewBeforeGate(NodeID)
    /// An agent step (a prompt) comes after the Review, so it would change code that was already approved.
    case agentAfterReview(NodeID)
    /// A step continues the session of something that is not a Prompt upstream of it, or a Review continues one.
    case badSessionSource(NodeID)
    /// A step and the step it continues run in different worktrees (one in the candidates, one not).
    case sessionScopeMismatch(NodeID)
    /// A second step continues a session that another step already continues; this is the second.
    case sessionContinuedTwice(NodeID)
    /// An MCP Tool node's arguments are not a JSON object.
    case badMCPArguments(NodeID)
    /// A group call node names a group the flow does not define.
    case unknownGroup(NodeID, GroupID)
    /// A group calls itself, directly or through other groups; these are the groups on the loop.
    case groupRecursion([GroupID])
    /// A group parameter has no place in the body to send its value to.
    case groupParameterWithoutTargets(GroupID, String)
    /// A group parameter's target is not an input of a node in the body.
    case groupTargetNotInBody(GroupID, String)
    /// Two parameters of a group have the same name.
    case duplicateGroupParameter(GroupID, String)
    /// The node a group returns is not in its body.
    case groupReturnNotInBody(GroupID)
    /// A group body holds a kind of node that cannot be grouped.
    case forbiddenInGroup(GroupID, NodeID)
    /// A group has no nodes.
    case emptyGroup(GroupID)
    /// Two groups share this ID.
    case duplicateGroup(GroupID)
    /// A group ID is empty or has characters outside `[A-Za-z0-9_-]`.
    case invalidGroupID(GroupID)
    /// A gate inside a group (this is its expanded ID) would send back an agent that is not in the same group.
    case gateFixesOutsideGroup(NodeID)
}

extension FlowError: LocalizedError {
    /// A readable message.
    public var errorDescription: String? {
        switch self {
        case .invalidNodeID(let id): return "invalid node id '\(id.rawValue)' (use letters, digits, _ and -)"
        case .cycle(let ids): return "the flow has a cycle through \(ids.map(\.rawValue).joined(separator: ", "))"
        case .danglingWire(let w): return "wire \(w.from.rawValue) -> \(w.to.rawValue) references a missing node"
        case .duplicateNode(let id): return "two nodes share the id '\(id.rawValue)'"
        case .duplicateInput(let id, let name): return "node '\(id.rawValue)' has two wires feeding {\(name)}"
        case .nestedFanOut(let id): return "fan-out node '\(id.rawValue)' sits downstream of another fan-out"
        case .multipleFanOuts(let id): return "the flow has more than one fan-out node ('\(id.rawValue)')"
        case .judgeWithoutFanOut(let id): return "judge '\(id.rawValue)' has no fan-out upstream"
        case .unboundInput(let id, let name): return FlowError.unboundMessage(title: id.rawValue, name: name)
        case .inputBoundTwice(let id, let name): return "node '\(id.rawValue)' has both a wire and a value for {\(name)}"
        case .openPRWithoutPick: return "Open PR needs a You pick before it."
        case .multipleOpenPRs: return "A flow can have only one Open PR node."
        case .reviewOutsideCandidates: return "A Review has to sit after a step with several candidates and before the judge."
        case .multipleReviews: return "A flow can have only one Review."
        case .reviewBeforeGate: return "A Review has to come after every gate, with no agent step between them."
        case .agentAfterReview: return "No agent step can come after a Review."
        case .badSessionSource(let id): return FlowError.badSourceMessage(title: id.rawValue)
        case .sessionScopeMismatch(let id): return FlowError.scopeMessage(title: id.rawValue)
        case .sessionContinuedTwice: return "Only one step can continue a given session."
        case .badMCPArguments(let id): return "MCP Tool '\(id.rawValue)': the arguments must be a JSON object"
        case .unknownGroup(let id, let group): return "node '\(id.rawValue)' calls the group '\(group.rawValue)', which the flow does not define"
        case .groupRecursion(let ids): return "groups call themselves in a loop: \(ids.map(\.rawValue).joined(separator: ", "))"
        case .groupParameterWithoutTargets(let g, let p): return "parameter '\(p)' of group '\(g.rawValue)' has nowhere to go"
        case .groupTargetNotInBody(let g, let p): return "parameter '\(p)' of group '\(g.rawValue)' points at a node that is not in the group"
        case .duplicateGroupParameter(let g, let p): return "group '\(g.rawValue)' has two parameters called '\(p)'"
        case .groupReturnNotInBody(let g): return "the node group '\(g.rawValue)' returns is not in the group"
        case .forbiddenInGroup(let g, let id): return "node '\(id.rawValue)' cannot be in group '\(g.rawValue)'"
        case .emptyGroup(let g): return "group '\(g.rawValue)' has no nodes"
        case .duplicateGroup(let g): return "two groups share the id '\(g.rawValue)'"
        case .invalidGroupID(let g): return "invalid group id '\(g.rawValue)' (use letters, digits, _ and -)"
        case .gateFixesOutsideGroup(let id): return "gate '\(id.rawValue)' is in a group but would send back an agent outside it"
        }
    }
}

extension FlowError {
    fileprivate static func badSourceMessage(title: String) -> String {
        "\(title) can only continue the session of a Prompt that runs before it."
    }
    fileprivate static func scopeMessage(title: String) -> String {
        "\(title) and the step it continues have to run in the same worktree: both candidates, or neither."
    }
    fileprivate static func unboundMessage(title: String, name: String) -> String {
        "\(title): input {\(name)} has no value — wire it, give it a value, or expose it"
    }
}

extension Flow {
    /// What to call a node in a message: its title, or for an expanded ID (`call.inner`) the title the expansion gave it,
    /// "Group title › Inner title". The ID itself when nothing has that ID.
    func displayTitle(_ id: NodeID) -> String {
        if let n = node(id) { return n.title }
        if id.rawValue.contains("."), let n = (try? expanded())?.node(id) { return n.title }
        return id.rawValue
    }

    /// The name of a group in a message.
    func groupName(_ id: GroupID) -> String { group(id)?.name ?? id.rawValue }

    /// A readable message for `error`, naming nodes by title where the error carries a node. An error from the
    /// expanded flow names an expanded node as "Group title › Inner title".
    public func message(for error: FlowError) -> String {
        switch error {
        case .unboundInput(let id, let name):
            return FlowError.unboundMessage(title: displayTitle(id), name: name)
        case .inputBoundTwice(let id, let name):
            return "\(displayTitle(id)): input {\(name)} is both wired and set — choose one"
        case .duplicateInput(let id, let name):
            return "\(displayTitle(id)): two wires feed {\(name)}"
        case .cycle(let ids):
            return "The flow has a cycle through \(ids.map(displayTitle).joined(separator: ", "))"
        case .badSessionSource(let id):
            return FlowError.badSourceMessage(title: displayTitle(id))
        case .sessionScopeMismatch(let id):
            return FlowError.scopeMessage(title: displayTitle(id))
        case .badMCPArguments(let id):
            return "\(displayTitle(id)): the arguments must be a JSON object, such as {\"name\": \"value\"}"
        case .unknownGroup(let id, _):
            return "\(displayTitle(id)) calls a group that no longer exists."
        case .groupRecursion(let ids):
            return "A group cannot call itself, even through another group: \(ids.map(groupName).joined(separator: " › "))."
        case .groupParameterWithoutTargets(let g, let p):
            return "\(groupName(g)): the parameter \(p) is not connected to anything inside the group."
        case .groupTargetNotInBody(let g, let p):
            return "\(groupName(g)): the parameter \(p) points at a node that is not in the group."
        case .duplicateGroupParameter(let g, let p):
            return "\(groupName(g)) has two parameters called \(p)."
        case .groupReturnNotInBody(let g):
            return "\(groupName(g)): the node it returns is not in the group."
        case .forbiddenInGroup(let g, let id):
            let title = group(g)?.nodes.first { $0.id == id }?.title ?? id.rawValue
            return "\(title) cannot be in \(groupName(g)): a group holds only Prompt (without candidates), Shell, Gate and MCP Tool steps, and other groups."
        case .emptyGroup(let g):
            return "\(groupName(g)) has no nodes."
        case .duplicateGroup(let g):
            return "Two groups share the id \(g.rawValue)."
        case .invalidGroupID(let g):
            return "Invalid group id '\(g.rawValue)' (use letters, digits, _ and -)."
        case .gateFixesOutsideGroup(let id):
            return "\(displayTitle(id)): a gate inside a group can only send back an agent from the same group."
        default:
            return error.errorDescription ?? "\(error)"
        }
    }
}

/// The result of validating a flow: execution order and fan-out structure.
public struct FlowPlan: Hashable, Sendable {
    /// Topological order, ties broken by node order in the flow.
    public let order: [NodeID]
    /// The single fan-out node, if any.
    public let fanOut: NodeID?
    /// The fan-out node and its descendants, excluding judge/pick nodes and anything downstream of one.
    public let laneScoped: Set<NodeID>
}

extension Node {
    /// The step whose session this Prompt or Judge continues, if any.
    fileprivate var continuesSessionOf: NodeID? {
        switch kind {
        case .prompt(let c), .judge(let c): return c.continuesSessionOf
        default: return nil
        }
    }
    fileprivate var isFanOut: Bool {
        if case .prompt(let c) = kind { return c.candidates.count > 1 }
        return false
    }
    fileprivate var isJudgeOrPick: Bool {
        switch kind {
        case .judge, .pick, .openPR: return true
        default: return false
        }
    }
}

extension Flow {
    /// Checks the flow and returns its execution plan.
    ///
    /// This is `prepared().plan`: groups are expanded first, so the plan names expanded nodes (`call.inner`) and
    /// nothing validates a flow that a run would not see. Use `prepared()` to get the flow the plan belongs to.
    public func validate() throws(FlowError) -> FlowPlan { try prepared().plan }

    /// Checks a flow that has no group calls (an expansion, or a flow with no groups) and returns its plan. Not for
    /// callers: `validate()` and `prepared()` are the way in, so a group can never be forgotten.
    func validateExpanded() throws(FlowError) -> FlowPlan {
        for n in nodes where !n.id.isValidExpandedIdentifier { throw .invalidNodeID(n.id) }
        var seen = Set<NodeID>()
        for n in nodes where !seen.insert(n.id).inserted { throw .duplicateNode(n.id) }
        for w in wires where !seen.contains(w.from) || !seen.contains(w.to) { throw .danglingWire(w) }
        var inputs = Set<String>()
        for w in wires where !inputs.insert("\(w.to.rawValue)\u{0}\(w.input)").inserted {
            throw .duplicateInput(w.to, w.input)
        }

        let order = try topologicalOrder()

        var children: [NodeID: [NodeID]] = [:]
        for w in wires { children[w.from, default: []].append(w.to) }
        func descendants(of id: NodeID) -> Set<NodeID> {
            var out = Set<NodeID>(), stack = children[id] ?? []
            while let n = stack.popLast() { if out.insert(n).inserted { stack += children[n] ?? [] } }
            return out
        }

        let fanOuts = order.filter { node($0)?.isFanOut == true }
        for f in fanOuts {
            let desc = descendants(of: f)
            if let nested = fanOuts.first(where: { desc.contains($0) }) { throw .nestedFanOut(nested) }
        }
        if fanOuts.count > 1 { throw .multipleFanOuts(fanOuts[1]) }
        let fanOut = fanOuts.first

        let downstreamOfFan = fanOut.map { descendants(of: $0) } ?? []
        for id in order {
            if let n = node(id), case .judge = n.kind, !downstreamOfFan.contains(id) {
                throw .judgeWithoutFanOut(id)
            }
        }

        // An Open PR publishes a candidate, so it needs the user's pick before it, however many wires away.
        let openPRs = order.filter { if case .openPR? = node($0)?.kind { true } else { false } }
        if openPRs.count > 1 { throw .multipleOpenPRs(openPRs[1]) }
        var parents: [NodeID: [NodeID]] = [:]
        for w in wires { parents[w.to, default: []].append(w.from) }
        for open in openPRs {
            var upstream = Set<NodeID>(), stack = parents[open] ?? []
            while let n = stack.popLast() { if upstream.insert(n).inserted { stack += parents[n] ?? [] } }
            if !upstream.contains(where: { node($0)?.kind == .pick }) { throw .openPRWithoutPick(open) }
        }

        for id in order {
            guard let n = node(id) else { continue }
            if case .mcpTool(let config) = n.kind, (try? MCPArguments.parse(config.arguments)) == nil { throw .badMCPArguments(id) }
            let wired = Set(self.inputs(of: id).map(\.input))
            for name in inputNames(of: id) {
                let bound = n.inputs[name] != nil
                if wired.contains(name) && bound { throw .inputBoundTwice(id, name) }
                if !wired.contains(name) && !bound { throw .unboundInput(id, name) }
            }
        }

        var scoped = Set<NodeID>()
        if let f = fanOut {
            var excluded = Set<NodeID>()
            for n in nodes where n.isJudgeOrPick {
                excluded.insert(n.id)
                excluded.formUnion(descendants(of: n.id))
            }
            scoped = Set([f]).union(descendants(of: f)).subtracting(excluded)
        }
        for id in order {
            if case .review? = node(id)?.kind, !scoped.contains(id) { throw .reviewOutsideCandidates(id) }
        }
        let reviews = order.filter { if case .review? = node($0)?.kind { true } else { false } }
        if reviews.count > 1 { throw .multipleReviews(reviews[1]) }
        // A fix sends the writing agent back and reruns what lies between, so every gate has to be on that path
        // and no other agent may sit on it, or the fix could skip a gate.
        if let review = reviews.first {
            var upstream = Set<NodeID>(), stack = parents[review] ?? []
            while let n = stack.popLast() { if upstream.insert(n).inserted { stack += parents[n] ?? [] } }
            let gates = order.filter { scoped.contains($0) && { if case .gate? = node($0)?.kind { true } else { false } }($0) }
            if gates.contains(where: { !upstream.contains($0) }) { throw .reviewBeforeGate(review) }
            // A fix goes to the first agent found upstream, so every agent that feeds the review has to feed every
            // gate too, or the gate would never rerun on what that agent changes.
            if !gates.isEmpty {
                let isPrompt: (NodeID) -> Bool = { if case .prompt? = self.node($0)?.kind { true } else { false } }
                for agent in upstream where scoped.contains(agent) && isPrompt(agent) {
                    let feeding = descendants(of: agent)
                    if gates.contains(where: { !feeding.contains($0) }) { throw .reviewBeforeGate(review) }
                }
            }
            for gate in gates {
                let between = descendants(of: gate).intersection(upstream)
                if between.contains(where: { if case .prompt? = node($0)?.kind { true } else { false } }) {
                    throw .reviewBeforeGate(review)
                }
            }
        }
        if let review = reviews.first {
            // Whatever an agent does after the Review changes code the Review already approved.
            if let agent = order.first(where: { id in
                descendants(of: review).contains(id) && { if case .prompt? = node(id)?.kind { true } else { false } }()
            }) { throw .agentAfterReview(agent) }
        }
        var continued = Set<NodeID>()
        for id in order {
            guard let n = node(id) else { continue }
            if case .review(let review) = n.kind, review.agent.continuesSessionOf != nil { throw .badSessionSource(id) }
            guard let source = n.continuesSessionOf else { continue }
            if let problem = sessionSourceProblem(source, for: id, scoped: scoped, upstream: upstream(of: id)) { throw problem }
            if !continued.insert(source).inserted { throw .sessionContinuedTwice(id) }
        }
        return FlowPlan(order: order, fanOut: fanOut, laneScoped: scoped)
    }

    /// The Prompts whose session `id` could continue: upstream of it by wires, in the same worktree scope, and not
    /// continued by any other step (the one `id` continues now stays listed). In plan order; empty for anything but
    /// a Prompt or Judge. For a flow that does not validate every step counts as outside the candidates.
    public func sessionSources(for id: NodeID) -> [NodeID] {
        guard let n = node(id) else { return [] }
        switch n.kind {
        case .prompt, .judge: break
        default: return []
        }
        let plan = try? validate()
        let scoped = plan?.laneScoped ?? []
        let order = plan?.order ?? nodes.map(\.id)
        let upstream = upstream(of: id)
        return order.filter { source in
            sessionSourceProblem(source, for: id, scoped: scoped, upstream: upstream) == nil
                && !nodes.contains { $0.id != id && $0.continuesSessionOf == source }
        }
    }

    /// The one rule for an eligible session source, shared by `validate` and `sessionSources`: a Prompt strictly
    /// upstream of `id` (`upstream` is every node that feeds it) that runs in the same worktree scope (`scoped` is the
    /// set of nodes that run once per candidate).
    private func sessionSourceProblem(_ source: NodeID, for id: NodeID, scoped: Set<NodeID>, upstream: Set<NodeID>) -> FlowError? {
        guard case .prompt? = node(source)?.kind else { return .badSessionSource(id) }
        guard upstream.contains(source) else { return .badSessionSource(id) }
        return scoped.contains(source) == scoped.contains(id) ? nil : .sessionScopeMismatch(id)
    }

    /// Every node that feeds `id`, directly or through others.
    private func upstream(of id: NodeID) -> Set<NodeID> {
        var parents: [NodeID: [NodeID]] = [:]
        for w in wires { parents[w.to, default: []].append(w.from) }
        var result = Set<NodeID>(), stack = parents[id] ?? []
        while let n = stack.popLast() { if result.insert(n).inserted { stack += parents[n] ?? [] } }
        return result
    }

    private func topologicalOrder() throws(FlowError) -> [NodeID] {
        var indegree: [NodeID: Int] = [:]
        for n in nodes { indegree[n.id] = 0 }
        for w in wires { indegree[w.to, default: 0] += 1 }
        var remaining = nodes.map(\.id)
        var order: [NodeID] = []
        while let idx = remaining.firstIndex(where: { indegree[$0] == 0 }) {
            let id = remaining.remove(at: idx)
            order.append(id)
            for w in wires where w.from == id { indegree[w.to, default: 0] -= 1 }
        }
        if !remaining.isEmpty {
            // Trim nodes that merely hang off a cycle so the report names the cycle itself.
            var cyc = Set(remaining)
            var changed = true
            while changed {
                changed = false
                for id in cyc where !wires.contains(where: { $0.from == id && cyc.contains($0.to) }) {
                    cyc.remove(id); changed = true
                }
            }
            throw .cycle(remaining.filter { cyc.contains($0) })
        }
        return order
    }
}

extension NodeID {
    /// The character that joins a call's ID to the IDs of its group's nodes in an expanded flow: `call.inner`.
    /// It is not an identifier character, so a user's ID can never contain it, and NodeKey, run files and the
    /// command line (`mflow retry call.inner`) take it as it is. Node IDs never reach a path or a git branch name.
    public static let expansionSeparator: Character = "."

    /// True when the ID is one or more identifiers joined by `expansionSeparator`: what an expanded flow's IDs look like.
    public var isValidExpandedIdentifier: Bool {
        !rawValue.isEmpty && rawValue.split(separator: NodeID.expansionSeparator, omittingEmptySubsequences: false)
            .allSatisfy { NodeID(rawValue: String($0)).isValidIdentifier }
    }

    /// True when the ID is non-empty and uses only `[A-Za-z0-9_-]`.
    public var isValidIdentifier: Bool {
        !rawValue.isEmpty && rawValue.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 == 45
        }
    }
}
