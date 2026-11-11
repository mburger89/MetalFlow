import Foundation

/// A problem found in a flow that a model wrote.
public struct FlowProblem: Sendable, Equatable {
    /// The node it concerns, when it concerns one.
    public var node: String?
    public var message: String

    public init(node: String? = nil, message: String) {
        self.node = node
        self.message = message
    }
}

/// Decoding and checking flows that arrive as JSON text.
public enum FlowAuthoring {
    /// Decodes flow JSON (a whole file or a bare flow). On failure the problem names the JSON path.
    public static func decode(_ data: Data) -> (flow: Flow?, problems: [FlowProblem]) {
        do { return (try FlowFile.decode(data), []) } catch let error as DecodingError {
            return (nil, [FlowProblem(message: describe(error))])
        } catch let error as FlowFile.LoadError {
            return (nil, [FlowProblem(message: error.localizedDescription)])
        } catch {
            return (nil, [FlowProblem(message: "not valid JSON: \(error.localizedDescription)")])
        }
    }

    /// Every problem that stops the flow from being saved and launched. `Flow.prepared()` stops at its first error,
    /// so a flow with several problems reports them one fix at a time; the launch rules are checked once it passes.
    public static func problems(in flow: Flow) -> [FlowProblem] {
        let prepared: PreparedFlow
        do { prepared = try flow.prepared() } catch {
            return [FlowProblem(node: node(of: error)?.rawValue, message: flow.message(for: error))]
        }
        do { _ = try prepared.launchFields(location: .library(file: URL(fileURLWithPath: "/proposed.flow"))) } catch {
            return [FlowProblem(message: flow.message(for: error))]
        }
        return []
    }

    private static func node(of error: FlowError) -> NodeID? {
        switch error {
        case .invalidNodeID(let id), .duplicateNode(let id), .duplicateInput(let id, _), .nestedFanOut(let id),
             .multipleFanOuts(let id), .judgeWithoutFanOut(let id), .unboundInput(let id, _), .inputBoundTwice(let id, _),
             .openPRWithoutPick(let id), .multipleOpenPRs(let id), .reviewOutsideCandidates(let id), .multipleReviews(let id),
             .reviewBeforeGate(let id), .agentAfterReview(let id), .badSessionSource(let id), .sessionScopeMismatch(let id),
             .sessionContinuedTwice(let id), .badMCPArguments(let id), .unknownGroup(let id, _),
             .forbiddenInGroup(_, let id), .gateFixesOutsideGroup(let id):
            return id
        case .groupRecursion, .groupParameterWithoutTargets, .groupTargetNotInBody, .duplicateGroupParameter,
             .groupReturnNotInBody, .emptyGroup, .duplicateGroup, .invalidGroupID:
            return nil
        case .cycle(let ids): return ids.first
        case .danglingWire(let wire): return wire.from
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            let parts = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            return parts.isEmpty ? "(top level)" : String(parts.drop { $0 == "." })
        }
        switch error {
        case .keyNotFound(let key, let context):
            return "missing key '\(key.stringValue)' at \(path(context))"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            return "\(context.debugDescription) at \(path(context))"
        @unknown default:
            return error.localizedDescription
        }
    }
}

/// One flow a model proposed, waiting for a person.
public struct Proposal: Sendable, Equatable, Identifiable {
    public var id: String { slug }
    /// The file stem under the proposed folder.
    public var slug: String
    public var flowName: String
    public var summary: String
    /// The MCP client that proposed it, when it said.
    public var client: String?
    public var proposedAt: Date
    public var file: URL

    public init(slug: String, flowName: String, summary: String, client: String?, proposedAt: Date, file: URL) {
        self.slug = slug
        self.flowName = flowName
        self.summary = summary
        self.client = client
        self.proposedAt = proposedAt
        self.file = file
    }
}

/// Flows that a model wrote and a person has not approved yet. They live in `<store>/proposed`, never in the library,
/// so nothing can launch one: `FlowCatalog.entries` does not look there.
public struct FlowProposals: Sendable {
    public let directory: URL

    public init(root: URL) { directory = root.appendingPathComponent("proposed", isDirectory: true) }

    private struct Sidecar: Codable {
        var flowName: String
        var summary: String
        var client: String?
        var proposedAt: Date
    }

    private func flowFile(_ slug: String) -> URL { directory.appendingPathComponent("\(slug).flow") }
    private func sidecarFile(_ slug: String) -> URL { directory.appendingPathComponent("\(slug).proposal.json") }

    /// Writes the proposal. One with the same flow name is replaced, so a model can revise.
    @discardableResult
    public func propose(_ flow: Flow, summary: String, client: String?, now: Date = Date()) throws -> Proposal {
        let existing = list().first { $0.flowName == flow.name }
        let slug = existing?.slug ?? FlowCatalog.newFileURL(name: flow.name, in: directory).deletingPathExtension().lastPathComponent
        try FlowFile.save(flow, to: flowFile(slug))
        let sidecar = Sidecar(flowName: flow.name, summary: summary, client: client, proposedAt: now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(sidecar).write(to: sidecarFile(slug), options: .atomic)
        return Proposal(slug: slug, flowName: flow.name, summary: summary, client: client, proposedAt: now, file: flowFile(slug))
    }

    /// The pending proposals, newest first.
    public func list() -> [Proposal] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return urls.filter { $0.lastPathComponent.hasSuffix(".proposal.json") }.compactMap { url in
            let slug = String(url.lastPathComponent.dropLast(".proposal.json".count))
            guard FileManager.default.fileExists(atPath: flowFile(slug).path),
                  let data = try? Data(contentsOf: url), let sidecar = try? decoder.decode(Sidecar.self, from: data)
            else { return nil }
            return Proposal(slug: slug, flowName: sidecar.flowName, summary: sidecar.summary, client: sidecar.client,
                            proposedAt: sidecar.proposedAt, file: flowFile(slug))
        }.sorted { $0.proposedAt > $1.proposedAt }
    }

    /// The pending proposal whose flow name or slug is `name`.
    public func find(_ name: String) -> Proposal? {
        let all = list()
        return all.first { $0.flowName == name } ?? all.first { $0.slug == name }
    }

    /// Deletes a proposal's files (Reject, Withdraw).
    public func remove(_ proposal: Proposal) throws {
        for url in [flowFile(proposal.slug), sidecarFile(proposal.slug)] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Saves `flow` (the proposal as a person may have edited it) into `library` the way Save does, under a name that
    /// is not taken, then deletes the proposal. Returns the new file.
    @discardableResult
    public func approve(_ proposal: Proposal, flow: Flow, library: URL) throws -> URL {
        let target = FlowCatalog.newFileURL(name: flow.name, in: library)
        let (prepared, _) = FlowCatalog.prepareForSave(flow, destination: .library(file: target), origin: nil)
        try FlowFile.save(prepared, to: target)
        try remove(proposal)
        return target
    }
}

extension RunStore {
    /// The flows models have proposed and people have not yet approved: `<root>/proposed`.
    public var proposals: FlowProposals { FlowProposals(root: root) }
}
