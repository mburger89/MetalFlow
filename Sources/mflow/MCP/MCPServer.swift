import Foundation
import os
import MetalFlowCore

/// The name an MCP client gave in `initialize`.
final class ClientName: Sendable {
    private let name = OSAllocatedUnfairLock<String?>(initialState: nil)
    var value: String? {
        get { name.withLock { $0 } }
        set { name.withLock { $0 = newValue } }
    }
}

/// What a tool returns: a readable text, optional structured data, and whether it is a domain failure.
struct ToolResult: Sendable {
    var text: String
    var structured: JSON?
    var isError = false

    static func failure(_ text: String) -> ToolResult { ToolResult(text: text, structured: nil, isError: true) }
}

/// A tool a client can call. `inputSchema` is a JSON Schema object; the server checks required arguments and their
/// basic types against it before calling `handler`.
struct MCPTool: Sendable {
    var name: String
    var description: String
    var inputSchema: JSON
    var outputSchema: JSON?
    var annotations: JSON?
    var handler: @Sendable ([String: JSON]) async throws -> ToolResult
}

/// An argument check that failed; becomes a JSON-RPC `-32602` error.
struct InvalidParams: Error { var message: String }

/// The MCP protocol over JSON-RPC 2.0, independent of any I/O: a request goes in as `Data`, the response comes out
/// as `Data` (nil for a notification, which gets no reply).
final class MCPServer: Sendable {
    static let latestVersion = "2025-06-18"
    static let supportedVersions: Set<String> = ["2025-06-18", "2025-03-26", "2024-11-05"]

    let name: String
    let version: String
    let instructions: String?
    let tools: [MCPTool]
    /// The text of a tool result for an error a handler threw.
    let errorText: @Sendable (Error) -> String
    /// Where the client's name from `initialize`'s `clientInfo` is kept, for tools that record who asked.
    let client: ClientName

    init(name: String, version: String, instructions: String? = nil, tools: [MCPTool], client: ClientName = ClientName(),
         errorText: @escaping @Sendable (Error) -> String = { $0.localizedDescription }) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.tools = tools
        self.client = client
        self.errorText = errorText
    }

    func handle(_ data: Data) async -> Data? {
        switch JSONRPCMessage.parse(data) {
        case .response:
            return nil
        case .invalid(let code, let message, let id):
            return jsonRPCError(id: id, code: code, message: message)
        case .request(let id, let method, let params):
            // A notification (no id) gets no reply, whatever it is: `notifications/initialized` and
            // `notifications/cancelled` are accepted and ignored.
            guard let id else { return nil }
            do {
                return jsonRPCResult(id: id, result: try await dispatch(method: method, params: params))
            } catch let e as InvalidParams {
                return jsonRPCError(id: id, code: JSONRPCCode.invalidParams, message: e.message)
            } catch let e as MethodNotFound {
                return jsonRPCError(id: id, code: JSONRPCCode.methodNotFound, message: e.message)
            } catch {
                return jsonRPCError(id: id, code: JSONRPCCode.internalError, message: error.localizedDescription)
            }
        }
    }

    private struct MethodNotFound: Error { var message: String }

    private func dispatch(method: String, params: JSON?) async throws -> JSON {
        switch method {
        case "initialize": return try initialize(params)
        case "ping": return .object([:])
        case "tools/list": return .object(["tools": .array(tools.map(Self.describe))])
        case "tools/call": return try await call(params)
        default: throw MethodNotFound(message: "method not found: \(method)")
        }
    }

    private func initialize(_ params: JSON?) throws -> JSON {
        guard case .object(let p)? = params else { throw InvalidParams(message: "initialize needs params") }
        if let name = p["clientInfo"]?["name"]?.stringValue, !name.isEmpty { client.value = name }
        let requested = p["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedVersions.contains($0) ? $0 : nil } ?? Self.latestVersion
        var result: [String: JSON] = [
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
            "serverInfo": .object(["name": .string(name), "version": .string(self.version)]),
        ]
        if let instructions { result["instructions"] = .string(instructions) }
        return .object(result)
    }

    private static func describe(_ tool: MCPTool) -> JSON {
        var o: [String: JSON] = [
            "name": .string(tool.name), "description": .string(tool.description), "inputSchema": tool.inputSchema,
        ]
        if let out = tool.outputSchema { o["outputSchema"] = out }
        if let a = tool.annotations { o["annotations"] = a }
        return .object(o)
    }

    private func call(_ params: JSON?) async throws -> JSON {
        guard case .object(let p)? = params, let toolName = p["name"]?.stringValue else {
            throw InvalidParams(message: "tools/call needs a tool name")
        }
        guard let tool = tools.first(where: { $0.name == toolName }) else {
            throw InvalidParams(message: "unknown tool '\(toolName)'")
        }
        var arguments: [String: JSON] = [:]
        switch p["arguments"] {
        case nil, .null?: break
        case .object(let o)?: arguments = o
        default: throw InvalidParams(message: "arguments must be an object")
        }
        try Self.check(arguments, against: tool.inputSchema, tool: tool.name)

        let result: ToolResult
        do { result = try await tool.handler(arguments) } catch {
            result = .failure(errorText(error))
        }
        var content: [String: JSON] = [
            "content": .array([.object(["type": .string("text"), "text": .string(result.text)])]),
            "isError": .bool(result.isError),
        ]
        if let structured = result.structured, !result.isError { content["structuredContent"] = structured }
        return .object(content)
    }

    /// Checks required arguments and the basic type of each declared one.
    static func check(_ arguments: [String: JSON], against schema: JSON, tool: String) throws {
        let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        for name in required where arguments[name] == nil || arguments[name] == .null {
            throw InvalidParams(message: "\(tool): missing required argument '\(name)'")
        }
        let properties = schema["properties"]?.objectValue ?? [:]
        for (name, value) in arguments {
            guard let declared = properties[name], let type = declared["type"]?.stringValue else { continue }
            if value == .null, !required.contains(name) { continue }
            guard matches(value, type: type, items: declared["items"]) else {
                throw InvalidParams(message: "\(tool): argument '\(name)' must be \(describe(type: type, items: declared["items"]))")
            }
        }
    }

    private static func matches(_ value: JSON, type: String, items: JSON?) -> Bool {
        switch type {
        case "string": return value.stringValue != nil
        case "integer": return value.intValue != nil
        case "number":
            switch value { case .int, .double: return true; default: return false }
        case "boolean":
            if case .bool = value { return true } else { return false }
        case "object": return value.objectValue != nil
        case "array":
            guard let array = value.arrayValue else { return false }
            guard let itemType = items?["type"]?.stringValue else { return true }
            return array.allSatisfy { matches($0, type: itemType, items: items?["items"]) }
        default: return true
        }
    }

    private static func describe(type: String, items: JSON?) -> String {
        switch type {
        case "array": return "an array" + (items?["type"]?.stringValue.map { " of \($0)s" } ?? "")
        case "integer": return "an integer"
        case "object": return "an object"
        default: return "a \(type)"
        }
    }
}
