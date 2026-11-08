import Foundation

/// How to reach one MCP server that another tool configured.
public struct MCPServerConfig: Sendable, Equatable {
    public enum Transport: Sendable, Equatable {
        case stdio(command: String, args: [String], env: [String: String])
        case http(url: URL, headers: [String: String])
        /// A server this version cannot talk to (SSE, or an unrecognised type); the text says why.
        case unsupported(String)
    }

    public var name: String
    public var transport: Transport

    public init(name: String, transport: Transport) {
        self.name = name
        self.transport = transport
    }
}

/// The servers found for a repo, with the files that could not be read.
public struct MCPServerCatalog: Sendable, Equatable {
    public var servers: [String: MCPServerConfig]
    /// One line per configuration file that exists but could not be read as JSON.
    public var problems: [String]

    public init(servers: [String: MCPServerConfig] = [:], problems: [String] = []) {
        self.servers = servers
        self.problems = problems
    }

    /// Server names, sorted.
    public var names: [String] { servers.keys.sorted() }

    /// The server called `name`, or the reason there is none.
    public func server(named name: String) throws -> MCPServerConfig {
        if let server = servers[name] { return server }
        throw MCPError.unknownServer(name, problems: problems)
    }

    /// Reads the user's Claude Code configuration, at run time. In the order they are applied, later ones replacing
    /// a server of the same name:
    /// 1. `~/.claude.json` top-level `mcpServers` (the user's servers);
    /// 2. the repo's `.mcp.json` (`mcpServers`);
    /// 3. `~/.claude.json` `projects[<repo path>].mcpServers` (the user's servers for this project).
    /// `${VAR}` and `${VAR:-default}` in commands, arguments, env values, URLs and headers are expanded from `environment`.
    public static func load(repo: URL?, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> MCPServerCatalog {
        var catalog = MCPServerCatalog()
        func read(_ url: URL) -> [String: Any]? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                catalog.problems.append("\(url.lastPathComponent) is not a JSON object")
                return nil
            }
            return object
        }
        func add(_ block: Any?) {
            guard let servers = block as? [String: Any] else { return }
            for (name, value) in servers {
                guard let entry = value as? [String: Any] else { continue }
                catalog.servers[name] = parse(name: name, entry, environment: environment)
            }
        }
        let user = read(home.appendingPathComponent(".claude.json"))
        add(user?["mcpServers"])
        if let repo {
            add(read(repo.appendingPathComponent(".mcp.json"))?["mcpServers"])
            if let projects = user?["projects"] as? [String: Any] {
                let wanted = [repo.path, repo.standardizedFileURL.path, repo.resolvingSymlinksInPath().path]
                for (path, value) in projects.sorted(by: { $0.key < $1.key }) {
                    let normalised = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                    if wanted.contains(path) || wanted.contains(normalised), let project = value as? [String: Any] {
                        add(project["mcpServers"])
                    }
                }
            }
        }
        return catalog
    }

    static func parse(name: String, _ entry: [String: Any], environment: [String: String]) -> MCPServerConfig {
        func expand(_ text: String) -> String { expandVariables(in: text, environment: environment) }
        func strings(_ value: Any?) -> [String] { (value as? [Any])?.compactMap { $0 as? String }.map(expand) ?? [] }
        func table(_ value: Any?) -> [String: String] {
            (value as? [String: Any])?.compactMapValues { ($0 as? String).map(expand) } ?? [:]
        }
        let type = (entry["type"] as? String)?.lowercased()
        let command = entry["command"] as? String
        if type == nil || type == "stdio" {
            if let command {
                return MCPServerConfig(name: name, transport: .stdio(
                    command: expand(command), args: strings(entry["args"]), env: table(entry["env"])))
            }
            if type == nil, let url = entry["url"] as? String { return http(name, url, entry, expand, table) }
            return MCPServerConfig(name: name, transport: .unsupported("MCP server \(name) has no command"))
        }
        switch type {
        case "http", "streamable-http", "streamablehttp":
            guard let url = entry["url"] as? String else {
                return MCPServerConfig(name: name, transport: .unsupported("MCP server \(name) has no url"))
            }
            return http(name, url, entry, expand, table)
        case "sse":
            return MCPServerConfig(name: name, transport: .unsupported(
                "MCP server \(name) uses SSE, which MetalFlow does not support; use stdio or http"))
        default:
            return MCPServerConfig(name: name, transport: .unsupported(
                "MCP server \(name) has the unsupported type \(type ?? "")"))
        }
    }

    private static func http(_ name: String, _ url: String, _ entry: [String: Any], _ expand: (String) -> String,
                             _ table: (Any?) -> [String: String]) -> MCPServerConfig {
        guard let parsed = URL(string: expand(url)), let scheme = parsed.scheme, scheme.hasPrefix("http") else {
            return MCPServerConfig(name: name, transport: .unsupported("MCP server \(name) has an invalid url"))
        }
        return MCPServerConfig(name: name, transport: .http(url: parsed, headers: table(entry["headers"])))
    }

    /// Replaces `${VAR}` and `${VAR:-default}`; an unset variable without a default becomes empty.
    static func expandVariables(in text: String, environment: [String: String]) -> String {
        guard text.contains("${") else { return text }
        var out = ""
        var rest = Substring(text)
        while let start = rest.range(of: "${") {
            out += rest[rest.startIndex..<start.lowerBound]
            guard let end = rest[start.upperBound...].firstIndex(of: "}") else {
                out += rest[start.lowerBound...]
                return out
            }
            let body = String(rest[start.upperBound..<end])
            if let split = body.range(of: ":-") {
                let value = environment[String(body[body.startIndex..<split.lowerBound])]
                out += (value?.isEmpty == false ? value : nil) ?? String(body[split.upperBound...])
            } else {
                out += environment[body] ?? ""
            }
            rest = rest[rest.index(after: end)...]
        }
        return out + rest
    }
}
