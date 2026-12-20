import Foundation
import PortlyCore

// MARK: - Terminal sessions (what lives in ~/.config/portly/studio.json)

/// What a pane runs on top of the login shell.
enum PaneKind: String, Codable, Hashable {
    /// A coding agent (Claude Code, Codex…) launched from the default preset.
    case agent
    /// A plain interactive shell.
    case shell
}

struct TerminalPaneConfig: Codable, Identifiable, Hashable {
    var id: String
    var kind: PaneKind
    /// Command typed into the shell right after it starts. Nil keeps a bare shell.
    var launchCommand: String?
    /// Last title reported by the process (OSC 0/2), kept so a restored session
    /// reads the same before its shells are respawned.
    var title: String?
    /// Claude Code conversation id for this pane, so a relaunch resumes the
    /// same chat (`--resume`) instead of starting over.
    var agentSessionID: String?

    init(
        id: String = TerminalPaneConfig.newID(),
        kind: PaneKind,
        launchCommand: String? = nil,
        title: String? = nil,
        agentSessionID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.launchCommand = launchCommand
        self.title = title
        self.agentSessionID = agentSessionID
    }

    static func newID() -> String { "pane_" + String(UUID().uuidString.prefix(8)).lowercased() }
}

enum SplitAxis: String, Codable, Hashable {
    /// Panes side by side (a vertical divider).
    case horizontal
    /// Panes stacked (a horizontal divider).
    case vertical
}

/// A binary split tree. Small enough that every operation is a plain recursion.
indirect enum PaneLayout: Codable, Hashable {
    case leaf(TerminalPaneConfig)
    case split(id: String, axis: SplitAxis, ratio: Double, first: PaneLayout, second: PaneLayout)

    static func newSplitID() -> String { "split_" + String(UUID().uuidString.prefix(8)).lowercased() }

    var panes: [TerminalPaneConfig] {
        switch self {
        case .leaf(let pane): return [pane]
        case .split(_, _, _, let first, let second): return first.panes + second.panes
        }
    }

    var paneIDs: [String] { panes.map(\.id) }

    func pane(_ id: String) -> TerminalPaneConfig? {
        panes.first { $0.id == id }
    }

    func contains(_ id: String) -> Bool {
        paneIDs.contains(id)
    }

    /// Replace the leaf `paneID` with a split holding it and `newPane`:
    /// after it (right or below), or before it (left) when `before` is set.
    func splitting(_ paneID: String, axis: SplitAxis, adding newPane: TerminalPaneConfig, before: Bool = false) -> PaneLayout {
        switch self {
        case .leaf(let pane):
            guard pane.id == paneID else { return self }
            return .split(
                id: PaneLayout.newSplitID(),
                axis: axis,
                ratio: 0.5,
                first: .leaf(before ? newPane : pane),
                second: .leaf(before ? pane : newPane)
            )
        case .split(let id, let splitAxis, let ratio, let first, let second):
            return .split(
                id: id,
                axis: splitAxis,
                ratio: ratio,
                first: first.splitting(paneID, axis: axis, adding: newPane, before: before),
                second: second.splitting(paneID, axis: axis, adding: newPane, before: before)
            )
        }
    }

    /// Remove a leaf; a split left with a single child collapses into it.
    /// Returns nil when the tree becomes empty.
    func removing(_ paneID: String) -> PaneLayout? {
        switch self {
        case .leaf(let pane):
            return pane.id == paneID ? nil : self
        case .split(let id, let axis, let ratio, let first, let second):
            let newFirst = first.removing(paneID)
            let newSecond = second.removing(paneID)
            switch (newFirst, newSecond) {
            case (nil, nil): return nil
            case (let only?, nil), (nil, let only?): return only
            case (let f?, let s?): return .split(id: id, axis: axis, ratio: ratio, first: f, second: s)
            }
        }
    }

    func updatingRatio(splitID: String, ratio newRatio: Double) -> PaneLayout {
        switch self {
        case .leaf: return self
        case .split(let id, let axis, let ratio, let first, let second):
            if id == splitID {
                return .split(id: id, axis: axis, ratio: newRatio, first: first, second: second)
            }
            return .split(
                id: id,
                axis: axis,
                ratio: ratio,
                first: first.updatingRatio(splitID: splitID, ratio: newRatio),
                second: second.updatingRatio(splitID: splitID, ratio: newRatio)
            )
        }
    }

    func updatingPane(_ paneID: String, _ change: (inout TerminalPaneConfig) -> Void) -> PaneLayout {
        switch self {
        case .leaf(var pane):
            guard pane.id == paneID else { return self }
            change(&pane)
            return .leaf(pane)
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(
                id: id,
                axis: axis,
                ratio: ratio,
                first: first.updatingPane(paneID, change),
                second: second.updatingPane(paneID, change)
            )
        }
    }
}

