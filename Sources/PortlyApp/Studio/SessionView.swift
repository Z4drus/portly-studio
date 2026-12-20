import AppKit
import PortlyCore
import SwiftUI

/// A coding session: one to five terminals, split any way you like, and
/// nothing else. No header names it (the sidebar does) and no bar sits over
/// it: the terminals run to every edge, with three small round buttons
/// floating over the top-right corner for what cannot be a shortcut.
struct SessionView: View {
    let sessionID: String

    @ObservedObject private var workspace = StudioWorkspace.shared

    private var session: TerminalSession? { workspace.session(sessionID) }

    var body: some View {
        if let session {
            content(session)
        } else {
            VStack(spacing: 8) {
                NucleoIconView(.terminal, size: 30)
                    .foregroundStyle(.tertiary)
                Text("This session no longer exists.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func content(_ session: TerminalSession) -> some View {
        let project = workspace.project(for: session)
        return SplitLayoutView(
            layout: session.layout,
            zoomedPaneID: session.zoomedPaneID,
            onRatioChange: { splitID, ratio in
                workspace.setRatio(sessionID: session.id, splitID: splitID, ratio: ratio)
            },
            leaf: { pane in
                AnyView(
                    PaneView(
                        session: session,
                        pane: pane,
                        runtime: workspace.runtime(for: pane, in: session),
                        isFocused: session.focusedPaneID == pane.id,
                        isZoomed: session.zoomedPaneID == pane.id,
                        canSplit: workspace.canAddPane(to: session.id)
                    )
                )
            }
        )
        .animation(Motion.paneSwap, value: session.layout.paneIDs)
        .animation(Motion.paneSwap, value: session.zoomedPaneID)
        .background(Color(nsColor: TerminalTheme.background))
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 5) {
                if Workplace.isRemote {
                    TransfersIndicator(scope: .project(session.projectID))
                }
                TerminalControls(
                    closeHelp: session.panes.count > 1 ? "Close this terminal (⌘W)" : "Close this session (⌘W)",
                    restartHelp: "Start over: a new chat in this terminal",
                    onClose: { closeFocusedPane(of: session) },
                    onRestart: { resetFocusedPane(of: session) },
                    menu: { SessionMenu.items(sessionID: session.id) },
                    onMenuHover: { refreshChats(of: project) }
                )
            }
            .padding(.top, WindowChrome.buttonsCentre - ControlButton<EmptyView>.diameter / 2)
            .padding(.trailing, 9)
        }
        .onAppear {
            // The keyboard commands follow the key window: a session coming
            // up in a window you are not typing in does not take them.
            if ProjectWindowCenter.shared.keyWindowShows(projectID: session.projectID) {
                workspace.activeSessionID = session.id
                workspace.activeProjectID = session.projectID
            }
            workspace.touchProject(session.projectID)
            focusCurrentPane(session)
            refreshChats(of: project)
        }
        .onDisappear {
            // Checked a beat later: the same session may already be showing
            // in another window (a project window handing it back to the
            // main one), and must stay the active one there.
            let id = session.id
            DispatchQueue.main.async {
                if workspace.activeSessionID == id, !workspace.isSessionShown(id) {
                    workspace.activeSessionID = nil
                }
            }
        }
    }

    private func focusCurrentPane(_ session: TerminalSession) {
        guard let id = session.focusedPaneID ?? session.panes.first?.id else { return }
        DispatchQueue.main.async {
            workspace.existingRuntime(paneID: id)?.focus()
        }
    }

    /// The cross asks nothing: the terminal goes, and with its last one the
    /// session. The window then shows the session that takes its place.
    private func closeFocusedPane(of session: TerminalSession) {
        guard let paneID = session.focusedPaneID ?? session.panes.first?.id else { return }
        workspace.closePane(sessionID: session.id, paneID: paneID)
    }

    /// Neither does starting over: a new conversation, at once. The one that
    /// was there stays in the chat history.
    private func resetFocusedPane(of session: TerminalSession) {
        guard let paneID = session.focusedPaneID ?? session.panes.first?.id else { return }
        workspace.resetPane(sessionID: session.id, paneID: paneID)
        DispatchQueue.main.async { workspace.existingRuntime(paneID: paneID)?.focus() }
    }

    /// Has the project's past chats read again, so the menu lists them the
    /// moment it opens.
    private func refreshChats(of project: Project?) {
        guard let root = project?.root else { return }
        Task { await ChatHistoryStore.shared.refresh(root: root) }
    }
}

// MARK: - Menu

/// What the third round button lists over a session: everything that used to
/// be a toolbar button, a header or a bar, in one place and out of the way.
@MainActor
enum SessionMenu {
    /// How many past chats the submenu lists before "All Chats…".
    static let listedChats = 24

