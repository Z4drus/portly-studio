import AppKit
import Combine
import Foundation
import PortlyCore
import SwiftTerm
import SwiftUI

/// Keyboard commands routed from the menu bar to whichever session is showing.
enum StudioCommand: Equatable {
    case newSession
    case newPane(PaneKind)
    case splitRight
    case splitLeft
    case splitDown
    case closePane
    case toggleZoom
    case focusNext
    case focusPrevious
    /// The session below or above in the sidebar, wrapping around.
    case nextSession
    case previousSession
    /// A new conversation in the focused terminal, at once.
    case resetPane
    case toggleQuickTerminal
    case editEnvironment
    case clearTerminal
    /// Remote terminals: write the prompt on this Mac, send it whole.
    case draftPrompt
}

/// What a pane is up to, as far as the sidebar can tell from its output.
enum PaneActivity: Equatable {
    case idle
    /// At work: Claude Code says so, or, for anything else that runs in a
    /// terminal, output has been streaming for the last few seconds.
    case working
    /// Was working, stopped, and nobody has looked at the session since.
    case finished
    /// Claude Code stopped on a question or a permission request, in a
    /// session nobody is looking at: it waits for you.
    case waiting
}

/// Owns every coding session and terminal pane in the app.
///
/// Sessions persist their shape (panes, splits, focus) in `studio.json`. A
/// launch puts the last run's sessions away and gives each project in the
/// sidebar one fresh session; a shell is spawned only when its session is
/// shown. Everything here runs on the main thread.
final class StudioWorkspace: ObservableObject {
    static let shared = StudioWorkspace()

    @Published private(set) var config: StudioConfig
    /// The session currently on screen, target of the keyboard commands.
    @Published var activeSessionID: String?
    /// The project on screen in the key window, target of the quick terminal.
    @Published var activeProjectID: String?
    /// The project whose quick terminal floats over its window. In the main
    /// window it follows you from project to project.
    @Published var quickTerminalProjectID: String?
    /// Projects open in a window of their own. They leave the sidebar while
    /// the window is open. Never saved: a relaunch puts every project back.
    @Published private(set) var detachedProjects: Set<String> = []
    /// The session each window shows, by project id (the main window under
    /// its own id), so its panes count as seen while it is up.
    private var windowSessions: [String: String] = [:]
    /// The project whose environment panel floats over the detail area.
    @Published var envPanelProjectID: String?
    /// Set when the workspace wants the main window to navigate somewhere.
    @Published var pendingSelection: MainView.Selection?
    /// Bumped on runtime changes that the sidebar should reflect.
    @Published private(set) var revision = 0
    /// Per-pane activity, re-evaluated every second and published on change only.
    @Published private(set) var paneActivity: [String: PaneActivity] = [:]
    /// Somebody asked to rename this session where its name shows: its row
    /// in the sidebar, or its tab in a project window.
    @Published var renameRequest: String?
    /// True while the free terminal is on screen: its tabs count as seen,
    /// and the keyboard commands go to them.
    @Published var terminalWorkspaceVisible = false
    /// The project whose Talvo mirror covers the detail area.
    @Published var talvoPanelProjectID: String?
    private var preparedSessions = false
    private var preparedSidebar = false
    /// The project of each session put away at launch, so a selection
    /// remembered on one of them lands on its project instead.
    private var putAwaySessionProjects: [String: String] = [:]
    /// Seconds until the next idle-project sweep, counted by the activity ticker.
    private var autoArchiveCountdown = 60

    private let store: StudioStore
    private var paneRuntimes: [String: TerminalPaneRuntime] = [:]
    private var quickRuntimes: [String: TerminalPaneRuntime] = [:]
    /// The free terminal's shells, by tab id.
    private var tabRuntimes: [String: TerminalPaneRuntime] = [:]

    /// The project id the free terminal's shells report: none of the real ones.
    static let terminalWorkspaceProjectID = "portly-terminal"

    private var keyMonitor: Any?
    private var activityTicker: Timer?
    /// What Claude Code says of the conversations in this Mac's terminals,
    /// by terminal, as last read (see `AgentSignals`).
    private var localAgentStatuses: [String: AgentStatus] = [:]
    private var readingAgentStatuses = false
    /// The terminals whose mark was last set on Claude Code's word rather
    /// than on what they printed.
    private var terminalsOnClaudesWord: Set<String> = []
    private let agentStatusQueue = DispatchQueue(label: "dev.portly.agent-signals", qos: .utility)
    private var hostObservation: AnyCancellable?
    /// Names the sessions that hold several conversations (see `SessionNaming`).
    private lazy var namer: SessionNamer = MainActor.assumeIsolated {
        SessionNamer(
            subject: { [weak self] in self?.namingSubject(ofSession: $0) },
            apply: { [weak self] sessionID, name in self?.setModelName(name, ofSession: sessionID) }
        )
    }
    /// The Claude terminals each session had when the model named it. While
    /// they are the same ones, the name is not given up for a single title.
    private var modelNamedTerminals: [String: Set<String>] = [:]

