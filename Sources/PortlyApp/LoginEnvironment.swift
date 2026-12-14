import Foundation

/// The PATH your terminal has, for an app that macOS started with almost none.
///
/// Launched from the Dock, an app gets `/usr/bin:/bin:/usr/sbin:/sbin`. Tools
/// like pnpm, bun or nvm live in directories that `~/.zshrc` adds, and a
/// non-interactive login shell never reads that file. So ask an interactive
/// login shell once, and hand its PATH to every process Portly starts.
enum LoginEnvironment {
    private static let lock = NSLock()
    private static var resolvedPath: String?
    private static var resolving = false
    private static let resolvedGroup = DispatchGroup()
    private static var groupEntered = false

    /// Best PATH known right now: the shell's once resolved, a generous
    /// default until then.
    static var path: String {
        lock.lock()
        defer { lock.unlock() }
        return merged(shellPath: resolvedPath)
    }

    static func apply(to environment: inout [String: String]) {
        environment["PATH"] = path
    }

    /// Runs the user's shell in the background and caches its PATH.
    static func resolveIfNeeded() {
        lock.lock()
        guard resolvedPath == nil, !resolving else {
            lock.unlock()
            return
        }
        resolving = true
        if !groupEntered {
            groupEntered = true
            resolvedGroup.enter()
        }
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async {
            let found = queryShellPath()
            lock.lock()
            resolving = false
            if let found, !found.isEmpty { resolvedPath = found }
            let entered = groupEntered
            groupEntered = false
            lock.unlock()
            if let found {
                // The app's own `Process` calls (sudo, git…) benefit too.
                setenv("PATH", merged(shellPath: found), 1)
            }
            if entered { resolvedGroup.leave() }
        }
    }

    /// Blocks briefly when a process starts before the shell answered, so the
    /// very first `pnpm dev` after launch still finds its tools.
    static func ensureResolved(timeout: TimeInterval = 5) {
        resolveIfNeeded()
        lock.lock()
        let pending = resolvedPath == nil && resolving
        lock.unlock()
        guard pending else { return }
        _ = resolvedGroup.wait(timeout: .now() + timeout)
    }

    /// `zsh -ilc 'print -r -- $PATH'`: interactive so `.zshrc` runs, login so
    /// `.zprofile` does. Bounded, because a chatty rc file must not hang us.
    static func queryShellPath(timeout: TimeInterval = 6) -> String? {
        let shell = loginShell
        let marker = "__PORTLY_PATH__"
        let command = shell.hasSuffix("fish")
            ? "printf '%s%s\\n' \(marker) \"$PATH\""
            : "printf '%s%s\\n' '\(marker)' \"$PATH\""
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb"
        environment.removeValue(forKey: "PORTLY")
        guard let data = outputInOwnSession(executable: shell, arguments: ["-ilc", command], environment: environment, timeout: timeout),
              let text = String(data: data, encoding: .utf8) else { return nil }
        // Take the last marker line: rc files may print before it.
        let line = text.split(separator: "\n").last { $0.hasPrefix(marker) }
        return line.map { String($0.dropFirst(marker.count)) }
    }

    /// Runs a program in a session of its own and returns what it printed,
    /// or nil when it could not be started.
    ///
    /// An interactive shell wants the terminal it was started from. Started
    /// in the background of one (Portly run from a terminal, a test run
    /// under a job runner), it is stopped by the system until someone brings
    /// it forward, which nobody does: it would sit there until the deadline
    /// and say nothing. In its own session it has no terminal to wait for.
    static func outputInOwnSession(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) -> Data? {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return nil }
        let (reading, writing) = (ends[0], ends[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writing, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, reading)
        posix_spawn_file_actions_addclose(&actions, writing)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(writing)
        guard spawned == 0 else {
            close(reading)
            return nil
        }

        // Past the deadline the whole session goes, whatever the rc files
        // started in it, so the pipe closes and the read below ends.
        let deadline = DispatchWorkItem { kill(-pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        let data = FileHandle(fileDescriptor: reading, closeOnDealloc: true).readDataToEndOfFile()
        deadline.cancel()
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return data
    }

    static var loginShell: String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }

    /// Shell PATH first, then the usual tool homes, then the system, deduplicated.
    static func merged(shellPath: String?, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let usual = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin",
            "\(home)/.local/bin", "\(home)/Library/pnpm", "\(home)/.bun/bin",
            "\(home)/.cargo/bin", "\(home)/.volta/bin", "\(home)/.deno/bin",
        ]
        let system = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        var result: [String] = []
        let shellEntries = (shellPath ?? "").split(separator: ":").map { stabilised(String($0)) }
        for entry in shellEntries + usual + system
        where !entry.isEmpty && seen.insert(entry).inserted {
            result.append(entry)
        }
        return result.joined(separator: ":")
    }

    /// fnm and similar managers hand each shell a throwaway symlink directory
    /// that disappears with that shell. Keep the real installation behind it.
    static func stabilised(_ entry: String) -> String {
        guard entry.contains("fnm_multishells") || entry.contains("/.nvm/") else { return entry }
        let resolved = URL(fileURLWithPath: entry).resolvingSymlinksInPath().path
        return FileManager.default.fileExists(atPath: resolved) ? resolved : entry
    }
}