struct TerminalSession: Codable, Identifiable, Hashable {
    var id: String
    var projectID: String
    var name: String
    /// True once you typed the name yourself: it then stays as it is. Until
    /// then the session is named after its conversations (`SessionNaming`).
    var isNamedByUser: Bool
    var createdAt: Date
    var layout: PaneLayout
    var focusedPaneID: String?
    var zoomedPaneID: String?

    init(
        id: String = TerminalSession.newID(),
        projectID: String,
        name: String,
        isNamedByUser: Bool = false,
        createdAt: Date = Date(),
        layout: PaneLayout,
        focusedPaneID: String? = nil,
        zoomedPaneID: String? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.name = name
        self.isNamedByUser = isNamedByUser
        self.createdAt = createdAt
        self.layout = layout
        self.focusedPaneID = focusedPaneID
        self.zoomedPaneID = zoomedPaneID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        projectID = try c.decode(String.self, forKey: .projectID)
        name = try c.decode(String.self, forKey: .name)
        // A file written before sessions named themselves says nothing of
        // who chose the name: there, anything but "Session 3" was typed.
        isNamedByUser = try c.decodeIfPresent(Bool.self, forKey: .isNamedByUser) ?? !SessionNaming.isPlaceholder(name)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        layout = try c.decode(PaneLayout.self, forKey: .layout)
        focusedPaneID = try c.decodeIfPresent(String.self, forKey: .focusedPaneID)
        zoomedPaneID = try c.decodeIfPresent(String.self, forKey: .zoomedPaneID)
    }

    static func newID() -> String { "ses_" + String(UUID().uuidString.prefix(8)).lowercased() }

    var panes: [TerminalPaneConfig] { layout.panes }
}

/// The order of a project's sessions, as its window's tab strip shows them.
enum SessionOrder {
    /// `sessions` with `id` moved to where `targetID` is, the way a dragged
    /// tab takes the place of the one it passes over. Sessions of other
    /// projects keep their places in the shared list.
    static func moving(_ id: String, onto targetID: String, in sessions: [TerminalSession]) -> [TerminalSession] {
        guard id != targetID,
              let from = sessions.firstIndex(where: { $0.id == id }),
              let to = sessions.firstIndex(where: { $0.id == targetID }) else { return sessions }
        var next = sessions
        let moved = next.remove(at: from)
        next.insert(moved, at: to)
        return next
    }

    /// The session to show once `removedID` is gone: the one that slides
    /// into its place, else the new last one, as a browser picks a tab.
    static func successor(afterRemoving removedID: String, from projectSessions: [TerminalSession]) -> String? {
        guard let index = projectSessions.firstIndex(where: { $0.id == removedID }) else {
            return projectSessions.first?.id
        }
        let remaining = projectSessions.filter { $0.id != removedID }
        guard !remaining.isEmpty else { return nil }
        return remaining[min(index, remaining.count - 1)].id
    }
}

/// The sidebar read top to bottom as one list of sessions: what ⌘1…⌘9 and
/// "next session" count in, and what tells which session takes over from
/// one that closes.
enum SidebarSessions {
    /// Every session of the listed projects, project after project, each
    /// project's sessions in their own order.
    static func ordered(projectIDs: [String], sessions: [TerminalSession]) -> [String] {
        projectIDs.flatMap { projectID in
            sessions.filter { $0.projectID == projectID }.map(\.id)
        }
    }

