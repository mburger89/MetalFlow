# MetalFlow MCP Server Implementation Plan

> **For agentic workers:** Implement task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `mflow mcp` runs MetalFlow as an MCP server over stdio. An MCP client such as Claude Code can then list flows and runs, start a run, watch it, and do everything a person does at a "needs you" point: answer, follow up, resume, pick, keep a branch, discard and cancel.

**Architecture:** This is a new subcommand in the existing `mflow` target. A small hand-written JSON-RPC 2.0 / MCP layer (no new package dependency) reads newline-delimited JSON from stdin and writes responses to stdout. It owns one long-lived `RunEngine`, built exactly as `mflow` builds it today. Runs execute inside the server process for as long as it lives, as they do inside a following `mflow` command. Tool calls return straight away with the run's state. Only `wait_for_run` blocks, and it has a time limit.

**Tech Stack:** Swift 6.1, Foundation `JSONSerialization` / `Codable`, Swift Testing. No MetalUI and no new dependencies.

**Spec:** None. The user asked for "an MCP for this app" and skipped the design questions on 2026-11-08. The Decisions below are the planner's calls and are the authority.

## Decisions

1. **Direction: MetalFlow is the server.** Clients drive MetalFlow. Agent nodes using MCP servers is a different feature and out of scope. The `claude` CLI agents already pick up the user's own MCP config.
2. **Transport: stdio only**, using newline-delimited JSON-RPC 2.0 messages. Protocol version `2025-06-18`. If the client asks for an older version that is listed in a small supported set (`2025-06-18`, `2025-03-26`, `2024-11-05`), echo it back; otherwise reply with `2025-06-18`. Capabilities: `tools` only (`listChanged: false`). No resources, prompts or sampling in v1.
3. **stdout is the protocol.** Everything else, including engine logs and diagnostics, goes to stderr. Nothing in the `mcp` path may `print`.
4. **One engine per server.** It is built like the existing commands: the same `RunStore(root: storeRoot())`, `AgentRouter` with Claude plus local sessions, `maxSessions` from settings and the PATH from `ExecutableResolver`. `engine.restore()` runs at startup. Before any tool that acts on a run, call `engine.reload(id)` (or `discover()` for lists) so the server sees runs started or changed by the app or another `mflow`.
5. **Non-blocking tools.** `launch_run`, `answer`, `follow_up`, `resume_run` and `pick` start the work and return the run summary straight away. The pass keeps running in the server. `wait_for_run(run_id, timeout_seconds)` blocks until the run settles (needs you, completed, failed or cancelled) or the timeout passes. The default timeout is 120 s, clamped to 1 to 600. It returns the summary with `"settled": true/false`. Settling uses the engine's existing `waitUntilSettled`, raced against the timeout.
6. **Locks.** A run that this server is driving holds the run lock, exactly as a following `mflow` does, so the app shows it as running elsewhere. A tool on a run that is locked by another process returns a tool error (`isError: true`) saying so. That's the engine's `runBusy`, mapped through `failureReport`-style text.
7. **Shutdown.** On stdin EOF, SIGTERM, SIGINT or SIGHUP, every run this server is driving is stopped the way `mflow`'s Ctrl-C stops it (look at `follow` in `Commands.swift`). A run that has had a follow-up is suspended, and any other run is cancelled. Then the process exits 0. Pick, discard and keep_branch finish before shutdown proceeds. Reuse `uninterruptible`'s idea: the shutdown waits for any in-flight must-finish tool.
8. **Errors.** Protocol problems (bad JSON, unknown method, missing params) are JSON-RPC errors (`-32700`, `-32601`, `-32602`). Domain failures (unknown run, refused follow-up, launch validation, runBusy) are tool results with `isError: true` and the same human text `mflow` prints. Notifications (no `id`) get no reply. `notifications/initialized` and `notifications/cancelled` are accepted and ignored.
9. **Output shape.** Each tool result has one `text` content item holding a readable summary, plus `structuredContent` with the same data as JSON. Each tool declares an `outputSchema` only where the shape is stable (run summary, run list, flow list). The run summary reuses `runSummary(_:)` for the text. The JSON is a new `RunSnapshot` struct: id, title, status, flow name, repo, created time, nodes (key, kind, state, needs-you reason if any, cost), lanes (id, gate passed, review passed), recommendation, pull request URL, total cost, and `running_elsewhere`.
10. **Tool set (names snake_case, every input field documented in the inputSchema):**
    - `list_flows`: the built-ins, library flows and known-repo flows (from `FlowCatalog.entries`), each with name, location, whether it needs a repo, and its launch inputs (name, label, required).
    - `list_runs` (optional `status` filter): newest first.
    - `get_run(run_id)`
    - `launch_run(flow, repo?, inputs?: {name: value})`. `flow` is a name or a file path, resolved with `selectFlow`. `repo` defaults to nothing: a flow that needs a repo and gets none fails with the flow's own message. Values go through `launchValues`. There is no cwd fallback, because a server's cwd is meaningless.
    - `answer(run_id, node, reply, allow_tools?)`
    - `follow_up(run_id, node, message)`
    - `resume_run(run_id)`
    - `pick(run_id, lane)`: when the flow opens a PR, the pass continues in the server, and the result says so. `wait_for_run` then shows the PR URL.
    - `keep_branch(run_id, lane, name)`
    - `discard_run(run_id)`
    - `cancel_run(run_id)`: only for a run this server is driving. Otherwise it's an error.
    - `retry_node(run_id, node)`
    - `get_diff(run_id, lane)`: `engine.laneDiff`, truncated to 200 KB with a note.
    - `wait_for_run(run_id, timeout_seconds?)`
    Tool `annotations`: `readOnlyHint` on list/get/diff/wait, and `destructiveHint` on discard_run, cancel_run and pick.
