import Foundation
import os
import MetalFlowCore

/// The MCP backend over the real `RunEngine`. It owns one engine for the life of the server. Runs execute in this
/// process, so they advance only while it lives; `shutdown()` stops them the way Ctrl-C stops a following `mflow`.
actor EngineBackend: MCPBackend {
    private let engine: RunEngine
    private let store: RunStore
    private let runner: any CommandRunner
    /// Runs this server started or continued; stopped on shutdown.
    private var driven: Set<RunID> = []
    /// Operations that must finish before shutdown proceeds (pick, discard, keep_branch).
    private var critical: [UUID: Task<Void, Never>] = [:]
    private var shuttingDown = false
    /// Set when the client closed its input: no one is left to read a long wait, so waits return at once.
    private var inputIsClosed = false
    private var closeWatchers: [UUID: @Sendable () -> Void] = [:]

    init(engine: RunEngine, store: RunStore, runner: any CommandRunner) {
        self.engine = engine
        self.store = store
        self.runner = runner
    }

    // MARK: - Reading

    func listFlows() async throws -> [FlowSummary] {
        FlowCatalog.entries(library: store.flowsDirectory, repos: store.knownRepos()).map { entry in
            var summary = FlowSummary(name: entry.name, location: Self.locationName(entry.location), path: entry.file?.path,
                                      needsRepo: false, inputs: [])
            let flow: Flow
            if let built = entry.builtinFlow { flow = built } else if let file = entry.file {
                do { flow = try FlowFile.load(from: file) } catch {
                    summary.problem = "cannot load: \(error.localizedDescription)"
                    return summary
                }
            } else { return summary }
            do {
                let fields = try flow.launchFields(location: entry.location)
                summary.needsRepo = fields.contains { $0.kind == .repo }
                summary.inputs = fields.map {
                    FlowInputSummary(name: $0.name, label: Self.label($0), required: $0.isRequired)
                }
            } catch let error as LaunchError { summary.problem = flow.message(for: error) } catch { summary.problem = error.localizedDescription }
            return summary
        }
    }

    func listRuns(status: String?) async throws -> [RunSnapshot] {
        _ = await engine.discover()
        var runs: [Run] = []
        for id in store.ids() { if let run = await engine.run(id) { runs.append(run) } }
        runs.sort { $0.createdAt > $1.createdAt }
        var out: [RunSnapshot] = []
        for run in runs {
            let snapshot = RunSnapshot(run, runningElsewhere: await engine.isRunningElsewhere(run.id))
            if status == nil || snapshot.status == status { out.append(snapshot) }
        }
        return out
    }

    func getRun(_ runID: String) async throws -> RunSnapshot {
        let (id, _) = try await fetch(runID)
        return try await requiredSnapshot(id)
    }

    func diff(_ runID: String, lane: String) async throws -> String {
        let (id, run) = try await fetch(runID)
        guard run.lanes.contains(where: { $0.id == lane }) else { throw RunEngineError.unknownLane(lane) }
        return await engine.laneDiff(id, lane: lane)
    }

    func nodeOutput(_ runID: String, node: String) async throws -> String {
        let (_, run) = try await fetch(runID)
        let key = try nodeKey(node)
        guard let nodeRun = run.nodes[key] else {
            throw CommandFailure(message: "run \(runID) has no node '\(node)'; its nodes are \(run.nodes.keys.map(\.description).sorted().joined(separator: ", "))")
        }
        return nodeRun.output ?? ""
    }

    // MARK: - Flow authoring

    func flowFile(_ flowArgument: String) async throws -> (name: String, json: String) {
        let (flow, _) = try selectFlow(flowArgument: flowArgument, cwdRepo: nil, library: store.flowsDirectory, repos: store.knownRepos())
        return (flow.name, String(decoding: try FlowFile.encoded(flow), as: UTF8.self))
    }

    func propose(_ flow: Flow, summary: String, client: String?) async throws -> ProposalSummary {
        try requireRunning()
        return Self.summary(try store.proposals.propose(flow, summary: summary, client: client), flow: flow)
    }

    func listProposals() async throws -> [ProposalSummary] {
        store.proposals.list().map { Self.summary($0, flow: try? FlowFile.load(from: $0.file)) }
    }

    func withdrawProposal(_ name: String) async throws -> String {
        guard let proposal = store.proposals.find(name) else { throw CommandFailure(message: "no proposal named '\(name)'") }
        try store.proposals.remove(proposal)
        return "withdrew the proposal '\(proposal.flowName)'"
    }

    private static func summary(_ p: Proposal, flow: Flow?) -> ProposalSummary {
        ProposalSummary(
            name: p.flowName, slug: p.slug, summary: p.summary, client: p.client,
            proposedAt: ISO8601DateFormatter().string(from: p.proposedAt), path: p.file.path,
            riskyNodes: flow.map { NodeCatalog.riskyNodes(in: $0).map(\.title) } ?? [])
    }

    // MARK: - Starting work

    func launch(flow flowArgument: String, repo: String?, inputs: [String: String]) async throws -> ActionResult {
        try requireRunning()
        let repoURL: URL? = if let repo { try await resolveRepo(repo, runner: runner) } else { nil }
        let (flow, location) = try selectFlow(
            flowArgument: flowArgument, cwdRepo: nil, library: store.flowsDirectory, repos: store.knownRepos())
        var args = Arguments()
        args.repo = repoURL?.path
        args.sets = inputs.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        let values = try launchValues(flow: flow, location: location, args: args, cwdRepo: repoURL, cwdError: nil)
        let id: RunID
        do { id = try await engine.launch(flow: flow, location: location, values: values) } catch let e as RunEngineError {
            if case .launch(let le) = e { throw CommandFailure(message: flow.message(for: le)) }
            throw CommandFailure(message: e.localizedDescription)
        }
        driven.insert(id)
        return ActionResult(message: "started run \(id.rawValue)", run: await snapshot(id))
    }

    func answer(_ runID: String, node: String, reply: String, allowTools: [String]) async throws -> ActionResult {
        try requireRunning()
        let (id, _) = try await fetch(runID)
        try await engine.answer(id, node: try nodeKey(node), reply: reply, allowTools: allowTools)
        driven.insert(id)
        return ActionResult(message: "answered \(node); the run continues", run: await snapshot(id))
    }

    func followUp(_ runID: String, node: String, message: String) async throws -> ActionResult {
        try requireRunning()
        let (id, _) = try await fetch(runID)
        try await engine.followUp(id, node: try nodeKey(node), message: message)
        driven.insert(id)
        return ActionResult(message: "sent the follow-up to \(node); the run continues", run: await snapshot(id))
    }

    func resume(_ runID: String) async throws -> ActionResult {
        try requireRunning()
        let (id, _) = try await fetch(runID)
        try await engine.resumeInterrupted(id)
        driven.insert(id)
        return ActionResult(message: "resumed; the run continues", run: await snapshot(id))
    }

    func retry(_ runID: String, node: String) async throws -> ActionResult {
        try requireRunning()
        let (id, _) = try await fetch(runID)
        try await engine.retry(id, node: try nodeKey(node))
        driven.insert(id)
        return ActionResult(message: "retrying \(node); the run continues", run: await snapshot(id))
    }

    // MARK: - Deciding

    func pick(_ runID: String, lane: String) async throws -> ActionResult {
        try requireRunning()
        let (id, _) = try await fetch(runID)
        let engine = engine
        let result = try await mustFinish { [self] in
            let result = try await engine.pick(id, lane: lane)
            if case .handedToPullRequest = result { await self.markDriven(id) }
            return result
        }
        let run = await snapshot(id)
        switch result {
        case .handedToPullRequest:
            return ActionResult(
                message: "picked \(lane); opening a pull request in the background. Call wait_for_run, then read pull_request_url.",
                run: run)
        case .merged:
            return ActionResult(message: mergeResultText(result), run: run)
        case .blockedDirty, .conflict:
            return ActionResult(message: mergeResultText(result), run: run, isError: true)
        }
    }

    func keepBranch(_ runID: String, lane: String, name: String) async throws -> ActionResult {
        try requireRunning()
        let (id, _) = try await fetch(runID)
        let engine = engine
        try await mustFinish { try await engine.branchFromHere(id, lane: lane, name: name) }
        return ActionResult(message: "kept branch \(name)", run: await snapshot(id))
    }

    func discard(_ runID: String) async throws -> ActionResult {
        try requireRunning()
        let (id, _) = try await fetch(runID)
        let engine = engine
        try await mustFinish { try await engine.discard(id) }
        return ActionResult(message: "discarded \(id.rawValue)", run: await snapshot(id))
    }

    func cancel(_ runID: String) async throws -> ActionResult {
        let (id, run) = try await fetch(runID)
        guard run.status == .running, !(await engine.isRunningElsewhere(id)) else {
            throw CommandFailure(message: "run \(id.rawValue) is not running in this server, so it cannot be cancelled here")
        }
        await engine.cancel(id)
        await engine.waitUntilSettled(id)
        let after = await snapshot(id)
        let message = after?.status == "cancelled" ? "cancelled" : "stopped; resume_run continues it"
        return ActionResult(message: message, run: after)
    }

    // MARK: - Waiting

    /// The client closed its input. Pending and later `wait` calls return their current state without waiting.
    func inputClosed() {
        inputIsClosed = true
        let watchers = closeWatchers.values
        closeWatchers = [:]
        for wake in watchers { wake() }
    }

    func wait(_ runID: String, timeoutSeconds: Int) async throws -> WaitResult {
        let (id, _) = try await fetch(runID)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeoutSeconds))
        while true {
            if let run = await engine.reload(id), run.status != .running {
                await engine.waitUntilSettled(id)
                return WaitResult(run: try await requiredSnapshot(id), settled: true)
            }
            let remaining = deadline - clock.now
            if remaining <= .zero || inputIsClosed { return WaitResult(run: try await requiredSnapshot(id), settled: false) }
            if await engine.isRunningElsewhere(id) {
                // Another process drives it: poll its saved state.
                try? await Task.sleep(for: min(remaining, .seconds(1)))
            } else if await settled(id, within: remaining) {
                try? await Task.sleep(for: .milliseconds(50))  // let the final status land before looking again
            } else {
                return WaitResult(run: try await requiredSnapshot(id), settled: false)
            }
        }
    }

    /// True when the run's pass ended before `timeout`. The waiter is not cancellable, so the first to finish wins.
    private func settled(_ id: RunID, within timeout: Duration) async -> Bool {
        let engine = engine
        let watcher = UUID()
        defer { closeWatchers[watcher] = nil }
        return await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool) -> Void = { value in
                let first = done.withLock { was -> Bool in defer { was = true }; return !was }
                if first { continuation.resume(returning: value) }
            }
            let timer = Task { try? await Task.sleep(for: timeout); finish(false) }
            closeWatchers[watcher] = { finish(false) }
            if inputIsClosed { finish(false) }
            Task { await engine.waitUntilSettled(id); timer.cancel(); finish(true) }
        }
    }

    // MARK: - Shutdown

    /// Finishes pick, discard and keep_branch, then stops every run this server drives: a run that has had a
    /// follow-up is suspended, any other is cancelled (`RunEngine.cancel` decides). Waits for them to settle.
    func shutdown() async {
        shuttingDown = true
        for task in critical.values { await task.value }
        for id in driven {
            guard let run = await engine.run(id), run.status == .running else { continue }
            await engine.cancel(id)
            await engine.waitUntilSettled(id)
        }
    }

    // MARK: - Helpers

    private func markDriven(_ id: RunID) { driven.insert(id) }

    private func requireRunning() throws {
        if shuttingDown { throw CommandFailure(message: "the server is shutting down") }
    }

    private func mustFinish<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { try await body() }
        let key = UUID()
        critical[key] = Task { _ = await task.result }
        defer { critical[key] = nil }
        return try await task.value
    }

    private func nodeKey(_ text: String) throws -> NodeKey {
        guard let key = NodeKey(description: text) else {
            throw CommandFailure(message: "'\(text)' is not a node key (use node or node@lane)")
        }
        return key
    }

    /// The run after reloading it, so a change made by the app or another mflow is seen.
    private func fetch(_ runID: String) async throws -> (RunID, Run) {
        let id = try parseRunID(runID)
        guard let run = await engine.reload(id) else { throw RunEngineError.unknownRun(id) }
        return (id, run)
    }

    private func snapshot(_ id: RunID) async -> RunSnapshot? {
        guard let run = await engine.run(id) else { return nil }
        return RunSnapshot(run, runningElsewhere: await engine.isRunningElsewhere(id))
    }

    private func requiredSnapshot(_ id: RunID) async throws -> RunSnapshot {
        guard let s = await snapshot(id) else { throw RunEngineError.unknownRun(id) }
        return s
    }

    private static func locationName(_ location: FlowLocation) -> String {
        switch location {
        case .builtin: "built-in"
        case .unsaved: "unsaved"
        case .library: "library"
        case .repo(let root, _): "repo \(root.path)"
        }
    }

    private static func label(_ field: LaunchField) -> String {
        switch field.kind {
        case .text: field.name
        case .githubIssue: "\(field.name) (GitHub issue number or URL)"
        case .repo: "repo (path to a git repository)"
        }
    }
}
