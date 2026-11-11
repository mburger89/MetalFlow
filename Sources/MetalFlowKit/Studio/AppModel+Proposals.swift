import Foundation
import MetalFlowCore

extension AppModel {
    /// Re-reads the proposals (off the main actor). A proposal that vanished while it was open (withdrawn by the model,
    /// or approved or rejected elsewhere) stops being a proposal: the draft stays as an unsaved flow, with a notice.
    public func refreshProposals() async {
        let client = client
        let found = await Task.detached { client.proposals() }.value
        let known = Set(proposals.map(\.slug))
        let arrived = found.filter { !known.contains($0.slug) }
        if found != proposals { proposals = found }
        // Only a proposal that turns up while the app is running is news; the ones already waiting at launch are not.
        if proposalsLoaded, let latest = arrived.first {
            notice = Notice("\(latest.client ?? "An MCP client") proposed the flow \u{201C}\(latest.flowName)\u{201D}. Open it from File > Open Flow to review it.", kind: .info)
        }
        proposalsLoaded = true
        if let shown = draft?.proposal, !found.contains(where: { $0.slug == shown.slug }) {
            draft?.proposal = nil
            notice = Notice("The proposal \u{201C}\(shown.flowName)\u{201D} was withdrawn. You can still save this flow.", kind: .info)
        }
    }

    /// Opens a proposal in the Studio for review; with unsaved edits to anything else it asks first. The proposal that
    /// is already the draft keeps its draft (and any edits).
    public func openProposal(_ proposal: Proposal) {
        isOpenFlowVisible = false
        commitStudioEdit()
        if draft?.proposal?.slug == proposal.slug {
            screen = .studio
            return
        }
        if let draft, draft.isDirty {
            pendingAction = .openProposal(proposal.slug)
            screen = .studio
            return
        }
        loadProposal(proposal)
    }

    func loadProposal(_ proposal: Proposal) {
        do {
            let flow = try client.loadFlow(proposal.file)
            let next = FlowDraft(flow: flow, location: .unsaved)
            next.proposal = proposal
            draft = next
            screen = .studio
        } catch {
            notice = Notice(error.localizedDescription)
        }
    }

    /// Approve: saves the draft (with the person's edits) into the library the way Save does, deletes the proposal, and
    /// shows the saved flow. Refused while the flow has errors. Returns whether it was approved.
    @discardableResult
    public func approveProposal() async -> Bool {
        commitStudioEdit()
        guard let draft, let proposal = draft.proposal else { return false }
        guard draftIsValid else {
            notice = Notice("Fix the flow's errors before approving it.")
            return false
        }
        let flow = draft.fullFlow.droppingOrphanBindings()
        let client = client
        let url: URL
        do {
            url = try await Task.detached { try client.approveProposal(proposal, flow: flow) }.value
        } catch {
            notice = Notice(error.localizedDescription)
            return false
        }
        // The draft can change while the proposal is written out.
        if self.draft === draft {
            let saved = (try? client.loadFlow(url)) ?? flow
            self.draft = FlowDraft(flow: saved, location: .library(file: url))
            if !workingOn.contains(.flow(url)) { workingOn.append(.flow(url)) }
        }
        notice = Notice("Approved \u{201C}\(proposal.flowName)\u{201D}: saved to the library as \(url.lastPathComponent).", kind: .info)
        await refreshCatalog()
        await refreshProposals()
        return true
    }

    /// Reject: deletes the proposal and closes its draft. Returns whether it was rejected.
    @discardableResult
    public func rejectProposal() async -> Bool {
        guard let draft, let proposal = draft.proposal else { return false }
        let client = client
        do {
            try await Task.detached { try client.rejectProposal(proposal) }.value
        } catch {
            notice = Notice(error.localizedDescription)
            return false
        }
        if self.draft === draft {
            self.draft = nil
            ensureDraft()
        }
        notice = Notice("Rejected \u{201C}\(proposal.flowName)\u{201D}.", kind: .info)
        await refreshProposals()
        return true
    }

    /// "Proposed by claude-code: <summary>", the banner's headline.
    public static func proposalHeadline(_ proposal: Proposal) -> String {
        let who = proposal.client.map { $0.isEmpty ? "an MCP client" : $0 } ?? "an MCP client"
        return proposal.summary.isEmpty ? "Proposed by \(who)" : "Proposed by \(who): \(proposal.summary)"
    }

    /// The warning for a flow with nodes that act on the machine or outside it, listing them by title; nil when it has none.
    public static func proposalWarning(for flow: Flow) -> String? {
        let titles = NodeCatalog.riskyNodes(in: flow).map(\.title)
        guard !titles.isEmpty else { return nil }
        return "Read before approving: \(titles.joined(separator: ", ")). These nodes run commands on your machine or act outside it."
    }
}