11. **Node keys** use the existing `NodeKey(description:)` format (`node` or `node@lane`), the same as `mflow`.
12. **Docs.** Add an `mcp` line to `usageText` and a README section: `claude mcp add metalflow -- <path>/mflow mcp`, plus a note that runs only advance while a client keeps the server alive.

## Global Constraints

- Work in the worktree `/Users/maxburger/Developer/MetalFlow/.claude/worktrees/mcp-server` (branch `mcp-server`, from `finish-v1-design` b8b7c2e). Don't touch other checkouts. Don't push.
- Test command (zsh, literal flags): `swift test --no-parallel -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`. Redirect long runs to a file and read the summary. Record the baseline counts first: Core 546, Kit 540, mflow 70.
- No attribution lines in commits. Commit messages are short and plain, and say what the change does.
- Read first: `Sources/mflow/main.swift`, `Sources/mflow/Commands.swift` (`follow`, `selectFlow`, `launchValues`, `runSummary`, `failureReport`, `handleSignals`, `uninterruptible`), `Sources/MetalFlowCore/Run/RunEngine.swift` and its extensions, `Sources/MetalFlowCore/Graph/FlowCatalog.swift`, `FlowLaunch.swift`, and `Tests/mflowTests/*`.
- To keep it testable, split the protocol from I/O: an `MCPServer` type that takes a request as `Data` and returns the response `Data?`, with tool handlers written against a small protocol `MCPBackend` that the real engine adapter implements and a test fake implements too. Test the stdio loop once end to end by spawning the built `mflow mcp` binary.

## Task 1: Protocol core

**Files:** `Sources/mflow/MCP/JSONRPC.swift`, `Sources/mflow/MCP/MCPServer.swift`, `Tests/mflowTests/MCPProtocolTests.swift`.

