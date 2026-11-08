import Foundation
import MetalFlowCore
import MetalUI

/// The Open Flow panel (⌘O): a layer over the window with the catalog's flow files and Cancel.
/// MetalUI has no sheet, so this is an in-window overlay. Clicking outside it, or Escape, cancels.
struct OpenFlowPanel: Component {
    let model: AppModel
    @FocusState var focused: Bool

    var content: some ElementGroup {
        ZStack {
            Palette.chrome.opacity(0.6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture { model.hideOpenFlow() }
            VStack(alignment: .leading, spacing: Spacing.md) {
                Text("Open flow").font(size: 15).foregroundColor(Palette.text)
                if model.catalog.isEmpty {
                    Text("No flows").foregroundColor(Palette.muted)
                        .accessibilityIdentifier("openFlow.empty")
                } else {
                    let ids = UniqueIdentifiers.dedupe(model.catalog.map(Self.identifier(of:)))
                    ForEach(Array(zip(model.catalog, ids)), id: \.0.id) { entry, id in
                        Button(LaunchBar.title(of: entry)) { model.chooseEntry(entry) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier(id)
                    }
                }
                if !model.proposals.isEmpty {
                    Text("Proposed").font(size: 12).foregroundColor(Palette.muted)
                        .accessibilityIdentifier("openFlow.proposed")
                    let ids = UniqueIdentifiers.dedupe(model.proposals.map { "openFlow.proposed.\($0.slug)" })
                    ForEach(Array(zip(model.proposals, ids)), id: \.0.slug) { proposal, id in
                        Button(Self.title(of: proposal)) { model.openProposal(proposal) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier(id)
                    }
                }
                Button("Cancel") { model.hideOpenFlow() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("openFlow.cancel")
            }
            .padding(Edges(all: Spacing.lg))
            .frame(width: Pixels(420))
            .background(Palette.panel)
            .roundedBorder(Palette.line, radius: 14)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("openFlow.panel")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focused($focused)
        .onKeyPress(.escape) { model.hideOpenFlow(); return .handled }
        .task { focused = true }
    }
}

extension OpenFlowPanel {
    /// "Flow name · by claude-code" for a proposal row.
    static func title(of proposal: Proposal) -> String {
        proposal.client.map { "\(proposal.flowName) \u{00B7} by \($0)" } ?? proposal.flowName
    }

    /// `openFlow.builtin` for the default built-in, `openFlow.builtin.<slug of its name>` for the others, otherwise
    /// `openFlow.<file name>`; the panel suffixes repeats (see `UniqueIdentifiers`).
    static func identifier(of entry: FlowEntry) -> String {
        if let file = entry.file { return "openFlow.\(file.lastPathComponent)" }
        if entry.name == BuiltinFlows.all.first?.name { return "openFlow.builtin" }
        return "openFlow.builtin.\(FlowCatalog.slug(entry.name))"
    }
}
