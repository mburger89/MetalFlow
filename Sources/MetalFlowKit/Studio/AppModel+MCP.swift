import Foundation
import MetalFlowCore

extension AppModel {
    /// Reads the MCP server names for the open flow's repo, for the MCP Tool inspector's server picker.
    public func refreshMCPServers() async {
        guard let draft else { return }
        let names = await client.mcpServerNames(repo: draft.mcpRepo)
        if draft.mcpServerNames != names { draft.mcpServerNames = names }
    }

    /// Connects to the server an MCP Tool node names and lists its tools into `draft.mcpTools`; the inspector offers
    /// them. Errors show inline instead of as a banner.
    public func loadMCPTools(_ id: NodeID) {
        guard let draft, let config = draft.mcpConfig(id) else { return }
        let server = config.server.trimmingCharacters(in: .whitespaces)
        guard !server.isEmpty else {
            draft.mcpTools[id] = .failed("Choose a server first.")
            return
        }
        draft.mcpTools[id] = .loading
        let client = client, repo = draft.mcpRepo
        Task { [weak draft] in
            let state: MCPToolsState
            do { state = .loaded(try await client.mcpTools(server: server, repo: repo)) } catch {
                state = .failed(error.localizedDescription)
            }
            // The server may have been changed meanwhile; then the answer is for something else.
            guard let draft, draft.mcpConfig(id)?.server.trimmingCharacters(in: .whitespaces) == server,
                  draft.mcpTools[id] == .loading else { return }
            draft.mcpTools[id] = state
        }
    }
}
