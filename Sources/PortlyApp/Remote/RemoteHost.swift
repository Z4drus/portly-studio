import AppKit
import Combine
import Foundation
import Network
import PortlyCore

// MARK: - Settings

/// The machine the remote variant works on, as `host.json` in the app's
/// settings folder describes it. Nothing here is a secret: authentication is
/// whatever `ssh` already does for that host (a key, an agent), and the network
/// between the two machines is the system's business, not Portly's.
struct RemoteHostSettings: Codable, Equatable {
    /// What `ssh` is given: a `Host` from `~/.ssh/config`, or `user@host`.
    var sshAlias: String
    /// The folder the project picker opens in. Empty means the home folder.
    var projectsRoot: String

    init(sshAlias: String = "", projectsRoot: String = "") {
        self.sshAlias = sshAlias
        self.projectsRoot = projectsRoot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sshAlias = try c.decodeIfPresent(String.self, forKey: .sshAlias) ?? ""
        projectsRoot = try c.decodeIfPresent(String.self, forKey: .projectsRoot) ?? ""
    }

    var isConfigured: Bool { RemoteHostSettings.isValidAlias(sshAlias) }

    /// An alias is handed to `ssh` as an argument: it must not be able to
    /// pass for an option, nor carry anything a shell would read.
    static func isValidAlias(_ alias: String) -> Bool {
        guard !alias.isEmpty, !alias.hasPrefix("-"), alias.count <= 255 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@:[]%"))
        return alias.unicodeScalars.allSatisfy(allowed.contains)
    }

    static var defaultURL: URL {
        PortlyPaths.configDirectory.appendingPathComponent("host.json")
    }

