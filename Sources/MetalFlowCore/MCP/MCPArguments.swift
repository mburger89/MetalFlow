import Foundation

/// The arguments of an MCP Tool node: JSON object text whose string values may hold `{name}` placeholders.
/// The JSON is parsed first and values are substituted inside the parsed strings, so a value can never break the
/// JSON or add keys.
public enum MCPArguments {
    public enum ParseError: Error, Equatable, LocalizedError {
        case notJSON
        case notAnObject

        public var errorDescription: String? {
            switch self {
            case .notJSON: return "the arguments are not valid JSON"
            case .notAnObject: return "the arguments must be a JSON object, such as {\"name\": \"value\"}"
            }
        }
    }

    /// Parses the argument text; it must be a JSON object.
    public static func parse(_ text: String) throws -> JSON {
        guard let json = try? JSON.parse(Data(text.utf8)) else { throw ParseError.notJSON }
        guard case .object = json else { throw ParseError.notAnObject }
        return json
    }

    /// Placeholder names in the string values (not the keys), in order, duplicates kept; empty when the text is
    /// not a JSON object.
    public static func placeholders(in text: String) -> [String] {
        guard let json = try? parse(text) else { return [] }
        var names: [String] = []
        func walk(_ value: JSON) {
            switch value {
            case .string(let s): names += Template.placeholders(in: s)
            case .array(let a): a.forEach(walk)
            case .object(let o): o.sorted { $0.key < $1.key }.forEach { walk($0.value) }
            default: break
            }
        }
        walk(json)
        return names
    }

    /// `arguments` with placeholders filled. A string that is exactly one placeholder and whose value is a JSON
    /// number, bool, object or array becomes that JSON value; every other string gets the value as text.
    public static func fill(_ arguments: JSON, with values: [String: String]) -> JSON {
        switch arguments {
        case .string(let s): return fillString(s, values)
        case .array(let a): return .array(a.map { fill($0, with: values) })
        case .object(let o): return .object(o.mapValues { fill($0, with: values) })
        default: return arguments
        }
    }

    private static func fillString(_ s: String, _ values: [String: String]) -> JSON {
        let names = Template.placeholders(in: s)
        if names.count == 1, s == "{\(names[0])}", let value = values[names[0]],
           let parsed = try? JSON.parse(Data(value.utf8)) {
            switch parsed {
            case .int, .double, .bool, .object, .array: return parsed
            case .string, .null: break
            }
        }
        return .string(Template.fill(s, with: values))
    }
}
