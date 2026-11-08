import Foundation
import MetalFlowCore

/// The largest diff `get_diff` returns, in bytes.
let maxDiffBytes = 200_000

private func prop(_ type: String, _ description: String, items: String? = nil, values: [String]? = nil) -> JSON {
    var o: [String: JSON] = ["type": .string(type), "description": .string(description)]
    if let items { o["items"] = .object(["type": .string(items)]) }
    if let values { o["enum"] = .array(values.map(JSON.string)) }
    return .object(o)
}

private func schema(_ properties: KeyValuePairs<String, JSON> = [:], required: [String] = []) -> JSON {
    var o: [String: JSON] = ["type": .string("object"), "properties": .object(Dictionary(uniqueKeysWithValues: properties.map { ($0.key, $0.value) }))]
    if !required.isEmpty { o["required"] = .array(required.map(JSON.string)) }
    return .object(o)
}

private let runIDProp = prop("string", "The run's id, as launch_run and list_runs report it.")
private let nodeProp = prop("string", "A node key: the node's id, or node@lane for a node inside one candidate lane (for example implement@a). get_run lists the keys.")
private let laneProp = prop("string", "A candidate lane id such as a, b or c. get_run lists the lanes.")

private let runSchema: JSON = .object([
    "type": .string("object"),
    "properties": .object([
        "id": .object(["type": .string("string")]),
        "title": .object(["type": .string("string")]),
        "status": .object(["type": .string("string"), "enum": .array(runStatusKeys.map(JSON.string))]),
        "status_text": .object(["type": .string("string")]),
        "flow": .object(["type": .string("string")]),
        "repo": .object(["type": .string("string")]),
        "created_at": .object(["type": .string("string")]),
        "nodes": .object(["type": .string("array")]),
        "lanes": .object(["type": .string("array")]),
        "recommendation": .object(["type": .string("string")]),
        "pull_request_url": .object(["type": .string("string")]),
        "total_cost_usd": .object(["type": .string("number")]),
        "running_elsewhere": .object(["type": .string("boolean")]),
    ]),
    "required": .array(["id", "title", "status", "flow", "repo", "nodes", "lanes", "running_elsewhere"].map(JSON.string)),
])

private func readOnly() -> JSON { .object(["readOnlyHint": .bool(true)]) }
private func destructive() -> JSON { .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(true)]) }

private func string(_ args: [String: JSON], _ name: String) throws -> String {
    guard let value = args[name]?.stringValue else { throw InvalidParams(message: "missing argument '\(name)'") }
    return value
}

/// Tool text and structured data for a run, with an optional lead line.
private func runResult(_ run: RunSnapshot, lead: String? = nil, extra: [String: JSON] = [:]) -> ToolResult {
    var fields = run.json.objectValue ?? [:]
    fields.merge(extra) { _, new in new }
    return ToolResult(text: ((lead.map { [$0] } ?? []) + run.summary).joined(separator: "\n"), structured: .object(fields))
}

private func actionResult(_ r: ActionResult) -> ToolResult {
    if let run = r.run {
        var result = runResult(run, lead: r.message, extra: ["message": .string(r.message)])
        result.isError = r.isError
        return result
    }
    return ToolResult(text: r.message, structured: .object(["message": .string(r.message)]), isError: r.isError)
}

/// `diff` cut to `limit` bytes at a character boundary, and whether it was cut.
func truncatedDiff(_ diff: String, limit: Int = maxDiffBytes) -> (text: String, truncated: Bool) {
    let data = Data(diff.utf8)
    guard data.count > limit else { return (diff, false) }
    var end = limit
    while end > 0, String(data: data.prefix(end), encoding: .utf8) == nil { end -= 1 }
    return (String(decoding: data.prefix(end), as: UTF8.self), true)
}

/// The default and largest page `get_node_output` returns, in characters.
let defaultOutputPage = 20_000
let maxOutputPage = 100_000