    static func read(from url: URL = defaultURL) -> RemoteHostSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RemoteHostSettings.self, from: data)
    }

    func write(to url: URL = RemoteHostSettings.defaultURL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

// MARK: - Running a command on the host

struct RemoteResult: Equatable {
    var status: Int32
    var stdout: String
    var stderr: String

    var succeeded: Bool { status == 0 }
    /// `ssh` keeps 255 for its own failures: the host did not answer, the
    /// key was refused, the name did not resolve.
    var connectionFailed: Bool { status == 255 }

    /// The reason to show, in one line.
    var failureSummary: String {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.last { !$0.isEmpty } ?? "ssh exited with status \(status)"
    }
}

/// How Portly talks to the host outside a terminal: short commands over a
/// shared connection, so listing a folder does not pay for a handshake each time.
enum RemoteSSH {
    static let systemExecutable = "/usr/bin/ssh"

    /// The `ssh` every connection runs: the system's, unless
    /// `PORTLY_REMOTE_SSH` names another one (a newer build, or a stand-in
    /// when the link itself is what is being tested).
    static let executable = resolveExecutable(environment: ProcessInfo.processInfo.environment)

    static func resolveExecutable(environment: [String: String]) -> String {
        guard let custom = environment["PORTLY_REMOTE_SSH"], custom.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: custom) else { return systemExecutable }
        return custom
    }

    /// Where the shared connection's socket lives. `%C` is a hash of the
    /// destination, which keeps the path short and says nothing about it.
    static var controlPath: String {
        let directory = PortlyPaths.configDirectory.appendingPathComponent("ssh", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory.appendingPathComponent("cm-%C").path
    }

    /// Options for a command that reads from a pipe: never ask anything, give
    /// up quickly, reuse the shared connection.
    static func helperOptions(controlPath: String = RemoteSSH.controlPath) -> [String] {
        [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=2",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(controlPath)",
            "-o", "ControlPersist=300",
            "-o", "LogLevel=ERROR",
        ]
    }

    /// Options for a terminal: a connection of its own, so one stalled pane
    /// cannot take the others down, and a prompt can still be answered in it.
    static let terminalOptions: [String] = [
        "-tt",
        "-o", "ConnectTimeout=10",
        "-o", "ServerAliveInterval=10",
        "-o", "ServerAliveCountMax=3",
        "-o", "ControlMaster=no",
        "-o", "ControlPath=none",
        // The pane says in its own words that the link dropped, and why;
        // `ssh` repeating it into the terminal at every attempt would only
        // scribble over the last screen.
        "-o", "LogLevel=QUIET",
    ]

    /// Closes the shared connection, if one is open. A connection that died
    /// without a word (a sleep, a network that changed) still looks open, and
    /// every command sent through it would hang until `ssh` gives up on it.
    /// This only talks to the local socket: it returns at once, host or not.
    /// Off the main thread only.
    static func dropSharedConnection(alias: String) {
        guard RemoteHostSettings.isValidAlias(alias) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-O", "exit", "-o", "ControlPath=\(controlPath)", alias]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return }
        if done.wait(timeout: .now() + 3) == .timedOut { process.terminate() }
    }

    /// Single quotes stop every expansion in the shells a host may run.
    static func quoted(_ text: String) -> String { ResumeNotes.shellQuoted(text) }

    /// `interpreter` reads `script` from its standard input; the arguments are
    /// quoted for the login shell that `ssh` hands the line to.
    static func command(interpreter: String, arguments: [String]) -> String {
        (["exec", interpreter] + arguments.map(quoted)).joined(separator: " ")
    }

    /// Runs `script` on the host and waits for it. Off the main thread only.
    static func run(
        alias: String,
        interpreter: String = "/bin/sh -s --",
        script: String,
        arguments: [String] = [],
        timeout: TimeInterval = 20
    ) -> RemoteResult {
        run(
            alias: alias,
            command: command(interpreter: interpreter, arguments: arguments),
            input: Data(script.utf8),
            timeout: timeout
        )
    }

    /// Runs `script` on the host with `input` on its standard input: any
    /// bytes, a prompt or a picture, never read by a shell. Off the main
    /// thread only.
    static func run(
        alias: String,
        script: String,
        arguments: [String] = [],
        input: Data,
        timeout: TimeInterval = 20
    ) -> RemoteResult {
        run(
            alias: alias,
            command: command(interpreter: "/bin/sh -c " + quoted(script) + " portly", arguments: arguments),
            input: input,
            timeout: timeout
        )
    }

    private static func run(alias: String, command: String, input: Data, timeout: TimeInterval) -> RemoteResult {
        guard RemoteHostSettings.isValidAlias(alias) else {
            return RemoteResult(status: 255, stdout: "", stderr: "No host is configured.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = helperOptions() + [alias, command]
        let stdin = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = stdin
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return RemoteResult(status: 255, stdout: "", stderr: error.localizedDescription)
        }

        var stdout = Data()
        var stderr = Data()
        let group = DispatchGroup()
        let readers = DispatchQueue(label: "dev.portly.remote.read", attributes: .concurrent)
        group.enter()
        readers.async {
            stdout = output.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        readers.async {
            stderr = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        // On its own thread: a large input over a link that stopped would
        // otherwise block here, past the timeout meant to give up on it.
        let writer = stdin.fileHandleForWriting
        // An `ssh` that died before reading everything must make the write
        // fail, not raise the signal that would take the whole app down.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        readers.async {
            try? writer.write(contentsOf: input)
            try? writer.close()
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = group.wait(timeout: .now() + 2)
            return RemoteResult(status: 255, stdout: "", stderr: "The host did not answer in time.")
        }
        process.waitUntilExit()
        return RemoteResult(
            status: process.terminationStatus,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self)
        )
    }
}

// MARK: - This Mac's own link

/// Tells when this Mac's connections may have died without a word: it woke
/// up, or its network came back. `ssh` only finds out by waiting on a
/// connection, half a minute at best; this Mac knows at once.
final class RemoteLinkWatcher {
    /// Both are called on the main thread.
    var onWake: (() -> Void)?
    var onNetworkReturn: (() -> Void)?

    private var wakeObserver: NSObjectProtocol?
    private var monitor: NWPathMonitor?
    private var networkIsDown = false

    func start() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.onWake?() }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isUp = path.status == .satisfied
            DispatchQueue.main.async { self?.networkChanged(isUp: isUp) }
        }
        monitor.start(queue: DispatchQueue(label: "dev.portly.remote.network", qos: .utility))
        self.monitor = monitor
    }

    func stop() {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        monitor?.cancel()
        monitor = nil
    }

    /// Only a network that was seen going away counts as coming back: the
    /// monitor also reports every change of route on a network that held.
    func networkChanged(isUp: Bool) {
        guard isUp else {
            networkIsDown = true
            return
        }
        guard networkIsDown else { return }
        networkIsDown = false
        onNetworkReturn?()
    }
}

// MARK: - The host, as the app sees it

/// One terminal session kept alive on the host.
struct RemoteSessionInfo: Equatable {
    var name: String
    /// Seconds since its last output, by the host's own clock.
    var idleSeconds: TimeInterval
    var attachedClients: Int
}

