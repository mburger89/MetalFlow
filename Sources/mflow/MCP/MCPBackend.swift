import Foundation
import MetalFlowCore

/// The run statuses `list_runs` can filter by, as `RunSnapshot.status` spells them.
let runStatusKeys = ["running", "needs_you", "completed", "failed", "cancelled", "merged", "pr_opened", "discarded"]

/// How many characters of a node's output a run snapshot carries.
let outputPreviewLength = 500

/// The words the app shows for what a node waits on: the question itself, or the approval it needs. Nil for a pick.
func questionText(_ n: NeedsYou) -> String? {
    switch n {
    case .question(let q): q
    case .deniedTools(let tools): "Needs approval for \(tools.joined(separator: ", "))"
    case .pickWinner: nil
    }
}

struct NodeSnapshot: Codable, Sendable, Equatable {
    var key: String
    /// The node's kind: prompt, shell, gate, judge, pick, review, open_pr, repo or input.
    var kind: String
    /// waiting, running, succeeded, failed, needs_you, interrupted or cancelled.
    var state: String
    /// The failure message of a failed node.
    var detail: String?
    /// Why the node waits for you, in the words `mflow show` uses.
    var needsYou: String?
    /// What the node waits for a person to answer: the agent's question, or the approval it needs, as the app shows it.
    /// `answer` replies to this.
    var question: String?
    var costUSD: Double
    /// The first `outputPreviewLength` characters of the node's output; absent when it has none.
    var outputPreview: String?
    /// The output's length in characters; `get_node_output` reads all of it.
    var outputChars: Int?

    enum CodingKeys: String, CodingKey {
        case key, kind, state, detail, needsYou = "needs_you", question, costUSD = "cost_usd"
        case outputPreview = "output_preview", outputChars = "output_chars"
    }
}

struct LaneSnapshot: Codable, Sendable, Equatable {
    var id: String
    var gatePassed: Bool?
    var reviewPassed: Bool?

    enum CodingKeys: String, CodingKey { case id, gatePassed = "gate_passed", reviewPassed = "review_passed" }
}

/// A run as the tools report it. `summary` is the `mflow show` text and is not part of the JSON.
struct RunSnapshot: Codable, Sendable, Equatable {
    var id: String
    var title: String
    /// One of `runStatusKeys`.
    var status: String
    /// The status in `mflow`'s words, with the lane, failure message or pull request URL.
    var statusText: String
    var flow: String
    var repo: String
    var createdAt: String
    var nodes: [NodeSnapshot]
    var lanes: [LaneSnapshot]
    var recommendation: String?
    var pullRequestURL: String?
    var totalCostUSD: Double
    var runningElsewhere: Bool
    var summary: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, title, status, statusText = "status_text", flow, repo, createdAt = "created_at", nodes, lanes, recommendation
        case pullRequestURL = "pull_request_url", totalCostUSD = "total_cost_usd", runningElsewhere = "running_elsewhere"
    }

    init(id: String, title: String, status: String, statusText: String, flow: String, repo: String, createdAt: String,
         nodes: [NodeSnapshot] = [], lanes: [LaneSnapshot] = [], recommendation: String? = nil, pullRequestURL: String? = nil,
         totalCostUSD: Double = 0, runningElsewhere: Bool = false, summary: [String] = []) {
        self.id = id; self.title = title; self.status = status; self.statusText = statusText; self.flow = flow
        self.repo = repo; self.createdAt = createdAt; self.nodes = nodes; self.lanes = lanes
        self.recommendation = recommendation; self.pullRequestURL = pullRequestURL; self.totalCostUSD = totalCostUSD
        self.runningElsewhere = runningElsewhere; self.summary = summary
    }

    init(_ run: Run, runningElsewhere: Bool) {
        let nodeKeys = run.nodes.keys.sorted { $0.description < $1.description }
        let costs = run.nodes.values.reduce(0) { $0 + $1.costUSD }
        let statusLine = formatStatus(run.status)
        var pr: String?
        if case .prOpened(_, let url) = run.status { pr = url }
        self.init(
            id: run.id.rawValue, title: run.title, status: Self.statusKey(run.status), statusText: statusLine,
            flow: run.flow.name, repo: run.repo.path, createdAt: ISO8601DateFormatter().string(from: run.createdAt),
            nodes: nodeKeys.map { key in
                let node = run.nodes[key]
                var snapshot = NodeSnapshot(
                    key: key.description, kind: Self.kindName(run.flow.node(key.node)?.kind),
                    state: Self.stateKey(node?.state ?? .waiting), costUSD: node?.costUSD ?? 0)
                if case .failed(let message)? = node?.state { snapshot.detail = message }
                if case .needsYou(let why)? = node?.state { snapshot.needsYou = needsYouText(why); snapshot.question = questionText(why) }
                if let output = node?.output, !output.isEmpty {
                    snapshot.outputPreview = String(output.prefix(outputPreviewLength))
                    snapshot.outputChars = output.count
                }
                return snapshot
            },
            lanes: run.lanes.map { LaneSnapshot(id: $0.id, gatePassed: $0.gatePassed, reviewPassed: $0.reviewPassed) },
            recommendation: run.recommendation, pullRequestURL: pr, totalCostUSD: costs, runningElsewhere: runningElsewhere,
            summary: (runningElsewhere ? ["running in another mflow"] : []) + Self.summaryLines(run))
    }

    /// `mflow show`'s lines, with a preview of each node's output and the full question of each node waiting on one
    /// under its line.
    static func summaryLines(_ run: Run) -> [String] {
        var extra: [String: [String]] = [:]
        for (key, node) in run.nodes {
            var lines: [String] = []
            if case .needsYou(let why) = node.state, let question = questionText(why) {
                lines.append("    question:")
                lines += question.split(separator: "\n", omittingEmptySubsequences: false).map { "      \($0)" }
            }
            if let output = node.output, !output.isEmpty {
                let preview = String(output.prefix(outputPreviewLength))
                let note = output.count > preview.count ? "first \(preview.count) of \(output.count) characters; get_node_output reads the rest" : "\(output.count) characters"
                lines.append("    output (\(note)):")
                lines += preview.split(separator: "\n", omittingEmptySubsequences: false).map { "      \($0)" }
            }
            if !lines.isEmpty { extra["  \(key) "] = lines }
        }
        var out: [String] = []
        var inNodes = false
        for line in runSummary(run) {
            out.append(line)
            if line == "nodes:" { inNodes = true; continue }
            if inNodes {
                if !line.hasPrefix("  ") { inNodes = false; continue }
                if let match = extra.first(where: { line.hasPrefix($0.key) }) { out += match.value }
            }
        }
        return out
    }

    static func statusKey(_ s: RunStatus) -> String {
        switch s {
        case .running: "running"
        case .needsYou: "needs_you"
        case .merged: "merged"
        case .prOpened: "pr_opened"
        case .discarded: "discarded"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .completed: "completed"
        }
    }

    static func stateKey(_ s: NodeState) -> String {
        switch s {
        case .waiting: "waiting"
        case .running: "running"
        case .succeeded: "succeeded"
        case .failed: "failed"
        case .needsYou: "needs_you"
        case .interrupted: "interrupted"
        case .cancelled: "cancelled"
        }
    }

    static func kindName(_ kind: NodeKind?) -> String {
        switch kind {
        case .flowInput?: "input"
        case .repo?: "repo"
        case .prompt?: "prompt"
        case .shell?: "shell"
        case .gate?: "gate"
        case .judge?: "judge"
        case .pick?: "pick"
        case .openPR?: "open_pr"
        case .review?: "review"
        case .mcpTool?: "mcp_tool"
        case .group?: "group"
        case nil: "unknown"
        }
    }

    /// The JSON the tools return: the snapshot's fields.
    var json: JSON { JSON.from(self) }
}