/// One page of `text` from character `offset`: at most `maxChars` characters (default 20000, clamped to 1...100000),
/// and where the next page starts, nil at the end.
func outputPage(_ text: String, offset: Int?, maxChars: Int?) -> (text: String, total: Int, offset: Int, next: Int?) {
    let total = text.count
    let start = min(max(0, offset ?? 0), total)
    let length = min(maxOutputPage, max(1, maxChars ?? defaultOutputPage))
    let from = text.index(text.startIndex, offsetBy: start)
    let to = text.index(from, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
    let end = start + text.distance(from: from, to: to)
    return (String(text[from..<to]), total, start, end < total ? end : nil)
}

/// The tools of the MetalFlow server, written against a backend.
func metalFlowTools(backend: any MCPBackend, clientName: @escaping @Sendable () -> String? = { nil }) -> [MCPTool] {
    let advance = " The run advances only while this server is alive; call wait_for_run to watch it."
    return runTools(backend: backend, advance: advance) + authoringTools(backend: backend, clientName: clientName)
}

private func runTools(backend: any MCPBackend, advance: String) -> [MCPTool] {
    [
        MCPTool(
            name: "list_flows",
            description: "List the flows MetalFlow can run: the built-in ones, the user's library flows and the flows saved in known repos. Use it before launch_run to find a flow's name and the inputs it needs (and whether it needs a repo).",
            inputSchema: schema(),
            outputSchema: .object(["type": .string("object"), "properties": .object(["flows": .object(["type": .string("array")])]), "required": .array([.string("flows")])]),
            annotations: readOnly(),
            handler: { _ in
                let flows = try await backend.listFlows()
                let lines = flows.map { f -> String in
                    let inputs = f.inputs.map { "\($0.name)\($0.required ? "*" : "")" }.joined(separator: ", ")
                    return "\(f.name)  [\(f.location)]" + (f.needsRepo ? "  needs repo" : "") + (inputs.isEmpty ? "" : "  inputs: \(inputs)")
                        + (f.problem.map { "  (cannot launch: \($0))" } ?? "")
                }
                return ToolResult(text: lines.isEmpty ? "no flows" : lines.joined(separator: "\n") + "\n(* = required input)",
                                  structured: .object(["flows": .array(flows.map { JSON.from($0) })]))
            }),
        MCPTool(
            name: "list_runs",
            description: "List MetalFlow runs, newest first, each with its status. Use it to find a run's id or to see which runs need you. Pass status to see only runs in that state (needs_you are the ones waiting for an answer or a pick).",
            inputSchema: schema(["status": prop("string", "Only runs with this status.", values: runStatusKeys)]),
            outputSchema: .object(["type": .string("object"), "properties": .object(["runs": .object(["type": .string("array"), "items": runSchema])]), "required": .array([.string("runs")])]),
            annotations: readOnly(),
            handler: { args in
                let status = args["status"]?.stringValue
                if let status, !runStatusKeys.contains(status) {
                    return .failure("unknown status '\(status)'; use one of \(runStatusKeys.joined(separator: ", "))")
                }
                let runs = try await backend.listRuns(status: status)
                let lines = runs.map { "\($0.id)  \($0.runningElsewhere ? "running in another mflow" : $0.statusText)  \($0.title)" }
                return ToolResult(text: lines.isEmpty ? "no runs" : lines.joined(separator: "\n"),
                                  structured: .object(["runs": .array(runs.map(\.json))]))
            }),
        MCPTool(
            name: "get_run",
            description: "Show one run: its status, every node with its state and the first 500 characters of its output (output_preview, with output_chars for the full length; get_node_output reads the rest), what needs the user (a question, denied tools, or a pick between candidates), the candidate lanes with their gate and review results, the recommended lane, the cost and the pull request URL if one was opened. A node waiting on a person has a question: the full text of the agent's question or of the approval it needs, which is what answer replies to. Use it to see what a run produced or is waiting for before answering or picking.",
            inputSchema: schema(["run_id": runIDProp], required: ["run_id"]),
            outputSchema: runSchema,
            annotations: readOnly(),
            handler: { args in runResult(try await backend.getRun(try string(args, "run_id"))) }),
        MCPTool(
            name: "get_node_output",
            description: "Read the output text of one node of a run, such as what a Summarise step wrote, in pages. get_run shows only the first 500 characters (output_preview). Returns text, total_chars (the output's length in characters) and next_offset (null at the end; pass it as offset for the next page).",
            inputSchema: schema([
                "run_id": runIDProp, "node": nodeProp,
                "offset": prop("integer", "The character to start at; default 0."),
                "max_chars": prop("integer", "How many characters to return, 1 to 100000; default 20000."),
            ], required: ["run_id", "node"]),
            outputSchema: .object(["type": .string("object"), "properties": .object([
                "text": .object(["type": .string("string")]), "total_chars": .object(["type": .string("integer")]),
                "offset": .object(["type": .string("integer")]), "next_offset": .object(["type": .array([.string("integer"), .string("null")])]),
            ]), "required": .array(["text", "total_chars", "next_offset"].map(JSON.string))]),
            annotations: readOnly(),
            handler: { args in
                let page = outputPage(try await backend.nodeOutput(try string(args, "run_id"), node: try string(args, "node")),
                                      offset: args["offset"]?.intValue, maxChars: args["max_chars"]?.intValue)
                return ToolResult(text: page.text.isEmpty ? "(no output)" : page.text, structured: .object([
                    "text": .string(page.text), "total_chars": .int(page.total), "offset": .int(page.offset),
                    "next_offset": page.next.map { JSON.int($0) } ?? .null,
                ]))
            }),
        MCPTool(
            name: "launch_run",
            description: "Start a run of a flow and return straight away with the new run's state." + advance + " Find flow names and inputs with list_flows. A flow that needs a repo must be given repo; there is no default.",
            inputSchema: schema([
                "flow": prop("string", "The flow's name (case-insensitive) from list_flows, or the path to a .flow file."),
                "repo": prop("string", "Path to the git repository to run on. Required when the flow asks for a repo; a flow bound to one repo refuses a different one."),
                "inputs": prop("object", "The flow's inputs as {name: value}, for example {\"issue\": \"42\"}. The names come from list_flows."),
            ], required: ["flow"]),
            annotations: .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false)]),
            handler: { args in
                var inputs: [String: String] = [:]
                for (name, value) in args["inputs"]?.objectValue ?? [:] {
                    guard let text = value.stringValue else { throw InvalidParams(message: "inputs.\(name) must be a string") }
                    inputs[name] = text
                }
                return actionResult(try await backend.launch(flow: try string(args, "flow"), repo: args["repo"]?.stringValue, inputs: inputs))
            }),
        MCPTool(
            name: "answer",
            description: "Reply to a node that paused with a question (get_run shows it under needs you), and continue the run." + advance + " allow_tools lists tools the agent may use from now on when it was denied some.",
            inputSchema: schema([
                "run_id": runIDProp, "node": nodeProp,
                "reply": prop("string", "Your answer to the agent's question."),
                "allow_tools": prop("array", "Tool names to allow the agent from now on, such as [\"Bash(git push:*)\"].", items: "string"),
            ], required: ["run_id", "node", "reply"]),
            annotations: .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false)]),
            handler: { args in
                let allow = args["allow_tools"]?.arrayValue?.compactMap(\.stringValue) ?? []
                return actionResult(try await backend.answer(try string(args, "run_id"), node: try string(args, "node"),
                                                             reply: try string(args, "reply"), allowTools: allow))
            }),
        MCPTool(
            name: "follow_up",
            description: "Send a message to a Prompt or Judge step that has finished, so the agent continues its session with your message (for example to ask for changes), then carry on to the next pick." + advance,
            inputSchema: schema(["run_id": runIDProp, "node": nodeProp, "message": prop("string", "What to tell the agent.")],
                                required: ["run_id", "node", "message"]),
            annotations: .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false)]),
            handler: { args in
                actionResult(try await backend.followUp(try string(args, "run_id"), node: try string(args, "node"), message: try string(args, "message")))
            }),
        MCPTool(
            name: "resume_run",
            description: "Continue a run whose steps were interrupted (the server or app stopped while they ran, or a run was suspended). Use it when get_run shows interrupted nodes." + advance,
            inputSchema: schema(["run_id": runIDProp], required: ["run_id"]),
            annotations: .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false)]),
            handler: { args in actionResult(try await backend.resume(try string(args, "run_id"))) }),
        MCPTool(
            name: "pick",
            description: "Choose the winning candidate lane of a run that is waiting at its pick. The flow decides what happens: the lane is merged into the base branch, or, when the flow has an Open PR step, it is pushed and a pull request is opened in the background (call wait_for_run, then read pull_request_url). Merging cannot be undone by this server. Look at get_diff first.",
            inputSchema: schema(["run_id": runIDProp, "lane": laneProp], required: ["run_id", "lane"]),
            annotations: destructive(),
            handler: { args in actionResult(try await backend.pick(try string(args, "run_id"), lane: try string(args, "lane"))) }),
        MCPTool(
            name: "keep_branch",
            description: "Keep a candidate lane as a local git branch with the given name, without merging it. Use it when you want the work but not as the pick.",
            inputSchema: schema(["run_id": runIDProp, "lane": laneProp, "name": prop("string", "The new branch name.")],
                                required: ["run_id", "lane", "name"]),
            annotations: .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false)]),
            handler: { args in
                actionResult(try await backend.keepBranch(try string(args, "run_id"), lane: try string(args, "lane"), name: try string(args, "name")))
            }),
        MCPTool(
            name: "discard_run",
            description: "Throw a run away: its worktrees and candidate branches are deleted. The run must not be running; cancel_run it first.",
            inputSchema: schema(["run_id": runIDProp], required: ["run_id"]),
            annotations: destructive(),
            handler: { args in actionResult(try await backend.discard(try string(args, "run_id"))) }),
        MCPTool(
            name: "cancel_run",
            description: "Stop a running run that this server is driving. A run that has had a follow-up is suspended instead (resume_run continues it). It does not work on a run another mflow or the app is driving.",
            inputSchema: schema(["run_id": runIDProp], required: ["run_id"]),
            annotations: destructive(),
            handler: { args in actionResult(try await backend.cancel(try string(args, "run_id"))) }),
        MCPTool(
            name: "retry_node",
            description: "Run a failed node again, and the steps after it." + advance,
            inputSchema: schema(["run_id": runIDProp, "node": nodeProp], required: ["run_id", "node"]),
            annotations: .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false)]),
            handler: { args in actionResult(try await backend.retry(try string(args, "run_id"), node: try string(args, "node"))) }),
        MCPTool(
            name: "get_diff",
            description: "Return the unified diff of one candidate lane against the run's branch. Use it to review a candidate before pick. Output over 200 KB is cut and says so.",
            inputSchema: schema(["run_id": runIDProp, "lane": laneProp], required: ["run_id", "lane"]),
            annotations: readOnly(),
            handler: { args in
                let (text, truncated) = truncatedDiff(try await backend.diff(try string(args, "run_id"), lane: try string(args, "lane")))
                let body = text.isEmpty ? "(no changes)" : text
                return ToolResult(text: truncated ? body + "\n\n[diff truncated at \(maxDiffBytes / 1000) KB]" : body,
                                  structured: .object(["diff": .string(text), "truncated": .bool(truncated)]))
            }),
        MCPTool(
            name: "wait_for_run",
            description: "Wait until a run settles (needs you, completed, failed or cancelled) or the timeout passes, then return its state with settled true or false. Each node carries output_preview and output_chars (get_node_output reads a node's whole output), and a node waiting on a person carries its question, which is what answer replies to. Runs advance only while this server is alive, so call this after launch_run, answer, follow_up, resume_run or pick to see progress. If settled is false the run is still working: call it again.",
            inputSchema: schema(["run_id": runIDProp, "timeout_seconds": prop("integer", "How long to wait, 1 to 600; default 120.")], required: ["run_id"]),
            annotations: readOnly(),
            handler: { args in
                let seconds = min(600, max(1, args["timeout_seconds"]?.intValue ?? 120))
                let result = try await backend.wait(try string(args, "run_id"), timeoutSeconds: seconds)
                let lead = result.settled ? "settled" : "still running after \(seconds) s; call wait_for_run again"
                return runResult(result.run, lead: lead, extra: ["settled": .bool(result.settled)])
            }),
    ]
}