- [ ] JSON-RPC message parsing and encoding: request, notification, response, error. `id` may be a string or a number and is echoed back exactly.
- [ ] `initialize` (decision 2), `ping`, `tools/list`, `tools/call` dispatch to a tool registry, and the notifications from decision 8.
- [ ] Tool registry: name, description, inputSchema, optional outputSchema and annotations, and an async handler `([String: Any]) async throws -> ToolResult`. Before calling the handler, check required arguments and their basic types (string, object, array of strings, integer) against the schema. A missing or wrong argument is a `-32602` error.
- [ ] Tests: initialize handshake and version negotiation, unknown method, bad JSON, a notification gets no reply, tools/list shape, an argument check failure, and a handler that throws a domain error producing `isError: true`.
- [ ] Commit.

## Task 2: Tools against a backend

**Files:** `Sources/mflow/MCP/MCPBackend.swift` (the protocol plus the `RunSnapshot` and `FlowSummary` Codable types), `Sources/mflow/MCP/MetalFlowTools.swift` (the tool definitions from decision 10), `Sources/mflow/MCP/EngineBackend.swift` (the real adapter over `RunEngine`), `Tests/mflowTests/MCPToolTests.swift` with a fake backend.

- [ ] Every tool from decision 10, with clear descriptions written for a model reader: say what the tool does, when to use it, and that runs advance only while the server lives, so call `wait_for_run` to see progress.
- [ ] `EngineBackend` implements decisions 4 to 7: reload or discover before acting, track which runs this server drives, a non-blocking start, and `wait_for_run` with the clamped timeout.
- [ ] Map errors through the same text as `failureReport`.
- [ ] Tests with the fake backend: each tool's argument mapping and result text/structuredContent, `wait_for_run` timeout clamping, and `cancel_run` refused for a run this server isn't driving.
- [ ] Engine-backed tests using the fakes that `mflowTests` or `MetalFlowCoreTests` already use (stub agent, temp git repo), where they exist and are cheap: launch a tiny flow through `EngineBackend`, `wait_for_run` until it settles, and `get_run` shows it. If no cheap fake exists in mflowTests, add only what's needed and say so.
- [ ] Commit.

## Task 3: stdio loop, shutdown, docs

**Files:** `Sources/mflow/MCP/StdioTransport.swift`, `Sources/mflow/main.swift` (the `mcp` command, handled before the switch, since the server builds the engine itself and never returns a following exit code), `Sources/mflow/Commands.swift` (usage), `README.md`, and `Tests/mflowTests/MCPStdioTests.swift`.

- [ ] Read stdin line by line on a background task. Handle requests concurrently, so a blocking `wait_for_run` doesn't hold up `get_run`. Serialise writes to stdout so each message is written whole and flushed. Make stdout fully buffered or unbuffered as long as each message is flushed.
- [ ] Shutdown as in decision 7.
- [ ] `commandLineProblem` and the usage text accept `mcp` with no arguments.
- [ ] Stdio test: spawn the built `mflow` with `mcp` and `METALFLOW_HOME` set to a temp dir, send initialize, initialized, tools/list and list_runs, check the responses, close stdin, and check that it exits 0 promptly.
- [ ] README section (decision 12).
- [ ] Full suite green. Commit.

## Added 2026-11-08: node catalog and proposed flows

The user asked that an LLM using the server can list the available nodes and generate flows for a human to review. Planner's calls:

13. **One node catalog in Core.** Add `NodeCatalog` in `Sources/MetalFlowCore/Graph/NodeCatalog.swift`. For every `NodeKind` case it gives the kind's file key (`prompt`, `shell`, …), a title, a one-paragraph description written for a model (what it does, which inputs and outputs it has, where it may go: in lanes or not, how many per flow), its config fields (name, type, required, default, meaning), and one complete example node in the exact flow-file JSON shape. Keep it next to `NodeKind`, with a test that fails when a `NodeKind` case has no catalog entry: switch over a sample of every case, so adding a kind without a catalog entry won't compile. The Studio palette keeps its own labels; don't touch it in this task.
14. **Flows are authored in the native file format.** It's the same JSON that `FlowFile.save` writes, including the `{"prompt":{"_0":{…}}}` shape, so there's one schema and no translation layer. `list_node_types` returns the catalog. `get_flow(flow)` returns any catalog flow's file JSON to use as a worked example. There's also a top-level flow-shape description: name, nodes, wires, inputs, notes, and how templates like `{{issue}}` and upstream outputs work. Read `Template.swift` and the built-ins to describe these exactly.
15. **`validate_flow(flow_json)`** decodes and runs `Flow.validate()`. It returns `ok`, or every problem it can find, each with the `message(for:)` text and the node id. Decoding errors name the JSON path. If `validate()` only reports the first error, report that one; don't rewrite validation.
16. **Generated flows are proposals, never live.** `propose_flow(flow_json, summary)` validates first and refuses an invalid flow, returning the problems. A valid flow is written to `<store>/proposed/<slug>.flow`, using `FlowCatalog.newFileURL`/`slug`, plus a sidecar `<slug>.proposal.json` holding `summary`, the client's name (from `initialize`'s `clientInfo.name`) and the time. Proposing again with the same flow name replaces that proposal, so a model can revise. Proposed flows are **not** in `FlowCatalog.entries`, so neither `launch_run` nor the app can run one until a human approves it. `list_proposals` and `withdraw_proposal(name)` round this out.
17. **Human review happens in Studio.** Studio gets a "Proposed" group in its flow list (or the same place library flows are listed; follow the existing UI). Opening a proposal shows the flow on the canvas with a banner: "Proposed by <client>: <summary>", plus **Approve** and **Reject**. The banner warns, listing the nodes by title, when the flow contains Shell, Gate, Open PR or MCP Tool nodes, since those act on the machine or outside it. The human may edit before approving. Approve saves the flow into the library through the existing save path (`prepareForSave`, `UniqueIdentifiers.dedupe` on clashes) and deletes the proposal files. Reject deletes them. MetalUI gaps go to the MetalUI session; don't patch MetalUI.

## Task 4: Node catalog and flow authoring tools

**Files:** `Sources/MetalFlowCore/Graph/NodeCatalog.swift`, `Sources/MetalFlowCore/Graph/FlowProposals.swift` (store paths, write/list/withdraw/approve/reject, sidecar Codable), the mflow tools (`list_node_types`, `get_flow`, `validate_flow`, `propose_flow`, `list_proposals`, `withdraw_proposal`), and tests in Core and mflow.

- [ ] Decisions 13–16. The tool descriptions must tell the model the workflow: read `list_node_types` and an example with `get_flow`, then `validate_flow`, then `propose_flow`; a human approves it in the MetalFlow app before it can run.
- [ ] Core tests: every built-in flow round-trips through the catalog examples' shape, i.e. each catalog example decodes as a `Node`; propose, revise, list, withdraw, approve and reject on a temp store; and a proposal isn't listed by `FlowCatalog.entries`.
- [ ] mflow tests through the fake backend for the new tools.
- [ ] Full suite green. Commit.

## Task 5: Review proposals in Studio

**Files:** the Studio flow list and loading (`AppModel+Studio.swift`, `StudioView.swift`, `FlowDraft.swift`), a banner view, and Kit tests.

- [ ] Decision 17. Proposals are discovered with the same polling or refresh the flow list already uses. A proposal written while the app is open appears without a relaunch.
- [ ] Kit tests: a proposal shows up, the banner text and warning list are right, Approve lands the flow in the library and removes the proposal, Reject removes it, and editing then approving saves the edits.
- [ ] Full suite green. Commit.

## Task 6 (controller): live check

Register the server with `claude` in a throwaway config (`claude -p --mcp-config <file>` with the built `mflow mcp`), using a temp `METALFLOW_HOME` and a cheap model copy of a flow against the `mburger89/metalflow-e2e` repo. The check: list the flows, launch, wait, answer or pick if asked, and confirm with `mflow show`. Write `docs/notes/e2e-2026-11-08-mcp.md`. Budget about $1.