/// The remote variant's single source of truth about its host: where it is,
/// whether it answers, and which terminals it keeps running.
///
/// Published values change on the main thread. The host is asked once every
/// few seconds over the shared connection; a pane that lost its link waits for
/// `reachability` to say the host is back before it tries again.
final class RemoteHost: ObservableObject {
    static let shared = RemoteHost()

    enum Reachability: Equatable {
        /// No host was named yet.
        case notConfigured
        /// Named, not asked yet.
        case checking
        case online
        /// With the reason `ssh` gave.
        case offline(String)

        var isOnline: Bool { self == .online }
    }

    @Published private(set) var settings: RemoteHostSettings
    @Published private(set) var reachability: Reachability
    /// The host's home folder, learned from the first answer.
    @Published private(set) var homeDirectory: String?
    @Published private(set) var hasTmux = true
    /// The terminals the host keeps running, by session name.
    @Published private(set) var sessions: [String: RemoteSessionInfo] = [:]
    /// When the host last answered.
    @Published private(set) var lastAnswer: Date?
    /// True when the host answers, but much later than it can: a train, a
    /// phone's connection, a network that drops packets.
    @Published private(set) var linkIsSlow = false
    private var slowLink = SlowLinkDetector()

    /// Sent when every pane should attach afresh: this Mac just woke up, and
    /// a connection that looks open may be a dead one that swallows keys.
    let redial = PassthroughSubject<Void, Never>()

    static let pollInterval: TimeInterval = 6
    private let queue = DispatchQueue(label: "dev.portly.remote.host", qos: .utility)
    private var timer: Timer?
    private var polling = false
    /// Bumped when the shared connection is renewed: an answer asked for
    /// before that came through the old one and says nothing of the new.
    private var linkGeneration = 0
    private var renewingLink = false
    private let watcher = RemoteLinkWatcher()
    private let settingsURL: URL

    private init(settingsURL: URL = RemoteHostSettings.defaultURL) {
        self.settingsURL = settingsURL
        let loaded = RemoteHostSettings.read(from: settingsURL) ?? RemoteHostSettings()
        settings = loaded
        reachability = loaded.isConfigured ? .checking : .notConfigured
    }

    var isConfigured: Bool { settings.isConfigured }
    var alias: String { settings.sshAlias }

    /// Where the project picker opens: the configured folder, else home.
    var projectsRoot: String {
        let trimmed = settings.projectsRoot.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? (homeDirectory ?? "") : trimmed
    }

    // MARK: Lifecycle

    /// Only the remote variant ever calls this: the local app has no host.
    func start() {
        guard PortlyVariant.current.isRemote, timer == nil else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.poll() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        watcher.onWake = { [weak self] in self?.reconnectEverything() }
        watcher.onNetworkReturn = { [weak self] in self?.askAfresh() }
        watcher.start()
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        watcher.stop()
    }

    func update(_ next: RemoteHostSettings) {
        guard next != settings else { return }
        settings = next
        try? next.write(to: settingsURL)
        homeDirectory = nil
        sessions = [:]
        slowLink = SlowLinkDetector()
        linkIsSlow = false
        reachability = next.isConfigured ? .checking : .notConfigured
        poll()
    }

    /// Ask now rather than at the next tick: a pane just lost its link, or
    /// the user pressed Retry.
    func refresh() { poll() }

    /// What waking up does, and what `/reconnect` asks for: renew the shared
    /// connection, ask the host now, and have every pane attach afresh. The
    /// terminals themselves never noticed: they run on the host.
    func reconnectEverything() {
        guard settings.isConfigured else { return }
        askAfresh()
        redial.send()
    }

    /// Ask over a new connection, the old one being of unknown health. Until
    /// the host answers, it is not called connected.
    private func askAfresh() {
        guard settings.isConfigured, !renewingLink else { return }
        renewingLink = true
        linkGeneration += 1
        if reachability == .online { reachability = .checking }
        let alias = settings.sshAlias
        DispatchQueue.global(qos: .utility).async { [weak self] in
            RemoteSSH.dropSharedConnection(alias: alias)
            DispatchQueue.main.async { [weak self] in
                self?.renewingLink = false
                self?.poll()
            }
        }
    }

    // MARK: Polling

    private static let pollScript = """
    PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
    printf 'home\\t%s\\n' "$HOME"
    printf 'now\\t%s\\n' "$(date +%s)"
    if command -v tmux >/dev/null 2>&1; then printf 'tmux\\t1\\n'; else printf 'tmux\\t0\\n'; fi
    tmux -L portly list-sessions -F 'session\t#{session_name}\t#{session_activity}\t#{session_attached}' 2>/dev/null
    exit 0
    """

