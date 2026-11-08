# MCP Tool Node Implementation Plan

> **For agentic workers:** Implement task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A new flow node, **MCP Tool**, calls one tool on another MCP server with arguments built from the flow's inputs and upstream outputs. The tool's text result becomes the node's output for later nodes. It's deterministic (no LLM in between), like a Shell node.

**Architecture:** An MCP client in `MetalFlowCore` reuses the JSON-RPC types from the server work (`Sources/MetalFlowCore/MCP/JSONRPC.swift`). A new `NodeKind.mcpTool(MCPToolConfig)` runs in the engine next to Shell. Servers come from the user's existing Claude Code configuration, so there's no new settings screen. Studio gets a palette entry and inspector fields.

**Builds on:** `docs/superpowers/plans/2026-11-08-mcp-server.md` (same branch `mcp-server`). Start after its Task 5 is merged on the branch, because the node catalog (decision 13 there) must include this kind.

**Spec:** None. The user asked on 2026-11-08 for "a node to call other mcp's in flows" and skipped the design questions. The Decisions are the planner's calls.

## Decisions

1. **Config:** `MCPToolConfig { server: String, tool: String, arguments: String, timeoutSeconds: Int? }`. `arguments` is JSON object text. Placeholders (`{{name}}`, using the same names and lookup as `Template.fill` does for Shell and Prompt nodes) may appear **only inside JSON string values**. Parse the JSON first, then fill placeholders inside each string value, recursively, so a substituted value can never break the JSON or inject keys. If a string value is exactly one placeholder and the value parses as JSON (number, bool, object or array), use that JSON value; otherwise use the text. Validation rejects arguments that aren't a JSON object, and unknown placeholder names, the same way Prompt templates are checked.
2. **Where servers come from:** first the run repo's `.mcp.json` (`mcpServers`), then the user's `~/.claude.json` top-level `mcpServers`, then that file's `projects[<repo path>].mcpServers`. On a name clash, the project-level one wins. Read them at run time, not at save time. Env values get `${VAR}` expansion from MetalFlow's shell environment, as Claude Code does. An unknown server name fails the node with "No MCP server named X in .mcp.json or ~/.claude.json".
3. **Transports in v1:** `stdio` (`command`, `args`, `env`) and `http` (streamable HTTP with static `headers`, no OAuth). An `sse` server, or a server that needs OAuth, fails the node with a clear message. Treat `type` missing plus `command` present as stdio.
4. **Call lifecycle:** each node run starts a fresh client: spawn or connect, `initialize` (protocol `2025-06-18`, `clientInfo` `MetalFlow`), `notifications/initialized`, `tools/call`, then shut down. For stdio that means closing stdin and terminating after 2 s if needed. Use the existing `ProcessRunner`/`ExecutableResolver` for spawning and PATH. The timeout defaults to 120 s. Cancelling the run cancels the call, kills the child and sends `notifications/cancelled`. No pooling or reuse across nodes in v1.
5. **Result:** the `text` items of the result's `content`, joined with blank lines, become the node output. If `structuredContent` is present, it's appended as pretty JSON in a fenced block. Non-text items are summarised in one line each (`[image, image/png, 12 KB]`). If `isError: true`, the node fails with that text. Protocol errors also fail the node. The output is stored like a Shell node's.
6. **Engine behaviour:** an MCP Tool node behaves like a Shell node for state, retry, cost (always $0), logs and the session limit. It doesn't count against the Claude session limit. It may appear anywhere a Shell node may, including inside lanes. In a lane it runs once per lane with that lane's values. It has no fix attempts.
7. **Studio:** a palette entry "MCP Tool" in the same group as Shell. The inspector has a Server picker (names from decision 2 for the flow's repo when known, plus free text), a Tool field, an Arguments editor (monospace, multi-line) and a Timeout field. Add a **"Load tools"** button that connects to the chosen server and lists its tools (`tools/list`) to pick from. Picking a tool fills the Tool field and pre-fills Arguments with a skeleton from the tool's `inputSchema` (required properties with empty strings or zero values). Errors show inline. The node card shows `server · tool`. MetalUI gaps go to the MetalUI session.
8. **Run view:** the step shows the output like a Shell step's, and its log shows the request arguments after substitution.
9. **mflow / MCP server:** nothing new beyond the catalog entry (decision 13 of the server plan) and making sure `validate_flow`/`propose_flow` accept the kind. In Studio's proposal banner (server plan, decision 17), MCP Tool nodes are already listed among the warnings.
10. **Out of scope:** letting Prompt nodes (Claude agents) use MCP servers, resources, prompts, sampling, OAuth and SSE.

## Global Constraints

Same as the server plan: the worktree `.claude/worktrees/mcp-server`, the test command, no attribution lines, no push. The baseline is the count at the start of this plan's Task 1. Read `Flow.swift` (`NodeKind` coding), `FlowValidation.swift`, `Template.swift`, `RunEngine+Nodes.swift` (the Shell path), `ProcessRunner`, and the Studio palette and inspector files first.

## Task 1: MCP client in Core

**Files:** `Sources/MetalFlowCore/MCP/MCPClient.swift`, `MCPServerConfig.swift` (decision 2's loading), `StdioMCPTransport.swift`, `HTTPMCPTransport.swift`, and `Tests/MetalFlowCoreTests/MCPClientTests.swift`.

- [ ] Config loading with all the precedence and expansion rules, tested on temp files.
- [ ] The client handshake, `tools/list` and `tools/call` against an in-process fake transport, plus one stdio test against a tiny fake server script (a shell or python script in Fixtures, or `mflow mcp` itself if that's simpler and fast). Test the timeout and cancellation.
- [ ] HTTP transport tested against a local `URLProtocol` stub, covering both JSON and `text/event-stream` responses and the `Mcp-Session-Id` header.
- [ ] Commit.

## Task 2: The node in the engine

**Files:** `Flow.swift` (the kind and coding), `FlowValidation.swift`, `NodeCatalog.swift` (its entry), `RunEngine+Nodes.swift` (or a new `RunEngine+MCPTool.swift`), the argument filling (decision 1), and tests.

- [ ] Decisions 1, 5, 6 and 8. A flow file without the new kind still decodes, and old files are unchanged.
- [ ] Engine tests with a fake client factory injected into `RunEngine` (add an init parameter with a real default): success output, isError, timeout, cancel, a lane run, and argument substitution including the escaping cases.
- [ ] Commit.

## Task 3: Studio

- [ ] Decision 7. Kit tests: palette add, inspector edits saved, Load tools with a fake lister, the skeleton pre-fill and the card text.
- [ ] Full suite green. Commit.

## Task 4 (controller): live check

A small flow: Text input → MCP Tool against a real local stdio server (e.g. `@modelcontextprotocol/server-everything`'s `echo`, or `mflow mcp`'s own `list_flows`) → Prompt (haiku) summarising the output. Run it from the app and from `mflow`, and note the result in `docs/notes/e2e-2026-11-08-mcp-node.md`.