    static func items(sessionID: String) -> [ControlsMenuItem] {
        let workspace = StudioWorkspace.shared
        guard let session = workspace.session(sessionID) else { return [] }
        let project = workspace.project(for: session)
        var items: [ControlsMenuItem] = [
            .action("New Session", shortcut: .command("n")) { workspace.perform(.newSession) },
        ]
        if let project {
            items.append(chatHistory(sessionID: sessionID, project: project))
        }
        items.append(.separator)

        if let project, TalvoCenter.shared.presence.isConfigured {
            items.append(talvo(project: project))
        }
        if let project, Workplace.readsProjectFiles, GitCenter.shared.isRepository(root: project.root) {
            items.append(git(root: project.root))
        }
        items.append(.action("Environment Files", shortcut: .shiftCommand("e")) { workspace.perform(.editEnvironment) })
        items.append(.action("Quick Terminal", shortcut: .command("j")) { workspace.perform(.toggleQuickTerminal) })
        if Workplace.isRemote {
            items.append(transfers(scope: .project(session.projectID)))
        }
        items.append(things())
        if Workplace.watchesThisMac {
            items.append(KeepAwakeMenu.item())
        }
        items.append(.separator)

        if Workplace.isRemote {
            items.append(.action("Write Prompt on This Mac", shortcut: .command("i")) { workspace.perform(.draftPrompt) })
        }
        items.append(.action("Rename Session…") { workspace.renameRequest = sessionID })
        items.append(.action("Clear Terminal", shortcut: .command("k")) { workspace.perform(.clearTerminal) })
        items.append(.separator)
        items.append(contentsOf: common())
        return items
    }

    /// The lines every controls menu ends with.
    static func common() -> [ControlsMenuItem] {
        [
            .action("Keyboard Shortcuts") {
                ControlsPopover.toggle(id: "shortcuts") { ShortcutsHelpPopover() }
            },
            .action(SidebarLayout.isHidden ? "Show Sidebar" : "Hide Sidebar", shortcut: .controlCommand("s")) {
                SidebarLayout.toggle()
            },
            .action("Settings…", shortcut: .command(",")) { UsageCenter.shared.openSettings() },
        ]
    }

    // MARK: Chats

    /// The project's past conversations, newest first, one hover away: the
    /// quickest way back into an old chat. Picking one resumes it in the
    /// focused terminal.
    private static func chatHistory(sessionID: String, project: Project) -> ControlsMenuItem {
        let root = project.root
        return .submenu(
            "Chat History",
            items: { chatItems(ChatHistoryStore.shared.listing(forRoot: root), sessionID: sessionID) },
            refresh: { deliver in
                Task { @MainActor in
                    let fresh = await ChatHistoryStore.shared.refresh(root: root)
                    deliver(chatItems(fresh, sessionID: sessionID))
                }
            }
        )
    }

    private static func chatItems(_ listing: ChatHistoryStore.Listing?, sessionID: String) -> [ControlsMenuItem] {
        let workspace = StudioWorkspace.shared
        let all: ControlsMenuItem = .action("All Chats…") {
            ControlsPopover.toggle(id: "chats") { ChatHistoryPopover(sessionID: sessionID) }
        }
        guard let listing else {
            return [.note(Workplace.isRemote ? "Asking the host…" : "Reading the conversations…"), .separator, all]
        }
        if let failure = listing.failure, listing.chats.isEmpty {
            return [.note(failure.hostUnreachable ? "The host is unreachable" : failure.message), .separator, all]
        }
        guard !listing.chats.isEmpty else {
            return [.note("No past chats in this project yet")]
        }
        let focusedPaneID = workspace.session(sessionID)?.focusedPaneID
        var items: [ControlsMenuItem] = []
        let newest = listing.chats.sorted { $0.lastExchange > $1.lastExchange }.prefix(listedChats)
        for group in ChatHistory.grouped(Array(newest)) {
            items.append(.heading(group.period.title))
            for chat in group.chats {
                let place = ChatHistory.place(
                    openIn: workspace.location(ofChat: chat.id),
                    listedFrom: sessionID,
                    focusedPaneID: focusedPaneID,
                    isOnPhone: listing.onPhone.contains(chat.id),
                    isRunning: listing.running.contains(chat.id)
                )
                items.append(.action(
                    chatTitle(chat.title),
                    subtitle: chatSubtitle(chat, place: place),
                    isOn: place == .here,
                    isEnabled: place.canBePicked
                ) {
                    workspace.resumeChat(chat, fromSession: sessionID)
                })
            }
        }
        items.append(.separator)
        items.append(all)
        return items
    }

