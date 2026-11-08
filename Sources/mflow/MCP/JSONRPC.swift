import Foundation

/// A JSON value. `Sendable`, unlike `Any`, so tool arguments and results can cross tasks.
enum JSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
    var objectValue: [String: JSON]? { if case .object(let o) = self { return o } else { return nil } }
    var arrayValue: [JSON]? { if case .array(let a) = self { return a } else { return nil } }
    /// A whole number, from an `.int` or a `.double` with no fraction.
    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return d == d.rounded() && abs(d) < 9e15 ? Int(d) : nil
        default: return nil
        }
    }
    subscript(key: String) -> JSON? { objectValue?[key] }

    /// Converts a value produced by `JSONSerialization`.
    init(any: Any) {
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

    var foundationValue: Any {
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
    static func parse(_ data: Data) throws -> JSON {
        JSON(any: try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    /// Compact UTF-8 JSON on a single line (no newline inside, as the stdio transport needs).
    func encoded() -> Data {
        (try? JSONSerialization.data(withJSONObject: foundationValue, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]))
            ?? Data("null".utf8)
    }

    /// Encodes any `Encodable` into a JSON value.
    static func from<T: Encodable>(_ value: T, encoder: JSONEncoder = JSONEncoder()) -> JSON {
        guard let data = try? encoder.encode(value), let json = try? parse(data) else { return .null }
        return json
    }
}

/// The JSON-RPC 2.0 error codes the server uses.
enum JSONRPCCode {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
    static let internalError = -32603
}

/// A JSON-RPC request id: a string or a number, echoed back exactly as received.
typealias JSONRPCID = JSON

/// One incoming JSON-RPC message.
enum JSONRPCMessage {
    /// `id` is nil for a notification.
    case request(id: JSONRPCID?, method: String, params: JSON?)
    /// A response from the client to something we sent. The server sends no requests, so these are ignored.
    case response
    /// Why the line was not a message, and the id to answer it with (null when unknown).
    case invalid(code: Int, message: String, id: JSONRPCID?)

    static func parse(_ data: Data) -> JSONRPCMessage {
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

func jsonRPCResult(id: JSONRPCID, result: JSON) -> Data {
    JSON.object(["jsonrpc": .string("2.0"), "id": id, "result": result]).encoded()
}

func jsonRPCError(id: JSONRPCID?, code: Int, message: String) -> Data {
    JSON.object([
        "jsonrpc": .string("2.0"), "id": id ?? .null,
        "error": .object(["code": .int(code), "message": .string(message)]),
    ]).encoded()
}
