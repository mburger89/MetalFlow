import Foundation
import os

/// Talks to an MCP server it starts as a child process, one JSON message per line on stdin and stdout.
public final class StdioMCPTransport: MCPTransport, @unchecked Sendable {
    private struct State {
        var pending: [Int: CheckedContinuation<JSON, Error>] = [:]
        var finished = false
        var framing = LineFraming()
        var stderrTail = Data()
    }

    private let command: String
    private let arguments: [String]
    private let extraEnvironment: [String: String]
    private let workingDirectory: URL?
    private let resolver: ExecutableResolver
    private let box = ProcessBox()
    private let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let writeLock = NSLock()

    public init(command: String, arguments: [String], environment: [String: String], workingDirectory: URL?,
                resolver: ExecutableResolver) {
        self.command = command
        self.arguments = arguments
        self.extraEnvironment = environment
        self.workingDirectory = workingDirectory
        self.resolver = resolver
    }

    public func start() async throws {
        let url: URL
        do { url = try await resolver.resolve(command) } catch {
            throw MCPError.launchFailed("\(command): executable not found on PATH")
        }
        let path = await resolver.searchPath().joined(separator: ":")
        let process = box.process
        process.executableURL = url
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        var environment = ProcessInfo.processInfo.environment
        if !path.isEmpty { environment["PATH"] = path }
        process.environment = environment.merging(extraEnvironment) { _, new in new }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { handle.readabilityHandler = nil; return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.endOfOutput()
            } else {
                self.received(data)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.state.withLock { s in
                s.stderrTail.append(data)
                if s.stderrTail.count > 4096 { s.stderrTail = Data(s.stderrTail.suffix(4096)) }
            }
        }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            throw MCPError.launchFailed("\(url.path): \(error.localizedDescription)")
        }
        box.markStarted()
    }

    public func request(_ message: JSON, id: Int) async throws -> JSON {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSON, Error>) in
                let closed = state.withLock { s -> Bool in
                    if s.finished { return true }
                    s.pending[id] = continuation
                    return false
                }
                if closed { return continuation.resume(throwing: MCPError.serverExited(stderrText())) }
                if Task.isCancelled { return resolve(id, .failure(CancellationError())) }
                do { try write(message) } catch { resolve(id, .failure(MCPError.serverExited(stderrText()))) }
            }
        } onCancel: {
            self.resolve(id, .failure(CancellationError()))
        }
    }

    public func notify(_ message: JSON) async throws {
        do { try write(message) } catch { throw MCPError.serverExited(stderrText()) }
    }

    public func close() async {
        try? stdin.fileHandleForWriting.close()
        // A well-behaved server leaves when its stdin closes; after two seconds (or when cancelled) it is terminated.
        for _ in 0..<40 {
            if !box.process.isRunning || Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if box.process.isRunning { box.terminate() }
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        failAll(MCPError.serverExited(""))
    }

    // MARK: -

    private func write(_ message: JSON) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try stdin.fileHandleForWriting.write(contentsOf: LineFraming.frame(message.encoded()))
    }

    private func stderrText() -> String {
        let data = state.withLock { $0.stderrTail }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func resolve(_ id: Int, _ result: Result<JSON, Error>) {
        let continuation = state.withLock { $0.pending.removeValue(forKey: id) }
        continuation?.resume(with: result)
    }

    private func failAll(_ error: Error) {
        let waiting = state.withLock { s -> [CheckedContinuation<JSON, Error>] in
            s.finished = true
            defer { s.pending = [:] }
            return Array(s.pending.values)
        }
        for continuation in waiting { continuation.resume(throwing: error) }
    }

    private func endOfOutput() {
        failAll(MCPError.serverExited(stderrText()))
    }

    private func received(_ data: Data) {
        let lines = state.withLock { $0.framing.append(data) }
        for line in lines {
            guard case .object(let object)? = try? JSON.parse(line) else { continue }
            let id = object["id"]
            if object["method"] != nil {
                // The server asks something of us. We offer nothing, so only ping is answered.
                guard let id else { continue }
                if object["method"]?.stringValue == "ping" {
                    try? write(.object(["jsonrpc": .string("2.0"), "id": id, "result": .object([:])]))
                } else {
                    try? write(.object([
                        "jsonrpc": .string("2.0"), "id": id,
                        "error": .object(["code": .int(JSONRPCCode.methodNotFound), "message": .string("method not found")]),
                    ]))
                }
            } else if let id = id?.intValue {
                resolve(id, .success(.object(object)))
            }
        }
    }
}
