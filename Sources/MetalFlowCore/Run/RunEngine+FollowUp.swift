import Foundation

extension Run {
    /// Whether `key` can take a follow-up message: a finished Prompt or Judge step with a session that is not before the candidates split, in a run that is
    /// waiting on the user, failed or completed. A Review is left out: a resumed turn sends only the message, so the
    /// reviewer would get no `VERDICT` instruction.
    public func canFollowUp(_ key: NodeKey) -> Bool {
        switch status {
        case .needsYou, .failed, .completed: break
        default: return false
        }
        guard let kind = flow.node(key.node)?.kind else { return false }
        switch kind {
        case .prompt, .judge: break
        default: return false
        }
        guard let node = nodes[key], node.state == .succeeded, node.sessionID != nil else { return false }
        // A step before the candidates split would reset every lane and restart them on worktrees that already hold
        // the earlier attempt's commits.
        guard let plan = try? flow.executionPlan() else { return false }
        if key.lane == nil {
            var children: [NodeID: [NodeID]] = [:]
            for w in flow.wires { children[w.from, default: []].append(w.to) }
            var seen = Set<NodeID>()
            var stack = [key.node]
            while let n = stack.popLast() {
                for c in children[n] ?? [] where seen.insert(c).inserted { stack.append(c) }
            }
            if !seen.isDisjoint(with: plan.laneScoped) { return false }
        }
        return true
    }
}

extension RunEngine {
    /// Sends `message` to a finished Prompt or Judge step's agent session and re-runs everything downstream of it.
    ///
    /// Throws `emptyFollowUp` when the message is empty after trimming, and `notFollowable` unless `Run.canFollowUp(node)`. The step resumes its own session with the trimmed message as the prompt; its output, and
    /// that of every later step (and the recommendation), is cleared the way `retry` clears them. This never picks
    /// or merges anything: the run stops at the pick again.
    public func followUp(_ id: RunID, node: NodeKey, message: String) throws {
        guard runs[id] != nil else { throw RunEngineError.unknownRun(id) }
        let reply = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { throw RunEngineError.emptyFollowUp }
        try ensureLock(id)
        defer { releaseLockIfIdle(id) }
        guard let run = runs[id], !picking.contains(id), !deciding.contains(id),
              run.canFollowUp(node) else { throw RunEngineError.notFollowable(node) }
        guard let plan = try? run.flow.executionPlan() else { throw RunEngineError.notFollowable(node) }
        if let blocked = followUpBlocker(node, in: run, plan: plan) { throw RunEngineError.followUpBlocked(blocked) }
        try clearSuspension(id)

        mutate(id) { run in
            let recommendation = run.recommendation
            let previousOutput = run.nodes[node]?.output
            let pickWasOffered = pickNodeKey(run).map { key in
                if case .needsYou(.pickWinner)? = run.nodes[key]?.state { true } else { false }
            } ?? false
            resetForRerun(node, plan: plan, in: &run)
            run.nodes[node]?.pendingReply = reply
            run.nodes[node]?.followUpMessage = reply
            run.nodes[node]?.appendLog("↩ follow-up: " + reply.prefix(200))
            if case .judge? = run.flow.node(node.node)?.kind {
                // A question put to the judge does not withdraw its verdict.
                run.recommendation = recommendation
                run.nodes[node]?.followUpBase = FollowUpBase(previousOutput: previousOutput ?? "", message: reply)
            }
            run.followedUp = true
            run.pickToRestore = nil
            // A pick still waiting on the user would stop the pass before it reached a step that does not feed the
            // pick; it asks again once the pass gets there.
            if pickWasOffered, let pickNode = pickNodeKey(run) {
                run.nodes[pickNode]?.state = .waiting
                // If this step fails the pick is offered again, since no candidate changed.
                if node.lane == nil { run.pickToRestore = node }
            }
            run.status = .running
        }
        requestPass(id)
    }

    /// Why a follow-up to the step outside the candidates `node` could not run, or nil. Its pass stops at a question, an
    /// interrupted step or (before the pick is made) a failed step before it, so the message would wait with the step unrun. Nodes the follow-up would reset do not
    /// count, and a candidate's follow-up is never blocked this way: its own lane runs anyway.
    func followUpBlocker(_ node: NodeKey, in run: Run, plan: FlowPlan) -> String? {
        guard node.lane == nil else { return nil }
        var scratch = run
        resetForRerun(node, plan: plan, in: &scratch)
        let target = plan.order.firstIndex(of: node.node) ?? Int.max
        // Once the pick is made the pass goes past failed steps, so they no longer stop it.
        let pickMade = pickNodeKey(scratch).map { scratch.nodes[$0]?.state == .succeeded } ?? false
        for key in scratch.orderedNodeKeys {
            guard let state = scratch.nodes[key]?.state else { continue }
            let title = scratch.flow.node(key.node)?.title ?? key.node.rawValue
            let before = key.lane != nil || (plan.order.firstIndex(of: key.node) ?? Int.max) < target
            guard before else { continue }
            switch state {
            case .needsYou(.question): return "Answer the question on \"\(title)\" first, then send this."
            case .interrupted: return "Resume \"\(title)\" first, then send this."
            // Until the pick is made a failed step ahead of the target stops the pass before it gets there; a failed
            // candidate does not.
            case .failed where key.lane == nil && !pickMade: return "Retry \"\(title)\" first, then send this."
            // After the pick the pass goes past a failed step, but skips the target or a gate that depends on it.
            case .failed where key.lane == nil && pickMade && Self.failedStepStrands(key.node, target: node.node, in: scratch):
                return "Retry \"\(title)\" first, then send this."
            default: continue
            }
        }
        return nil
    }

    /// True when, with the pick made, the pass would skip the follow-up's target or a non-lane gate because `failed`
    /// has failed.
    private static func failedStepStrands(_ failed: NodeID, target: NodeID, in run: Run) -> Bool {
        var parents: [NodeID: [NodeID]] = [:]
        for w in run.flow.wires { parents[w.to, default: []].append(w.from) }
        func dependsOnFailed(_ node: NodeID) -> Bool {
            var seen = Set<NodeID>(), stack = [node]
            while let n = stack.popLast() {
                for p in parents[n] ?? [] where seen.insert(p).inserted { stack.append(p) }
            }
            return seen.contains(failed)
        }
        func isWaiting(_ n: NodeID) -> Bool { run.nodes[NodeKey(node: n)]?.state == .waiting }
        if isWaiting(target), dependsOnFailed(target), skipsAfterPick(run, target) { return true }
        return run.flow.nodes.contains { n in
            guard case .gate = n.kind, isWaiting(n.id), dependsOnFailed(n.id) else { return false }
            return skipsAfterPick(run, n.id)
        }
    }
}