// MARK: - Flow authoring

private let authoringWorkflow = "To author a flow: read list_node_types, look at a complete example with get_flow, write the flow, check it with validate_flow until it is ok, then hand it over with propose_flow. A proposed flow cannot run: a person reviews it in the MetalFlow app (Studio) and approves or rejects it first."

/// The flow JSON argument as bytes: a JSON object, or a string holding JSON.
private func flowData(_ args: [String: JSON]) throws -> Data {
    switch args["flow_json"] {
    case .string(let text)?: return Data(text.utf8)
    case .object(let o)?: return JSON.object(o).encoded()
    default: throw InvalidParams(message: "flow_json must be the flow as a JSON object (or a string of JSON)")
    }
}

private func problemsText(_ problems: [FlowProblem]) -> String {
    problems.map { "- " + ($0.node.map { "[\($0)] " } ?? "") + $0.message }.joined(separator: "\n")
}

private func problemsJSON(_ problems: [FlowProblem]) -> JSON {
    .array(problems.map { p in
        var o: [String: JSON] = ["message": .string(p.message)]
        if let node = p.node { o["node"] = .string(node) }
        return .object(o)
    })
}

private func nodeTypeJSON(_ info: NodeTypeInfo) -> JSON {
    .object([
        "key": .string(info.key), "title": .string(info.title), "description": .string(info.summary),
        "fields": .array(info.fields.map { f in
            var o: [String: JSON] = ["name": .string(f.name), "type": .string(f.type), "required": .bool(f.required), "meaning": .string(f.meaning)]
            if let d = f.defaultValue { o["default"] = .string(d) }
            return .object(o)
        }),
        "example_node": info.exampleJSON,
    ])
}

