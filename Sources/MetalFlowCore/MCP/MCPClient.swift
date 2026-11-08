import Foundation

/// Why a call to another MCP server failed.
public enum MCPError: Error, Equatable, Sendable {
    case unknownServer(String, problems: [String])
    case unsupported(String)
    case launchFailed(String)
    /// The server closed its output (or the process ended) before answering; carries the end of its stderr.
    case serverExited(String)
    case timedOut(seconds: Int)
    /// The server answered a request with a JSON-RPC error.
    case rpc(code: Int, message: String)
    case badResponse(String)
    case http(status: Int, detail: String)
    /// The tool ran and reported `isError`; carries its text.
    case toolFailed(String)
}

extension MCPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unknownServer(let name, let problems):
            let extra = problems.isEmpty ? "" : " (" + problems.joined(separator: "; ") + ")"
            return "No MCP server named \(name) in .mcp.json or ~/.claude.json" + extra
        case .unsupported(let message): return message
        case .launchFailed(let message): return "Could not start the MCP server: \(message)"
        case .serverExited(let tail):
            return "The MCP server ended before it answered" + (tail.isEmpty ? "" : ": " + tail)
        case .timedOut(let seconds): return "The MCP server did not answer within \(seconds) s"
        case .rpc(let code, let message): return "MCP error \(code): \(message)"
        case .badResponse(let message): return "The MCP server sent an unusable reply: \(message)"
        case .http(let status, let detail):
            if status == 401 || status == 403 {
                return "The MCP server refused access (HTTP \(status)); MetalFlow supports static headers only, not OAuth"
            }
            return "The MCP server answered HTTP \(status)" + (detail.isEmpty ? "" : ": " + detail)
        case .toolFailed(let text): return text
        }
    }
}

/// A tool a server offers.
public struct MCPToolInfo: Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSON

    public init(name: String, description: String = "", inputSchema: JSON = .object([:])) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    /// Arguments text to start from: the schema's required properties, each with an empty value of its type.
    public func argumentSkeleton() -> String {
        var skeleton: [String: JSON] = [:]
        let properties = inputSchema["properties"]?.objectValue ?? [:]
        for name in (inputSchema["required"]?.arrayValue ?? []).compactMap(\.stringValue) {
            switch properties[name]?["type"]?.stringValue {
            case "integer": skeleton[name] = .int(0)
            case "number": skeleton[name] = .int(0)
            case "boolean": skeleton[name] = .bool(false)
            case "array": skeleton[name] = .array([])
            case "object": skeleton[name] = .object([:])
            default: skeleton[name] = .string("")
            }
        }
        return JSON.object(skeleton).prettyPrinted()
    }
}

extension JSON {
    /// Indented, key-sorted JSON text.
    public func prettyPrinted() -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: foundationValue, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes, .fragmentsAllowed])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

/// What a tool call returned.
public struct MCPToolResult: Sendable, Equatable {
    public enum Item: Sendable, Equatable {
        case text(String)
        /// Anything that is not text, summarised in one line such as `[image, image/png, 12 KB]`.
        case other(String)
    }

    public var items: [Item]
    public var structured: JSON?
    public var isError: Bool

    public init(items: [Item], structured: JSON? = nil, isError: Bool = false) {
        self.items = items
        self.structured = structured
        self.isError = isError
    }

    /// Reads a `tools/call` result.
    public init(json: JSON) {
        var items: [Item] = []
        for part in json["content"]?.arrayValue ?? [] {
            let type = part["type"]?.stringValue ?? "unknown"
            switch type {
            case "text":
                items.append(.text(part["text"]?.stringValue ?? ""))
            case "image", "audio":
                let mime = part["mimeType"]?.stringValue ?? "unknown type"
                let bytes = (part["data"]?.stringValue?.utf8.count ?? 0) * 3 / 4
                items.append(.other("[\(type), \(mime), \(max(1, (bytes + 512) / 1024)) KB]"))
            case "resource":
                if let text = part["resource"]?["text"]?.stringValue { items.append(.text(text)) } else {
                    let uri = part["resource"]?["uri"]?.stringValue ?? ""
                    items.append(.other("[resource, \(uri)]"))
                }
            case "resource_link":
                items.append(.other("[resource_link, \(part["uri"]?.stringValue ?? "")]"))
            default:
                items.append(.other("[\(type)]"))
            }
        }
        var structured = json["structuredContent"]
        if case .null? = structured { structured = nil }
        self.init(items: items, structured: structured, isError: json["isError"] == .bool(true))
    }

    /// The node output: text items joined by blank lines, then summaries of the other items, then the structured
    /// content as pretty JSON in a fenced block.
    public var outputText: String {
        var blocks = items.map { item -> String in
            switch item {
            case .text(let t), .other(let t): return t
            }
        }
        if let structured { blocks.append("```json\n" + structured.prettyPrinted() + "\n```") }
        return blocks.joined(separator: "\n\n")
    }
}

/// Carries JSON-RPC over one connection to one server.
public protocol MCPTransport: Sendable {
    /// Connects (spawns the process); a transport is used once.
    func start() async throws
    /// Sends a request and returns the whole response object. Cancelling the caller abandons the wait.
    func request(_ message: JSON, id: Int) async throws -> JSON
    func notify(_ message: JSON) async throws
    /// The protocol version the server agreed to, for transports that must repeat it.
    func negotiated(protocolVersion: String) async
    /// Ends the connection and the server process, within about two seconds.
    func close() async
}

extension MCPTransport {
    public func negotiated(protocolVersion: String) async {}
}