    /// A menu is not a page: a long title is cut rather than widen it.
    private static func chatTitle(_ title: String) -> String {
        title.count > 58 ? String(title.prefix(57)) + "…" : title
    }

    private static func chatSubtitle(_ chat: ClaudeChat, place: ChatHistory.Place) -> String {
        let when = ChatHistoryRow.timeLabel(chat.lastExchange)
        switch place {
        case .here: return "\(when) · in this terminal"
        case .open: return "\(when) · open in another terminal"
        case .onPhone: return "\(when) · running on the phone"
        case .elsewhere: return "\(when) · running elsewhere"
        case .closed: return when
        }
    }

    // MARK: Panels

    private static func talvo(project: Project) -> ControlsMenuItem {
        let workspace = StudioWorkspace.shared
        let center = TalvoCenter.shared
        guard let linked = workspace.talvoProjectID(for: project.id).flatMap({ center.data.projects[$0] }) else {
            return .action("Link to Talvo…") {
                ControlsPopover.toggle(id: "talvo-link") { TalvoLinkPicker(project: project) }
            }
        }
        let open = center.data.openIssueCount(inProject: linked.id)
        let urgent = center.data.urgentOpenIssueCount(inProject: linked.id)
        var facts = open == 1 ? "1 open issue" : "\(open) open issues"
        if urgent > 0 { facts += " · \(urgent) urgent" }
        return .action(
            "Talvo · \(linked.name)",
            subtitle: facts,
            isOn: workspace.talvoPanelProjectID == project.id
        ) {
            workspace.toggleTalvoPanel(projectID: project.id)
        }
    }

    private static func git(root: String) -> ControlsMenuItem {
        let monitor = GitCenter.shared.monitor(forRoot: root)
        var subtitle: String?
        if let snapshot = monitor.snapshot {
            var parts: [String] = []
            if let branch = snapshot.branch { parts.append(branch) }
            parts.append(snapshot.isClean ? "clean" : "+\(snapshot.linesAdded) −\(snapshot.linesRemoved)")
            if snapshot.ahead > 0 { parts.append("\(snapshot.ahead) to push") }
            subtitle = parts.joined(separator: " · ")
        }
        return .action("Git", subtitle: subtitle) {
            monitor.refreshNow()
            ControlsPopover.toggle(id: "git") { GitPopoverView(monitor: monitor) }
        }
    }

    static func transfers(scope: TransferScope) -> ControlsMenuItem {
        let active = HostTransfers.shared.active(in: scope).count
        return .action(
            "Transfers",
            subtitle: active == 0 ? nil : (active == 1 ? "1 under way" : "\(active) under way")
        ) {
            ControlsPopover.toggle(id: "transfers") { HostTransfersPopover(scope: scope) }
        }
    }

    static func things() -> ControlsMenuItem {
        let chrome = ThingsCenter.shared.chrome
        return .action(
            "Things To-dos",
            subtitle: chrome.needsYouCount > 0 && !chrome.isVisible ? "\(chrome.needsYouCount) to review" : nil,
            shortcut: .optionCommand("t"),
            isOn: chrome.isVisible
        ) {
            ThingsCenter.shared.toggleVisible()
        }
    }
}

// MARK: - Pane

/// One terminal, and nothing around it. The actions that used to sit in a
/// header are shortcuts, the context menu, or the floating buttons.
private struct PaneView: View {
    let session: TerminalSession
    let pane: TerminalPaneConfig
    @ObservedObject var runtime: TerminalPaneRuntime
    let isFocused: Bool
    let isZoomed: Bool
    let canSplit: Bool

    @ObservedObject private var workspace = StudioWorkspace.shared

    /// Terminals sit edge to edge, square, with no margin around them. With
    /// several side by side, the one you type in gets a hairline of accent
    /// on its own edge; alone, it needs none.
    private var outline: Color {
        isFocused && session.panes.count > 1 && !isZoomed ? Color.accentColor.opacity(0.42) : .clear
    }

