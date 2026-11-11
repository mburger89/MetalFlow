import Foundation
import MetalFlowCore
import MetalUI

extension FlowDraft {
    /// The group whose body is open, if one is.
    var currentGroup: GroupDef? { scope.last.flatMap { fullFlow.group($0) } }

    /// Leaves the scopes whose group is gone (an undo took the group back, say).
    func dropStaleScope() {
        var kept = scope
        while let last = kept.last, fullFlow.group(last) == nil { kept.removeLast() }
        if kept != scope { changeScope(to: kept) }
    }

    // MARK: Opening

    /// Shows `path` on the canvas: clears the selection, remembers the view left and restores or fits the new one.
    private func changeScope(to path: [GroupID]) {
        commitNoteEdit()
        savedGeometry[scope] = geometry
        scope = path
        canvasSelection = CanvasSelection()
        lastEditName = nil
        titleFocusRequest = nil
        if let saved = savedGeometry[path] {
            geometry = saved
        } else if let canvasSize {
            geometry = CanvasGeometry().fit(flow, in: canvasSize)
        } else {
            geometry = CanvasGeometry()
        }
    }

    /// Opens the body of call node `id` on the canvas. False when `id` is not a call of a known group, or the group
    /// is open already.
    @discardableResult
    func openGroup(_ id: NodeID) -> Bool {
        guard let def = flow.callee(of: id), !scope.contains(def.id) else { return false }
        changeScope(to: scope + [def.id])
        return true
    }

    /// Opens the selected node when it is a call node (Return on the canvas).
    @discardableResult
    func openSelectedGroup() -> Bool {
        guard let id = selection else { return false }
        return openGroup(id)
    }

    /// Goes up one level: from a group's body to where it was opened.
    func closeScope() {
        guard !scope.isEmpty else { return }
        changeScope(to: Array(scope.dropLast()))
    }

    /// Goes up to `depth` levels open (0 is the top level).
    func closeScope(toDepth depth: Int) {
        guard depth >= 0, depth < scope.count else { return }
        changeScope(to: Array(scope.prefix(depth)))
    }

    // MARK: Grouping

    /// ⌘G: turns the selected nodes into a group and replaces them with one call node, as one undo step. The call
    /// node is selected and its title asked to take focus. Returns the notice to show when the selection cannot be
    /// grouped, and changes nothing then.
    @discardableResult
    func groupSelection() -> String? {
        commitNoteEdit()
        let before = flow
        let selected = before.nodes.filter { canvasSelection.nodes.contains($0.id) }
        let callID = uniqueID(prefix: "group")
        let rects = selected.map { geometry.nodeRect($0) }
        var position: CanvasPoint?
        if let first = rects.first {
            let minX = rects.reduce(first.x) { min($0, $1.x) }, minY = rects.reduce(first.y) { min($0, $1.y) }
            let maxX = rects.reduce(first.maxX) { max($0, $1.maxX) }, maxY = rects.reduce(first.maxY) { max($0, $1.maxY) }
            let size = geometry.nodeRect(Node(id: callID, title: "", kind: .group(GroupCallConfig(group: "x")), position: CanvasPoint(x: 0, y: 0)))
            position = CanvasPoint(x: ((minX + maxX - size.w) / 2).rounded(), y: ((minY + maxY - size.h) / 2).rounded())
        }
        do throws(GroupingRefusal) {
            var result = try before.grouping(canvasSelection.nodes, callID: callID, position: position)
            // The call stands where the returned node stood.
            if let current = scope.last, let i = result.flow.groups.firstIndex(where: { $0.id == current }),
               selected.contains(where: { $0.id == result.flow.groups[i].returns }) {
                result.flow.groups[i].returns = callID
            }
            let grouped = result.flow
            apply("group", coalescing: false) { $0 = grouped }
            canvasSelection = CanvasSelection(nodes: [callID])
            titleFocusRequest = callID
            return nil
        } catch {
            return before.notice(for: error)
        }
    }