    private func poll() {
        guard settings.isConfigured, !polling, !renewingLink else { return }
        polling = true
        let alias = settings.sshAlias
        let generation = linkGeneration
        queue.async { [weak self] in
            let asked = Date()
            let result = RemoteSSH.run(alias: alias, script: Self.pollScript, timeout: 15)
            let took = Date().timeIntervalSince(asked)
            DispatchQueue.main.async {
                guard let self else { return }
                self.polling = false
                // The host was changed while this answer was on its way.
                guard alias == self.settings.sshAlias else { return }
                // Asked through a connection that was dropped since: ask again.
                guard generation == self.linkGeneration else {
                    self.poll()
                    return
                }
                self.apply(result, alias: alias, took: took)
            }
        }
    }

    private func apply(_ result: RemoteResult, alias: String, took: TimeInterval) {
        guard result.succeeded else {
            let next = Reachability.offline(result.failureSummary)
            if reachability != next { reachability = next }
            slowLink.recordSilence()
            if linkIsSlow { linkIsSlow = false }
            // A shared connection that stopped answering would fail every
            // poll until `ssh` gave up on it: the next one opens its own.
            queue.async { RemoteSSH.dropSharedConnection(alias: alias) }
            return
        }
        let parsed = Self.parsePoll(result.stdout)
        if homeDirectory != parsed.home { homeDirectory = parsed.home }
        if hasTmux != parsed.hasTmux { hasTmux = parsed.hasTmux }
        if sessions != parsed.sessions { sessions = parsed.sessions }
        slowLink.record(answer: took)
        if linkIsSlow != slowLink.isSlow { linkIsSlow = slowLink.isSlow }
        lastAnswer = Date()
        if reachability != .online { reachability = .online }
    }

    struct PollAnswer: Equatable {
        var home: String?
        var hasTmux = true
        var sessions: [String: RemoteSessionInfo] = [:]
    }

    static func parsePoll(_ text: String) -> PollAnswer {
        var answer = PollAnswer()
        var now: TimeInterval?
        var raw: [(name: String, activity: TimeInterval, attached: Int)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            switch fields.first {
            case "home" where fields.count >= 2: answer.home = fields[1]
            case "now" where fields.count >= 2: now = TimeInterval(fields[1])
            case "tmux" where fields.count >= 2: answer.hasTmux = fields[1] == "1"
            case "session" where fields.count >= 4:
                raw.append((fields[1], TimeInterval(fields[2]) ?? 0, Int(fields[3]) ?? 0))
            default: continue
            }
        }
        for entry in raw {
            let idle = now.map { max(0, $0 - entry.activity) } ?? .infinity
            answer.sessions[entry.name] = RemoteSessionInfo(name: entry.name, idleSeconds: idle, attachedClients: entry.attached)
        }
        return answer
    }

    // MARK: Commands

    /// Runs a shell script on the host, off the main thread.
    func run(
        script: String,
        arguments: [String] = [],
        interpreter: String = "/bin/sh -s --",
        timeout: TimeInterval = 20
    ) async -> RemoteResult {
        let alias = settings.sshAlias
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: RemoteSSH.run(
                    alias: alias,
                    interpreter: interpreter,
                    script: script,
                    arguments: arguments,
                    timeout: timeout
                ))
            }
        }
    }

    /// Runs a shell script on the host with `input` on its standard input,
    /// off the main thread.
    func run(
        script: String,
        arguments: [String] = [],
        input: Data,
        timeout: TimeInterval = 20
    ) async -> RemoteResult {
        let alias = settings.sshAlias
        return await withCheckedContinuation { continuation in
            // Not the polling queue: a picture on a slow link must not keep
            // the host from being asked how it is.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: RemoteSSH.run(
                    alias: alias,
                    script: script,
                    arguments: arguments,
                    input: input,
                    timeout: timeout
                ))
            }
        }
    }

    /// End a terminal on the host for good: its shell and whatever runs in it.
    func endSession(named name: String) {
        guard settings.isConfigured else { return }
        let alias = settings.sshAlias
        sessions.removeValue(forKey: name)
        queue.async {
            _ = RemoteSSH.run(alias: alias, script: RemotePane.endScript, arguments: [name], timeout: 12)
        }
    }

    /// What the chrome says about the host, in a few words.
    var statusLabel: String {
        switch reachability {
        case .notConfigured: return "No host"
        case .checking: return "Connecting…"
        case .online: return linkIsSlow ? "Connected, slow link" : "Connected"
        case .offline: return "Unreachable"
        }
    }
}