    var body: some View {
        ZStack {
            StudioTerminalHost(runtime: runtime)
            if runtime.isLaunching {
                AgentLaunchOverlay(
                    agentName: runtime.agentName,
                    iconID: kindIcon,
                    resumes: runtime.launchResumesConversation
                )
                .transition(AgentLaunchOverlay.transition)
            }
            if !runtime.isRunning, !linkIsLost {
                exitedOverlay
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) { RemotePaneFooter(runtime: runtime) }
        .overlay(alignment: .topLeading) {
            // Keys on their way over a slow link: said in one word, and
            // gone when they land.
            if runtime.isRunning, !linkIsLost, runtime.isSyncing {
                Text("syncing…")
                    .font(PortlyTypography.label)
                    .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.5))
                    .padding(.horizontal, 7)
                    .frame(height: 18)
                    .background(Color(nsColor: TerminalTheme.background).opacity(0.8), in: Capsule())
                    .padding(8)
                    .transition(.opacity)
                    .help("What you typed is on its way to the host. Nothing is lost; ⌘I writes a prompt on this Mac instead.")
            }
        }
        .background(Color(nsColor: TerminalTheme.background))
        .overlay {
            Rectangle()
                .strokeBorder(outline, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .animation(Motion.state, value: isFocused)
        .animation(Motion.paneSwap, value: runtime.isRunning)
        .animation(Motion.paneSwap, value: runtime.remoteLink)
        .animation(Motion.state, value: runtime.isSyncing)
        .animation(AgentLaunchOverlay.lift, value: runtime.isLaunching)
        .contextMenu { paneMenu }
    }

    private var linkIsLost: Bool {
        if case .lost = runtime.remoteLink { return true }
        return false
    }

    private var kindIcon: String {
        if pane.kind == .agent {
            return workspace.config.defaultAgent.iconID
        }
        return AppIcon.terminal.rawValue
    }

    private var exitedOverlay: some View {
        VStack(spacing: 10) {
            NucleoIconView(.power, size: 26)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.5))
            Text(runtime.remote != nil
                ? "This terminal ended on the host"
                : runtime.exitCode.map { "Shell exited with code \($0)" } ?? "Shell exited")
                .font(PortlyTypography.body)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.75))
            HStack(spacing: 8) {
                Button(runtime.remote != nil ? "New Terminal" : "New Shell") { runtime.restart() }
                    .buttonStyle(.borderedProminent)
                Button("Close") {
                    workspace.closePane(sessionID: session.id, paneID: pane.id)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .padding(20)
        .background(Color(nsColor: TerminalTheme.background).opacity(0.86), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: TerminalTheme.border))
        }
    }

    @ViewBuilder
    private var paneMenu: some View {
        Button("Split Left") { workspace.split(sessionID: session.id, paneID: pane.id, axis: .horizontal, before: true) }
            .disabled(!canSplit)
        Button("Split Right") { workspace.split(sessionID: session.id, paneID: pane.id, axis: .horizontal) }
            .disabled(!canSplit)
        Button("Split Down") { workspace.split(sessionID: session.id, paneID: pane.id, axis: .vertical) }
            .disabled(!canSplit)
        Divider()
        Button(isZoomed ? "Unzoom" : "Zoom") { workspace.toggleZoom(sessionID: session.id, paneID: pane.id) }
            .disabled(session.panes.count < 2 && !isZoomed)
        Button("Clear") { runtime.clear() }
        Button("Start Over (new chat)") { workspace.resetPane(sessionID: session.id, paneID: pane.id) }
        if !runtime.isRunning {
            Button("New Shell") { runtime.restart() }
        }
        Divider()
        Button("Close Terminal") { workspace.closePane(sessionID: session.id, paneID: pane.id) }
    }
}

/// Hosts a pane's terminal view. The runtime owns the view; this only parents
/// it, so switching sessions never rebuilds a terminal.
struct StudioTerminalHost: NSViewRepresentable {
    let runtime: TerminalPaneRuntime
    var inset: CGFloat = 10

    func makeNSView(context: Context) -> Container {
        let container = Container()
        container.inset = inset
        container.embed(runtime.terminalView())
        return container
    }

    func updateNSView(_ nsView: Container, context: Context) {
        nsView.inset = inset
        nsView.embed(runtime.terminalView())
    }

    final class Container: NSView {
        var inset: CGFloat = 10 {
            didSet { if inset != oldValue { pinHost() } }
        }
        private let host = DeferredResizeHost()
        private var edges: [NSLayoutConstraint] = []

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = TerminalTheme.background.cgColor
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            pinHost()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
        }

        func embed(_ view: NSView) {
            guard host.contentView !== view else { return }
            view.wantsLayer = true
            view.layer?.backgroundColor = TerminalTheme.background.cgColor
            host.embed(view)
        }

        private func pinHost() {
            NSLayoutConstraint.deactivate(edges)
            edges = [
                host.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                host.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
                host.topAnchor.constraint(equalTo: topAnchor, constant: 6),
                host.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            ]
            NSLayoutConstraint.activate(edges)
        }
    }
}