    /// The session to show once `closedID` is gone from `before`: the one
    /// that slid into its place in `after`, else the new last one. Nil when
    /// nothing is left.
    static func successor(of closedID: String, before: [String], after: [String]) -> String? {
        guard !after.isEmpty else { return nil }
        guard let index = before.firstIndex(of: closedID) else { return after.first }
        // What followed it and is still there comes first, then what preceded.
        if let next = before[(index + 1)...].first(where: after.contains) { return next }
        return before[..<index].last(where: after.contains) ?? after.first
    }

    /// The session `offset` places away from `currentID`, wrapping around.
    static func adjacent(to currentID: String?, by offset: Int, in ordered: [String]) -> String? {
        guard !ordered.isEmpty else { return nil }
        guard let currentID, let index = ordered.firstIndex(of: currentID) else {
            return offset >= 0 ? ordered.first : ordered.last
        }
        return ordered[(index + offset + ordered.count) % ordered.count]
    }
}

/// What becomes of the last run's sessions when Portly starts.
enum LaunchSessions {
    struct Plan: Equatable {
        /// Sessions that stay and start at once: an agent left a resume note
        /// for one of their conversations, asking to carry on after a quit.
        var kept: [TerminalSession]
        /// The projects that get a fresh session, in sidebar order: every
        /// listed one that keeps nothing.
        var freshSessionProjects: [String]
    }

    /// Everything else is put away. A Claude conversation lives on in its
    /// transcript and comes back from Chats; a shell has nothing to keep.
    static func plan(
        sessions: [TerminalSession],
        listedProjects: [String],
        resumeNoteIDs: Set<String>
    ) -> Plan {
        let kept = sessions.filter { session in
            session.panes.contains { pane in pane.agentSessionID.map(resumeNoteIDs.contains) == true }
        }
        let covered = Set(kept.map(\.projectID))
        return Plan(kept: kept, freshSessionProjects: listedProjects.filter { !covered.contains($0) })
    }
}

// MARK: - Free terminal tabs

/// One tab of the free terminal: a login shell that belongs to no project and
/// starts in your home folder, or wherever it was last time.
struct TerminalTab: Codable, Identifiable, Hashable {
    var id: String
    /// A name you gave it. Nil shows what the shell reports (its title or
    /// its folder).
    var name: String?
    var createdAt: Date
    /// The folder the shell was in when last seen (OSC 7), so a relaunch
    /// reopens the tab where you left it rather than at home.
    var lastDirectory: String?

    init(
        id: String = TerminalTab.newID(),
        name: String? = nil,
        createdAt: Date = Date(),
        lastDirectory: String? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.lastDirectory = lastDirectory
    }

    static func newID() -> String { "tab_" + String(UUID().uuidString.prefix(8)).lowercased() }
}

/// The tab strip's arithmetic, kept pure so it can be checked.
enum TerminalTabs {
    /// A new tab goes right after the active one, as in a browser, so a tab
    /// opened from the middle does not land at the far end.
    static func inserting(_ tab: TerminalTab, into tabs: [TerminalTab], after activeID: String?) -> [TerminalTab] {
        var next = tabs
        if let activeID, let index = next.firstIndex(where: { $0.id == activeID }) {
            next.insert(tab, at: index + 1)
        } else {
            next.append(tab)
        }
        return next
    }

    /// The tabs without `id`, and which one to show next: the neighbour on
    /// the right, then the one on the left, when the closed tab was active.
    static func removing(_ id: String, from tabs: [TerminalTab], active activeID: String?) -> (tabs: [TerminalTab], active: String?) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return (tabs, activeID) }
        var next = tabs
        next.remove(at: index)
        guard activeID == id else { return (next, activeID) }
        guard !next.isEmpty else { return (next, nil) }
        return (next, next[min(index, next.count - 1)].id)
    }

    /// The tab moved to the place of the one it was dropped on.
    static func moving(_ id: String, onto targetID: String, in tabs: [TerminalTab]) -> [TerminalTab] {
        guard id != targetID,
              let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == targetID }) else { return tabs }
        var next = tabs
        let moved = next.remove(at: from)
        next.insert(moved, at: to)
        return next
    }

    /// The tab `offset` places away from the active one, wrapping around.
    static func adjacent(to activeID: String?, by offset: Int, in tabs: [TerminalTab]) -> String? {
        guard !tabs.isEmpty else { return nil }
        let current = tabs.firstIndex { $0.id == activeID } ?? 0
        return tabs[(current + offset + tabs.count) % tabs.count].id
    }
}

