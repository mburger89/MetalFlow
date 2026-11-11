# Node Groups Implementation Plan

> **For agentic workers:** Implement task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Select several nodes in Studio and press ⌘G to turn them into a **group**. A group works like a function: it has a name, parameters (the values wired into it), a body (the nodes) and one return value. It shows on the canvas as a single node, can be opened to edit its body, can be used again elsewhere in the same flow, and can be ungrouped with ⇧⌘G.

**Architecture:** Groups are defined once in the flow file (`Flow.groups`) and called by a new node kind, `.group(GroupCallConfig)`. Running a flow never sees a group: before validation and planning, `Flow.expanded()` inlines every call into ordinary nodes with namespaced ids, like a macro. That way the engine, runs, retry, follow-up, lanes, `mflow` and the MCP server work unchanged. Studio edits the unexpanded flow.

**Tech Stack:** Swift 6.1, Swift Testing, MetalUI (path dependency; never patch it, and report gaps to the MetalUI session).

**Spec:** None. On 2026-11-10 the user asked: "when I select multiple nodes and hit cmd + g it should put those nodes in a group", then "a group is like a function", and skipped the design questions. The Decisions below are the planner's calls.

## Decisions

1. **Model.**
   ```
   GroupID: like NoteID ("group1", "group2", ...)
   GroupDef { id: GroupID, name: String, nodes: [Node], wires: [Wire],
              parameters: [GroupParameter], returns: NodeID }
   GroupParameter { name: String, targets: [WireTarget] }   // where the value goes inside: (node, input) pairs
   NodeKind.group(GroupCallConfig { group: GroupID })
   Flow.groups: [GroupDef]   // decodeIfPresent ?? [], omitted from the file when empty (like notes)
   ```
   A call node's inputs are the group's parameter names. They're fed by wires (`Wire.input` = the parameter name) or by the call node's `inputs` map, exactly as for any node. The call node's output is the output of the body node `returns`.
2. **One return value.** Groups return one value, like a function. When ⌘G finds wires leaving the selection from more than one inner node, it refuses with a notice: "A group returns one value: only one of the selected nodes may feed nodes outside it." Several wires from the same inner node are fine.
3. **What may go in a group:** Prompt with no candidates (no fan-out), Shell, Gate, MCP Tool, and group calls (nesting is allowed). Flow input, Repo, Judge, Pick, Open PR, Review and fan-out Prompts may not. ⌘G refuses with a notice naming the first offending node. A Gate inside a group may only name a fixing agent inside the same group; validation checks this after expansion anyway. Recursion (a group calling itself, directly or through another group) is a validation error.
4. **Expansion** (`Flow.expanded() throws(FlowError) -> Flow`, in Core, with no file or engine knowledge):
   - Every call node `c` with group `g` is replaced by `g`'s body nodes, each with id `c.<innerID>` (`.` can't appear in user ids; check `isValidIdentifier`, `NodeKey(description:)` parsing and run-store paths accept it, and choose another separator if not), position irrelevant, and title `<call title> › <inner title>`.
   - Body wires are re-pointed to the new ids.
   - Each wire into `c` with input `p` becomes one wire per target of parameter `p`. A value from `c.inputs[p]` becomes an `inputs` binding on each target.
   - Each wire out of `c` becomes a wire from `c.<returns>`.
   - Nested calls are expanded recursively, giving ids like `c.d.x`.
   - Prompt `continuesSessionOf` inside the body is re-pointed to the expanded id.
   - `expanded()` is idempotent on a flow with no groups.
   - Validation, `FlowPlan`, launch fields, the run engine, `mflow`, the MCP server and NodeCatalog risk checks all use the expanded flow. Find every place that calls `validate()` or builds a plan from a `Flow` and make it go through one function (e.g. `Flow.prepared()` = expanded + validated), so nothing forgets. The run record stores the expanded flow, as it stores the flow today, so runs are self-contained.