struct FlowInputSummary: Codable, Sendable, Equatable {
    var name: String
    var label: String
    var required: Bool
}

struct FlowSummary: Codable, Sendable, Equatable {
    var name: String
    /// built-in, library, or repo.
    var location: String
    /// The flow file; absent for built-ins.
    var path: String?
    /// True when the launch takes a repo (`launch_run`'s `repo`).
    var needsRepo: Bool
    var inputs: [FlowInputSummary]
    /// Why the flow cannot be launched, when it cannot.
    var problem: String?

    enum CodingKeys: String, CodingKey { case name, location, path, needsRepo = "needs_repo", inputs, problem }
}

/// A flow a model proposed, waiting for a person to approve it in the app.
struct ProposalSummary: Codable, Sendable, Equatable {
    var name: String
    var slug: String
    var summary: String
    var client: String?
    var proposedAt: String
    var path: String
    /// Titles of the Shell, Gate and Open PR nodes, which act on the machine or outside it.
    var riskyNodes: [String]

    enum CodingKeys: String, CodingKey { case name, slug, summary, client, proposedAt = "proposed_at", path, riskyNodes = "risky_nodes" }
}

/// What a tool that changes a run reports.
struct ActionResult: Sendable, Equatable {
    var message: String
    var run: RunSnapshot?
    /// True when the action did not do what was asked (a merge that conflicted, for example).
    var isError = false
}

struct WaitResult: Sendable, Equatable {
    var run: RunSnapshot
    var settled: Bool
}

/// What the tools need from MetalFlow. `EngineBackend` implements it over the real `RunEngine`; tests use a fake.
/// Run ids and node keys arrive as the strings the client sent; a bad one throws.
protocol MCPBackend: Sendable {
    func listFlows() async throws -> [FlowSummary]
    func listRuns(status: String?) async throws -> [RunSnapshot]
    func getRun(_ runID: String) async throws -> RunSnapshot
    func launch(flow: String, repo: String?, inputs: [String: String]) async throws -> ActionResult
    func answer(_ runID: String, node: String, reply: String, allowTools: [String]) async throws -> ActionResult
    func followUp(_ runID: String, node: String, message: String) async throws -> ActionResult
    func resume(_ runID: String) async throws -> ActionResult
    func pick(_ runID: String, lane: String) async throws -> ActionResult
    func keepBranch(_ runID: String, lane: String, name: String) async throws -> ActionResult
    func discard(_ runID: String) async throws -> ActionResult
    func cancel(_ runID: String) async throws -> ActionResult
    func retry(_ runID: String, node: String) async throws -> ActionResult
    func diff(_ runID: String, lane: String) async throws -> String
    /// The whole output of one node (`node` or `node@lane`); empty when it has none yet. Throws for an unknown node.
    func nodeOutput(_ runID: String, node: String) async throws -> String
    /// The flow as the file holds it (pretty JSON), for a flow in the catalog named by name or file path.
    func flowFile(_ flow: String) async throws -> (name: String, json: String)
    func propose(_ flow: Flow, summary: String, client: String?) async throws -> ProposalSummary
    func listProposals() async throws -> [ProposalSummary]
    /// Removes a pending proposal by flow name or slug.
    func withdrawProposal(_ name: String) async throws -> String
    /// Blocks until the run settles or `timeoutSeconds` pass.
    func wait(_ runID: String, timeoutSeconds: Int) async throws -> WaitResult
}

private func formatStatus(_ s: RunStatus) -> String { statusText(s) }
