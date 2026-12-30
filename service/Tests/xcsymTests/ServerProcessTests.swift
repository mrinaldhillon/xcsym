import Foundation
import Testing
@testable import xcsym

/// The server as Claude Code runs it: a process that is started, answers, and
/// is told to stop. The other suites call the code in the test's own process,
/// where nothing exits.
@Suite("Server process")
struct ServerProcessTests {
    /// SIGTERM once ended in a crash (SIGTRAP): the `atexit` hook belonged to
    /// the main actor, and the signal's task calls `exit` from another thread.
    @Test("a stop signal ends the server normally", arguments: [SIGTERM, SIGINT])
    func stopsOnSignal(_ signal: Int32) throws {
        let server = try RunningServer()
        _ = try server.initialize()
        kill(server.process.processIdentifier, signal)
        server.process.waitUntilExit()
        #expect(server.process.terminationReason == .exit)
        #expect(server.process.terminationStatus == 0)
    }

    @Test("closing the input ends the server normally")
    func stopsOnEndOfInput() throws {
        let server = try RunningServer()
        _ = try server.initialize()
        try server.input.fileHandleForWriting.close()
        server.process.waitUntilExit()
        #expect(server.process.terminationReason == .exit)
        #expect(server.process.terminationStatus == 0)
    }

    /// One message over the MCP library's limit of 16 MiB ends the connection
    /// with an error. The process must still close its databases and say why it
    /// ends, not crash.
    @Test("a message over the limit ends the server with a reason")
    func stopsOnOversizedMessage() throws {
        let server = try RunningServer()
        _ = try server.initialize()
        try server.input.fileHandleForWriting.write(contentsOf: Data(count: (16 << 20) + 1))
        server.process.waitUntilExit()
        #expect(server.process.terminationReason == .exit)
        #expect(server.process.terminationStatus == 1)
        #expect(server.errorText().contains("[xcsym] the connection to Claude Code failed"))
    }

    @Test("the server reports the plugin's version")
    func reportsPluginVersion() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try Data(contentsOf: repository.appending(path: ".claude-plugin/plugin.json"))
        let plugin = try #require(try JSONSerialization.jsonObject(with: manifest) as? [String: Any])

        let server = try RunningServer()
        defer { server.process.terminate() }
        let answer = try server.initialize()
        let result = try #require(answer["result"] as? [String: Any])
        let info = try #require(result["serverInfo"] as? [String: Any])
        #expect(info["version"] as? String == plugin["version"] as? String)
    }

    /// Claude Code gives a session these with the names of the tools, before any
    /// description, and cuts them at 4,096 characters.
    @Test("the server says what its tools are for")
    func givesInstructions() throws {
        let server = try RunningServer()
        defer { server.process.terminate() }
        let result = try #require(try server.initialize()["result"] as? [String: Any])
        let instructions = try #require(result["instructions"] as? String)
        #expect(instructions.count < 1000)
        #expect(instructions.contains("find_symbol"))
        #expect(instructions.contains("the name also needs a word search"))
        #expect(instructions.contains("xcsym:swift-symbols"))
    }

    /// In plan mode Claude Code refuses a tool without this mark ("Cannot call
    /// ... while in plan mode"), so its Plan agent could not use the index.
    @Test("every tool is marked read-only")
    func marksEveryToolReadOnly() throws {
        let server = try RunningServer()
        defer { server.process.terminate() }
        _ = try server.initialize()
        let answer = try server.listTools()
        let result = try #require(answer["result"] as? [String: Any])
        let tools = try #require(result["tools"] as? [[String: Any]])
        #expect(tools.count == 8)
        for tool in tools {
            let annotations = tool["annotations"] as? [String: Any]
            #expect(annotations?["readOnlyHint"] as? Bool == true, "\(tool["name"] ?? "a tool without a name")")
        }
    }
}

/// The built `xcsym`, running in an empty folder: no project, no index.
private final class RunningServer {
    let process = Process()
    let input = Pipe()
    private let output = Pipe()
    private let errors: URL
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xcsym-server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A file, not a pipe: nobody reads it while the server runs.
        errors = folder.appending(path: "stderr.txt")
        try Data().write(to: errors)
        // The build puts the executable next to the test bundle.
        process.executableURL = Bundle(for: RunningServer.self).bundleURL
            .deletingLastPathComponent().appending(path: "xcsym")
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        environment["CLAUDE_PROJECT_DIR"] = folder.path
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
    }

    deinit {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: folder)
    }

    /// What the server wrote to its standard error so far.
    func errorText() -> String {
        (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
    }

    /// Sends `initialize` and returns the server's one-line answer.
    func initialize() throws -> [String: Any] {
        let request = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":"#
            + #"{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
        return try answer(to: [request])
    }

    /// Sends `tools/list`, after `initialize`, and returns the server's answer.
    func listTools() throws -> [String: Any] {
        try answer(to: [
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
        ])
    }

    /// Writes the messages, one line each, and reads the one line that answers.
    private func answer(to messages: [String]) throws -> [String: Any] {
        let lines = messages.map { $0 + "\n" }.joined()
        try input.fileHandleForWriting.write(contentsOf: Data(lines.utf8))
        var line = Data()
        while !line.contains(UInt8(ascii: "\n")) {
            let part = output.fileHandleForReading.availableData
            if part.isEmpty { break }
            line.append(part)
        }
        return try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
    }
}