/// The text `list_node_types` returns: the flow guide, then each node kind with its settings and example.
func nodeCatalogText() -> String {
    var out = ["FLOW FORMAT", NodeCatalog.flowGuide, "", "NODE TYPES"]
    for info in NodeCatalog.all {
        out.append("")
        out.append("## \(info.title)  (kind key: \(info.key))")
        out.append(info.summary)
        if info.fields.isEmpty { out.append("Settings: none.") } else {
            out.append("Settings, inside kind.\(info.key)._0:")
            for f in info.fields {
                out.append("- \(f.name) (\(f.type), \(f.required ? "required" : "optional")\(f.defaultValue.map { ", default \($0)" } ?? "")): \(f.meaning)")
            }
        }
        out.append("Example node:")
        out.append(String(decoding: info.exampleJSON.encoded(), as: UTF8.self))
    }
    return out.joined(separator: "\n")
}

private func authoringTools(backend: any MCPBackend, clientName: @escaping @Sendable () -> String?) -> [MCPTool] {
    let flowJSONProp: JSON = .object(["description": .string("The flow as a JSON object: either the whole file {\"formatVersion\":1,\"flow\":{...}} or just the flow object {\"name\",\"nodes\",\"wires\"}. A string holding that JSON is also accepted.")])
    return [
        MCPTool(
            name: "list_node_types",
            description: "Describe how to write a MetalFlow flow: the flow file format (nodes, wires, {placeholders}, lanes) and every kind of node with what it does, where it may go, its settings (name, type, required, default, meaning) and one complete example node. Read this first when you are asked to create or change a flow. " + authoringWorkflow,
            inputSchema: schema(),
            annotations: readOnly(),
            handler: { _ in
                ToolResult(text: nodeCatalogText(), structured: .object([
                    "flow_guide": .string(NodeCatalog.flowGuide), "node_types": .array(NodeCatalog.all.map(nodeTypeJSON)),
                ]))
            }),
        MCPTool(
            name: "get_flow",
            description: "Return an existing flow (a built-in, a library flow or a known repo's flow) as the JSON a flow file holds, to use as a worked example when writing a new flow. Find names with list_flows. The built-in 'Fix GitHub issue' and 'Build a feature' flows use every common node kind.",
            inputSchema: schema(["flow": prop("string", "The flow's name from list_flows (case-insensitive), or the path to a .flow file.")], required: ["flow"]),
            annotations: readOnly(),
            handler: { args in
                let (name, json) = try await backend.flowFile(try string(args, "flow"))
                return ToolResult(text: json, structured: .object(["name": .string(name), "flow": (try? JSON.parse(Data(json.utf8))) ?? .null]))
            }),
        MCPTool(
            name: "validate_flow",
            description: "Check a flow you wrote without saving it. Returns ok, or the problems that stop it from running, each with the message MetalFlow shows and the node it concerns; JSON mistakes name the path (for example nodes[2].kind.shell._0). It reports one structural problem at a time, so fix it and validate again until ok. " + authoringWorkflow,
            inputSchema: schema(["flow_json": flowJSONProp], required: ["flow_json"]),
            annotations: readOnly(),
            handler: { args in
                let (flow, decodeProblems) = FlowAuthoring.decode(try flowData(args))
                let problems = flow.map(FlowAuthoring.problems(in:)) ?? decodeProblems
                let name = flow?.name
                if problems.isEmpty, let flow {
                    return ToolResult(text: "ok: '\(flow.name)' is a valid flow with \(flow.nodes.count) nodes and \(flow.wires.count) wires.",
                                      structured: .object(["ok": .bool(true), "name": .string(flow.name), "problems": .array([])]))
                }
                var structured: [String: JSON] = ["ok": .bool(false), "problems": problemsJSON(problems)]
                if let name { structured["name"] = .string(name) }
                return ToolResult(text: "not valid:\n" + problemsText(problems), structured: .object(structured))
            }),
        MCPTool(
            name: "propose_flow",
            description: "Hand a flow you wrote to the person for review. It is checked first and refused with the problems if invalid. A valid flow is saved as a proposal, not as a runnable flow: it does not appear in list_flows and launch_run cannot start it. The person opens it in the MetalFlow app, may edit it, and approves or rejects it; only an approved flow joins the library. Proposing again with the same flow name replaces your earlier proposal, so use that to revise. Give a short summary of what the flow does and why. " + authoringWorkflow,
            inputSchema: schema(["flow_json": flowJSONProp, "summary": prop("string", "What the flow does and why, in a sentence or two. The person reads this when reviewing.")],
                                required: ["flow_json", "summary"]),
            annotations: .object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false)]),
            handler: { args in
                let (flow, decodeProblems) = FlowAuthoring.decode(try flowData(args))
                guard let flow else { return .failure("not proposed: the flow is not valid:\n" + problemsText(decodeProblems)) }
                let problems = FlowAuthoring.problems(in: flow)
                guard problems.isEmpty else { return .failure("not proposed: the flow is not valid:\n" + problemsText(problems)) }
                let proposal = try await backend.propose(flow, summary: try string(args, "summary"), client: clientName())
                var text = "proposed '\(proposal.name)'. It cannot run yet: a person reviews it in the MetalFlow app and approves or rejects it."
                if !proposal.riskyNodes.isEmpty { text += " The reviewer will be warned about: \(proposal.riskyNodes.joined(separator: ", "))." }
                return ToolResult(text: text, structured: JSON.from(proposal))
            }),
        MCPTool(
            name: "list_proposals",
            description: "List the flows that have been proposed and are waiting for a person's approval in the MetalFlow app. Use it to see whether your proposal is still pending: once approved or rejected it disappears from this list (an approved flow then shows in list_flows).",
            inputSchema: schema(),
            annotations: readOnly(),
            handler: { _ in
                let proposals = try await backend.listProposals()
                let lines = proposals.map { "\($0.name)  proposed by \($0.client ?? "unknown client"): \($0.summary)" }
                return ToolResult(text: lines.isEmpty ? "no pending proposals" : lines.joined(separator: "\n"),
                                  structured: .object(["proposals": .array(proposals.map { JSON.from($0) })]))
            }),
        MCPTool(
            name: "withdraw_proposal",
            description: "Take back a pending proposal so the person no longer sees it. Use it when you proposed a flow by mistake or no longer want it reviewed. To change a proposal, propose_flow again under the same name instead.",
            inputSchema: schema(["name": prop("string", "The flow's name as list_proposals shows it.")], required: ["name"]),
            annotations: destructive(),
            handler: { args in
                let message = try await backend.withdrawProposal(try string(args, "name"))
                return ToolResult(text: message, structured: .object(["message": .string(message)]))
            }),
    ]
}
