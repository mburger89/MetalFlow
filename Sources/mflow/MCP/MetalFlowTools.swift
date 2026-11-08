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

/// The tools of the MetalFlow server, written against a backend.
func metalFlowTools(backend: any MCPBackend) -> [MCPTool] {
    let advance = " The run advances only while this server is alive; call wait_for_run to watch it."
    return [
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
            description: "Show one run: its status, every node with its state, what needs the user (a question, denied tools, or a pick between candidates), the candidate lanes with their gate and review results, the recommended lane, the cost and the pull request URL if one was opened. Use it to see what a run is waiting for before answering or picking.",
            inputSchema: schema(["run_id": runIDProp], required: ["run_id"]),
            outputSchema: runSchema,
            annotations: readOnly(),
            handler: { args in runResult(try await backend.getRun(try string(args, "run_id"))) }),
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
            description: "Wait until a run settles (needs you, completed, failed or cancelled) or the timeout passes, then return its state with settled true or false. Runs advance only while this server is alive, so call this after launch_run, answer, follow_up, resume_run or pick to see progress. If settled is false the run is still working: call it again.",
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
