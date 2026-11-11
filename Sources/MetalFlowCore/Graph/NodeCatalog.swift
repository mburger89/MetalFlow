import Foundation

/// One setting of a node, as a flow file spells it.
public struct NodeConfigField: Sendable, Equatable {
    public var name: String
    /// string, integer, boolean, "array of string", "node id", or an object/enum described in `meaning`.
    public var type: String
    public var required: Bool
    /// The value used when the key is left out, or nil when there is none.
    public var defaultValue: String?
    public var meaning: String

    public init(_ name: String, _ type: String, required: Bool = true, defaultValue: String? = nil, _ meaning: String) {
        self.name = name
        self.type = type
        self.required = required
        self.defaultValue = defaultValue
        self.meaning = meaning
    }
}

/// What a model needs to know to use one kind of node.
public struct NodeTypeInfo: Sendable, Equatable {
    /// The key in a flow file: `{"<key>": ...}` under the node's `kind`.
    public var key: String
    public var title: String
    /// What the node does, its inputs and outputs, and where it may go.
    public var summary: String
    /// The settings inside `kind.<key>._0`. Empty for a node without settings.
    public var fields: [NodeConfigField]
    /// A complete node, valid as an element of a flow's `nodes`.
    public var example: Node

    /// The example as the JSON a flow file holds.
    public var exampleJSON: JSON {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(example), let json = try? JSON.parse(data) else { return .null }
        return json
    }
}

/// One way to write an enum-valued setting in a flow file, as the JSON the Swift type encodes and decodes.
public struct EnumForm: Sendable, Equatable {
    public var json: String
    public var meaning: String
    public init(_ json: String, _ meaning: String) { self.json = json; self.meaning = meaning }
}

/// The settings whose value is a Swift enum. A flow file spells each as a JSON object with one key (never a bare string):
/// an enum case without values is `{"case":{}}`, and a case with a labelled value is `{"case":{"label":...}}`. The unlabelled
/// value of `InputBinding.fixed` is `_0`. The forms listed here are the only source of the descriptions a model reads, and
/// a test decodes every one into the real type, so the text cannot drift from the code.
public enum EnumFieldDoc: CaseIterable, Sendable {
    /// `flowInput` node, `source`.
    case flowInputSource
    /// `flowInput` node, `binding`.
    case flowInputBinding
    /// `repo` node, `mode`.
    case repoMode
    /// A value in a node's `inputs` map.
    case nodeInput

