import Foundation

extension RunEngine {
    /// Applies the run's unattended policy to every node waiting on a person. Called at the end of a pass, before the
    /// run is saved as needs-you, so the run never shows a wait the policy settles. Returns true when it changed a
    /// node (answered or failed it), so the pass must run once more. Does nothing for a run with no policy or `park`.
    ///
    /// A pick that `auto` makes itself is not done here: it needs the run saved as needs-you and the pass over, as a
    /// user's pick does; `startUnattendedPick` starts it.
    func applyUnattendedPolicy(_ id: RunID) -> Bool {
        guard let run = runs[id], let policy = run.unattended, policy != .park, !suspended.contains(id) else { return false }
        var changed = false
        for (key, item) in run.needsYou {
            switch (item, policy) {
            case (.question(let question), .auto):
                let used = run.nodes[key]?.autoReplies ?? 0
                if used < UnattendedPolicy.maxAutoReplies {
                    updateNode(id, key) {
                        $0.autoReplies += 1
                        $0.appendLog("Unattended: answered automatically")
                    }
                    do {
                        try answer(id, node: key, reply: UnattendedPolicy.autoReply)
                    } catch {
                        finish(id, key, .failed(error.localizedDescription))
                    }
                } else {
                    finish(id, key, .failed("Asked a question while unattended: \(question)"))
                }
                changed = true
            case (.question(let question), .fail):
                finish(id, key, .failed("Asked a question while unattended: \(question)"))
                changed = true
            case (.pickWinner(let recommended, let allFailed), .auto):
                if allFailed {
                    finish(id, key, .failed("No candidate passed its checks; a person must pick"))
                    changed = true
                } else if recommended == nil {
                    finish(id, key, .failed("No recommended candidate; a person must pick"))
                    changed = true
                }
            case (.pickWinner, .fail):
                finish(id, key, .failed("A candidate must be picked while unattended"))
                changed = true
            default:
                break
            }
        }
        return changed
    }

    /// After the pass saved the run as needs-you: an `auto` run waiting on a recommended pick picks it, through the
    /// public `pick`, which waits for this pass to end first.
    func startUnattendedPick(_ id: RunID) {
        guard let run = runs[id], run.awaitsUnattendedAction, unattendedPicks[id] == nil,
              let pickNode = pickNodeKey(run),
              case .needsYou(.pickWinner(let recommended?, _))? = run.nodes[pickNode]?.state else { return }
        unattendedPicks[id] = Task {
            await self.performUnattendedPick(id, pickNode: pickNode, lane: recommended)
            self.unattendedPicks[id] = nil
        }
    }

    private func performUnattendedPick(_ id: RunID, pickNode: NodeKey, lane: LaneID) async {
        await waitForPass(id)
        do {
            let result = try await pick(id, lane: lane)
            switch result {
            case .merged, .handedToPullRequest: return
            default: failUnattendedPick(id, pickNode, "Could not merge the recommended candidate: \(describe(result))")
            }
        } catch {
            failUnattendedPick(id, pickNode, error.localizedDescription)
        }
    }

    private func describe(_ result: MergeResult) -> String {
        switch result {
        case .merged: "merged"
        case .blockedDirty(let url): "the base branch is checked out at \(url.path) with uncommitted changes"
        case .conflict(let files): "conflicts in \(files.joined(separator: ", "))"
        case .handedToPullRequest: "handed to a pull request"
        }
    }

    /// The automatic pick did not happen: fails the pick node and lets a pass settle the run like any other failure.
    private func failUnattendedPick(_ id: RunID, _ pickNode: NodeKey, _ message: String) {
        guard let run = runs[id], run.status == .needsYou,
              case .needsYou(.pickWinner)? = run.nodes[pickNode]?.state else { return }
        try? ensureLock(id)
        mutate(id) { run in
            run.nodes[pickNode]?.state = .failed(message)
            run.nodes[pickNode]?.endedAt = Date()
            run.status = .running
        }
        requestPass(id)
        releaseLockIfIdle(id)
    }
}