/// One connection to a server, speaking the MCP client side.
public actor MCPClient {
    public static let protocolVersion = "2025-06-18"

    private let transport: any MCPTransport
    private var nextID = 1

    public init(transport: any MCPTransport) { self.transport = transport }

    /// Connects, sends `initialize` and `notifications/initialized`.
    public func start() async throws {
        try await transport.start()
        let result = try await request("initialize", .object([
            "protocolVersion": .string(Self.protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("MetalFlow"), "version": .string("1")]),
        ]))
        await transport.negotiated(protocolVersion: result["protocolVersion"]?.stringValue ?? Self.protocolVersion)
        try await transport.notify(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
    }

    /// Every tool the server lists, following pagination.
    public func listTools() async throws -> [MCPToolInfo] {
        var tools: [MCPToolInfo] = []
        var cursor: String?
        repeat {
            let result = try await request("tools/list", cursor.map { .object(["cursor": .string($0)]) })
            for tool in result["tools"]?.arrayValue ?? [] {
                guard let name = tool["name"]?.stringValue else { continue }
                tools.append(MCPToolInfo(
                    name: name, description: tool["description"]?.stringValue ?? "",
                    inputSchema: tool["inputSchema"] ?? .object([:])))
            }
            cursor = result["nextCursor"]?.stringValue
        } while cursor != nil
        return tools
    }

    /// Calls one tool. An `isError` result is returned, not thrown.
    public func callTool(name: String, arguments: JSON) async throws -> MCPToolResult {
        MCPToolResult(json: try await request("tools/call", .object(["name": .string(name), "arguments": arguments])))
    }

    public func close() async { await transport.close() }

    private func request(_ method: String, _ params: JSON?) async throws -> JSON {
        let id = nextID
        nextID += 1
        var message: [String: JSON] = ["jsonrpc": .string("2.0"), "id": .int(id), "method": .string(method)]
        if let params { message["params"] = params }
        let response: JSON
        do {
            response = try await transport.request(.object(message), id: id)
        } catch is CancellationError {
            // Detached, so the cancelled task does not cut the notice short.
            let transport = self.transport
            await Task.detached {
                try? await transport.notify(.object([
                    "jsonrpc": .string("2.0"), "method": .string("notifications/cancelled"),
                    "params": .object(["requestId": .int(id), "reason": .string("MetalFlow run cancelled")]),
                ]))
            }.value
            throw CancellationError()
        }
        if let error = response["error"] {
            throw MCPError.rpc(code: error["code"]?.intValue ?? 0, message: error["message"]?.stringValue ?? "unknown error")
        }
        guard let result = response["result"] else { throw MCPError.badResponse("no result for \(method)") }
        return result
    }
}

/// Calls tools on servers, one fresh connection per operation. The engine and Studio use this, so tests replace it.
public protocol MCPToolCaller: Sendable {
    func call(server: MCPServerConfig, tool: String, arguments: JSON, timeoutSeconds: Int) async throws -> MCPToolResult
    func listTools(server: MCPServerConfig, timeoutSeconds: Int) async throws -> [MCPToolInfo]
}

/// The real caller: connects over stdio or HTTP, does the handshake, runs the one operation and shuts down.
public struct LiveMCPToolCaller: MCPToolCaller {
    public typealias TransportFactory = @Sendable (MCPServerConfig, URL?) throws -> any MCPTransport

    private let makeTransport: TransportFactory
    private let workingDirectory: URL?

    /// `makeTransport` defaults to the stdio and HTTP transports; tests pass their own.
    public init(resolver: ExecutableResolver = ExecutableResolver(), workingDirectory: URL? = nil,
                makeTransport: TransportFactory? = nil) {
        self.workingDirectory = workingDirectory
        self.makeTransport = makeTransport ?? { server, directory in
            switch server.transport {
            case .stdio(let command, let args, let env):
                return StdioMCPTransport(command: command, arguments: args, environment: env, workingDirectory: directory, resolver: resolver)
            case .http(let url, let headers):
                return HTTPMCPTransport(url: url, headers: headers)
            case .unsupported(let message):
                throw MCPError.unsupported(message)
            }
        }
    }

    /// The same caller, running servers in `directory`.
    public func inDirectory(_ directory: URL?) -> LiveMCPToolCaller {
        LiveMCPToolCaller(workingDirectory: directory, makeTransport: makeTransport)
    }

    public func call(server: MCPServerConfig, tool: String, arguments: JSON, timeoutSeconds: Int) async throws -> MCPToolResult {
        try await withClient(server, timeoutSeconds) { try await $0.callTool(name: tool, arguments: arguments) }
    }

    public func listTools(server: MCPServerConfig, timeoutSeconds: Int) async throws -> [MCPToolInfo] {
        try await withClient(server, timeoutSeconds) { try await $0.listTools() }
    }

    private func withClient<T: Sendable>(_ server: MCPServerConfig, _ seconds: Int,
                                         _ body: @escaping @Sendable (MCPClient) async throws -> T) async throws -> T {
        let client = MCPClient(transport: try makeTransport(server, workingDirectory))
        do {
            let value = try await withMCPTimeout(seconds: seconds) {
                try await client.start()
                return try await body(client)
            }
            await client.close()
            return value
        } catch {
            await client.close()
            throw error
        }
    }
}

/// Runs `operation`, cancelling it and throwing `MCPError.timedOut` when it takes longer than `seconds`.
func withMCPTimeout<T: Sendable>(seconds: Int, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw MCPError.timedOut(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw CancellationError() }
        return first
    }
}
