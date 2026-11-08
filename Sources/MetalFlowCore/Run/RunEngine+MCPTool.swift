import Foundation

extension RunEngine {
    /// Longest argument text written to a step's log.
    static let maxMCPLogCharacters = 2000

    /// Calls one tool on another MCP server. Like a Shell node it uses no agent session and costs nothing; there are
    /// no fix attempts, so any failure fails the node and Retry runs the call again.
    func runMCPTool(_ id: RunID, _ key: NodeKey, config: MCPToolConfig, plan: FlowPlan) async {
        guard let run = runs[id] else { return }
        func fail(_ message: String, output: String? = nil) {
            updateNode(id, key) { $0.appendLog("✕ " + message.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init)!) }
            finish(id, key, .failed(message), output: output)
        }
        let arguments: JSON
        do {
            arguments = MCPArguments.fill(try MCPArguments.parse(config.arguments), with: templateValues(id, key, plan: plan))
        } catch {
            return fail(error.localizedDescription)
        }
        let argumentText = String(decoding: arguments.encoded(), as: UTF8.self)
        let clipped = argumentText.count > Self.maxMCPLogCharacters
            ? String(argumentText.prefix(Self.maxMCPLogCharacters)) + "…" : argumentText
        updateNode(id, key) { $0.appendLog("▸ \(config.server) · \(config.tool) \(clipped)") }

        let server: MCPServerConfig
        do { server = try mcpServers(run.repo).server(named: config.server) } catch {
            return fail(error.localizedDescription)
        }
        do {
            let result = try await mcp.call(
                server: server, tool: config.tool, arguments: arguments,
                timeoutSeconds: config.effectiveTimeoutSeconds, directory: run.repo)
            if result.isError {
                let text = result.outputText
                return fail(text.isEmpty ? "The tool reported an error" : text, output: text)
            }
            finish(id, key, .succeeded, output: result.outputText)
        } catch {
            if error is CancellationError { finish(id, key, .failed("interrupted")) } else { fail(error.localizedDescription) }
        }
    }
}
