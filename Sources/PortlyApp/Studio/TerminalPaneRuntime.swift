import AppKit
import Combine
import Foundation
import SwiftTerm

/// Shared look for every terminal Portly draws: server output and coding
/// sessions read as one surface.
enum TerminalStyling {
    static func font(size: CGFloat) -> NSFont {
        NSFont(name: "GeistMono-Regular", size: size)
            ?? NSFont(name: "JetBrainsMono-Regular", size: size)
            ?? NSFont(name: "CommitMono-Regular", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// A calm, editor-inspired ANSI palette. Bright variants remain distinct
    /// without the saturated red/green/blue of the default terminal palette.
    static let palette: [SwiftTerm.Color] = [
        color(0x1B1D23), // black
        color(0xFF6B81), // red
        color(0xA7D46F), // green
        color(0xF5C76D), // yellow
        color(0x82AAFF), // blue
        color(0xC792EA), // magenta
        color(0x63D4D5), // cyan
        color(0xD8DEE9), // white
        color(0x5C6370), // bright black
        color(0xFF879A), // bright red
        color(0xC3E88D), // bright green
        color(0xFFD580), // bright yellow
        color(0x9CC4FF), // bright blue
        color(0xDDB6F2), // bright magenta
        color(0x89DDFF), // bright cyan
        color(0xFFFFFF), // bright white
    ]

    static func color(_ hex: UInt32) -> SwiftTerm.Color {
        let red = UInt16((hex >> 16) & 0xFF) * 257
        let green = UInt16((hex >> 8) & 0xFF) * 257
        let blue = UInt16(hex & 0xFF) * 257
        return SwiftTerm.Color(red: red, green: green, blue: blue)
    }

    static func apply(to view: TerminalView, fontSize: CGFloat) {
        view.font = font(size: fontSize)
        view.nativeForegroundColor = TerminalTheme.foreground
        view.nativeBackgroundColor = TerminalTheme.background
        view.installColors(palette)
        view.useBrightColors = true
        view.caretColor = NSColor(srgbRed: 0.49, green: 0.78, blue: 1, alpha: 1)
        view.caretTextColor = TerminalTheme.background
        view.selectedTextBackgroundColor = NSColor(srgbRed: 0.16, green: 0.22, blue: 0.32, alpha: 1)
        view.selectedTextForegroundColor = NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1)
    }

    /// The user's login shell, so aliases and PATH match their real terminal.
    static var loginShell: String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }

    /// Variables an agent session leaves behind. When the app itself was
    /// launched from inside Claude Code (say, `open` from a terminal), a
    /// nested `claude` would otherwise think it is a child session and stop
    /// saving transcripts. A login shell rebuilds anything legitimate.
    static let inheritedAgentPrefixes = ["CLAUDE", "CODEX_", "CURSOR_", "ITERM_", "TMUX", "TERM_SESSION_ID", "SHLVL"]

    static func sanitized(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            !inheritedAgentPrefixes.contains { key.hasPrefix($0) }
        }
    }

    static func environment(projectRoot: String, extra: [String: String] = [:]) -> [String] {
        var env = sanitized(ProcessInfo.processInfo.environment)
        LoginEnvironment.apply(to: &env)
        env.removeValue(forKey: "NO_COLOR")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Portly"
        env["PORTLY"] = "1"
        env["PORTLY_STUDIO"] = "1"
        env["PORTLY_PROJECT_ROOT"] = projectRoot
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        for (key, value) in extra { env[key] = value }
        return env.map { "\($0.key)=\($0.value)" }
    }
}

/// How the Option key behaves in every terminal Portly draws.
///
/// SwiftTerm defaults to Option-as-Meta, which sends `ESC` plus the bare key and
/// drops the character the layout would have produced. On a US layout nobody
/// notices; on Swiss, German, French and most other ISO layouts it makes
/// `{ } [ ] @ | ~ #` and the backslash impossible to type. So Option composes
/// characters, as it does everywhere else on the Mac, and stays Meta only for
/// the keys that produce no character: ⌥← and ⌥⌫ still move and delete by word.
enum TerminalOptionKey {
    /// Arrows and the editing keys, by virtual key code.
    static let metaKeyCodes: Set<UInt16> = [
        123, 124, 125, 126, // arrows
        51, 117,            // backspace, forward delete
        36, 76, 48, 53,     // return, enter, tab, escape
        115, 119, 116, 121, // home, end, page up, page down
    ]

    static func actsAsMeta(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.contains(.option) && metaKeyCodes.contains(keyCode)
    }

    /// SwiftTerm keeps `keyDown` closed to subclasses, so the mode is set from
    /// the app's key monitor just before the event reaches the view.
    static func prepare(_ view: TerminalView, for event: NSEvent) {
        let wanted = actsAsMeta(keyCode: event.keyCode, modifiers: event.modifierFlags)
        if view.optionAsMetaKey != wanted { view.optionAsMetaKey = wanted }
    }
}