// MARK: - Agent presets

/// The coding CLI a fresh terminal starts with.
enum AgentPreset: String, Codable, CaseIterable, Identifiable {
    case claudeBypass
    case claude
    case codexFullAuto
    case codex
    case cursorAgent
    case gemini
    case custom
    case shell

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claudeBypass: return "Claude Code · bypass permissions"
        case .claude: return "Claude Code"
        case .codexFullAuto: return "Codex · full auto"
        case .codex: return "Codex"
        case .cursorAgent: return "Cursor Agent"
        case .gemini: return "Gemini CLI"
        case .custom: return "Custom command"
        case .shell: return "Plain shell"
        }
    }

    /// Short name for pane titles before the process reports its own.
    var shortName: String {
        switch self {
        case .claudeBypass, .claude: return "Claude Code"
        case .codexFullAuto, .codex: return "Codex"
        case .cursorAgent: return "Cursor Agent"
        case .gemini: return "Gemini"
        case .custom: return "Agent"
        case .shell: return "Shell"
        }
    }

    /// Nil means "no launch command", a bare shell.
    func command(custom: String) -> String? {
        switch self {
        case .claudeBypass: return "claude --dangerously-skip-permissions"
        case .claude: return "claude"
        case .codexFullAuto: return "codex --full-auto"
        case .codex: return "codex"
        case .cursorAgent: return "cursor-agent"
        case .gemini: return "gemini"
        case .custom:
            let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .shell: return nil
        }
    }

    var iconID: String {
        switch self {
        case .claudeBypass, .claude: return AppIcon.claude.rawValue
        case .codexFullAuto, .codex: return AppIcon.aiDeveloper.rawValue
        case .cursorAgent: return AppIcon.magicWand.rawValue
        case .gemini: return AppIcon.sparkle.rawValue
        case .custom: return AppIcon.robot.rawValue
        case .shell: return AppIcon.terminal.rawValue
        }
    }
}

// MARK: - Studio configuration

struct StudioConfig: Codable {
    var version: Int
    var defaultAgent: AgentPreset
    var customAgentCommand: String
    /// When on, every new pane starts the default agent; off gives bare shells.
    var launchAgentInNewPanes: Bool
    var fontSize: Double
    var maxPanesPerSession: Int
    var quickTerminalSize: CGSize
    var envPanelSize: CGSize
    /// Respawn every session's shells at launch and resume their agents, so
    /// the app comes back exactly where it was. Off, a launch puts the
    /// sessions away (their Claude conversations wait under Chats) and gives
    /// each project in the sidebar one fresh session that starts only when
    /// it is opened.
    ///
    /// Stored under a new key: the old `reopenSessionsAtLaunch` was on for
    /// everybody and is deliberately no longer read.
    var restoreSessionsAtLaunch: Bool
    /// Pre-approve a new project's folder in Claude Code, so its workspace trust
    /// dialog never interrupts the first agent terminal opened there.
    var trustNewProjectsInClaudeCode: Bool
    /// Name each session after its Claude conversations until you name it
    /// yourself. Off, a session stays "Session 2".
    var nameSessionsAfterConversations: Bool
    var sessions: [TerminalSession]
    /// When each project was last worked on: a session opened or an agent busy
    /// in it, a server started or stopped, the project added or brought back
    /// from the archive, a real exchange in one of its Claude conversations.
    var projectActivity: [String: Date]
    /// Projects put away, out of the sidebar: a search by name finds them
    /// again. Explicit state: a project stays archived until it is brought
    /// back, or until one of its servers starts, whatever its activity
    /// dates say.
    var archivedProjects: Set<String>
    /// The sidebar order, top first. Projects missing from it follow in
    /// configuration order.
    var projectOrder: [String]
    /// Days without activity before a project archives itself; 0 means never.
    var autoArchiveDays: Int
    /// The free terminal's tabs, in strip order.
    var terminalTabs: [TerminalTab]
    var activeTerminalTabID: String?
    /// Which Talvo project each Portly project mirrors, by Portly project id.
    var talvoLinks: [String: String]