    private init(store: StudioStore = StudioStore()) {
        self.store = store
        config = store.config
        installKeyMonitor()
        startActivityTicker()
        if PortlyVariant.current.isRemote {
            // What the host says of its terminals feeds the sidebar's
            // "live" and "working" marks for sessions not attached here.
            hostObservation = RemoteHost.shared.$sessions
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.bump() }
        }
    }

    // MARK: - Project activity

    /// Writes closer together than this are dropped: the sidebar asks about a
    /// day, so a busy agent must not rewrite the config every second.
    private static let activityResolution: TimeInterval = 5 * 60

    /// When the project was last worked on, as far as Portly knows.
    func lastActivity(forProject projectID: String) -> Date? {
        config.projectActivity[projectID]
    }

    /// Record that the project is being worked on right now.
    func touchProject(_ projectID: String, now: Date = Date()) {
        if let previous = config.projectActivity[projectID],
           now.timeIntervalSince(previous) < Self.activityResolution {
            return
        }
        mutate { $0.projectActivity[projectID] = now }
    }

    /// Once per launch, before the sidebar is drawn: bring the activity dates
    /// up to date with what the Claude conversations say, forget projects that
    /// no longer exist, and archive the ones idle for too long.
    ///
    /// Configurations written before version 2 dated projects by their
    /// transcripts' modification times, which Claude Code moves on every
    /// resume, so those dates are replaced rather than trusted.
    private func prepareSidebarAtLaunch(projects: [Project]) {
        // No projects most likely means a config that could not be read; the
        // archive and the order must survive until it can.
        guard !preparedSidebar, !projects.isEmpty else { return }
        preparedSidebar = true
        let exchanges = lastExchanges(projects: projects)
        let known = Set(projects.map(\.id))
        mutate { config in
            config.projectActivity = config.projectActivity.filter { known.contains($0.key) }
            config.archivedProjects.formIntersection(known)
            if config.version < 2 {
                for (projectID, date) in exchanges { config.projectActivity[projectID] = date }
            } else {
                for (projectID, date) in exchanges where date > (config.projectActivity[projectID] ?? .distantPast) {
                    config.projectActivity[projectID] = date
                }
            }
            config.projectOrder = SidebarVisibility.complete(config.projectOrder, projects: projects)
            config.version = StudioConfig.currentVersion
        }
        autoArchiveIdleProjects()
    }

    /// The last real exchange in each project's Claude conversations, or the
    /// session's creation when it never had one. One short tail read per agent
    /// pane, which also catches work done while Portly was closed.
    private func lastExchanges(projects: [Project]) -> [String: Date] {
        // The transcripts are on the host: the dates Portly recorded itself
        // are all the remote variant goes by.
        guard !PortlyVariant.current.isRemote else { return [:] }
        var latest: [String: Date] = [:]
        for session in config.sessions {
            guard let project = projects.first(where: { $0.id == session.projectID }) else { continue }
            let root = NSString(string: project.root).expandingTildeInPath
            let exchanges = session.panes.compactMap { pane in
                pane.agentSessionID.flatMap { ClaudeTranscripts.lastExchange(sessionID: $0, projectRoot: root) }
            }
            let date = ([session.createdAt] + exchanges).max() ?? session.createdAt
            if date > (latest[project.id] ?? .distantPast) { latest[project.id] = date }
        }
        return latest
    }

    // MARK: - Sidebar order and archive

    func isArchived(_ projectID: String) -> Bool {
        config.archivedProjects.contains(projectID)
    }

    /// The projects the sidebar lists, in its order: neither archived nor
    /// open in a window of their own.
    func sidebarProjects(_ projects: [Project]) -> [Project] {
        SidebarVisibility.ordered(projects, order: config.projectOrder)
            .filter { !config.archivedProjects.contains($0.id) && !detachedProjects.contains($0.id) }
    }

    // MARK: - Project windows

    func isDetached(_ projectID: String) -> Bool {
        detachedProjects.contains(projectID)
    }

    /// The projects open in their own window, in sidebar order.
    func detachedProjects(_ projects: [Project]) -> [Project] {
        SidebarVisibility.ordered(projects, order: config.projectOrder)
            .filter { detachedProjects.contains($0.id) }
    }

    /// The project moves to a window of its own. Opening it is using it: it
    /// comes back from the archive if it was there.
    func markDetached(_ projectID: String) {
        if isArchived(projectID) {
            unarchiveProject(projectID)
        } else {
            touchProject(projectID)
        }
        detachedProjects.insert(projectID)
    }

    /// Its window closed: the project is back in the sidebar, where it was.
    /// Its floating panels close with the window rather than reappear in
    /// the main one.
    func markReattached(_ projectID: String) {
        detachedProjects.remove(projectID)
        windowSessions.removeValue(forKey: projectID)
        if quickTerminalProjectID == projectID { quickTerminalProjectID = nil }
        if envPanelProjectID == projectID { envPanelProjectID = nil }
        if talvoPanelProjectID == projectID { talvoPanelProjectID = nil }
        if activeProjectID == projectID { activeProjectID = nil }
    }

    /// The session a project window shows, nil when it shows a server.
    func setWindowSession(_ sessionID: String?, forProject projectID: String) {
        windowSessions[projectID] = sessionID
    }

    /// True while some window shows the session.
    func isSessionShown(_ sessionID: String) -> Bool {
        windowSessions.values.contains(sessionID)
    }

    /// The project a destination belongs to, if any.
    func projectID(of selection: MainView.Selection) -> String? {
        switch selection {
        case .project(let id): return id
        case .session(let id): return session(id)?.projectID
        case .server(let id): return Supervisor.shared.project(containing: id)?.id
        case .resources, .ports, .terminal: return nil
        }
    }

    /// Go somewhere: the project's own window when it has one, else the
    /// main window.
    func navigate(to selection: MainView.Selection) {
        if ProjectWindowCenter.shared.route(selection) { return }
        pendingSelection = selection
    }

    /// The projects waiting in the archive.
    func archivedProjects(_ projects: [Project]) -> [Project] {
        projects.filter { config.archivedProjects.contains($0.id) }
    }

    /// Put a project away. Its sessions and servers are left as they are.
    func archiveProject(_ projectID: String) {
        guard !isArchived(projectID) else { return }
        mutate { $0.archivedProjects.insert(projectID) }
        if quickTerminalProjectID == projectID { quickTerminalProjectID = nil }
        if envPanelProjectID == projectID { envPanelProjectID = nil }
    }

    /// Back in the sidebar, at the top where it will be seen.
    func unarchiveProject(_ projectID: String) {
        let projects = Supervisor.shared.projects
        mutate {
            $0.archivedProjects.remove(projectID)
            $0.projectOrder = SidebarVisibility.movingToTop(projectID, in: $0.projectOrder, projects: projects)
        }
        touchProject(projectID)
    }

    func moveProjectToTop(_ projectID: String) {
        let projects = Supervisor.shared.projects
        let next = SidebarVisibility.movingToTop(projectID, in: config.projectOrder, projects: projects)
        guard next != config.projectOrder else { return }
        mutate { $0.projectOrder = next }
    }

    /// A dragged project takes the place of the one it passes over.
    func moveProject(_ projectID: String, onto targetID: String) {
        let projects = Supervisor.shared.projects
        let next = SidebarVisibility.moving(projectID, onto: targetID, in: config.projectOrder, projects: projects)
        guard next != config.projectOrder else { return }
        mutate { $0.projectOrder = next }
    }

    /// One step up (-1) or down (+1) among the projects the sidebar shows.
    func moveProject(_ projectID: String, by offset: Int, among visible: [String]) {
        let projects = Supervisor.shared.projects
        let next = SidebarVisibility.moving(projectID, by: offset, among: visible, in: config.projectOrder, projects: projects)
        guard next != config.projectOrder else { return }
        mutate { $0.projectOrder = next }
    }

    /// A server just started, by hand or on its own: its project comes back
    /// from the archive if it was there, and goes to the top of the sidebar,
    /// where it stays after the server stops.
    func projectServerStarted(_ projectID: String) {
        if isArchived(projectID) {
            unarchiveProject(projectID)
        } else {
            moveProjectToTop(projectID)
        }
    }

    func setAutoArchiveDays(_ days: Int) {
        mutate { $0.autoArchiveDays = max(0, days) }
        autoArchiveIdleProjects()
    }

    /// Archive every project idle for longer than the setting allows.
    func autoArchiveIdleProjects(now: Date = Date()) {
        let days = config.autoArchiveDays
        guard days > 0 else { return }
        let supervisor = Supervisor.shared
        let running = Set(supervisor.runtimes.values.filter(\.isRunning).map(\.projectID))
        let idle = supervisor.projects
            .filter { project in
                !config.archivedProjects.contains(project.id)
                    && !detachedProjects.contains(project.id)
                    && SidebarVisibility.shouldAutoArchive(
                        lastActivity: config.projectActivity[project.id],
                        hasRunningServer: running.contains(project.id),
                        isWorking: isWorking(projectID: project.id, now: now),
                        isSelected: activeProjectID == project.id,
                        afterDays: days,
                        now: now
                    )
            }
            .map(\.id)
        guard !idle.isEmpty else { return }
        mutate { $0.archivedProjects.formUnion(idle) }
    }

    private func isWorking(projectID: String, now: Date) -> Bool {
        paneRuntimes.values.contains {
            $0.projectID == projectID && isWorking($0, now: now)
        }
    }

    /// Bring a project back from the archive: it returns to the top of the
    /// sidebar, and a coding session opens on it. Its servers are listed but
    /// left alone; starting one is still the user's call.
    @discardableResult
    func revealProject(_ projectID: String) -> TerminalSession {
        if isArchived(projectID) {
            unarchiveProject(projectID)
        } else {
            touchProject(projectID)
        }
        let existing = sessions(for: projectID).max { $0.createdAt < $1.createdAt }
        return existing ?? createSession(projectID: projectID)
    }

    // MARK: - Activity

    private func startActivityTicker() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.evaluateActivity() }
        activityTicker = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func evaluateActivity(now: Date = Date()) {
        readLocalAgentStatuses()
        let runtimes = paneRuntimes.merging(tabRuntimes, uniquingKeysWith: { first, _ in first })
        var next = paneActivity
        var tracked = Set(runtimes.keys)
        // A terminal of the host that was not opened in this run is followed
        // too, through what Claude Code says there.
        if PortlyVariant.current.isRemote {
            tracked.formUnion(knownTerminalIDs.filter { agentStatus(forPane: $0) != nil })
        }
        for id in tracked {
            let previous = paneActivity[id] ?? .idle
            let runtime = runtimes[id]
            guard let working = isWorking(paneID: id, runtime: runtime, previous: previous, now: now) else { continue }
            let waiting = agentStatus(forPane: id) == .waiting
            var state = previous.following(working: working, waiting: waiting, onScreen: isOnScreen(paneID: id))
            // Claude Code just started to speak for this terminal, and says
            // it is not at work: the work guessed from what it printed while
            // starting was no work, and leaves no mark behind.
            let onClaudesWord = agentStatus(forPane: id) != nil
            if onClaudesWord, !terminalsOnClaudesWord.contains(id), previous == .working, !working, !waiting { state = .idle }
            if onClaudesWord { terminalsOnClaudesWord.insert(id) } else { terminalsOnClaudesWord.remove(id) }
            if previous == .working, !working, state != .idle || isOnScreen(paneID: id), runtime?.kind == .agent,
               let session = config.sessions.first(where: { $0.layout.contains(id) }) {
                // An agent stopped: a message was answered, and the
                // session's name may have to follow.
                nameSessionAfterItsConversations(session.id)
            }
            if state != previous { next[id] = state }
            if working, let projectID = runtime?.projectID ?? config.sessions.first(where: { $0.layout.contains(id) })?.projectID,
               projectID != Self.terminalWorkspaceProjectID {
                touchProject(projectID, now: now)
            }
        }
        for id in next.keys where !tracked.contains(id) {
            next.removeValue(forKey: id)
        }
        terminalsOnClaudesWord.formIntersection(tracked)
        if next != paneActivity { paneActivity = next }
        autoArchiveCountdown -= 1
        if autoArchiveCountdown <= 0 {
            autoArchiveCountdown = 60
            if preparedSidebar { autoArchiveIdleProjects(now: now) }
        }
    }

    /// Every terminal the workspace knows of, opened in this run or not.
    private var knownTerminalIDs: [String] {
        config.sessions.flatMap { $0.panes.map(\.id) } + config.terminalTabs.map(\.id)
    }

    /// What Claude Code says of the conversation held in a terminal, or nil
    /// when none is held there (or Claude Code does not say).
    func agentStatus(forPane paneID: String) -> AgentStatus? {
        PortlyVariant.current.isRemote
            ? RemoteHost.shared.agentStatuses[RemotePane.sessionName(for: paneID)]
            : localAgentStatuses[paneID]
    }

    /// Whether a terminal is at work, or nil when that cannot be told right
    /// now and its mark must stay as it is.
    ///
    /// Claude Code's own word settles it. Without it, output is all there is
    /// to go by, and output heard during a repaint, or too soon after one to
    /// tell work that goes on from work that stopped, settles nothing.
    private func isWorking(paneID: String, runtime: TerminalPaneRuntime?, previous: PaneActivity, now: Date) -> Bool? {
        if let status = agentStatus(forPane: paneID) { return status == .busy }
        guard let runtime else { return nil }
        if previous == .working, !runtime.hasActivitySettled(now: now) { return nil }
        return runtime.isProducingOutput(within: KeepAwake.workingWindow, now: now)
    }

    /// Whether the terminal is at work, as far as can be told now.
    private func isWorking(_ runtime: TerminalPaneRuntime, now: Date) -> Bool {
        isWorking(paneID: runtime.id, runtime: runtime, previous: paneActivity[runtime.id] ?? .idle, now: now)
            ?? (paneActivity[runtime.id] == .working)
    }

    /// Read again what Claude Code says of this Mac's conversations. Off the
    /// main thread; the answer serves the next evaluation, a second later.
    private func readLocalAgentStatuses() {
        guard !PortlyVariant.current.isRemote, !readingAgentStatuses else { return }
        let runtimes = Array(paneRuntimes.values) + Array(tabRuntimes.values)
        let shells = Dictionary(
            runtimes.compactMap { runtime in runtime.shellPID.map { ($0, runtime.id) } },
            uniquingKeysWith: { first, _ in first }
        )
        guard !shells.isEmpty else {
            localAgentStatuses = [:]
            return
        }
        readingAgentStatuses = true
        agentStatusQueue.async { [weak self] in
            let statuses = AgentSignals.local(shells: shells)
            DispatchQueue.main.async {
                self?.readingAgentStatuses = false
                self?.localAgentStatuses = statuses
            }
        }
    }

    private func isOnScreen(paneID: String) -> Bool {
        guard NSApp.isActive else { return false }
        if tabRuntimes[paneID] != nil {
            return terminalWorkspaceVisible && config.activeTerminalTabID == paneID
        }
        let shown = Set([activeSessionID].compactMap { $0 } + windowSessions.values)
        return shown.contains { session($0)?.layout.contains(paneID) == true }
    }

    func activity(for paneID: String) -> PaneActivity {
        if let known = paneActivity[paneID], known != .idle { return known }
        // A terminal of the host not attached in this run, in which Claude
        // Code does not run: the host's own account of its last output
        // stands in.
        if PortlyVariant.current.isRemote, paneRuntimes[paneID]?.isRunning != true,
           agentStatus(forPane: paneID) == nil,
           let info = RemoteHost.shared.sessions[RemotePane.sessionName(for: paneID)],
           info.idleSeconds < Self.remoteWorkingWindow {
            return .working
        }
        return paneActivity[paneID] ?? .idle
    }

    /// How recent a host terminal's last output must be, when the host was
    /// last asked, for it to count as working.
    static let remoteWorkingWindow: TimeInterval = 5

    /// Waiting for you beats working beats finished beats idle, across the
    /// session's panes.
    func activity(for session: TerminalSession) -> PaneActivity {
        let states = session.panes.map { activity(for: $0.id) }
        if states.contains(.waiting) { return .waiting }
        if states.contains(.working) { return .working }
        if states.contains(.finished) { return .finished }
        return .idle
    }

    /// Whether any terminal is at work, opened in this run or only known
    /// through what the host says of it.
    var hasWorkingTerminal: Bool {
        paneActivity.values.contains(.working) || workingPaneCount() > 0
    }

    /// Panes (sessions and quick terminals) at work. `agentsOnly` leaves out
    /// shells and quick terminals, whose output can be a log that never stops.
    func workingPaneCount(now: Date = Date(), agentsOnly: Bool = false) -> Int {
        let all = agentsOnly
            ? paneRuntimes.values.filter { $0.kind == .agent }
            : Array(paneRuntimes.values) + Array(quickRuntimes.values) + Array(tabRuntimes.values)
        return all.filter { isWorking($0, now: now) }.count
    }

    // MARK: - Free terminal

    var terminalTabs: [TerminalTab] { config.terminalTabs }

    /// The tab on show: the one last selected, or the first.
    var activeTerminalTab: TerminalTab? {
        config.terminalTabs.first { $0.id == config.activeTerminalTabID } ?? config.terminalTabs.first
    }

    /// True while a free-terminal shell is streaming output, for the sidebar.
    var isTerminalWorkspaceWorking: Bool {
        config.terminalTabs.contains { activity(for: $0.id) == .working }
    }

    /// A new tab next to the active one, starting in `directory` or at home.
    @discardableResult
    func createTerminalTab(directory: String? = nil) -> TerminalTab {
        let tab = TerminalTab(lastDirectory: directory)
        mutate {
            $0.terminalTabs = TerminalTabs.inserting(tab, into: $0.terminalTabs, after: $0.activeTerminalTabID)
            $0.activeTerminalTabID = tab.id
        }
        return tab
    }

    func selectTerminalTab(_ id: String) {
        guard config.terminalTabs.contains(where: { $0.id == id }) else { return }
        if config.activeTerminalTabID != id {
            mutate { $0.activeTerminalTabID = id }
        }
        DispatchQueue.main.async { self.tabRuntimes[id]?.focus() }
    }

    func selectAdjacentTerminalTab(offset: Int) {
        guard let next = TerminalTabs.adjacent(to: config.activeTerminalTabID, by: offset, in: config.terminalTabs) else { return }
        selectTerminalTab(next)
    }

    func closeTerminalTab(_ id: String) {
        endTerminal(id, runtime: tabRuntimes.removeValue(forKey: id))
        let result = TerminalTabs.removing(id, from: config.terminalTabs, active: config.activeTerminalTabID)
        mutate {
            $0.terminalTabs = result.tabs
            $0.activeTerminalTabID = result.active
        }
        if let next = result.active {
            DispatchQueue.main.async { self.tabRuntimes[next]?.focus() }
        }
    }

    func closeOtherTerminalTabs(_ id: String) {
        for tab in config.terminalTabs where tab.id != id {
            endTerminal(tab.id, runtime: tabRuntimes.removeValue(forKey: tab.id))
        }
        mutate {
            $0.terminalTabs = $0.terminalTabs.filter { $0.id == id }
            $0.activeTerminalTabID = id
        }
    }

    /// Nil, or a blank name, goes back to the automatic title.
    func renameTerminalTab(_ id: String, to name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        mutate { config in
            guard let index = config.terminalTabs.firstIndex(where: { $0.id == id }) else { return }
            config.terminalTabs[index].name = trimmed.isEmpty ? nil : trimmed
        }
    }

    func moveTerminalTab(_ id: String, onto targetID: String) {
        let next = TerminalTabs.moving(id, onto: targetID, in: config.terminalTabs)
        guard next != config.terminalTabs else { return }
        mutate { $0.terminalTabs = next }
    }

    func moveTerminalTab(_ id: String, by offset: Int) {
        guard let index = config.terminalTabs.firstIndex(where: { $0.id == id }),
              config.terminalTabs.indices.contains(index + offset) else { return }
        moveTerminalTab(id, onto: config.terminalTabs[index + offset].id)
    }

    /// The live shell behind a tab, spawned on first request in the folder
    /// the tab was last seen in, or at home.
    func terminalTabRuntime(for tab: TerminalTab) -> TerminalPaneRuntime {
        if let existing = tabRuntimes[tab.id] { return existing }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let remote = remoteTarget(for: tab.id, launch: nil)
        // On the host an empty folder means its home, which only it knows.
        let directory = remote != nil
            ? ""
            : tab.lastDirectory.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? home
        let runtime = TerminalPaneRuntime(
            id: tab.id,
            projectID: Self.terminalWorkspaceProjectID,
            projectRoot: directory,
            kind: .shell,
            launchCommand: nil,
            initialTitle: "Terminal",
            fontSize: CGFloat(config.fontSize),
            remote: remote
        )
        runtime.onCloseShortcut = { [weak self] runtime in
            self?.closeTerminalTab(runtime.id)
        }
        runtime.onTitleChange = { [weak self] _ in self?.bump() }
        runtime.onDirectoryChange = { [weak self] runtime in
            guard let self, let directory = runtime.currentDirectory else { return }
            self.mutate { config in
                guard let index = config.terminalTabs.firstIndex(where: { $0.id == runtime.id }),
                      config.terminalTabs[index].lastDirectory != directory else { return }
                config.terminalTabs[index].lastDirectory = directory
            }
        }
        runtime.onExit = { [weak self] _ in self?.bump() }
        tabRuntimes[tab.id] = runtime
        return runtime
    }

    func existingTerminalTabRuntime(_ id: String) -> TerminalPaneRuntime? {
        tabRuntimes[id]
    }

    /// Spawn every tab's shell, as iTerm restores all of its tabs at once,
    /// so switching between them is instant and each reopens in its folder.
    func warmTerminalTabs() {
        for tab in config.terminalTabs {
            let runtime = terminalTabRuntime(for: tab)
            guard !runtime.hasStarted else { continue }
            runtime.muteActivity(for: 8)
            _ = runtime.terminalView()
        }
    }

    /// Once per launch, before anything is shown. The sidebar is brought up
    /// to date first, while the last run's sessions can still tell when each
    /// project was worked on. Then those sessions are put away: their Claude
    /// conversations stay on disk and come back one click away under Chats,
    /// so a launch no longer wakes an agent per session and fills the memory.
    /// Each project the sidebar lists gets one fresh session instead, whose
    /// shell starts only when it is opened.
    ///
    /// A session an agent left a resume note for is kept and started at
    /// once: it quit Portly on purpose (to replace it) and must carry on.
    /// With *Bring every session back* on, everything stays and the listed
    /// projects respawn their sessions, as before.
    func prepareSessionsAtLaunch(projects: [Project]) {
        // No projects most likely means a config that could not be read:
        // leave the sessions alone until it can.
        guard !preparedSessions, !projects.isEmpty else { return }
        preparedSessions = true
        prepareSidebarAtLaunch(projects: projects)

        let listed = sidebarProjects(projects).map(\.id)
        if PortlyVariant.current.isRemote {
            // The host kept every terminal running while the app was closed:
            // the sessions stay as they were, and each one attaches again
            // when it is shown. A project that has none gets its first.
            let covered = Set(config.sessions.map(\.projectID))
            let fresh = listed.filter { !covered.contains($0) }.map {
                makeSession(projectID: $0, name: SessionNaming.placeholder(number: 1))
            }
            if !fresh.isEmpty { mutate { $0.sessions += fresh } }
            nameUnnamedSessions()
            return
        }
        let respawning: [TerminalSession]
        if config.restoreSessionsAtLaunch {
            let shown = Set(listed)
            respawning = config.sessions.filter { shown.contains($0.projectID) }
        } else {
            let plan = LaunchSessions.plan(
                sessions: config.sessions,
                listedProjects: listed,
                resumeNoteIDs: ResumeNotes.pendingSessionIDs()
            )
            let kept = Set(plan.kept.map(\.id))
            for session in config.sessions where !kept.contains(session.id) {
                putAwaySessionProjects[session.id] = session.projectID
                for pane in session.panes { paneRuntimes.removeValue(forKey: pane.id)?.terminate() }
            }
            let fresh = plan.freshSessionProjects.map {
                makeSession(projectID: $0, name: SessionNaming.placeholder(number: 1))
            }
            mutate { $0.sessions = plan.kept + fresh }
            respawning = plan.kept
        }
        nameUnnamedSessions()
        guard !respawning.isEmpty else { return }
        // Give the window a beat to appear before spawning shells.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            for session in respawning {
                guard let current = self.session(session.id) else { continue }
                for pane in current.panes {
                    let runtime = self.runtime(for: pane, in: current)
                    runtime.muteActivity(for: 20)
                    _ = runtime.terminalView()
                }
            }
        }
    }

    /// The project a session put away at this launch belonged to.
    func projectOfPutAwaySession(_ sessionID: String) -> String? {
        putAwaySessionProjects[sessionID]
    }

    /// ⌘W closes the focused terminal instead of the window, iTerm-style. A
    /// local monitor sees the key before the menu bar does.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Server terminals are plain `TerminalView`s and need this too.
            if let terminal = event.window?.firstResponder as? TerminalView {
                TerminalOptionKey.prepare(terminal, for: event)
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // ⌘1…⌘9 jump between sessions, as iTerm jumps between tabs: the
            // sidebar's sessions counted from the top in the main window,
            // wherever the keyboard is in it; a project window's own tabs.
            if flags == [.command], let self,
               let digit = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(digit) {
                if let model = ProjectWindowCenter.shared.model(for: event.window) {
                    model.selectSession(at: digit - 1)
                    return nil
                }
                if event.window?.identifier?.rawValue.contains(WindowOpener.mainWindowID) == true {
                    self.selectSidebarSession(at: digit - 1)
                    return nil
                }
            }
            guard let view = event.window?.firstResponder as? StudioTerminalView else { return event }
            view.onKeyDown?()
            if flags == [.command], event.charactersIgnoringModifiers == "w",
               let handler = view.onCloseShortcut, handler() {
                return nil
            }
            // keyCode 36 is Return; ⇧↩ must not send the message.
            if flags == [.shift], event.keyCode == 36, let handler = view.onShiftReturn, handler() {
                return nil
            }
            // ⌃V asks an agent to paste a picture. One running on another
            // machine would look at that machine's clipboard: the picture
            // is sent there first.
            if flags == [.control], event.charactersIgnoringModifiers == "v",
               let handler = view.onPictureKey, handler() {
                return nil
            }
            // A terminal with no link takes no key: text goes to its draft.
            if let handler = view.onDivertKey, handler(event) {
                return nil
            }
            return event
        }
    }

    // MARK: - Sessions

    func sessions(for projectID: String) -> [TerminalSession] {
        config.sessions.filter { $0.projectID == projectID }
    }

    func session(_ id: String) -> TerminalSession? {
        config.sessions.first { $0.id == id }
    }

    func project(for session: TerminalSession) -> Project? {
        Supervisor.shared.projects.first { $0.id == session.projectID }
    }

    /// The sidebar's sessions read as one list, top to bottom: what ⌘1…⌘9
    /// count in.
    func orderedSidebarSessionIDs() -> [String] {
        SidebarSessions.ordered(
            projectIDs: sidebarProjects(Supervisor.shared.projects).map(\.id),
            sessions: config.sessions
        )
    }

    /// ⌘1…⌘9 in the main window: the session at that place in the sidebar.
    func selectSidebarSession(at index: Int) {
        let ids = orderedSidebarSessionIDs()
        guard ids.indices.contains(index) else { NSSound.beep(); return }
        navigate(to: .session(ids[index]))
    }

    /// The session below (+1) or above (-1): in the sidebar for the main
    /// window, in the tab strip for a project window.
    private func selectAdjacentSession(offset: Int) {
        if let model = ProjectWindowCenter.shared.model(for: NSApp.keyWindow) {
            let ids = sessions(for: model.projectID).map(\.id)
            if let next = SidebarSessions.adjacent(to: model.sessionID, by: offset, in: ids) {
                model.selectSession(next)
            }
            return
        }
        guard let next = SidebarSessions.adjacent(to: activeSessionID, by: offset, in: orderedSidebarSessionIDs()) else {
            NSSound.beep()
            return
        }
        navigate(to: .session(next))
    }

    /// What a click on a project's name opens: a session to start working
    /// in at once. The one a launch gave the project and nobody has opened
    /// yet is used first, so clicking twice never leaves an empty session
    /// behind; otherwise a new one is made. The project comes back from the
    /// archive if it was there.
    func freshSession(projectID: String) -> TerminalSession {
        if isArchived(projectID) {
            unarchiveProject(projectID)
        } else {
            touchProject(projectID)
        }
        if let unused = sessions(for: projectID).first(where: isUnused) { return unused }
        return createSession(projectID: projectID)
    }

    /// A session nothing ever happened in: one terminal, never started in
    /// this run, not running on the host, still called "Session 3".
    private func isUnused(_ session: TerminalSession) -> Bool {
        session.panes.count == 1
            && !session.isNamedByUser
            && SessionNaming.isPlaceholder(session.name)
            && !hasStarted(session)
            && !isLive(session)
    }

    /// A dragged session tab takes the place of the one it passes over.
    func moveSession(_ id: String, onto targetID: String) {
        let next = SessionOrder.moving(id, onto: targetID, in: config.sessions)
        guard next != config.sessions else { return }
        mutate { $0.sessions = next }
    }

    /// One step left (-1) or right (+1) among the project's sessions.
    func moveSession(_ id: String, by offset: Int) {
        guard let projectID = session(id)?.projectID else { return }
        let siblings = sessions(for: projectID)
        guard let index = siblings.firstIndex(where: { $0.id == id }),
              siblings.indices.contains(index + offset) else { return }
        moveSession(id, onto: siblings[index + offset].id)
    }

    @discardableResult
    func createSession(projectID: String, kind: PaneKind? = nil) -> TerminalSession {
        let session = makeSession(
            projectID: projectID,
            name: SessionNaming.placeholder(number: sessions(for: projectID).count + 1),
            pane: makePane(kind: kind ?? defaultPaneKind)
        )
        mutate {
            $0.sessions.append(session)
            $0.projectActivity[projectID] = Date()
        }
        return session
    }

    /// A one-terminal session, not yet saved. Its shell starts when it is
    /// first shown.
    private func makeSession(projectID: String, name: String, pane: TerminalPaneConfig? = nil) -> TerminalSession {
        let pane = pane ?? makePane(kind: defaultPaneKind)
        return TerminalSession(projectID: projectID, name: name, layout: .leaf(pane), focusedPaneID: pane.id)
    }

    /// True once a terminal of the session has been spawned in this run.
    func hasStarted(_ session: TerminalSession) -> Bool {
        session.panes.contains { paneRuntimes[$0.id]?.hasStarted == true }
    }

    /// A name you type stays: the session is never named after its
    /// conversations again. Confirming the name it already has changes
    /// nothing, and a blank one hands the naming back to Portly.
    func renameSession(_ id: String, to name: String) {
        guard let session = session(id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            guard session.isNamedByUser else { return }
            update(id) { $0.isNamedByUser = false }
            nameSessionAfterItsConversations(id)
            return
        }
        guard trimmed != session.name else { return }
        update(id) {
            $0.name = trimmed
            $0.isNamedByUser = true
        }
        forgetNaming(ofSession: id)
    }

    func removeSession(_ id: String) {
        guard let session = session(id) else { return }
        for pane in session.panes {
            endTerminal(pane.id, runtime: paneRuntimes.removeValue(forKey: pane.id))
        }
        mutate { $0.sessions.removeAll { $0.id == id } }
        forgetNaming(ofSession: id)
        if activeSessionID == id { activeSessionID = nil }
    }

    // MARK: - Session names

    /// The session's Claude terminals: the ones whose titles and
    /// conversations can name it.
    private func claudePanes(of session: TerminalSession) -> [TerminalPaneConfig] {
        session.panes.filter { $0.kind == .agent && $0.launchCommand?.hasPrefix("claude") == true }
    }

    private func namingSource(of session: TerminalSession) -> SessionNaming.Source {
        SessionNaming.source(topics: claudePanes(of: session).map {
            SessionNaming.topic(ofTitle: $0.title, launchCommand: $0.launchCommand)
        })
    }

    /// Bring the session's name up to date with what its Claude terminals
    /// are about, unless you named it or turned this off. One conversation:
    /// the session takes its title at once. Several: a small model is asked
    /// what they have in common, a moment later and only when there is
    /// something new to go by. `onlyIfUnnamed` leaves that question out for
    /// a session that already has a name of the kind.
    private func nameSessionAfterItsConversations(_ sessionID: String, onlyIfUnnamed: Bool = false) {
        guard config.nameSessionsAfterConversations,
              let session = session(sessionID), !session.isNamedByUser else { return }
        switch namingSource(of: session) {
        case .none:
            return
        case .title(let name):
            // A terminal of a session the model named lost its title for a
            // moment (its agent restarting, a cleared conversation): the
            // session keeps the name of the whole.
            if modelNamedTerminals[sessionID] == Set(claudePanes(of: session).map(\.id)) { return }
            modelNamedTerminals.removeValue(forKey: sessionID)
            setAutomaticName(name, ofSession: sessionID)
        case .model:
            if onlyIfUnnamed, !SessionNaming.isPlaceholder(session.name) { return }
            MainActor.assumeIsolated { namer.sessionChanged(sessionID) }
        }
    }

    /// At launch, and when the setting is turned on: every session takes the
    /// name its terminals' titles already call for. A session the model
    /// named in an earlier run keeps that name until something moves in it.
    private func nameUnnamedSessions() {
        for session in config.sessions {
            nameSessionAfterItsConversations(session.id, onlyIfUnnamed: true)
        }
    }

    private func setAutomaticName(_ name: String, ofSession sessionID: String) {
        guard !name.isEmpty, let session = session(sessionID), !session.isNamedByUser, session.name != name else { return }
        update(sessionID) { $0.name = name }
        ProjectWindowCenter.shared.sessionWasRenamed(inProject: session.projectID)
    }

    /// The model's answer, which was asked for a while ago: the session may
    /// have been named by hand, closed, or left with one conversation since.
    private func setModelName(_ name: String, ofSession sessionID: String) {
        guard namingSubject(ofSession: sessionID) != nil, let session = session(sessionID) else { return }
        modelNamedTerminals[sessionID] = Set(claudePanes(of: session).map(\.id))
        setAutomaticName(name, ofSession: sessionID)
    }

    private func forgetNaming(ofSession sessionID: String) {
        modelNamedTerminals.removeValue(forKey: sessionID)
        MainActor.assumeIsolated { namer.forget(sessionID) }
    }

    /// What the namer is given to work on; nil when the session is not, or
    /// no longer, one for the model to name.
    private func namingSubject(ofSession sessionID: String) -> SessionNamer.Subject? {
        guard config.nameSessionsAfterConversations,
              let session = session(sessionID), !session.isNamedByUser,
              namingSource(of: session) == .model else { return nil }
        let project = project(for: session)
        return SessionNamer.Subject(
            projectName: project?.name,
            projectRoot: project?.root ?? "",
            currentName: SessionNaming.isPlaceholder(session.name) ? nil : session.name,
            conversations: claudePanes(of: session).map { pane in
                SessionNaming.Conversation(
                    id: pane.agentSessionID ?? pane.id,
                    title: SessionNaming.topic(ofTitle: pane.title, launchCommand: pane.launchCommand)
                )
            }
        )
    }

    func removeSessions(inProject projectID: String) {
        for session in sessions(for: projectID) {
            removeSession(session.id)
        }
        endTerminal("quick_" + projectID, runtime: quickRuntimes.removeValue(forKey: projectID))
        if talvoPanelProjectID == projectID { talvoPanelProjectID = nil }
        if quickTerminalProjectID == projectID { quickTerminalProjectID = nil }
        mutate {
            $0.projectActivity.removeValue(forKey: projectID)
            $0.archivedProjects.remove(projectID)
            $0.projectOrder.removeAll { $0 == projectID }
            $0.talvoLinks.removeValue(forKey: projectID)
        }
    }

    // MARK: - Past chats

    /// Where a Claude conversation is open in Portly, if it is.
    func location(ofChat chatID: String) -> (sessionID: String, paneID: String)? {
        for session in config.sessions {
            if let pane = session.panes.first(where: { $0.agentSessionID == chatID }) {
                return (session.id, pane.id)
            }
        }
        return nil
    }

    /// Bring a past conversation back, from the Chats list of a session.
    ///
    /// Open in a terminal already, that terminal is shown. Otherwise it
    /// takes over the session's focused Claude terminal: the shell restarts
    /// on `claude --resume`, behind the launch screen, and the conversation
    /// that was there waits under Chats in turn. An agent at work is never
    /// cut off: the chat then opens in a session of its own.
    func resumeChat(_ chat: ClaudeChat, fromSession sessionID: String) {
        if let open = location(ofChat: chat.id) {
            reveal(paneID: open.paneID, inSession: open.sessionID)
            return
        }
        guard let session = session(sessionID) else { return }
        let claudePanes = session.panes.filter { $0.kind == .agent && $0.launchCommand?.hasPrefix("claude") == true }
        let target = claudePanes.first { $0.id == session.focusedPaneID } ?? claudePanes.first
        guard let target, activity(for: target.id) != .working else {
            let pane = TerminalPaneConfig(
                kind: .agent,
                launchCommand: claudeLaunchCommand,
                title: chat.title,
                agentSessionID: chat.id
            )
            let resumed = makeSession(
                projectID: session.projectID,
                name: SessionNaming.placeholder(number: sessions(for: session.projectID).count + 1),
                pane: pane
            )
            mutate { $0.sessions.append(resumed) }
            nameSessionAfterItsConversations(resumed.id)
            touchProject(session.projectID)
            navigate(to: .session(resumed.id))
            return
        }
        update(sessionID) {
            $0.focusedPaneID = target.id
            $0.layout = $0.layout.updatingPane(target.id) { pane in
                pane.agentSessionID = chat.id
                pane.title = chat.title
            }
        }
        nameSessionAfterItsConversations(sessionID)
        touchProject(session.projectID)
        // A terminal never shown yet starts on the chat when it is; one that
        // runs restarts on it now.
        guard let runtime = paneRuntimes[target.id],
              let pane = self.session(sessionID)?.layout.pane(target.id) else { return }
        if PortlyVariant.current.isRemote {
            runtime.reset(remoteLaunch: remoteLaunch(for: pane))
        } else {
            let root = project(for: session).map { NSString(string: $0.root).expandingTildeInPath }
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            runtime.reset(launchCommand: effectiveLaunchCommand(for: pane, projectRoot: root))
        }
        DispatchQueue.main.async { runtime.focus() }
    }

    /// The default agent when it is Claude Code, with its flags; plain
    /// `claude` when another agent is the default.
    private var claudeLaunchCommand: String {
        if presetUsesClaude, let command = config.agentLaunchCommand { return command }
        return AgentPreset.claude.command(custom: "") ?? "claude"
    }

    private func reveal(paneID: String, inSession sessionID: String) {
        focusPane(sessionID: sessionID, paneID: paneID)
        navigate(to: .session(sessionID))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.paneRuntimes[paneID]?.focus()
        }
    }

    // MARK: - Talvo

    /// The Talvo project a Portly project mirrors, if it was linked.
    func talvoProjectID(for projectID: String) -> String? {
        config.talvoLinks[projectID]
    }

    /// Link a Portly project to a Talvo project, or unlink it with nil.
    func linkTalvoProject(_ talvoProjectID: String?, to projectID: String) {
        mutate {
            if let talvoProjectID {
                $0.talvoLinks[projectID] = talvoProjectID
            } else {
                $0.talvoLinks.removeValue(forKey: projectID)
            }
        }
        if talvoProjectID == nil, talvoPanelProjectID == projectID { talvoPanelProjectID = nil }
    }

    /// Give each project here the Talvo link its namesake has in the other
    /// Portly on this Mac, when it has none of its own. The two apps list
    /// the same projects under different ids, so names are what match.
    /// Returns how many links were added.
    @discardableResult
    func adoptSiblingTalvoLinks(projects: [Project]) -> Int {
        let folder = PortlyPaths.configDirectory
            .deletingLastPathComponent()
            .appendingPathComponent(TalvoCredentials.sibling.configDirectoryName, isDirectory: true)
        let adopted = SiblingTalvoLinks.read(
            configFile: folder.appendingPathComponent("config.json"),
            studioFile: folder.appendingPathComponent("studio.json")
        ).matching(projects, alreadyLinked: Set(config.talvoLinks.keys))
        guard !adopted.isEmpty else { return 0 }
        mutate { config in
            for (projectID, talvoID) in adopted { config.talvoLinks[projectID] = talvoID }
        }
        return adopted.count
    }

    /// Show or hide the Talvo mirror of a project over the detail area.
    func toggleTalvoPanel(projectID: String) {
        if talvoPanelProjectID == projectID {
            talvoPanelProjectID = nil
        } else {
            if quickTerminalProjectID == projectID { quickTerminalProjectID = nil }
            if envPanelProjectID == projectID { envPanelProjectID = nil }
            talvoPanelProjectID = projectID
        }
    }

    // MARK: - Panes

    private var defaultPaneKind: PaneKind {
        config.launchAgentInNewPanes && config.agentLaunchCommand != nil ? .agent : .shell
    }

    private var presetUsesClaude: Bool {
        config.agentLaunchCommand?.hasPrefix("claude") == true
    }

    private func makePane(kind: PaneKind) -> TerminalPaneConfig {
        switch kind {
        case .agent:
            return TerminalPaneConfig(
                kind: .agent,
                launchCommand: config.agentLaunchCommand,
                title: config.defaultAgent.shortName,
                agentSessionID: presetUsesClaude ? UUID().uuidString.lowercased() : nil
            )
        case .shell:
            return TerminalPaneConfig(kind: .shell, launchCommand: nil, title: "Shell")
        }
    }

    func canAddPane(to sessionID: String) -> Bool {
        guard let session = session(sessionID) else { return false }
        return session.panes.count < config.maxPanesPerSession
    }

    /// Split the focused pane (or the given one): the new terminal opens to
    /// its right or below it, or to its left with `before`. Returns its id.
    @discardableResult
    func split(
        sessionID: String,
        paneID: String? = nil,
        axis: SplitAxis,
        before: Bool = false,
        kind: PaneKind? = nil
    ) -> String? {
        guard var session = session(sessionID), canAddPane(to: sessionID) else {
            NSSound.beep()
            return nil
        }
        let target = paneID ?? session.focusedPaneID ?? session.panes.last?.id
        guard let target, session.layout.contains(target) else { return nil }
        let pane = makePane(kind: kind ?? defaultPaneKind)
        session.layout = session.layout.splitting(target, axis: axis, adding: pane, before: before)
        session.focusedPaneID = pane.id
        session.zoomedPaneID = nil
        replace(session)
        return pane.id
    }

    func closePane(sessionID: String, paneID: String) {
        guard var session = session(sessionID) else { return }
        endTerminal(paneID, runtime: paneRuntimes.removeValue(forKey: paneID))
        guard let layout = session.layout.removing(paneID) else {
            // The window that showed it moves on to the session that slides
            // into its place (see `SidebarSessions.successor`).
            removeSession(sessionID)
            return
        }
        session.layout = layout
        if session.zoomedPaneID == paneID { session.zoomedPaneID = nil }
        if session.focusedPaneID == paneID || session.focusedPaneID == nil {
            session.focusedPaneID = layout.paneIDs.first
        }
        replace(session)
        nameSessionAfterItsConversations(sessionID)
        if let next = session.focusedPaneID {
            DispatchQueue.main.async { self.paneRuntimes[next]?.focus() }
        }
    }

    func focusPane(sessionID: String, paneID: String) {
        guard let session = session(sessionID), session.focusedPaneID != paneID else { return }
        update(sessionID) { $0.focusedPaneID = paneID }
        for pane in session.panes where pane.id != paneID {
            paneRuntimes[pane.id]?.markUnfocused()
        }
    }

    func focusAdjacent(sessionID: String, offset: Int) {
        guard let session = session(sessionID) else { return }
        let ids = session.layout.paneIDs
        guard ids.count > 1 else { return }
        let current = ids.firstIndex(of: session.focusedPaneID ?? "") ?? 0
        let next = ids[(current + offset + ids.count) % ids.count]
        update(sessionID) {
            $0.focusedPaneID = next
            if $0.zoomedPaneID != nil { $0.zoomedPaneID = next }
        }
        paneRuntimes[next]?.focus()
    }

    func toggleZoom(sessionID: String, paneID: String? = nil) {
        guard let session = session(sessionID) else { return }
        let target = paneID ?? session.focusedPaneID
        update(sessionID) {
            if $0.zoomedPaneID != nil, paneID == nil || $0.zoomedPaneID == paneID {
                $0.zoomedPaneID = nil
            } else {
                $0.zoomedPaneID = target
                if let target { $0.focusedPaneID = target }
            }
        }
        if let target { DispatchQueue.main.async { self.paneRuntimes[target]?.focus() } }
    }

    func setRatio(sessionID: String, splitID: String, ratio: Double) {
        update(sessionID) {
            $0.layout = $0.layout.updatingRatio(splitID: splitID, ratio: min(max(ratio, 0.15), 0.85))
        }
    }

    // MARK: - Runtimes

    /// The command a pane types on start: the preset, plus Claude's session id
    /// so a conversation survives an app relaunch.
    private func effectiveLaunchCommand(for pane: TerminalPaneConfig, projectRoot: String) -> String? {
        guard let base = pane.launchCommand else { return nil }
        guard let sessionID = pane.agentSessionID else { return base }
        let hasTranscript = ClaudeTranscripts.transcriptExists(sessionID: sessionID, projectRoot: projectRoot)
        return ClaudeTranscripts.launchCommand(
            base: base,
            sessionID: sessionID,
            hasTranscript: hasTranscript,
            resumeNote: hasTranscript ? ResumeNotes.take(sessionID: sessionID) : nil
        )
    }

    // MARK: - Remote terminals

    /// Where the terminal `id` lives on the host; nil in the local app.
    private func remoteTarget(for id: String, launch: RemoteLaunch?) -> RemoteTerminalTarget? {
        guard PortlyVariant.current.isRemote else { return nil }
        return RemoteTerminalTarget(
            alias: RemoteHost.shared.alias,
            sessionName: RemotePane.sessionName(for: id),
            launch: launch
        )
    }

    /// What a new session of the pane starts with on the host. Whether the
    /// conversation is opened or resumed is the host's call: it has the
    /// transcripts.
    private func remoteLaunch(for pane: TerminalPaneConfig) -> RemoteLaunch? {
        guard let command = pane.launchCommand, !command.isEmpty else { return nil }
        let resumable = command.hasPrefix("claude") ? pane.agentSessionID : nil
        return RemoteLaunch(command: command, conversationID: resumable)
    }

    /// The project of the terminal that runs under this name on the host;
    /// nil for a free terminal's tab or a name that is no terminal's.
    func projectID(ofHostSession name: String) -> String? {
        for session in config.sessions {
            if session.panes.contains(where: { RemotePane.sessionName(for: $0.id) == name }) { return session.projectID }
        }
        return Supervisor.shared.projects.first { RemotePane.sessionName(for: "quick_" + $0.id) == name }?.id
    }

    /// Close a terminal for good. A remote one may never have been attached
    /// in this run (no runtime) and still be running on the host: it is
    /// ended there by name.
    private func endTerminal(_ id: String, runtime: TerminalPaneRuntime?) {
        if let runtime {
            runtime.terminate()
        } else if PortlyVariant.current.isRemote {
            RemoteHost.shared.endSession(named: RemotePane.sessionName(for: id))
            // Its draft, kept from an earlier run, has nowhere to go any more.
            RemoteDraftStore.shared.set(nil, for: id)
        }
    }

    /// Start over in one pane: a fresh shell, and a fresh conversation id.
    func resetPane(sessionID: String, paneID: String) {
        guard let session = session(sessionID), var pane = session.layout.pane(paneID) else { return }
        if pane.agentSessionID != nil {
            pane.agentSessionID = UUID().uuidString.lowercased()
            let newID = pane.agentSessionID
            update(sessionID) {
                $0.layout = $0.layout.updatingPane(paneID) { $0.agentSessionID = newID }
            }
        }
        if PortlyVariant.current.isRemote {
            paneRuntimes[paneID]?.reset(remoteLaunch: remoteLaunch(for: pane))
            return
        }
        let root = project(for: session).map { NSString(string: $0.root).expandingTildeInPath }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let command = effectiveLaunchCommand(for: pane, projectRoot: root)
        if let runtime = paneRuntimes[paneID] {
            runtime.reset(launchCommand: command)
        }
    }

    /// The live shell for a pane, spawned on first request.
    func runtime(for pane: TerminalPaneConfig, in session: TerminalSession) -> TerminalPaneRuntime {
        if let existing = paneRuntimes[pane.id] { return existing }
        let remote = remoteTarget(for: pane.id, launch: remoteLaunch(for: pane))
        let root: String
        if remote != nil {
            // A path on the host, absolute as the folder picker gave it.
            root = project(for: session)?.root ?? ""
        } else {
            root = project(for: session).map { NSString(string: $0.root).expandingTildeInPath }
                ?? FileManager.default.homeDirectoryForCurrentUser.path
        }
        let runtime = TerminalPaneRuntime(
            id: pane.id,
            projectID: session.projectID,
            projectRoot: root,
            kind: pane.kind,
            launchCommand: remote != nil ? pane.launchCommand : effectiveLaunchCommand(for: pane, projectRoot: root),
            initialTitle: pane.title ?? (pane.kind == .agent ? config.defaultAgent.shortName : "Shell"),
            fontSize: CGFloat(config.fontSize),
            remote: remote
        )
        let sessionID = session.id
        runtime.onFocus = { [weak self] runtime in
            self?.focusPane(sessionID: sessionID, paneID: runtime.id)
        }
        runtime.onCloseShortcut = { [weak self] runtime in
            self?.closePane(sessionID: sessionID, paneID: runtime.id)
        }
        runtime.onTitleChange = { [weak self] runtime in
            guard let self else { return }
            self.update(sessionID) {
                $0.layout = $0.layout.updatingPane(runtime.id) { $0.title = runtime.title }
            }
            self.nameSessionAfterItsConversations(sessionID)
        }
        runtime.onExit = { [weak self] _ in
            self?.bump()
        }
        paneRuntimes[pane.id] = runtime
        // Asked for while a view is drawn: tell the sidebar a beat later
        // that the session has started.
        DispatchQueue.main.async { [weak self] in self?.bump() }
        return runtime
    }

    func existingRuntime(paneID: String) -> TerminalPaneRuntime? {
        paneRuntimes[paneID]
    }

    func focusedRuntime(sessionID: String) -> TerminalPaneRuntime? {
        guard let session = session(sessionID), let id = session.focusedPaneID else { return nil }
        return paneRuntimes[id]
    }

    /// True when any pane of the session has a live shell: attached here,
    /// or, in the remote variant, still running on the host.
    func isLive(_ session: TerminalSession) -> Bool {
        session.panes.contains { pane in
            if paneRuntimes[pane.id]?.isRunning == true { return true }
            guard PortlyVariant.current.isRemote else { return false }
            return RemoteHost.shared.sessions[RemotePane.sessionName(for: pane.id)] != nil
        }
    }

    /// One scratch shell per project, kept while the app runs.
    func quickTerminal(for project: Project) -> TerminalPaneRuntime {
        if let existing = quickRuntimes[project.id] { return existing }
        let remote = remoteTarget(for: "quick_" + project.id, launch: nil)
        let runtime = TerminalPaneRuntime(
            id: "quick_" + project.id,
            projectID: project.id,
            projectRoot: remote != nil ? project.root : NSString(string: project.root).expandingTildeInPath,
            kind: .shell,
            launchCommand: nil,
            initialTitle: "Quick terminal",
            fontSize: CGFloat(config.fontSize),
            remote: remote
        )
        quickRuntimes[project.id] = runtime
        return runtime
    }

    func setQuickTerminalSize(_ size: CGSize) {
        mutate { $0.quickTerminalSize = size }
    }

    func setEnvPanelSize(_ size: CGSize) {
        mutate { $0.envPanelSize = size }
    }

    /// The quick terminal of the project on screen in the key window, when
    /// it floats there.
    private var visibleQuickRuntime: TerminalPaneRuntime? {
        guard let projectID = activeProjectID, quickTerminalProjectID == projectID else { return nil }
        return quickRuntimes[projectID]
    }

    /// The two floating panels share a window's top-right corner, so one at
    /// a time per project.
    func toggleQuickTerminal() {
        guard let projectID = activeProjectID else { NSSound.beep(); return }
        if quickTerminalProjectID == projectID {
            quickTerminalProjectID = nil
        } else {
            if envPanelProjectID == projectID { envPanelProjectID = nil }
            if talvoPanelProjectID == projectID { talvoPanelProjectID = nil }
            quickTerminalProjectID = projectID
        }
    }

    func toggleEnvPanel(projectID: String) {
        if envPanelProjectID == projectID {
            envPanelProjectID = nil
        } else {
            if quickTerminalProjectID == projectID { quickTerminalProjectID = nil }
            if talvoPanelProjectID == projectID { talvoPanelProjectID = nil }
            envPanelProjectID = projectID
        }
    }

    /// Whether `insertIntoFocusedTerminal` has somewhere to type: the quick
    /// terminal when it shows, else a live focused pane of the session on screen.
    var canInsertIntoFocusedTerminal: Bool {
        if visibleQuickRuntime?.isRunning == true { return true }
        guard let sessionID = activeSessionID else { return false }
        return focusedRuntime(sessionID: sessionID)?.isRunning == true
    }

    /// Type text into the focused pane of the active session (or the quick
    /// terminal when it is showing), without pressing Return.
    func insertIntoFocusedTerminal(_ text: String) {
        if let runtime = visibleQuickRuntime {
            runtime.send(text: text)
            runtime.focus()
            return
        }
        guard let sessionID = activeSessionID, let runtime = focusedRuntime(sessionID: sessionID) else {
            NSSound.beep()
            return
        }
        runtime.send(text: text)
        runtime.focus()
    }

    // MARK: - Settings

    func updateSettings(_ change: (inout StudioConfig) -> Void) {
        let previousFont = config.fontSize
        let namedSessions = config.nameSessionsAfterConversations
        mutate(change)
        if config.nameSessionsAfterConversations, !namedSessions { nameUnnamedSessions() }
        if config.fontSize != previousFont {
            // One size for every terminal there is: sessions, quick
            // terminals, the free terminal's tabs and the servers.
            let size = CGFloat(config.fontSize)
            for runtime in paneRuntimes.values { runtime.setFontSize(size) }
            for runtime in quickRuntimes.values { runtime.setFontSize(size) }
            for runtime in tabRuntimes.values { runtime.setFontSize(size) }
            for runtime in Supervisor.shared.runtimes.values { runtime.applyTerminalFontSize() }
        }
    }

    // MARK: - Commands

    func perform(_ command: StudioCommand) {
        // The free terminal reads the shortcuts only while its window, the
        // main one, has the keyboard; a project window keeps its own.
        if terminalWorkspaceVisible, !ProjectWindowCenter.shared.isKeyWindowProjectWindow,
           performInTerminalWorkspace(command) { return }
        switch command {
        case .newSession:
            guard let projectID = activeProjectID else { NSSound.beep(); return }
            let session = createSession(projectID: projectID)
            navigate(to: .session(session.id))
        case .newPane(let kind):
            guard let sessionID = activeSessionID else { NSSound.beep(); return }
            split(sessionID: sessionID, axis: .horizontal, kind: kind)
        case .splitRight:
            guard let sessionID = activeSessionID else { NSSound.beep(); return }
            split(sessionID: sessionID, axis: .horizontal)
        case .splitLeft:
            guard let sessionID = activeSessionID else { NSSound.beep(); return }
            split(sessionID: sessionID, axis: .horizontal, before: true)
        case .splitDown:
            guard let sessionID = activeSessionID else { NSSound.beep(); return }
            split(sessionID: sessionID, axis: .vertical)
        case .closePane:
            guard let sessionID = activeSessionID, let paneID = session(sessionID)?.focusedPaneID else {
                NSSound.beep()
                return
            }
            closePane(sessionID: sessionID, paneID: paneID)
        case .toggleZoom:
            guard let sessionID = activeSessionID else { return }
            toggleZoom(sessionID: sessionID)
        case .focusNext:
            guard let sessionID = activeSessionID else { return }
            focusAdjacent(sessionID: sessionID, offset: 1)
        case .focusPrevious:
            guard let sessionID = activeSessionID else { return }
            focusAdjacent(sessionID: sessionID, offset: -1)
        case .nextSession:
            selectAdjacentSession(offset: 1)
        case .previousSession:
            selectAdjacentSession(offset: -1)
        case .resetPane:
            guard let sessionID = activeSessionID, let paneID = session(sessionID)?.focusedPaneID else {
                NSSound.beep()
                return
            }
            resetPane(sessionID: sessionID, paneID: paneID)
        case .toggleQuickTerminal:
            toggleQuickTerminal()
        case .editEnvironment:
            guard let projectID = activeProjectID else { NSSound.beep(); return }
            toggleEnvPanel(projectID: projectID)
        case .clearTerminal:
            if let runtime = visibleQuickRuntime {
                runtime.clear()
            } else if let sessionID = activeSessionID {
                focusedRuntime(sessionID: sessionID)?.clear()
            }
        case .draftPrompt:
            toggleDraft(of: visibleQuickRuntime ?? activeSessionID.flatMap(focusedRuntime(sessionID:)))
        }
    }

    /// Open the draft of a remote terminal, or close it and hand the
    /// keyboard back. A local terminal has none: typing there costs nothing.
    private func toggleDraft(of runtime: TerminalPaneRuntime?) {
        guard let runtime, let composer = runtime.composer else { NSSound.beep(); return }
        if composer.toggle() { runtime.focus() }
    }

    /// The same shortcuts, read as a browser reads them while the free
    /// terminal is on screen: tabs instead of panes. False hands the command
    /// back to the session logic.
    private func performInTerminalWorkspace(_ command: StudioCommand) -> Bool {
        switch command {
        case .newPane:
            createTerminalTab()
        case .closePane:
            guard let tab = activeTerminalTab else { NSSound.beep(); return true }
            closeTerminalTab(tab.id)
        case .focusNext:
            selectAdjacentTerminalTab(offset: 1)
        case .focusPrevious:
            selectAdjacentTerminalTab(offset: -1)
        case .resetPane:
            guard let tab = activeTerminalTab else { NSSound.beep(); return true }
            tabRuntimes[tab.id]?.restart()
        case .clearTerminal:
            guard let tab = activeTerminalTab else { return true }
            tabRuntimes[tab.id]?.clear()
        case .draftPrompt:
            toggleDraft(of: activeTerminalTab.flatMap { tabRuntimes[$0.id] })
        case .splitRight, .splitLeft, .splitDown, .toggleZoom:
            NSSound.beep()
        case .newSession, .toggleQuickTerminal, .editEnvironment, .nextSession, .previousSession:
            return false
        }
        return true
    }

    // MARK: - Lifecycle

    /// Called on quit: every shell goes down with the app. Remote terminals
    /// are only let go of: they keep running on the host, to be found again
    /// at the next launch.
    func terminateEverything() {
        store.saveNow()
        // Drafts, and prompts still waiting for the host, are found again
        // at the next launch.
        if PortlyVariant.current.isRemote { RemoteDraftStore.shared.flush() }
        for runtime in paneRuntimes.values { runtime.detach() }
        for runtime in quickRuntimes.values { runtime.detach() }
        for runtime in tabRuntimes.values { runtime.detach() }
    }

    // MARK: - Mutation helpers

    private func mutate(_ change: (inout StudioConfig) -> Void) {
        store.mutate(change)
        config = store.config
    }

    private func update(_ sessionID: String, _ change: (inout TerminalSession) -> Void) {
        mutate { config in
            guard let index = config.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
            change(&config.sessions[index])
        }
    }

    private func replace(_ session: TerminalSession) {
        mutate { config in
            guard let index = config.sessions.firstIndex(where: { $0.id == session.id }) else { return }
            config.sessions[index] = session
        }
    }

    private func bump() {
        revision &+= 1
    }
}

