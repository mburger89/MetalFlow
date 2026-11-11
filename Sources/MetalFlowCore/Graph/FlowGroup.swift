import Foundation

/// Stable identifier of a group definition within a flow: `group1`, `group2`, ...
public struct GroupID: RawRepresentable, Codable, Hashable, Sendable, ExpressibleByStringLiteral {
    public var rawValue: String
    /// Creates an ID from its string form.
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Creates an ID from a string literal.
    public init(stringLiteral value: String) { self.rawValue = value }
    /// Decodes from a single string value.
    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }
    /// Encodes as a single string value.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// An input of a node: the place inside a group where a parameter's value goes.
public struct WireTarget: Codable, Hashable, Sendable {
    public var node: NodeID
    /// The placeholder name in `node`.
    public var input: String
    /// Creates a target.
    public init(node: NodeID, input: String) {
        self.node = node
        self.input = input
    }
}

/// One value a group takes, like a function parameter.
public struct GroupParameter: Codable, Hashable, Sendable {
    /// The name of the input the group's call node has.
    public var name: String
    /// Where the value goes inside the body. Every target receives it.
    public var targets: [WireTarget]
    /// Creates a parameter.
    public init(name: String, targets: [WireTarget]) {
        self.name = name
        self.targets = targets
    }
}

/// A group defined once in a flow and called by `.group` nodes: a name, parameters, a body of nodes and wires, and
/// the one body node whose output is the group's return value. A run never sees a group (see `Flow.expanded()`).
public struct GroupDef: Codable, Hashable, Sendable {
    public var id: GroupID
    public var name: String
    public var nodes: [Node]
    public var wires: [Wire]
    public var parameters: [GroupParameter]
    /// The body node whose output a call returns.
    public var returns: NodeID
    /// Creates a group.
    public init(id: GroupID, name: String, nodes: [Node], wires: [Wire], parameters: [GroupParameter], returns: NodeID) {
        self.id = id
        self.name = name
        self.nodes = nodes
        self.wires = wires
        self.parameters = parameters
        self.returns = returns
    }
}

/// Configuration of a group call node.
public struct GroupCallConfig: Codable, Hashable, Sendable {
    public var group: GroupID
    /// Creates a configuration.
    public init(group: GroupID) { self.group = group }
}

extension Node {
    /// Whether this node may sit in a group body: a Prompt with no fan-out, Shell, Gate, MCP Tool, or a group call.
    public var canBeGrouped: Bool {
        switch kind {
        case .prompt(let c): return c.candidates.count <= 1
        case .shell, .gate, .mcpTool, .group: return true
        case .flowInput, .repo, .judge, .pick, .openPR, .review: return false
        }
    }
}

extension Flow {
    /// The group with the given ID, if any.
    public func group(_ id: GroupID) -> GroupDef? { groups.first { $0.id == id } }

    /// The call nodes of the flow itself that call `id`.
    public func calls(of id: GroupID) -> [Node] {
        nodes.filter { if case .group(let c) = $0.kind { c.group == id } else { false } }
    }

    /// How many call nodes use group `id`, in the flow and in the bodies of its groups.
    public func callCount(of id: GroupID) -> Int {
        let inBodies = groups.reduce(0) { total, def in
            total + def.nodes.filter { if case .group(let c) = $0.kind { c.group == id } else { false } }.count
        }
        return calls(of: id).count + inBodies
    }

    /// The group `id` is a call of, when node `id` is a call node.
    public func callee(of id: NodeID) -> GroupDef? {
        guard case .group(let c)? = node(id)?.kind else { return nil }
        return group(c.group)
    }

    /// The smallest `group<n>` that no group uses.
    public func nextGroupID() -> GroupID {
        var n = 1
        while groups.contains(where: { $0.id.rawValue == "group\(n)" }) { n += 1 }
        return GroupID(rawValue: "group\(n)")
    }

    /// "Group N" with the smallest N that no group uses as its name.
    public func nextGroupName() -> String {
        var n = 1
        while groups.contains(where: { $0.name == "Group \(n)" }) { n += 1 }
        return "Group \(n)"
    }
}