    /// Version 2 rebuilt the activity dates from real exchanges and made the
    /// archive an explicit list. Version 3 gave every terminal one text
    /// size, set in the settings only.
    static let currentVersion = 3
    static let defaultAutoArchiveDays = 1
    static let autoArchiveChoices = [0, 1, 3, 7, 30]

    static let defaultFontSize: Double = 12
    static let minimumFontSize: Double = 9
    static let maximumFontSize: Double = 28

    init(
        version: Int = StudioConfig.currentVersion,
        defaultAgent: AgentPreset = .claudeBypass,
        customAgentCommand: String = "",
        launchAgentInNewPanes: Bool = true,
        fontSize: Double = StudioConfig.defaultFontSize,
        maxPanesPerSession: Int = 5,
        quickTerminalSize: CGSize = CGSize(width: 560, height: 360),
        envPanelSize: CGSize = CGSize(width: 760, height: 520),
        restoreSessionsAtLaunch: Bool = false,
        trustNewProjectsInClaudeCode: Bool = true,
        nameSessionsAfterConversations: Bool = true,
        sessions: [TerminalSession] = [],
        projectActivity: [String: Date] = [:],
        archivedProjects: Set<String> = [],
        projectOrder: [String] = [],
        autoArchiveDays: Int = StudioConfig.defaultAutoArchiveDays,
        terminalTabs: [TerminalTab] = [],
        activeTerminalTabID: String? = nil,
        talvoLinks: [String: String] = [:]
    ) {
        self.version = version
        self.defaultAgent = defaultAgent
        self.customAgentCommand = customAgentCommand
        self.launchAgentInNewPanes = launchAgentInNewPanes
        self.fontSize = fontSize
        self.maxPanesPerSession = maxPanesPerSession
        self.quickTerminalSize = quickTerminalSize
        self.envPanelSize = envPanelSize
        self.restoreSessionsAtLaunch = restoreSessionsAtLaunch
        self.trustNewProjectsInClaudeCode = trustNewProjectsInClaudeCode
        self.nameSessionsAfterConversations = nameSessionsAfterConversations
        self.sessions = sessions
        self.projectActivity = projectActivity
        self.archivedProjects = archivedProjects
        self.projectOrder = projectOrder
        self.autoArchiveDays = autoArchiveDays
        self.terminalTabs = terminalTabs
        self.activeTerminalTabID = activeTerminalTabID
        self.talvoLinks = talvoLinks
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        defaultAgent = try c.decodeIfPresent(AgentPreset.self, forKey: .defaultAgent) ?? .claudeBypass
        customAgentCommand = try c.decodeIfPresent(String.self, forKey: .customAgentCommand) ?? ""
        launchAgentInNewPanes = try c.decodeIfPresent(Bool.self, forKey: .launchAgentInNewPanes) ?? true
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? StudioConfig.defaultFontSize
        maxPanesPerSession = try c.decodeIfPresent(Int.self, forKey: .maxPanesPerSession) ?? 5
        quickTerminalSize = try c.decodeIfPresent(CGSize.self, forKey: .quickTerminalSize) ?? CGSize(width: 560, height: 360)
        envPanelSize = try c.decodeIfPresent(CGSize.self, forKey: .envPanelSize) ?? CGSize(width: 760, height: 520)
        restoreSessionsAtLaunch = try c.decodeIfPresent(Bool.self, forKey: .restoreSessionsAtLaunch) ?? false
        trustNewProjectsInClaudeCode = try c.decodeIfPresent(Bool.self, forKey: .trustNewProjectsInClaudeCode) ?? true
        nameSessionsAfterConversations = try c.decodeIfPresent(Bool.self, forKey: .nameSessionsAfterConversations) ?? true
        sessions = try c.decodeIfPresent([TerminalSession].self, forKey: .sessions) ?? []
        projectActivity = try c.decodeIfPresent([String: Date].self, forKey: .projectActivity) ?? [:]
        archivedProjects = try c.decodeIfPresent(Set<String>.self, forKey: .archivedProjects) ?? []
        projectOrder = try c.decodeIfPresent([String].self, forKey: .projectOrder) ?? []
        autoArchiveDays = try c.decodeIfPresent(Int.self, forKey: .autoArchiveDays) ?? StudioConfig.defaultAutoArchiveDays
        terminalTabs = try c.decodeIfPresent([TerminalTab].self, forKey: .terminalTabs) ?? []
        activeTerminalTabID = try c.decodeIfPresent(String.self, forKey: .activeTerminalTabID)
        talvoLinks = try c.decodeIfPresent([String: String].self, forKey: .talvoLinks) ?? [:]
        // Before version 3 each session, project and the free terminal could
        // have a size of their own, and the default was 13: all of that goes,
        // and every terminal starts again from the one default.
        if version < 3 {
            fontSize = StudioConfig.defaultFontSize
            // A version 1 file still has its activity dates to rebuild,
            // which the workspace does at launch before it moves on.
            if version == 2 { version = 3 }
        }
    }