// MARK: - Terminals, for the Things panel

/// A live Portly terminal: a session pane or a free-terminal tab.
struct WatchedTerminal: Equatable {
    let paneID: String
    let shellPID: Int32
    /// The folder it works in: the project root, or the tab's current folder.
    let directory: String
    let projectID: String?
}

extension StudioWorkspace {
    /// Every terminal whose shell runs. Quick terminals are left out: they
    /// are scratch shells, not where agents are put to work.
    func watchedTerminals() -> [WatchedTerminal] {
        let panes = paneRuntimes.values.compactMap { runtime -> WatchedTerminal? in
            guard let pid = runtime.shellPID else { return nil }
            return WatchedTerminal(paneID: runtime.id, shellPID: pid, directory: runtime.projectRoot, projectID: runtime.projectID)
        }
        let tabs = tabRuntimes.values.compactMap { runtime -> WatchedTerminal? in
            guard let pid = runtime.shellPID else { return nil }
            return WatchedTerminal(
                paneID: runtime.id,
                shellPID: pid,
                directory: runtime.currentDirectory ?? runtime.projectRoot,
                projectID: nil
            )
        }
        return panes + tabs
    }

    /// "Project · Session 2" for a pane, "Terminal · name" for a tab; nil
    /// once the terminal was closed.
    func terminalName(paneID: String) -> String? {
        if let tab = config.terminalTabs.first(where: { $0.id == paneID }) {
            let title = tab.name ?? tabRuntimes[paneID]?.title ?? "Tab"
            return "Terminal · \(title)"
        }
        guard let session = config.sessions.first(where: { $0.layout.contains(paneID) }) else { return nil }
        let project = project(for: session)?.name ?? "Project"
        return session.panes.count > 1
            ? "\(project) · \(session.name) · \((session.panes.firstIndex { $0.id == paneID } ?? 0) + 1)"
            : "\(project) · \(session.name)"
    }