/// When the launch screen over a new agent terminal may lift.
///
/// Nothing in the byte stream says "Claude Code is ready", and the prompt
/// format changes between versions, so readiness is read from the shape of
/// the output instead: the shell prompt and the typed command arrive first
/// and are small; the agent's first screen is big, and then the stream goes
/// quiet. The agent naming its window is the other reliable sign.
enum AgentLaunchGate {
    /// How long the output must have settled before it is judged.
    static let quietInterval: TimeInterval = 0.45
    /// Before this, whatever arrived is the shell, not the agent.
    static let minimumElapsed: TimeInterval = 1.2
    /// A drawn screen weighs more than a prompt and an echoed command.
    static let minimumBytes = 1_500
    /// Quiet with too little output for this long: show whatever there is,
    /// an error message most likely.
    static let giveUpAfter: TimeInterval = 3.0
    /// Never keep the terminal covered longer than this.
    static let hardCap: TimeInterval = 10.0

    static func revealsAfterQuiet(elapsed: TimeInterval, bytes: Int) -> Bool {
        (elapsed >= minimumElapsed && bytes >= minimumBytes) || elapsed >= giveUpAfter
    }

    /// A title that carries the agent's name, set by the agent itself and
    /// not by the shell echoing the command line it is about to run (which
    /// also carries the name, as `claude --session-id …`).
    static func titleAnnouncesAgent(_ title: String, agentName: String, launchCommand: String?) -> Bool {
        let lowered = title.lowercased()
        guard lowered.contains(agentName.lowercased()) else { return false }
        if lowered.contains("--") { return false }
        if let launchCommand, lowered == launchCommand.lowercased() { return false }
        return true
    }
}

/// `TerminalView` that tells its owner when it gains keyboard focus. SwiftTerm
/// does not open its responder overrides, so focus is read off the window.
final class StudioTerminalView: TerminalView {
    var onFocus: (() -> Void)?
    var onCloseShortcut: (() -> Bool)?
    /// ⇧↩ should insert a newline in an agent prompt, not send the message.
    var onShiftReturn: (() -> Bool)?
    /// Any key typed, before the view sees it: a launch screen lifts on it.
    var onKeyDown: (() -> Void)?
    /// ⌘V, before the text of the clipboard is pasted. True when the owner
    /// took the clipboard itself (pictures, for a terminal on another machine).
    var onPaste: (() -> Bool)?
    /// ⌃V, the key agents paste a picture with. True when the owner sent the
    /// picture itself rather than let the key through.
    var onPictureKey: (() -> Bool)?
    /// A key about to be typed. True when the owner took it elsewhere,
    /// because this terminal cannot receive it right now.
    var onDivertKey: ((NSEvent) -> Bool)?
    private var focusObservation: NSKeyValueObservation?

    /// The main window has no title bar and the terminal runs to its top
    /// edge. A press on the first lines of text must start a selection, as
    /// anywhere else in the terminal, not drag the window by what AppKit
    /// still counts as its title bar.
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            guard let self, window.firstResponder === self else { return }
            self.onFocus?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
    }

    override func paste(_ sender: Any) {
        if onPaste?() == true { return }
        super.paste(sender)
    }
}

/// Where a remote terminal lives: the host, the session it keeps there, and
/// what a brand new session starts with.
struct RemoteTerminalTarget: Equatable {
    var alias: String
    var sessionName: String
    var launch: RemoteLaunch?
}

/// The link between a remote terminal and its host.
enum RemoteLink: Equatable {
    /// A local terminal, or a remote one not started yet.
    case none
    case connected
    /// The connection dropped; the terminal itself still runs on the host.
    /// Carries the number of attempts made since.
    case lost(attempts: Int)
}

/// A picture on its way from this Mac's clipboard to a remote terminal.
enum RemoteTransfer: Equatable {
    case sending(count: Int)
    case failed(String)
}

/// One interactive shell inside a session pane, or the project's quick terminal.
///
/// Owns the PTY and the terminal view so both outlive SwiftUI re-renders and
/// survive switching sessions; the view is only re-parented.
///
/// With a `remote` target the shell is not on this Mac: the PTY runs `ssh`,
/// attached to a session the host keeps alive. Losing the connection then
/// ends nothing, and the pane attaches again as soon as the host answers.
final class TerminalPaneRuntime: NSObject, ObservableObject, LocalProcessDelegate, TerminalViewDelegate {
    let id: String
    let projectID: String
    let projectRoot: String
    let kind: PaneKind
    private(set) var launchCommand: String?
    private(set) var remote: RemoteTerminalTarget?
    /// How the pane stands with its host. Always `.none` for a local shell.
    @Published private(set) var remoteLink: RemoteLink = .none
    /// True while keys are on their way and nothing came back yet: a slow
    /// link, said by a word in the pane's header rather than by silence.
    @Published private(set) var isSyncing = false
    /// A pasted picture travelling to the host, or why it did not get there.
    @Published private(set) var transfer: RemoteTransfer?
    /// The prompt written on this Mac for this terminal. Nil for a local shell.
    let composer: RemoteComposer?