    /// The command a new agent pane types, or nil for a bare shell.
    var agentLaunchCommand: String? {
        defaultAgent.command(custom: customAgentCommand)
    }
}

/// Reads and writes `~/.config/portly/studio.json`, beside Portly's own config
/// so the CLI and agents never see terminal-session state in `config.json`.
final class StudioStore {
    private(set) var config: StudioConfig
    private let url: URL
    private var pendingSave: DispatchWorkItem?

    init(url: URL = StudioStore.defaultURL) {
        self.url = url
        config = StudioStore.read(from: url) ?? StudioConfig()
    }

    static var defaultURL: URL {
        PortlyPaths.configDirectory.appendingPathComponent("studio.json")
    }

    static func read(from url: URL) -> StudioConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(StudioConfig.self, from: data)
    }

    func mutate(_ block: (inout StudioConfig) -> Void) {
        block(&config)
        scheduleSave()
    }

    /// Divider drags mutate dozens of times per second; coalesce the writes.
    private func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(config) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}


// MARK: - Claude Code transcripts

/// Where Claude Code keeps conversations: `~/.claude/projects/<encoded cwd>/<id>.jsonl`.
enum ClaudeTranscripts {
    static var projectsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
    }

    /// `/Users/me/Documents/app` becomes `-Users-me-Documents-app`.
    static func encodedDirectoryName(forProjectRoot root: String) -> String {
        let expanded = NSString(string: root).expandingTildeInPath
        return expanded.replacingOccurrences(of: "/", with: "-")
    }

    static func transcriptExists(sessionID: String, projectRoot: String) -> Bool {
        let fm = FileManager.default
        let direct = projectsDirectory
            .appendingPathComponent(encodedDirectoryName(forProjectRoot: projectRoot), isDirectory: true)
            .appendingPathComponent("\(sessionID).jsonl")
        if fm.fileExists(atPath: direct.path) { return true }
        // The encoding has changed across versions; a shallow scan catches it.
        guard let directories = try? fm.contentsOfDirectory(atPath: projectsDirectory.path) else { return false }
        return directories.contains { directory in
            fm.fileExists(atPath: projectsDirectory.appendingPathComponent(directory).appendingPathComponent("\(sessionID).jsonl").path)
        }
    }

    /// When somebody last spoke in the conversation: the timestamp of its
    /// latest user or assistant entry, inside Portly or out of it.
    ///
    /// Not the file's modification date. Claude Code appends bookkeeping
    /// (`cost-state` and friends) every time a conversation is resumed or
    /// closed, so the date moved at every launch of Portly, which put every
    /// project back in the sidebar and respawned it, which moved it again.
    static func lastExchange(sessionID: String, projectRoot: String) -> Date? {
        let url = projectsDirectory
            .appendingPathComponent(encodedDirectoryName(forProjectRoot: projectRoot), isDirectory: true)
            .appendingPathComponent("\(sessionID).jsonl")
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        // The bookkeeping after the last exchange grows with every resume
        // (tens of kilobytes after a few weeks); read further back only when
        // it, or a huge tool result, pushed the exchange out of the window.
        for window in [UInt64(128 * 1024), UInt64(1024 * 1024), UInt64(8 * 1024 * 1024)] {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil,
                  let data = try? handle.readToEnd() else { return nil }
            if let date = lastExchange(inTail: data, isWholeFile: start == 0) { return date }
            if start == 0 { return nil }
        }
        return nil
    }

    /// The newest user or assistant timestamp in the tail of a transcript.
    /// The first line of a tail read mid-file is partial and skipped.
    static func lastExchange(inTail data: Data, isWholeFile: Bool) -> Date? {
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        if !isWholeFile, !lines.isEmpty { lines.removeFirst() }
        let markers = [Data(#""type":"user""#.utf8), Data(#""type":"assistant""#.utf8)]
        for line in lines.reversed() {
            guard markers.contains(where: { line.range(of: $0) != nil }),
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = object["type"] as? String, type == "user" || type == "assistant",
                  let stamp = object["timestamp"] as? String,
                  let date = parseTimestamp(stamp)
            else { continue }
            return date
        }
        return nil
    }

    /// `2026-09-16T13:56:03.633Z`, with or without the fraction.
    static func parseTimestamp(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }

    /// The command that starts or resumes the pane's Claude conversation.
    /// A `resumeNote` rides along as the first message of a resumed one.
    static func launchCommand(
        base: String,
        sessionID: String?,
        hasTranscript: Bool,
        resumeNote: String? = nil
    ) -> String {
        guard let sessionID, base.hasPrefix("claude") else { return base }
        guard hasTranscript else { return "\(base) --session-id \(sessionID)" }
        let resumed = "\(base) --resume \(sessionID)"
        guard let resumeNote, !resumeNote.isEmpty else { return resumed }
        return "\(resumed) \(ResumeNotes.shellQuoted(resumeNote))"
    }
}

// MARK: - Resume notes

/// One-shot messages for an agent to find when its conversation is resumed.
///
/// Quitting Portly ends every agent it runs, including one that is in the
/// middle of replacing Portly itself. Relaunching brings the conversation back
/// (`--resume`), but a resumed agent waits to be spoken to. A note left in
/// `~/.config/portly/resume-notes.json`, keyed by conversation id, is handed to
/// that conversation as its first message and deleted as it is read, so work
/// that had to interrupt itself can say how to carry on:
///
///     { "<conversation id>": "The new build is installed. Verify it and report." }
///
/// This grants nothing new: whoever can write that file can already edit the
/// launch commands in `studio.json` beside it.
enum ResumeNotes {
    static let maximumLength = 2000

    static var defaultURL: URL {
        StudioStore.defaultURL.deletingLastPathComponent().appendingPathComponent("resume-notes.json")
    }

    /// The note for a conversation, removed from the file as it is returned.
    static func take(sessionID: String, url: URL = defaultURL) -> String? {
        guard let data = try? Data(contentsOf: url),
              var notes = try? JSONDecoder().decode([String: String].self, from: data),
              let note = notes.removeValue(forKey: sessionID) else { return nil }
        if notes.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let remaining = try? JSONEncoder().encode(notes) {
            try? remaining.write(to: url, options: .atomic)
        }
        let cleaned = sanitized(note)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// The conversations a note waits for, read without delivering anything.
    static func pendingSessionIDs(url: URL = defaultURL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let notes = try? JSONDecoder().decode([String: String].self, from: data) else { return [] }
        return Set(notes.keys)
    }

    /// One line, bounded: the note is typed into a shell.
    static func sanitized(_ note: String) -> String {
        let singleLine = note.components(separatedBy: .newlines).joined(separator: " ")
        let printable = singleLine.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String(String.UnicodeScalarView(printable))
            .trimmingCharacters(in: .whitespaces)
            .prefix(maximumLength))
    }

    /// Single quotes stop every expansion in zsh, bash and fish alike; an
    /// embedded quote closes, escapes itself, and reopens.
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