    public var forms: [EnumForm] {
        switch self {
        case .flowInputSource:
            [EnumForm(#"{"text":{}}"#, "free text"),
             EnumForm(#"{"githubIssue":{}}"#, "an issue number or URL that is looked up on GitHub")]
        case .flowInputBinding:
            [EnumForm(#"{"exposed":{}}"#, "asked at launch"),
             EnumForm(#"{"exposed":{"default":"text"}}"#, "asked at launch, pre-filled with the default"),
             EnumForm(#"{"fixed":{"_0":"text"}}"#, "the value is baked into the flow")]
        case .repoMode:
            [EnumForm(#"{"exposed":{}}"#, "asked at launch"),
             EnumForm(#"{"exposed":{"default":"/abs/path"}}"#, "asked at launch, with a default repo path"),
             EnumForm(#"{"fixed":{"path":"/abs/path"}}"#, "always this repo"),
             EnumForm(#"{"thisRepo":{}}"#, "the repo the flow file is saved in; only valid for a flow saved inside a repo, so use exposed for a flow you propose")]
        case .nodeInput:
            [EnumForm(#"{"fixed":{"_0":"text"}}"#, "a literal value"),
             EnumForm(#"{"exposed":{}}"#, "asked at launch"),
             EnumForm(#"{"exposed":{"default":"text"}}"#, "asked at launch, pre-filled with the default")]
        }
    }

    /// The forms as prose: `{"text":{}} (free text), or {"githubIssue":{}} (...)`.
    public var formsText: String {
        let items = forms.map { "\($0.json) (\($0.meaning))" }
        guard items.count > 1 else { return items.joined() }
        return items.dropLast().joined(separator: ", ") + ", or " + items[items.count - 1]
    }
}

/// The node kinds a flow can hold, described for a model. `info(for:)` switches over every `NodeKind` case with no
/// default, so adding a kind without describing it here does not compile.
public enum NodeCatalog {
    /// One sample of every kind, in the order the catalog lists them.
    private static let samples: [NodeKind] = [
        .flowInput(FlowInputConfig(name: "issue", source: .text)),
        .repo(RepoConfig(mode: .exposed(default: nil))),
        .prompt(PromptConfig(model: "sonnet", prompt: "", candidates: [], allowedTools: [], maxTurns: nil)),
        .shell(ShellConfig(command: "")),
        .gate(ShellConfig(command: "")),
        .mcpTool(MCPToolConfig(server: "", tool: "")),
        .review(ReviewConfig()),
        .judge(PromptConfig(model: "opus", prompt: "", candidates: [], allowedTools: [], maxTurns: nil)),
        .pick,
        .openPR(OpenPRConfig()),
        .group(GroupCallConfig(group: "group1")),
    ]

    /// Every kind, described.
    public static let all: [NodeTypeInfo] = samples.map(info(for:))

    /// The file key of a kind: `prompt`, `shell`, `openPR`, ...
    public static func key(of kind: NodeKind) -> String { info(for: kind).key }

    private static let tools = "Claude Code tool names, such as Read, Grep, Glob, Edit, Write, or Bash(<command>:*) to allow one shell command prefix"

    private static func node(_ id: String, _ title: String, _ kind: NodeKind, x: Double = 24, y: Double = 24,
                             inputs: [String: InputBinding] = [:]) -> Node {
        Node(id: NodeID(rawValue: id), title: title, kind: kind, position: Point(x: x, y: y), inputs: inputs)
    }

    private static let promptFields = [
        NodeConfigField("model", "string", "The model for a single run: sonnet, opus, haiku, a full Claude model id, or ollama:<name> / lmstudio:<name> for a local model. Ignored when candidates is not empty."),
        NodeConfigField("prompt", "string", "The instruction. {name} inserts the input called name; {{ writes a literal {."),
        NodeConfigField("candidates", "array of string", defaultValue: "[]", "Always write this key. One model per parallel lane. Two or more split the flow into lanes a, b, c, ... that each run this step with their own model (a fan-out); [] or one entry runs once. At most 26, and a flow can have only one fan-out."),
        NodeConfigField("allowedTools", "array of string", defaultValue: "[]", "Always write this key. Tools the agent may use without asking: " + tools + ". Anything else is denied. Give read-only tools to a step that must not change files."),
        NodeConfigField("maxTurns", "integer", required: false, "Limit on the agent's turns; leave out for no limit."),
        NodeConfigField("continuesSessionOf", "node id", required: false, "The id of an earlier Prompt on the path to this node whose conversation this step continues instead of starting fresh. Both must be in lanes or both outside them, and a session can be continued by only one step."),
    ]

    /// The description of one kind. Exhaustive: no default.
    public static func info(for kind: NodeKind) -> NodeTypeInfo {
        switch kind {
        case .flowInput:
            return NodeTypeInfo(
                key: "flowInput", title: "Flow input",
                summary: "A value the person gives when the flow is launched, such as an issue number or a feature description. Its output is that value (for source githubIssue, the issue's title and body, fetched with gh). Wire it into the nodes that use it, or reference it by name in a prompt. It has no inputs. A flow may have any number of them.",
                fields: [
                    NodeConfigField("name", "string", "The input's name, shown at launch and used by `mflow launch --set name=value`. Letters, digits and _ ; it may not be \"repo\"."),
                    NodeConfigField("source", "object", "Where the value comes from; an object with one key, never a bare string: " + EnumFieldDoc.flowInputSource.formsText + "."),
                    NodeConfigField("binding", "object", required: false, defaultValue: "{\"exposed\":{}}", "Where the value comes from; an object with one key: " + EnumFieldDoc.flowInputBinding.formsText + "."),
                ],
                example: node("issue", "Issue", .flowInput(FlowInputConfig(name: "issue", source: .githubIssue))))
        case .repo:
            return NodeTypeInfo(
                key: "repo", title: "Repo",
                summary: "The git repository the run works in. Every flow needs exactly one. Its output is the repository path, available as {repo} when wired into a prompt or command. Runs happen in worktrees of this repo, never in its checkout. It has no inputs.",
                fields: [
                    NodeConfigField("mode", "object", "Which repository; an object with one key, never a bare string: " + EnumFieldDoc.repoMode.formsText + "."),
                ],
                example: node("repo", "Repo", .repo(RepoConfig(mode: .exposed(default: nil)))))
        case .prompt:
            return NodeTypeInfo(
                key: "prompt", title: "Prompt",
                summary: "Runs an AI agent (Claude Code, or a local model) in the run's worktree with the given instruction. The agent may edit files if allowedTools lets it. Its output is its final reply, which downstream nodes get as {name} through a wire. Inputs: every {name} in the prompt must be fed by a wire from another node, or by a value in the node's `inputs` map. With two or more candidates it fans out: the node and everything after it, up to a judge or pick, run once per lane, each in its own worktree and branch. A flow can have at most one fan-out. An agent that asks a question pauses the run until a person answers.",
                fields: promptFields,
                example: node("plan", "Plan", .prompt(PromptConfig(
                    model: "opus",
                    prompt: "Read this GitHub issue and the code in this repository ({repo}), then write a short numbered plan to fix it. Do not edit files.\n\nIssue:\n{issue}",
                    candidates: [], allowedTools: ["Read", "Grep", "Glob", "Bash(git log:*)", "Bash(git diff:*)"], maxTurns: nil)),
                    x: 264, y: 140))
        case .shell:
            return NodeTypeInfo(
                key: "shell", title: "Shell",
                summary: "Runs a shell command with /bin/sh in the run's worktree (inside a lane, that lane's worktree). It runs on the user's machine with their permissions, so keep it to what the flow needs. Each {name} is replaced by the input's value quoted as one shell word, so never put quotes around it. Its output is \"exit <code>\" followed by the last lines of the command's output. The node succeeds whatever the exit code: a non-zero exit does not fail it or stop the run, and later nodes just see \"exit 1\" and the output in their input. Use a Gate when a failing command must count as failure. Only a command that cannot be started fails the node. Inputs come from wires or the `inputs` map.",
                fields: [
                    NodeConfigField("command", "string", "The command line, run by /bin/sh -c."),
                    NodeConfigField("fixAttempts", "integer", required: false, defaultValue: "0", "Unused by a Shell node; leave it out."),
                ],
                example: node("lint", "Lint", .shell(ShellConfig(command: "swiftlint --quiet")), x: 504, y: 185))
        case .gate:
            return NodeTypeInfo(
                key: "gate", title: "Gate",
                summary: "A shell command that must succeed, such as the test suite. Runs like a Shell node, but unlike a Shell node a non-zero exit counts as failure. Inside lanes it marks each candidate's gate as passed or failed (a failing candidate stays visible and the judge and the person see the result) instead of stopping the run. When fixAttempts is above 0 and the command fails, the agent that wrote the candidate is sent back with the failure output and the gate runs again, up to that many times. Outside lanes a failing gate stops the run. Place it after the Prompt whose work it checks.",
                fields: [
                    NodeConfigField("command", "string", "The command line, run by /bin/sh -c. Exit status 0 means passed."),
                    NodeConfigField("fixAttempts", "integer", required: false, defaultValue: "0", "How many times a failure may send the writing agent back to fix it before the gate gives up."),
                ],
                example: node("gate", "swift test", .gate(ShellConfig(command: "swift test", fixAttempts: 2)), x: 744, y: 185))
        case .mcpTool:
            return NodeTypeInfo(
                key: "mcpTool", title: "MCP Tool",
                summary: "Calls one tool on another MCP server, with no AI in between (like a Shell node, it is deterministic). The server is looked up by name when the node runs, in the repo's .mcp.json and the user's ~/.claude.json (stdio and http servers; no OAuth or SSE). Its output is the tool's text result (structured content is appended as JSON); a tool that reports an error fails the node. It acts on whatever that server can reach, outside this machine too, so use only servers and tools the flow needs. Placeholders {name} work only inside string values of the arguments JSON, never in keys; a string that is exactly one placeholder and whose value is a number, true/false, object or array is sent as that JSON value, otherwise as text. Inputs come from wires or the `inputs` map. It runs once, or once per lane inside lanes, and uses no agent session.",
                fields: [
                    NodeConfigField("server", "string", "The server's name as written in .mcp.json or ~/.claude.json, such as \"github\"."),
                    NodeConfigField("tool", "string", "The tool's name on that server."),
                    NodeConfigField("arguments", "string", defaultValue: "\"{}\"", "The tool's arguments as JSON object text (a string containing JSON, so quotes inside are escaped). {name} placeholders in string values are filled when the node runs; {{ writes a literal {."),
                    NodeConfigField("timeoutSeconds", "integer", required: false, defaultValue: "120", "How long the whole call may take before the node fails."),
                ],
                example: node("mcp", "Look up issue", .mcpTool(MCPToolConfig(
                    server: "github", tool: "get_issue", arguments: "{\"issue_number\": \"{issue}\"}")), x: 504, y: 90))
        case .review:
            return NodeTypeInfo(
                key: "review", title: "Review",
                summary: "An agent reads each candidate's diff and, if it finds problems, sends the writing agent back to fix them, then reviews again. Place it in the lanes after every gate and before the judge; it needs a fan-out, and a flow can have only one Review. No Prompt may come after it. In the review prompt {diff} is the candidate's diff; other {name} inputs come from wires or `inputs`. The reviewer ends its reply with `VERDICT: approve` or `VERDICT: changes` (the engine asks for this itself).",
                fields: [
                    NodeConfigField("agent", "object", "A Prompt's settings (model, prompt, candidates, allowedTools, ...) for the reviewer. Use candidates [] and read-only tools. Include {diff} in the prompt."),
                    NodeConfigField("fixAttempts", "integer", required: false, defaultValue: "1", "How many times the review may send the writing agent back."),
                ],
                example: node("review", "Review", .review(ReviewConfig()), x: 984, y: 185))
        case .judge:
            return NodeTypeInfo(
                key: "judge", title: "Judge",
                summary: "An agent that compares the candidates after the lanes finish and recommends one. It runs once, outside the lanes, so it needs a fan-out upstream. {candidates} in its prompt becomes one section per lane with its result; other {name} inputs come from wires or `inputs`. It should end its reply with a line `RECOMMEND: <lane>`. The recommendation is shown to the person at the pick; it never merges anything. Wire the last lane node (a Gate or Review) into it.",
                fields: promptFields,
                example: node("judge", "Recommend", .judge(PromptConfig(
                    model: "opus",
                    prompt: "You are judging candidate fixes for this issue. Prefer candidates whose tests pass, then the smallest correct diff. Explain briefly, then end with a final line `RECOMMEND: <lane>`.\n\nIssue:\n{issue}\n\nCandidates:\n{candidates}",
                    candidates: [], allowedTools: ["Read"], maxTurns: nil)), x: 984, y: 90))
        case .group:
            return NodeTypeInfo(
                key: "group", title: "Group",
                summary: "Calls a group defined once in the flow's top-level `groups` list, like calling a function. The group has parameters (the values wired into it), a body of nodes and wires, and one return node; this node's inputs are the group's parameter names, and its output is the return node's output. Wire into it with `input` set to a parameter name, or give the parameter a value in this node's `inputs` map, exactly as for any node. Use it to run the same few steps in several places. Before the flow is checked or run, every call is replaced by a copy of the body (nodes get ids like `call.inner`), so a run shows ordinary steps titled \"<call title> › <inner title>\". Only the settings below go in the node; the group itself goes in `groups` (see the flow guide).",
                fields: [
                    NodeConfigField("group", "group id", "The id of an entry in the flow's `groups` list."),
                ],
                example: node("group1", "Group 1", .group(GroupCallConfig(group: "group1")), x: 504, y: 270))
        case .pick:
            return NodeTypeInfo(
                key: "pick", title: "You pick",
                summary: "Pauses the run until a person chooses the winning candidate. Choosing merges that lane into the base branch, or, when the flow has an Open PR node, pushes it and opens a pull request. Put it after the judge (wire the judge into it so the recommendation is shown). It has no settings and no inputs of its own.",
                fields: [],
                example: node("pick", "You pick", .pick, x: 984, y: 330))
        case .openPR:
            return NodeTypeInfo(
                key: "openPR", title: "Open PR",
                summary: "After the person picks, pushes the picked branch to GitHub and opens a pull request instead of merging locally. This acts outside the machine (it needs gh and pushes a branch). A flow can have only one, and it needs a Pick node somewhere before it; wire the pick into it.",
                fields: [
                    NodeConfigField("draft", "boolean", required: false, defaultValue: "true", "Whether the pull request is opened as a draft."),
                ],
                example: node("openpr", "Open PR", .openPR(OpenPRConfig(draft: true)), x: 1224, y: 330))
        }
    }

    /// The nodes of `flow` that act on the machine or outside it, so a person should read them before approving.
    /// Nodes inside a group's body count, once per call, with the ID and title they have when the flow runs
    /// (`call.inner`, "Call title › Inner title"). Works on a flow that does not validate.
    public static func riskyNodes(in flow: Flow) -> [Node] {
        func risky(_ nodes: [Node], idPrefix: String, titlePrefix: String, visiting: [GroupID]) -> [Node] {
            nodes.flatMap { node -> [Node] in
                switch node.kind {
                case .shell, .gate, .openPR, .mcpTool:
                    var copy = node
                    copy.id = NodeID(rawValue: idPrefix + node.id.rawValue)
                    copy.title = titlePrefix + node.title
                    return [copy]
                case .group(let call):
                    guard let def = flow.group(call.group), !visiting.contains(def.id) else { return [] }
                    return risky(def.nodes, idPrefix: idPrefix + node.id.rawValue + String(NodeID.expansionSeparator),
                                 titlePrefix: titlePrefix + node.title + " › ", visiting: visiting + [def.id])
                case .flowInput, .repo, .prompt, .judge, .pick, .review: return []
                }
            }
        }
        return risky(flow.nodes, idPrefix: "", titlePrefix: "", visiting: [])
    }

    /// How a flow file is laid out, with the rules a model needs that are not per node.
    public static let flowGuide: String = """
    A flow is a directed acyclic graph of nodes joined by wires. Author it as JSON, the same JSON MetalFlow saves in a .flow file. \
    Either the whole file or just the flow object is accepted:

    {"formatVersion":1,"flow":{"name":"My flow","nodes":[...],"wires":[...],"notes":[]}}

    name: shown in the app; proposing again under the same name replaces your earlier proposal.
    nodes: each is {"id","title","kind","position":{"x","y"},"inputs"} (inputs is optional). id is unique and uses only letters, digits, _ and -. \
    kind is {"<key>":{"_0":{...settings}}} with the key and settings from list_node_types; a node without settings is {"pick":{}}. \
    position is where it sits on the canvas; lay nodes out left to right, about 240 apart.
    wires: {"from":"<node id>","to":"<node id>","input":"<name>"} carries the output of from into the placeholder {name} of to. \
    A wire also orders execution when the target's text does not mention its name (the usual way to feed a Judge or a Pick).
    Placeholders: {name} in a Prompt's prompt, a Shell/Gate command or a Judge/Review prompt is replaced when the node runs. \
    Write {{ for a literal {. In an MCP Tool, placeholders go only inside string values of its arguments JSON. In a shell command each value is quoted as one shell word for you. Every placeholder needs exactly one source: \
    a wire into it, or an entry in the node's `inputs` map, whose values are objects with one key: \(EnumFieldDoc.nodeInput.formsText). \
    Both is an error, and neither is an error. Special placeholders: {candidates} in a Judge, {diff} in a Review. A Repo node wired in gives {repo}.
    groups: optional list of group definitions, each {"id":"group1","name":"Build","nodes":[...],"wires":[...],"parameters":[{"name":"plan","targets":[{"node":"<body node id>","input":"<placeholder>"}]}],"returns":"<body node id>"}. \
    A group works like a function and is used by a `group` node ({"group":{"_0":{"group":"group1"}}}) that can appear any number of times. \
    Its body is ordinary nodes and wires (ids unique inside the group). A parameter is a value wired into the call node: a wire into the call with `input` set to the parameter name \
    (or an entry in the call node's `inputs`) is delivered to every target {node,input}, which is a placeholder of a body node. \
    `returns` is the one body node whose output the call node outputs. A body may hold only Prompt steps without candidates, Shell, Gate and MCP Tool nodes, and calls of other groups; \
    never Flow input, Repo, Judge, You pick, Open PR, Review or a fan-out. A group cannot call itself, even through another group. \
    A Gate in a group should check an agent in the same group. Every call is replaced by a copy of the body before the flow is checked or run.
    Lanes: a Prompt with two or more candidates fans the flow out. Everything downstream of it runs once per lane until a Judge, Pick or Open PR. \
    Wiring from a lane node to a node outside the lanes (the Judge) gathers every lane's output. A flow has at most one fan-out, and a Judge needs one upstream.
    A flow needs exactly one Repo node; use mode exposed (a flow you propose is saved in the library, not in a repo).
    notes: optional canvas stickies, ignored when running. Leave empty.
    Order of a typical flow: flowInput and repo, then Prompt (plan), Prompt with candidates (implement), Gate, optional Review, Judge, Pick, optional Open PR.
    Use get_flow on a built-in flow to see a complete worked example, validate_flow to check yours, and propose_flow to hand it to a person.
    """
}
