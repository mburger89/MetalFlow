import Foundation
import os
import MetalFlowCore

/// Writes whole messages to a file descriptor, one at a time, so concurrent replies never interleave.
final class MessageWriter: Sendable {
    private let fd: Int32
    private let lock = NSLock()

    init(fd: Int32) { self.fd = fd }

    /// Writes the message and its newline in one go. A closed pipe is ignored (the client is gone).
    func send(_ message: Data) {
        let bytes = [UInt8](LineFraming.frame(message))
        lock.withLock {
            var offset = 0
            while offset < bytes.count {
                let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                offset += n
            }
        }
    }
}

/// Counts requests still being answered.
final class PendingRequests: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    func begin() { count.withLock { $0 += 1 } }
    func end() { count.withLock { $0 -= 1 } }
    var isIdle: Bool { count.withLock { $0 == 0 } }

    /// Waits until nothing is pending or `grace` has passed.
    func drain(grace: Duration, stopWhen: @Sendable () -> Bool = { false }) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: grace)
        while !isIdle, !stopWhen(), clock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

/// Reads newline-delimited requests from `input`, answers each concurrently on `writer`, and returns when the
/// input ends. Every request runs in its own task, so a waiting `wait_for_run` never holds up `get_run`.
func serveLines(from input: Int32, server: MCPServer, writer: MessageWriter, pending: PendingRequests,
                onEnd: @escaping @Sendable () -> Void) {
    Thread.detachNewThread {
        var framing = LineFraming()
        var buffer = [UInt8](repeating: 0, count: 65536)
        func dispatch(_ line: Data) {
            pending.begin()
            Task {
                if let reply = await server.handle(line) { writer.send(reply) }
                pending.end()
            }
        }
        while true {
            let n = read(input, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            for line in framing.append(Data(buffer[0..<n])) { dispatch(line) }
        }
        if let rest = framing.finish() { dispatch(rest) }
        onEnd()
    }
}

let mcpInstructions = """
MetalFlow runs multi-step agent flows on a git repository: several candidate solutions in parallel lanes, checked \
by gates, then one is picked. Use list_flows to see what can run, launch_run to start one, wait_for_run to watch it, \
and get_run to see what it needs from you. To create a flow, read list_node_types, check your draft with validate_flow and hand it over with propose_flow; a person approves it in the MetalFlow app before it can run. When a run needs you it is waiting for an answer (answer) or a winner \
(get_diff, then pick or keep_branch). Runs advance only while this server is alive.
"""

/// `mflow mcp`: serves MCP over stdio until stdin closes or a signal arrives, then stops the runs it drives. After
/// stdin closes, requests already read are answered first.
func runMCPServer() async -> Int32 {
    signal(SIGPIPE, SIG_IGN)
    do {
        let resolver = ExecutableResolver()
        let runner = ProcessRunner(resolver: resolver)
        let store = RunStore(root: storeRoot())
        let engine = await makeEngine(store: store, runner: runner, resolver: resolver)
        _ = try await engine.restore()
        let backend = EngineBackend(engine: engine, store: store, runner: runner)
        let client = ClientName()
        let server = MCPServer(
            name: "metalflow", version: "0.1.0", instructions: mcpInstructions,
            tools: metalFlowTools(backend: backend, clientName: { client.value }), client: client, errorText: toolErrorText)
        let writer = MessageWriter(fd: STDOUT_FILENO)
        let pending = PendingRequests()

        // Whichever comes first ends the server: stdin closing (true), or SIGINT, SIGTERM or SIGHUP (false).
        let (ends, endSignal) = AsyncStream<Bool>.makeStream()
        let signalled = OSAllocatedUnfairLock(initialState: false)
        let sources = handleSignals([SIGINT, SIGTERM, SIGHUP]) {
            signalled.withLock { $0 = true }
            endSignal.yield(false)
            // A second signal ends the process at once.
            for sig in [SIGINT, SIGTERM, SIGHUP] { signal(sig, SIG_DFL) }
        }
        defer { sources.forEach { $0.cancel() } }
        serveLines(from: STDIN_FILENO, server: server, writer: writer, pending: pending) { endSignal.yield(true) }
        stderrPrint("mflow mcp: serving on stdio")

        var iterator = ends.makeAsyncIterator()
        if await iterator.next() == true {
            // The client closed stdin: every request already read still runs and gets its reply before the runs are
            // stopped. A wait_for_run has nobody left to wait for and returns at once. A signal cuts the wait short.
            await backend.inputClosed()
            await pending.drain(grace: .seconds(60)) { signalled.withLock { $0 } }
        }
        await backend.shutdown()
        await pending.drain(grace: .seconds(2))
        return 0
    } catch {
        stderrPrint(failureReport(error).message)
        return 1
    }
}