    @Published private(set) var title: String
    @Published private(set) var currentDirectory: String?
    @Published private(set) var isRunning = false
    @Published private(set) var exitCode: Int32?
    @Published private(set) var hasFocus = false
    /// False until the first shell is spawned: a pane that was never shown
    /// has not "exited", it simply has not started.
    @Published private(set) var hasStarted = false
    /// True from the moment an agent terminal starts until the agent has
    /// drawn its first screen: the pane shows a launch screen instead of the
    /// shell prompt and the command being typed into it.
    @Published private(set) var isLaunching = false
    /// The seconds in which output arrived lately. A working agent streams
    /// without a pause; an idle one refreshes a status line now and then, and
    /// repaints its whole screen in one burst when its window changes size.
    ///
    /// Deliberately not `@Published`: output arrives dozens of times a second,
    /// and publishing each chunk redrew the pane chrome at that rate. Activity
    /// is read from here once a second by `StudioWorkspace`.
    private var outputPulse = OutputPulse()

    /// Fires when the view becomes first responder, so the session can track
    /// which pane keyboard shortcuts act on.
    var onFocus: ((TerminalPaneRuntime) -> Void)?
    var onCloseShortcut: ((TerminalPaneRuntime) -> Void)?
    var onTitleChange: ((TerminalPaneRuntime) -> Void)?
    /// The shell moved to another folder (OSC 7).
    var onDirectoryChange: ((TerminalPaneRuntime) -> Void)?
    var onExit: ((TerminalPaneRuntime) -> Void)?

    private var process: LocalProcess?
    private var view: StudioTerminalView?
    private var fontSize: CGFloat
    private let defaultTitle: String
    private var launchWork: DispatchWorkItem?
    private var restartAfterExit = false
    private var launchStartedAt: Date?
    private var launchBytes = 0
    private var launchQuietWork: DispatchWorkItem?
    private var launchCapWork: DispatchWorkItem?
    /// Output before this date does not count as "working": a shell and an
    /// agent print a lot while starting, which is not the agent thinking.
    private(set) var activityMutedUntil: Date?
    /// Set while the pane closes its own connection, so the exit that
    /// follows is not read as a dropped link.
    private var closingConnection = false
    private var reconnectWork: DispatchWorkItem?
    private var hostObservation: AnyCancellable?
    private var redialObservation: AnyCancellable?
    /// The connection is being closed to open a new one at once (see `redial`).
    private var redialing = false
    /// Attempts that failed in a row, which is what spaces the next one.
    private var failedAttempts = 0
    private var connectionOpenedAt: Date?
    /// Holds what is typed until the host's side of a new connection is
    /// ready for it (see `RemoteInputGate`).
    private var inputGate = RemoteInputGate()
    private var attachScanner = TerminalMarkScanner(mark: RemotePane.readyMarker)
    private var showScanner = TerminalMarkScanner(mark: RemoteShowScripts.nudge)
    private var promptGraceWork: DispatchWorkItem?
    /// When the oldest key still without an answer was sent.
    private var awaitingEchoSince: Date?
    private var echoWork: DispatchWorkItem?
    private var answerObservation: AnyCancellable?
    private var transferClearWork: DispatchWorkItem?

    init(
        id: String,
        projectID: String,
        projectRoot: String,
        kind: PaneKind,
        launchCommand: String?,
        initialTitle: String,
        fontSize: CGFloat,
        remote: RemoteTerminalTarget? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.projectRoot = projectRoot
        self.kind = kind
        self.launchCommand = launchCommand
        self.defaultTitle = initialTitle
        self.title = initialTitle
        self.fontSize = fontSize
        self.remote = remote
        self.composer = remote.map { RemoteComposer(paneID: id, sessionName: $0.sessionName) }
        super.init()
    }

    // MARK: - View

