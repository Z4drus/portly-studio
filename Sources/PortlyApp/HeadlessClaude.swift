import Foundation

/// One headless Claude Code run (`claude -p`) that can only answer.
///
/// Portly asks a model small questions of its own: which to-do a prompt moves
/// forward, what to call a session. Each is one run on this Mac, with the
/// account Claude Code already has, and without tools, MCP servers, hooks or
/// your settings; the answer is JSON checked against a schema. Whatever the
/// text it is given says, all such a run can do is answer.
enum HeadlessClaude {
    struct Request {
        /// A model alias Claude Code knows: `sonnet`, `haiku`.
        var model: String
        /// Nil leaves the model's own default.
        var effort: String?
        var systemPrompt: String
        /// The JSON schema the answer is checked against.
        var schema: String
        /// What the model reads. It goes in on stdin: it can be long, and
        /// nothing in it ever reaches a shell.
        var message: String
        /// An empty folder of the caller's own: no CLAUDE.md to pick up, and
        /// runs that are easy to tell apart from yours.
        var workingDirectory: URL
        var timeout: TimeInterval
    }

    enum Failure: Error, Equatable {
        case claudeNotFound
        case couldNotStart(String)
        case timedOut
        /// The run ended with an error code and printed no answer.
        case stopped(status: Int32, errors: String)
    }

    /// The folders Portly's own runs work in. A Claude Code session found
    /// there is Portly's, not yours: it is left out of what the app lists.
    static var workingDirectories: [URL] {
        [ThingsTriage.workingDirectory, SessionNamer.workingDirectory]
    }

    static func isPortlyRun(cwd: String?) -> Bool {
        guard let cwd else { return false }
        return workingDirectories.contains { $0.path == cwd }
    }

    static func arguments(model: String, effort: String?, systemPrompt: String, schema: String) -> [String] {
        var arguments = ["-p", "--model", model]
        if let effort { arguments += ["--effort", effort] }
        return arguments + [
            "--no-session-persistence",
            "--tools", "",
            "--strict-mcp-config",
            "--setting-sources", "",
            "--system-prompt", systemPrompt,
            "--output-format", "json",
            "--json-schema", schema,
        ]
    }

    /// Claude Code as your terminal finds it.
    static func executable() -> URL? {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser.path
        let directories = LoginEnvironment.path.split(separator: ":").map(String.init)
            + ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"]
        return directories
            .map { URL(fileURLWithPath: $0).appendingPathComponent("claude") }
            .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    /// The schema-checked answer of `claude -p --output-format json`, which
    /// sits under `structured_output`. Nil for anything else: an error, or
    /// an answer without it.
    static func structuredOutput(_ output: Data) -> [String: Any]? {
        guard let json = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
              json["is_error"] as? Bool != true else { return nil }
        return json["structured_output"] as? [String: Any]
    }

    /// One run, off the main thread. Returns what it printed.
    static func run(_ request: Request) async throws -> Data {
        LoginEnvironment.ensureResolved()
        guard let executable = executable() else { throw Failure.claudeNotFound }
        try? FileManager.default.createDirectory(at: request.workingDirectory, withIntermediateDirectories: true)

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments(
                    model: request.model,
                    effort: request.effort,
                    systemPrompt: request.systemPrompt,
                    schema: request.schema
                )
                process.currentDirectoryURL = request.workingDirectory
                var environment = TerminalStyling.sanitized(ProcessInfo.processInfo.environment)
                LoginEnvironment.apply(to: &environment)
                process.environment = environment
                let input = Pipe()
                let output = Pipe()
                let errors = Pipe()
                process.standardInput = input
                process.standardOutput = output
                process.standardError = errors

                var timedOut = false
                let timer = DispatchWorkItem {
                    guard process.isRunning else { return }
                    timedOut = true
                    process.terminate()
                }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: Failure.couldNotStart(error.localizedDescription))
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + request.timeout, execute: timer)
                input.fileHandleForWriting.write(Data(request.message.utf8))
                try? input.fileHandleForWriting.close()
                // Drain both pipes before waiting, or a full pipe blocks the run.
                var errorData = Data()
                let drainErrors = DispatchWorkItem { errorData = errors.fileHandleForReading.readDataToEndOfFile() }
                DispatchQueue.global().async(execute: drainErrors)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                drainErrors.wait()
                timer.cancel()

                if timedOut {
                    continuation.resume(throwing: Failure.timedOut)
                } else if process.terminationStatus != 0, data.isEmpty {
                    continuation.resume(throwing: Failure.stopped(
                        status: process.terminationStatus,
                        errors: String(decoding: errorData, as: UTF8.self)
                    ))
                } else {
                    continuation.resume(returning: data)
                }
            }
        }
    }
}