5. **Errors.** New `FlowError` cases, each with `message(for:)` text and a node id where there is one: unknown group, recursion, a call missing a parameter value, a parameter with no targets, `returns` not in the body, a forbidden kind inside a body, and an empty group. Errors from the expanded flow name expanded ids; `message(for:)` turns `c.x` into "‹Group title› › ‹inner title›".
6. **⌘G in Studio** (canvas focused, two or more nodes selected; with one node selected it's still allowed): create a `GroupDef` from the selection.
   - **name:** "Group N", using the next free number.
   - **parameters:** one per distinct (outside source node, wire input name) pair coming in, named after the inner input name. Clashes are deduped with `-2`, `-3`, … in the style of `UniqueIdentifiers.dedupe`. Inner nodes' own `inputs` bindings stay inside the body.
   - **returns:** the single inner node with outgoing wires; with none, the last node in topological order of the selection.
   - Then replace the selection with one call node at the selection's bounding-box centre, rewire, and make it all **one undo step**. The new call node is selected and its title field focused for renaming. Notes fully inside the selection are left on the canvas.
7. **⇧⌘G ungroups** a selected call node. It inlines that one call back into the canvas: the body nodes are placed around the call's position, keeping their relative layout inside the group, with fresh unique ids. If the group has no other calls left, its definition is removed. One undo step.
8. **Opening a group:** double-click a call node, or press Return with one selected, to edit its body on the same canvas. A breadcrumb at the top ("‹Flow name› › ‹Group name›", where the flow name goes back up; Esc also goes back up) replaces the normal view. The body shows a **parameter node** per parameter on the left and a **Return** marker on the `returns` node.
   - Inside you can add, delete, move and rewire nodes, rename the group (breadcrumb text), and set the return node (inspector button "Return this value").
   - You can add a parameter by wiring from the parameter strip's "+" handle, and remove one by deleting its parameter node.
   - Edits change the definition, so every call updates. While editing, the inspector shows "Used N times in this flow".
   - Palette rules inside a body follow Decision 3: forbidden kinds are hidden.
9. **Reuse in the same flow.** The palette gets a "Groups" section listing the flow's groups. Adding one creates another call node. Copy/paste or duplicate of a call node, if the canvas has them, also makes another call.
10. **Card look.** A call node card shows the group name, "group" as its kind label, its parameter inputs as input ports, and a stacked-card edge to signal it holds several nodes. The inspector for a call shows the parameter list with bindings, like other nodes' inputs, plus an "Open group" button and a "Ungroup" button.
11. **Run view.** Expanded nodes appear as ordinary steps titled "‹Group› › ‹Inner›". No collapsing in v1, but steps from the same call are kept adjacent in the order the run view already uses.
12. **MCP server / NodeCatalog.** Add a catalog entry for `group` and a section in `flowGuide` describing `groups`, parameters, `returns` and the restrictions. `validate_flow`/`propose_flow` accept groups because they go through Decision 4's single path. `riskyNodes` looks inside group bodies and names risky inner nodes as "‹Group› › ‹Inner›". Update the enum-forms table if `GroupCallConfig` needs it.
13. **Out of scope:** sharing groups between flows (a group library), more than one return value, groups containing fan-out, judge, pick, review or Open PR, collapsing groups in the run view, and parameter default values.

## Global Constraints

- Work in the worktree `/Users/maxburger/Developer/MetalFlow/.claude/worktrees/node-groups` (branch `node-groups`, from `mcp-server` 97a3194). Builds resolve MetalUI through `../MetalUI`, an existing symlink in `.claude/worktrees`. Don't push. No attribution lines in commits.
- Test command, with output redirected to a file in the scratchpad `/private/tmp/claude-501/-Users-maxburger-Developer-MetalFlow/1cf0cf1a-439a-424b-b197-bd8d1120b4c7/scratchpad/`: `swift test --no-parallel -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`. Baseline: Core 616, Kit 562, mflow 120.
- Kit tests drive the UI the way the existing ones do (`window.runUntil`; element ids; wait on detached work with `runUntil`, never only `runUntilIdle`).
- Read first: `Flow.swift`, `FlowNote.swift` (how `notes` was added: Codable, omitted when empty, `droppingOrphanBindings`, prepareForSave/Copy), `FlowValidation.swift`, `FlowLaunch.swift`, `NodeCatalog.swift`, `FlowProposals.swift`, the `FlowDraft*` files, `CanvasView.swift` (key handling at about line 121), `CanvasSelection.swift`, `InspectorView.swift`, `PaletteView.swift` and `NodeCardView.swift`.

## Task 1: Core model and expansion

- [ ] Decisions 1, 4 and 5: types, Codable (old files decode unchanged, and `groups` is omitted when empty), `expanded()`, and the single prepared path used everywhere a flow is validated or planned.
- [ ] Tests: round-trip; expansion of one call; two calls of the same group (distinct ids, no shared state); nesting; recursion error; parameter fan-in to two targets; call `inputs` bindings; wires out of `returns`; `continuesSessionOf` inside a body; every error case; and an engine test running a flow with a group containing two Shell nodes, checking both steps run and the downstream node gets the return value.
- [ ] Commit.

## Task 2: Catalog and MCP

- [ ] Decision 12, with tests: catalog completeness still compiles; `validate_flow` on a flow with a group; risky inner nodes named.
- [ ] Commit.

## Task 3: Studio ⌘G and ⇧⌘G

- [ ] Decisions 2, 3, 6, 7, 10 (card and inspector without the open/edit part), and 9.
- [ ] Kit tests: ⌘G with a valid selection (one call node, rewired, undo restores it exactly, redo); each refusal notice; ⇧⌘G restores an equivalent graph; palette Groups section adds a second call; saving and reopening keeps the group.
- [ ] Commit.

## Task 4: Opening and editing a group

- [ ] Decisions 8 and 11.
- [ ] Kit tests: open by double-click and by Return; breadcrumb back and Esc; editing a body node changes what both calls run (check through `expanded()`); add and remove a parameter; set the return node; rename via the breadcrumb; forbidden kinds hidden in the palette.
- [ ] Full suite green. Commit.

## Task 5 (controller): live check

Build a flow in the real app with ⌘G around two steps, reuse the group twice, and run it with haiku and shell steps. Check the run view and an `mflow show`, then note the result in `docs/notes/e2e-2026-11-10-groups.md`. Then the user's on-screen check.
