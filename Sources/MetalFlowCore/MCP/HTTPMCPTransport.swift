import Foundation
import os

/// Talks to an MCP server over streamable HTTP: each message is a POST, and the answer is JSON or an event stream.
/// Authentication is static headers only.
public final class HTTPMCPTransport: MCPTransport, @unchecked Sendable {
    private struct State {
        var sessionID: String?
        var protocolVersion: String?
    }

    private let url: URL
    private let headers: [String: String]
    private let session: URLSession
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `configuration` lets tests install a `URLProtocol` stub.
    public init(url: URL, headers: [String: String], configuration: URLSessionConfiguration = .ephemeral) {
        self.url = url
        self.headers = headers
        self.session = URLSession(configuration: configuration)
    }

    public func start() async throws {}

    public func negotiated(protocolVersion: String) async {
        state.withLock { $0.protocolVersion = protocolVersion }
    }

    private func makeRequest(method: String = "POST", body: JSON? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = body.encoded()
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (sessionID, version) = state.withLock { ($0.sessionID, $0.protocolVersion) }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        return request
    }

    private func check(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw MCPError.badResponse("not an HTTP response") }
        if let id = http.value(forHTTPHeaderField: "Mcp-Session-Id") { state.withLock { $0.sessionID = id } }
        return http
    }

    public func request(_ message: JSON, id: Int) async throws -> JSON {
        let (bytes, response) = try await session.bytes(for: makeRequest(body: message))
        let http = try check(response)
        guard (200..<300).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes { data.append(byte); if data.count > 500 { break } }
            throw MCPError.http(status: http.statusCode, detail: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if type.contains("text/event-stream") {
            var data: [String] = []
            // Split by hand: `bytes.lines` drops the blank lines that end an event.
            var current = Data()
            var lines: [String] = []
            func flush() { lines.append(String(decoding: current, as: UTF8.self)); current = Data() }
            for try await byte in bytes {
                if byte != UInt8(ascii: "\n") { current.append(byte); continue }
                flush()
                var line = lines.removeLast()
                if line.hasSuffix("\r") { line.removeLast() }
                if line.isEmpty {
                    if let found = try Self.response(withID: id, in: data.joined(separator: "\n")) { return found }
                    data = []
                } else if line.hasPrefix("data:") {
                    data.append(String(line.dropFirst(5)).trimmingCharacters(in: .init(charactersIn: " ")))
                }
            }
            if !current.isEmpty {
                let line = String(decoding: current, as: UTF8.self)
                if line.hasPrefix("data:") { data.append(String(line.dropFirst(5)).trimmingCharacters(in: .init(charactersIn: " "))) }
            }
            // The stream may end without a final blank line.
            if let found = try Self.response(withID: id, in: data.joined(separator: "\n")) { return found }
            throw MCPError.badResponse("the event stream ended without an answer")
        }
        var body = Data()
        for try await byte in bytes { body.append(byte) }
        guard let found = try Self.response(withID: id, in: String(decoding: body, as: UTF8.self)) else {
            throw MCPError.badResponse("the reply did not answer request \(id)")
        }
        return found
    }

    /// The response to request `id` in a JSON document (a single message or a batch); nil when it holds none.
    private static func response(withID id: Int, in text: String) throws -> JSON? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let json = try? JSON.parse(Data(text.utf8)) else { throw MCPError.badResponse("not JSON") }
        let messages = json.arrayValue ?? [json]
        return messages.first { $0["id"]?.intValue == id && $0["method"] == nil }
    }

    public func notify(_ message: JSON) async throws {
        let (data, response) = try await session.data(for: makeRequest(body: message))
        let http = try check(response)
        guard (200..<300).contains(http.statusCode) else {
            throw MCPError.http(status: http.statusCode, detail: String(decoding: data.prefix(500), as: UTF8.self))
        }
    }

    public func close() async {
        if state.withLock({ $0.sessionID }) != nil {
            _ = try? await session.data(for: makeRequest(method: "DELETE"))
        }
        session.invalidateAndCancel()
    }
}
