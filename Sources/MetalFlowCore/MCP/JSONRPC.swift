import Foundation

/// A JSON value. `Sendable`, unlike `Any`, so tool arguments and results can cross tasks.
public enum JSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    public var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
    public var objectValue: [String: JSON]? { if case .object(let o) = self { return o } else { return nil } }
    public var arrayValue: [JSON]? { if case .array(let a) = self { return a } else { return nil } }
    /// A whole number, from an `.int` or a `.double` with no fraction.
    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return d == d.rounded() && abs(d) < 9e15 ? Int(d) : nil
        default: return nil
        }
    }
    public subscript(key: String) -> JSON? { objectValue?[key] }

    /// Converts a value produced by `JSONSerialization`.
    public init(any: Any) {
        switch any {
        case is NSNull: self = .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else if
                CFNumberIsFloatType(n) { self = .double(n.doubleValue) } else { self = .int(n.intValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map(JSON.init(any:)))
        case let o as [String: Any]: self = .object(o.mapValues(JSON.init(any:)))
        default: self = .null
        }
    }

    public var foundationValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return NSNumber(value: b)
        case .int(let i): return NSNumber(value: i)
        case .double(let d): return NSNumber(value: d)
        case .string(let s): return s
        case .array(let a): return a.map(\.foundationValue)
        case .object(let o): return o.mapValues(\.foundationValue)
        }
    }

    /// Parses one JSON document (any top-level value).
    public static func parse(_ data: Data) throws -> JSON {
        JSON(any: try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    /// Compact UTF-8 JSON on a single line (no newline inside, as the stdio transport needs).
    public func encoded() -> Data {
        (try? JSONSerialization.data(withJSONObject: foundationValue, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]))
            ?? Data("null".utf8)
    }

    /// Encodes any `Encodable` into a JSON value.
    public static func from<T: Encodable>(_ value: T, encoder: JSONEncoder = JSONEncoder()) -> JSON {
        guard let data = try? encoder.encode(value), let json = try? parse(data) else { return .null }
        return json
    }
}

/// The JSON-RPC 2.0 error codes the server uses.
public enum JSONRPCCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
}

/// A JSON-RPC request id: a string or a number, echoed back exactly as received.
public typealias JSONRPCID = JSON

/// One incoming JSON-RPC message.
public enum JSONRPCMessage {
    /// `id` is nil for a notification.
    case request(id: JSONRPCID?, method: String, params: JSON?)
    /// A response from the client to something we sent. The server sends no requests, so these are ignored.
    case response
    /// Why the line was not a message, and the id to answer it with (null when unknown).
    case invalid(code: Int, message: String, id: JSONRPCID?)

    public static func parse(_ data: Data) -> JSONRPCMessage {
        let json: JSON
        do { json = try JSON.parse(data) } catch {
            return .invalid(code: JSONRPCCode.parseError, message: "parse error: not valid JSON", id: nil)
        }
        guard case .object(let object) = json else {
            return .invalid(code: JSONRPCCode.invalidRequest, message: "invalid request: expected a JSON object", id: nil)
        }
        var id = object["id"]
        if let value = id {
            switch value {
            case .string, .int, .double: break
            default: id = nil
            }
        }
        guard let method = object["method"]?.stringValue else {
            if object["result"] != nil || object["error"] != nil { return .response }
            return .invalid(code: JSONRPCCode.invalidRequest, message: "invalid request: no method", id: id)
        }
        return .request(id: id, method: method, params: object["params"])
    }
}

public func jsonRPCResult(id: JSONRPCID, result: JSON) -> Data {
    JSON.object(["jsonrpc": .string("2.0"), "id": id, "result": result]).encoded()
}

public func jsonRPCError(id: JSONRPCID?, code: Int, message: String) -> Data {
    JSON.object([
        "jsonrpc": .string("2.0"), "id": id ?? .null,
        "error": .object(["code": .int(code), "message": .string(message)]),
    ]).encoded()
}

/// Newline-delimited framing for stdio: one JSON message per line, no newline inside a message.
public struct LineFraming: Sendable {
    private var buffer = Data()
    public init() {}

    /// Adds received bytes and returns the complete non-empty lines they finished (without the newline).
    public mutating func append(_ data: Data) -> [Data] {
        buffer.append(data)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            var line = buffer[buffer.startIndex..<newline]
            buffer = Data(buffer[buffer.index(after: newline)...])
            if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
            if !line.isEmpty { lines.append(Data(line)) }
        }
        return lines
    }

    /// What is left when the stream ends without a final newline (nil if nothing, or only whitespace).
    public mutating func finish() -> Data? {
        defer { buffer = Data() }
        let rest = buffer
        return rest.contains(where: { $0 != 0x20 && $0 != 0x0A && $0 != 0x0D && $0 != 0x09 }) ? rest : nil
    }

    /// A message ready to write: its bytes and one trailing newline.
    public static func frame(_ message: Data) -> Data { message + Data([UInt8(ascii: "\n")]) }
}