    /// Shows the terminal and puts the keyboard in it. False when it is gone.
    @discardableResult
    func revealTerminal(paneID: String) -> Bool {
        if config.terminalTabs.contains(where: { $0.id == paneID }) {
            navigate(to: .terminal)
            selectTerminalTab(paneID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.tabRuntimes[paneID]?.focus()
            }
            return true
        }
        guard let session = config.sessions.first(where: { $0.layout.contains(paneID) }) else { return false }
        if isArchived(session.projectID) { unarchiveProject(session.projectID) }
        reveal(paneID: paneID, inSession: session.id)
        return true
    }

    /// Hands the keyboard to the terminal on screen in the main window: the
    /// session's focused one, or the free terminal's tab.
    func focusTerminalOnScreen() {
        DispatchQueue.main.async { [self] in
            if terminalWorkspaceVisible, let tab = activeTerminalTab {
                tabRuntimes[tab.id]?.focus()
            } else if let sessionID = activeSessionID {
                focusedRuntime(sessionID: sessionID)?.focus()
            }
        }
    }

    /// The terminal you are looking at, to link by hand.
    func terminalOnScreen() -> String? {
        if terminalWorkspaceVisible, !ProjectWindowCenter.shared.isKeyWindowProjectWindow {
            return config.activeTerminalTabID
        }
        guard let sessionID = activeSessionID, let session = session(sessionID) else { return nil }
        return session.focusedPaneID ?? session.panes.first?.id
    }
}