    /// Main thread only. Creating the view spawns the shell on first use.
    func terminalView() -> StudioTerminalView {
        if let view { return view }
        let created = StudioTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480))
        created.optionAsMetaKey = false
        created.terminalDelegate = self
        TerminalStyling.apply(to: created, fontSize: fontSize)
        created.onFocus = { [weak self] in
            guard let self else { return }
            if !self.hasFocus { self.hasFocus = true }
            self.onFocus?(self)
        }
        created.onCloseShortcut = { [weak self] in
            guard let self, let onCloseShortcut = self.onCloseShortcut else { return false }
            onCloseShortcut(self)
            return true
        }
        // Backslash + Return is the newline escape every Claude Code build
        // understands, and a harmless line continuation in a shell.
        created.onShiftReturn = { [weak self] in
            guard let self, self.isRunning else { return false }
            self.send(text: "\\\r")
            return true
        }
        created.onKeyDown = { [weak self] in self?.revealTerminal() }
        if remote != nil {
            created.onPaste = { [weak self] in
                self?.sendPictures(RemotePasteboard.clip(preferringPictures: false)) ?? false
            }
            created.onPictureKey = { [weak self] in
                self?.sendPictures(RemotePasteboard.clip(preferringPictures: true)) ?? false
            }
            created.onDivertKey = { [weak self] event in self?.divertToDraft(event) ?? false }
        }
        view = created
        if process == nil { start() }
        return created
    }

    var hasView: Bool { view != nil }

    /// The pane's shell while it runs: whatever you start in the pane descends from it.
    var shellPID: Int32? {
        guard let process, process.running, process.shellPid > 0 else { return nil }
        return process.shellPid
    }

    /// The agent this pane starts, for the launch screen.
    var agentName: String { defaultTitle }

    /// Whether the launch brings a conversation back rather than opening one.
    var launchResumesConversation: Bool {
        launchCommand?.contains("--resume") == true
    }

    func focus() {
        guard let view, let window = view.window else { return }
        window.makeFirstResponder(view)
    }

    func markUnfocused() {
        if hasFocus { hasFocus = false }
    }

    /// Output from now on says nothing about work, for at least `seconds`:
    /// the terminal is about to print for a reason of its own (a start, an
    /// attachment, a new size). A longer silence already asked for stands.
    func muteActivity(for seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        if activityMutedUntil.map({ $0 < until }) ?? true { activityMutedUntil = until }
    }

    /// Whether output is being left out of account at `now`.
    func isActivityMuted(now: Date = Date()) -> Bool {
        activityMutedUntil.map { now < $0 } ?? false
    }

    /// How long after a silence the output heard is still too short a story
    /// to tell work that went on from work that stopped.
    static let activitySettling: TimeInterval = 5

    /// Whether the silence, and the time output needs to tell a story again,
    /// are both over.
    func hasActivitySettled(now: Date = Date()) -> Bool {
        activityMutedUntil.map { now >= $0.addingTimeInterval(Self.activitySettling) } ?? true
    }

    /// True when output has been *streaming* lately: in several of the last
    /// seconds, past the startup noise. A stray refresh or a single repaint,
    /// however large, does not count.
    func isProducingOutput(within window: TimeInterval, now: Date = Date()) -> Bool {
        guard isRunning, !isActivityMuted(now: now) else { return false }
        return outputPulse.isStreaming(within: window, now: now)
    }

    /// Wipe the terminal and start over with a fresh shell (and a fresh agent
    /// conversation when `launchCommand` changed).
    func reset(launchCommand newCommand: String?) {
        launchCommand = newCommand
        muteActivity(for: 4)
        if isRunning {
            restartAfterExit = true
            terminate()
        } else {
            restart()
        }
    }

    /// The remote counterpart: end the host's session, whatever ran in it,
    /// and open a new one on `launch`.
    func reset(remoteLaunch launch: RemoteLaunch?) {
        guard var target = remote else { return }
        target.launch = launch
        remote = target
        launchCommand = launch?.command
        muteActivity(for: 4)
        cancelReconnect()
        RemoteHost.shared.endSession(named: target.sessionName)
        if isRunning {
            // `ssh` returns on its own once the host has ended the session;
            // the new one must not be asked for before that.
            restartAfterExit = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, self.restartAfterExit, self.isRunning else { return }
                self.closeConnection()
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.restart() }
        }
    }

    func setFontSize(_ size: CGFloat) {
        guard size != fontSize else { return }
        fontSize = size
        view?.font = TerminalStyling.font(size: size)
        objectWillChange.send()
    }

    /// The terminal's own font, for what is written beside it.
    var font: NSFont { TerminalStyling.font(size: fontSize) }

    // MARK: - Process

    func start() {
        guard !isRunning else { return }
        if let remote {
            startRemote(remote)
            return
        }
        LoginEnvironment.ensureResolved()
        let directory = FileManager.default.fileExists(atPath: projectRoot)
            ? projectRoot
            : FileManager.default.homeDirectoryForCurrentUser.path
        let proc = LocalProcess(delegate: self)
        process = proc
        exitCode = nil
        let shell = TerminalStyling.loginShell
        proc.startProcess(
            executable: shell,
            args: ["-l"],
            environment: TerminalStyling.environment(projectRoot: projectRoot),
            execName: nil,
            currentDirectory: directory
        )
        isRunning = proc.running
        hasStarted = true
        title = defaultTitle
        if let launchCommand, !launchCommand.isEmpty {
            if kind == .agent { beginLaunchScreen() }
            // Let the prompt appear first so the command reads as typed, the way
            // an iTerm profile's "send text at start" does.
            let work = DispatchWorkItem { [weak self] in
                self?.send(text: launchCommand + "\n")
            }
            launchWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    // MARK: - Remote terminal

    /// Attach to the host's session, creating it on the first visit. The
    /// agent's command is typed by the host, and only into a new session: a
    /// terminal found again is shown as it was left.
    private func startRemote(_ target: RemoteTerminalTarget) {
        cancelReconnect()
        closingConnection = false
        holdInput()
        // `ssh` runs here: it needs this Mac's login environment (its agent
        // socket, its PATH), whatever the host's own may be.
        LoginEnvironment.ensureResolved()
        let proc = LocalProcess(delegate: self)
        process = proc
        exitCode = nil
        connectionOpenedAt = Date()
        let size = getWindowSize()
        proc.startProcess(
            executable: RemoteSSH.executable,
            args: RemotePane.sshArguments(
                alias: target.alias,
                sessionName: target.sessionName,
                directory: projectRoot,
                launch: target.launch,
                columns: Int(size.ws_col),
                rows: Int(size.ws_row)
            ),
            environment: TerminalStyling.environment(projectRoot: projectRoot),
            execName: nil,
            currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        isRunning = proc.running
        hasStarted = true
        title = defaultTitle
        // Still `.lost` while a new attempt is under way: the link counts as
        // back only once the host has sent something.
        if remoteLink == .none { remoteLink = .connected }
        // Attaching repaints the whole screen: that is not the agent working.
        // The mute outlasts the window activity is read over, or the repaint
        // would count the moment the mute ends.
        muteActivity(for: KeepAwake.workingWindow + 4)
        // A link coming back shows the screen it left; only a first visit
        // waits behind the launch screen for the agent to draw.
        if kind == .agent, target.launch != nil, remoteLink == .connected { beginLaunchScreen() }
        observeHost()
    }

    /// Leave the host's session running and drop only the connection, as
    /// quitting the app does.
    func detach() {
        cancelReconnect()
        hostObservation = nil
        redialObservation = nil
        answerObservation = nil
        guard remote != nil else {
            terminate()
            return
        }
        closeConnection()
    }

    // MARK: - Remote input

    /// A connection is about to be made: until the host says its line is
    /// ready, nothing is written to it. The emulator stops reporting the
    /// mouse and the focus meanwhile, and what is typed waits its turn.
    private func holdInput() {
        inputGate.hold()
        attachScanner.reset()
        promptGraceWork?.cancel()
        promptGraceWork = nil
        view?.feed(text: TerminalReports.silence)
        clearSync()
    }

    /// The host's side no longer echoes: what was typed meanwhile goes now.
    private func releaseInput() {
        promptGraceWork?.cancel()
        promptGraceWork = nil
        guard inputGate.isHolding else { return }
        let waiting = inputGate.open()
        guard !waiting.isEmpty, let process, process.running else { return }
        process.send(data: waiting[...])
        awaitEcho()
    }

    /// Everything bound for the host goes through here: keys, pastes, and
    /// what the emulator reports on its own.
    private func forward(_ data: ArraySlice<UInt8>) {
        guard remote != nil else {
            process?.send(data: data)
            return
        }
        guard let process, process.running else { return }
        switch inputGate.take(data) {
        case .pass:
            process.send(data: data)
            if !TerminalReports.isReport(data) { awaitEcho() }
            // A line was entered: if an agent reads it, it is about to work.
            if data.contains(13) { RemoteHost.shared.expectActivity() }
        case .held, .dropped:
            break
        }
    }

    /// A key left. If nothing has come back after a round trip's worth, the
    /// host is asked how it is; if that goes unanswered too, the link is
    /// slow, and the pane says it is catching up.
    private func awaitEcho() {
        guard awaitingEchoSince == nil else { return }
        awaitingEchoSince = Date()
        scheduleEchoCheck(after: RemoteSync.echoGrace) { [weak self] in
            // Some keys draw nothing. The host answering at all, after the
            // key left, is as good a sign that it arrived.
            RemoteHost.shared.refresh()
            self?.scheduleEchoCheck(after: RemoteSync.answerGrace) { [weak self] in
                guard let self, !self.isSyncing else { return }
                self.isSyncing = true
            }
        }
    }

    private func scheduleEchoCheck(after delay: TimeInterval, _ check: @escaping () -> Void) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.awaitingEchoSince != nil else { return }
            check()
        }
        echoWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func clearSync() {
        echoWork?.cancel()
        echoWork = nil
        awaitingEchoSince = nil
        if isSyncing { isSyncing = false }
    }

    /// Output without the host's mark is `ssh` asking something itself:
    /// after a moment, let the answer be typed.
    private func schedulePromptGrace() {
        guard promptGraceWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.inputGate.isHolding else { return }
            // Typed for the terminal, not for a password prompt.
            self.inputGate.discard()
            self.releaseInput()
        }
        promptGraceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + RemoteSync.promptGrace, execute: work)
    }

    /// With no link a key typed here would go nowhere: it opens the draft
    /// instead, where the prompt is written on this Mac and sent whole once
    /// the host answers.
    private func divertToDraft(_ event: NSEvent) -> Bool {
        guard let composer, case .lost = remoteLink, RemoteComposer.typesText(event) else { return false }
        composer.open(replaying: event)
        return true
    }

    // MARK: - Pictures

    /// Send pictures from the clipboard to the host and paste their paths
    /// here, which is how an agent takes a picture from a terminal. False
    /// when there is none to send: the key goes its usual way.
    private func sendPictures(_ clip: RemotePasteboard.Clip?) -> Bool {
        guard remote != nil, let clip else { return false }
        if case .sending = transfer { return true }
        transferClearWork?.cancel()
        if case .files(let urls) = clip {
            transfer = .sending(count: urls.count)
        } else {
            transfer = .sending(count: 1)
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            var paths: [String] = []
            var failure: String?
            let items = RemotePasteboard.items(from: clip)
            if items.isEmpty { failure = "The clipboard's picture could not be read." }
            for item in items {
                switch await RemotePaste.upload(item) {
                case .success(let path): paths.append(path)
                case .failure(let problem): failure = problem.message
                }
            }
            await MainActor.run { [weak self, paths, failure] in
                guard let self else { return }
                self.pastePaths(paths)
                if let failure {
                    self.transfer = .failed(failure)
                    self.clearTransfer(after: 8)
                } else {
                    self.transfer = nil
                }
            }
        }
        return true
    }

    /// One paste per path, a beat apart: each is attached on its own.
    private func pastePaths(_ paths: [String]) {
        for (index, path) in paths.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.3) { [weak self] in
                self?.paste(text: path)
            }
        }
    }

    /// Hand text to the terminal as a paste, bracketed when the program
    /// asked for that.
    private func paste(text: String) {
        let bracketed = view?.getTerminal().bracketedPasteMode == true
        send(text: bracketed ? "\u{1B}[200~\(text)\u{1B}[201~" : text)
    }

    func dismissTransfer() {
        transferClearWork?.cancel()
        transferClearWork = nil
        if case .failed = transfer { transfer = nil }
    }

    private func clearTransfer(after delay: TimeInterval) {
        transferClearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.dismissTransfer() }
        transferClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func closeConnection() {
        closingConnection = true
        guard let process, process.running, process.shellPid > 0 else {
            isRunning = false
            return
        }
        kill(process.shellPid, SIGHUP)
    }

    /// The connection dropped while the terminal goes on, on the host. Say
    /// so, and attach again: soon, then less often, and at once when the host
    /// answers again.
    private func connectionLost() {
        // Only a connection that held starts a new count. One that printed
        // a line and fell is the same outage going on, and resetting on it
        // would have the host tried every other second for as long as it lasts.
        let held = connectionOpenedAt.map { Date().timeIntervalSince($0) } ?? 0
        if remoteLink == .connected, RemoteReconnect.held(for: held) { failedAttempts = 0 }
        let attempts = failedAttempts
        failedAttempts += 1
        remoteLink = .lost(attempts: attempts)
        quietEmulator()
        if attempts == 0 {
            view?.feed(text: "\r\n\u{1B}[2m[portly] connection to the host lost; the terminal keeps running there.\u{1B}[0m\r\n")
        }
        RemoteHost.shared.refresh()
        scheduleReconnect(after: RemoteReconnect.delay(afterAttempts: attempts))
    }

    /// The link is gone: the mouse and the focus have nobody to report to,
    /// and nothing typed from here on may be written to a dying connection.
    private func quietEmulator() {
        inputGate.hold()
        view?.feed(text: TerminalReports.silence)
        clearSync()
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconnect() }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelReconnect() {
        reconnectWork?.cancel()
        reconnectWork = nil
    }

    /// Try the host again now. Also what the pane's Reconnect button does.
    func reconnect() {
        guard remote != nil, !isRunning else { return }
        if case .lost = remoteLink { remoteLink = .lost(attempts: failedAttempts) }
        // The last screen stays up under the notice: the host repaints it
        // in full the moment the session is attached again.
        start()
    }

    /// This Mac just woke up. A connection that was open before the sleep
    /// may be dead while still looking open, and `ssh` would take half a
    /// minute to notice, swallowing every key until then: attach afresh now.
    /// The host's session is untouched; it repaints the screen on attach.
    func redial() {
        guard remote != nil, hasStarted else { return }
        if isRunning, let process, process.running, process.shellPid > 0 {
            redialing = true
            failedAttempts = 0
            remoteLink = .lost(attempts: 0)
            quietEmulator()
            kill(process.shellPid, SIGHUP)
        } else if case .lost = remoteLink {
            // Already waiting for the host: stop waiting, and start the
            // spacing of the attempts over.
            failedAttempts = 0
            remoteLink = .lost(attempts: 0)
            scheduleReconnect(after: 0.2)
        }
    }

    private func observeHost() {
        if answerObservation == nil {
            answerObservation = RemoteHost.shared.$lastAnswer
                .receive(on: DispatchQueue.main)
                .sink { [weak self] answered in
                    guard let self, let answered, let since = self.awaitingEchoSince, answered > since else { return }
                    self.clearSync()
                }
        }
        if redialObservation == nil {
            redialObservation = RemoteHost.shared.redial
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.redial() }
        }
        guard hostObservation == nil else { return }
        hostObservation = RemoteHost.shared.$reachability
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reachability in
                guard let self, reachability.isOnline, case .lost = self.remoteLink, !self.isRunning else { return }
                self.scheduleReconnect(after: 0.3)
            }
    }

    // MARK: - Launch screen

    /// Cover the terminal until the agent has something to show. The cover
    /// lifts on the first sign of a ready agent (see `AgentLaunchGate`), on
    /// any key, when the process ends, and after a hard cap regardless.
    private func beginLaunchScreen() {
        launchStartedAt = Date()
        launchBytes = 0
        launchCapWork?.cancel()
        let cap = DispatchWorkItem { [weak self] in self?.revealTerminal() }
        launchCapWork = cap
        DispatchQueue.main.asyncAfter(deadline: .now() + AgentLaunchGate.hardCap, execute: cap)
        scheduleLaunchQuietCheck(after: AgentLaunchGate.giveUpAfter)
        if !isLaunching { isLaunching = true }
    }

    func revealTerminal() {
        guard isLaunching else { return }
        launchQuietWork?.cancel()
        launchQuietWork = nil
        launchCapWork?.cancel()
        launchCapWork = nil
        launchStartedAt = nil
        isLaunching = false
    }

    /// Re-armed by every chunk of output: when the stream has settled for a
    /// moment, ask the gate whether what arrived looks like a drawn screen.
    private func scheduleLaunchQuietCheck(after delay: TimeInterval) {
        launchQuietWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isLaunching, let started = self.launchStartedAt else { return }
            let elapsed = Date().timeIntervalSince(started)
            if AgentLaunchGate.revealsAfterQuiet(elapsed: elapsed, bytes: self.launchBytes) {
                self.revealTerminal()
            } else {
                self.scheduleLaunchQuietCheck(after: max(0.1, AgentLaunchGate.giveUpAfter - elapsed))
            }
        }
        launchQuietWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// A fresh shell in the same pane, after the previous one exited.
    func restart() {
        guard !isRunning else { return }
        view?.getTerminal().resetToInitialState()
        if let view { view.setNeedsDisplay(view.bounds) }
        start()
    }

    func terminate() {
        launchWork?.cancel()
        launchWork = nil
        if let remote {
            // Closing a remote terminal ends it on the host too; only a
            // quit (`detach`) leaves it running there.
            cancelReconnect()
            hostObservation = nil
            redialObservation = nil
            answerObservation = nil
            composer?.forget()
            RemoteHost.shared.endSession(named: remote.sessionName)
            closeConnection()
            return
        }
        guard let process, process.running, process.shellPid > 0 else {
            isRunning = false
            return
        }
        let pid = process.shellPid
        kill(-pid, SIGHUP)
        kill(pid, SIGHUP)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, let proc = self.process, proc.running else { return }
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
    }

    func send(text: String) {
        forward(ArraySlice(Array(text.utf8)))
    }

    func clear() {
        // The host draws a remote terminal: wiping the view under it would
        // leave the two out of step, so only the shell is asked to clear.
        guard remote == nil else {
            send(text: "\u{0C}")
            return
        }
        // Same as ⌃L, but also drops the scrollback so it reads as a fresh pane.
        view?.getTerminal().resetToInitialState()
        if let view { view.setNeedsDisplay(view.bounds) }
        send(text: "\u{0C}")
    }

    // MARK: - LocalProcessDelegate

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.exitCode = ServerRuntime.normalizedProcessExitCode(exitCode)
            self.isRunning = false
            self.process = nil
            self.revealTerminal()
            if self.restartAfterExit {
                self.restartAfterExit = false
                self.restart()
                return
            }
            if self.remote != nil {
                let closedOnPurpose = self.closingConnection
                self.closingConnection = false
                if closedOnPurpose {
                    self.redialing = false
                    self.remoteLink = .none
                    self.onExit?(self)
                    return
                }
                if self.redialing {
                    self.redialing = false
                    self.scheduleReconnect(after: 0.1)
                    self.onExit?(self)
                    return
                }
                // `ssh` returns the host's status: 0 when the session ended
                // there (its shell exited), its own 255 or a signal when the
                // link dropped under a session that still runs.
                if RemoteReconnect.sessionEnded(exitCode: self.exitCode) {
                    self.remoteLink = .none
                    self.view?.feed(text: "\r\n\u{1B}[2m[portly] the terminal ended on the host\u{1B}[0m\r\n")
                    self.onExit?(self)
                } else {
                    self.connectionLost()
                    self.onExit?(self)
                }
                return
            }
            let code = self.exitCode.map(String.init) ?? "signal"
            self.view?.feed(text: "\r\n\u{1B}[2m[portly] shell exited (\(code))\u{1B}[0m\r\n")
            self.onExit?(self)
        }
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.view?.feed(byteArray: slice)
            if self.remote != nil { self.remoteOutputArrived(slice) }
            if case .lost = self.remoteLink, self.isRunning { self.remoteLink = .connected }
            // What is printed during a silence is the repaint it was asked for.
            let now = Date()
            if !self.isActivityMuted(now: now) { self.outputPulse.record(at: now) }
            if self.isLaunching {
                self.launchBytes += slice.count
                self.scheduleLaunchQuietCheck(after: AgentLaunchGate.quietInterval)
            }
        }
    }

    /// Output from a remote terminal: the mark that opens the input gate, or
    /// the answer a key was waiting for.
    private func remoteOutputArrived(_ slice: ArraySlice<UInt8>) {
        // An agent in this pane just asked to show something: look now.
        if showScanner.sees(slice) { RemoteHost.shared.refresh() }
        if inputGate.isHolding {
            if attachScanner.sees(slice) {
                releaseInput()
            } else {
                schedulePromptGrace()
            }
        } else if awaitingEchoSince != nil {
            clearSync()
        }
    }

    /// How long a new size keeps output out of account: the time a full
    /// repaint takes to arrive, even from a host that is far away.
    private static let resizeQuiet: TimeInterval = 3

    func getWindowSize() -> winsize {
        guard let view else {
            return winsize(ws_row: 30, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
        }
        let terminal = view.getTerminal()
        return winsize(
            ws_row: UInt16(terminal.rows),
            ws_col: UInt16(terminal.cols),
            ws_xpixel: UInt16(view.frame.width),
            ws_ypixel: UInt16(view.frame.height)
        )
    }

    // MARK: - TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        forward(data)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard let process, process.running, process.childfd >= 0 else { return }
        // Whatever runs in the terminal draws its screen again at the new
        // size: that is the window moving, not an agent at work.
        muteActivity(for: Self.resizeQuiet)
        var size = winsize(ws_row: UInt16(newRows), ws_col: UInt16(newCols), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(process.childfd, TIOCSWINSZ, &size)
    }

    /// Claude Code prefixes its title with an animated glyph (✳ ✶ ✻ …) while it
    /// works. The sidebar draws its own spinner, so keep only the words.
    static func cleanTitle(_ raw: String) -> String {
        let scalars = raw.unicodeScalars
        let start = scalars.firstIndex { CharacterSet.alphanumerics.contains($0) } ?? scalars.startIndex
        let cleaned = String(String.UnicodeScalarView(scalars[start...])).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        let trimmed = Self.cleanTitle(title)
        let next = trimmed.isEmpty ? defaultTitle : trimmed
        if isLaunching, AgentLaunchGate.titleAnnouncesAgent(title, agentName: defaultTitle, launchCommand: launchCommand) {
            // The agent names its window as it draws its first screen; give
            // that frame a beat to land before the cover lifts.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.revealTerminal() }
        }
        guard next != self.title else { return }
        self.title = next
        onTitleChange?(self)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // OSC 7 sends a file URL; keep a plain path for the chrome. Shells
        // report the directory on every prompt, so only a real move publishes.
        var next = directory
        if let directory, let url = URL(string: directory), url.isFileURL {
            next = url.path
        }
        guard next != currentDirectory else { return }
        currentDirectory = next
        onDirectoryChange?(self)
    }

    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func clipboardRead(source: TerminalView) -> Data? {
        NSPasteboard.general.string(forType: .string)?.data(using: .utf8)
    }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
}

/// When a remote pane tries its host again.
enum RemoteReconnect {
    /// Quickly at first, for a Wi-Fi blip; then every half minute, which is
    /// also covered by the host monitor calling the pane back the moment the
    /// host answers.
    static func delay(afterAttempts attempts: Int) -> TimeInterval {
        let steps: [TimeInterval] = [1.5, 3, 6, 12, 20]
        return attempts < steps.count ? steps[attempts] : 30
    }

    /// A connection that lasted this long was a real one, not an attempt
    /// that got as far as printing something.
    static func held(for seconds: TimeInterval) -> Bool { seconds >= 5 }

    /// True when `ssh` reported the end of the host's session rather than a
    /// failure of its own.
    static func sessionEnded(exitCode: Int32?) -> Bool {
        exitCode == 0
    }
}