    /// ⇧⌘G: replaces the selected call node with the nodes of its group, as one undo step, and selects them. False when
    /// the selection is not one call node.
    @discardableResult
    func ungroupSelection() -> Bool {
        commitNoteEdit()
        guard let id = selection, let def = flow.callee(of: id), let ungrouped = flow.ungrouping(id) else { return false }
        let existing = Set(flow.nodes.map(\.id))
        let added = ungrouped.nodes.map(\.id).filter { !existing.contains($0) }
        apply("ungroup", coalescing: false) { flow in
            flow = ungrouped
            // The inlined copy of the returned node returns, where the call did.
            if let current = scope.last, let i = flow.groups.firstIndex(where: { $0.id == current }),
               flow.groups[i].returns == id,
               let inner = added.first(where: { $0 == def.returns }) ?? added.first(where: { $0.rawValue.hasPrefix(def.returns.rawValue + "-") }) {
                flow.groups[i].returns = inner
            }
        }
        canvasSelection = CanvasSelection(nodes: Set(added))
        return true
    }

    /// Makes `id`, a node of the open group, the one it returns, as one undo step.
    func setReturn(_ id: NodeID) {
        guard let current = scope.last, flow.node(id) != nil, !id.isParameterNode else { return }
        apply("return \(id.rawValue)", coalescing: false) { flow in
            if let i = flow.groups.firstIndex(where: { $0.id == current }) { flow.groups[i].returns = id }
        }
    }

    /// How many call nodes use the open group (see `Flow.callCount(of:)`).
    var openGroupUses: Int { scope.last.map { fullFlow.callCount(of: $0) } ?? 0 }

    // MARK: Palette

    /// The groups the palette offers here: all of them at the top level; inside a group's body, those that cannot lead
    /// back to the open group (a group calling itself is a validation error).
    var callableGroups: [GroupDef] {
        guard let current = scope.last else { return fullFlow.groups }
        return fullFlow.groups.filter { !fullFlow.group($0.id, reaches: current) }
    }

    /// Adds a call of `group` centred on a canvas-local screen point (the canvas centre by default), as one undo step,
    /// and selects it. Nil when the group is unknown or cannot be called here.
    @discardableResult
    func addGroupCall(_ group: GroupID, centredAt point: ScreenPoint? = nil) -> NodeID? {
        guard let def = callableGroups.first(where: { $0.id == group }) else { return nil }
        let at = point ?? canvasSize.map { ScreenPoint(x: $0.width / 2, y: $0.height / 2) } ?? ScreenPoint(x: Pixels(0), y: Pixels(0))
        let centre = geometry.toCanvas(at)
        let id = uniqueID(prefix: "group")
        var node = Node(id: id, title: def.name, kind: .group(GroupCallConfig(group: group)), position: centre)
        let size = geometry.nodeRect(node)
        node.position = CanvasPoint(x: (centre.x - size.w / 2).rounded(), y: (centre.y - size.h / 2).rounded())
        let added = node
        apply("add \(id.rawValue)", coalescing: false) { $0.nodes.append(added) }
        selection = id
        return id
    }

    /// The palette's sections for what is open: the node kinds a body may hold (all of them at the top level), the
    /// callable groups, and at the top level Note.
    var paletteGroups: [(title: String, items: [PaletteEntry])] {
        var sections: [(title: String, items: [PaletteEntry])] = PaletteKind.groups.compactMap { group in
            let items = group.items.filter { scope.isEmpty || $0.allowedInGroup }.map(PaletteEntry.node)
            return items.isEmpty ? nil : (group.title, items)
        }
        let groups = callableGroups
        if !groups.isEmpty { sections.append(("GROUPS", groups.map { PaletteEntry.group($0.id, $0.name) })) }
        if scope.isEmpty { sections.append(("NOTES", [PaletteEntry.note])) }
        return sections
    }
}

extension PaletteKind {
    /// Whether a group body may hold this kind (Decision 3). A Prompt can still be given candidates in the inspector;
    /// validation then refuses the group.
    var allowedInGroup: Bool {
        switch self {
        case .prompt, .shell, .gate, .mcpTool: true
        case .flowInput, .repo, .judge, .pick, .openPR, .review: false
        }
    }
}
