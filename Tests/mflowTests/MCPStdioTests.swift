import Foundation
import Testing
import MetalFlowCore
@testable import mflow

/// The built `mflow` next to the test bundle.
private final class BundleToken {}

private func mflowBinary() -> URL? {
    let bundle = Bundle(for: BundleToken.self)
    let url = URL(fileURLWithPath: bundle.bundlePath).deletingLastPathComponent().appendingPathComponent("mflow")
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
}

private final class Spawned: @unchecked Sendable {
    let process = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    let home: URL
    let exited = DispatchSemaphore(value: 0)

    init(binary: URL) throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mflow-stdio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        process.executableURL = binary
        process.arguments = ["mcp"]
        process.environment = ProcessInfo.processInfo.environment.merging(["METALFLOW_HOME": home.path]) { _, new in new }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func send(_ line: String) { stdin.fileHandleForWriting.write(Data((line + "\n").utf8)) }

    /// True when the process exited within `seconds`.
    func waitForExit(seconds: Double) -> Bool { exited.wait(timeout: .now() + seconds) == .success }
}

@Suite struct MCPStdioTests {
    @Test func handshakeListAndCleanExitOnEOF() throws {
        let binary = try #require(mflowBinary(), "built mflow not found next to the test bundle")
        let s = try Spawned(binary: binary)
        s.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        s.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        s.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        s.send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_runs","arguments":{}}}"#)
        try s.stdin.fileHandleForWriting.close()
        #expect(s.waitForExit(seconds: 15), "mflow mcp did not exit after stdin closed")
        #expect(s.process.terminationStatus == 0)

        let output = String(decoding: s.stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let lines = output.split(separator: "\n").map { Data($0.utf8) }
        let replies = try lines.map { try JSON.parse($0) }
        #expect(replies.count == 3, "one reply per request, none for the notification: \(output)")
        func reply(_ id: Int) -> JSON? { replies.first { $0["id"] == .int(id) } }
        #expect(reply(1)?["result"]?["serverInfo"]?["name"] == .string("metalflow"))
        #expect(reply(2)?["result"]?["tools"]?.arrayValue?.count == 21)
        #expect(reply(3)?["result"]?["isError"] == .bool(false))
        #expect(reply(3)?["result"]?["content"]?.arrayValue?.first?["text"] == .string("no runs"))
    }

    @Test func requestsReadBeforeEOFRunAndAreAnsweredBeforeShutdown() throws {
        let binary = try #require(mflowBinary(), "built mflow not found next to the test bundle")
        let s = try Spawned(binary: binary)
        let flow = Flow(name: "Eof proposal", nodes: [
            Node(id: "repo", title: "Repo", kind: .repo(RepoConfig(mode: .exposed(default: nil))), position: Point(x: 0, y: 0)),
            Node(id: "go", title: "Go", kind: .shell(ShellConfig(command: "echo hi")), position: Point(x: 240, y: 0)),
        ], wires: [])
        let flowJSON = String(decoding: JSON.string(String(decoding: try FlowFile.encoded(flow), as: UTF8.self)).encoded(), as: UTF8.self)
        s.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        s.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        s.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"propose_flow","arguments":{"flow_json":\#(flowJSON),"summary":"Says hi"}}}"#)
        try s.stdin.fileHandleForWriting.close()  // EOF straight after the request
        #expect(s.waitForExit(seconds: 30), "mflow mcp did not exit after stdin closed")
        #expect(s.process.terminationStatus == 0)

        let output = String(decoding: s.stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let replies = try output.split(separator: "\n").map { try JSON.parse(Data($0.utf8)) }
        let proposed = try #require(replies.first { $0["id"] == .int(2) }, "no reply to propose_flow: \(output)")
        #expect(proposed["result"]?["isError"] == .bool(false), "\(proposed)")
        #expect(proposed["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.hasPrefix("proposed 'Eof proposal'") == true)
        let saved = try FileManager.default.contentsOfDirectory(atPath: s.home.appendingPathComponent("proposed").path)
        #expect(saved.contains { $0.hasSuffix(".flow") }, "the proposal was not saved: \(saved)")
    }

    @Test func sigtermExitsZero() throws {
        let binary = try #require(mflowBinary(), "built mflow not found next to the test bundle")
        let s = try Spawned(binary: binary)
        s.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        _ = s.stdout.fileHandleForReading.availableData  // the server is up, with its signal handlers installed
        s.process.terminate()
        #expect(s.waitForExit(seconds: 15), "mflow mcp did not exit on SIGTERM")
        #expect(s.process.terminationStatus == 0)
    }

    @Test func mcpTakesNoArguments() {
        #expect(commandLineProblem(["mcp"]) == nil)
        #expect(commandLineProblem(["mcp", "x"])?.hasPrefix("mflow: mcp takes no arguments") == true)
        #expect(usageText.contains("  mcp "))
    }
}
