import AppKit
import PortlyCore
import SwiftUI

/// The main window: a sidebar of projects and their sessions, and whatever
/// is picked in it, edge to edge. No title bar, no toolbar, no header: a
/// session on screen is its terminals and three small round buttons.
struct MainView: View {
    enum Selection: Hashable {
        case resources
        case ports
        /// The free terminal and its tabs.
        case terminal
        /// A project, as a place to go: the window lands on one of its
        /// sessions, opening one if it has none. It has no page of its own.
        case project(String)
        case server(String)
        case session(String)
    }

    @EnvironmentObject private var supervisor: Supervisor
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var appSelection = AppSelection.shared
    @ObservedObject private var workspace = StudioWorkspace.shared
    @ObservedObject private var gitCenter = GitCenter.shared
    @ObservedObject private var remoteHost = RemoteHost.shared
    @ObservedObject private var talvoPresence = TalvoCenter.shared.presence
    @ObservedObject private var thingsChrome = ThingsCenter.shared.chrome
    @StateObject private var agentSetup = AgentSetup()
    @StateObject private var systemAccess = SystemAccessStatus()
    @AppStorage("agentOnboardingDismissed") private var agentOnboardingDismissed = false
    @AppStorage("systemAccessDismissed") private var systemAccessDismissed = false
    @AppStorage(SidebarLayout.hiddenKey) private var sidebarHidden = false
    @AppStorage(SidebarLayout.widthKey) private var sidebarWidth = SidebarLayout.defaultWidth
    @State private var selection: Selection?
    @State private var editingProject: Project?
    @State private var editingServer: EditingServer?
    @State private var addingProject = false
    /// The sidebar's width when a drag of its edge began.
    @State private var resizeStartWidth: Double?

    private static let lastSelectionKey = "lastSelection"
    private static let thingsPanelMargin: CGFloat = 10

    /// The env editor and the quick terminal sit left of the Things panel
    /// when it is open, so it never hides them.
    private var floatingTrailingInset: CGFloat {
        thingsChrome.isVisible ? thingsChrome.width + Self.thingsPanelMargin * 2 + 2 : 12
    }

    private var clampedSidebarWidth: CGFloat {
        CGFloat(min(max(sidebarWidth, SidebarLayout.widthRange.lowerBound), SidebarLayout.widthRange.upperBound))
    }

    var body: some View {
        let sessionOrder = workspace.orderedSidebarSessionIDs()
        HStack(spacing: 0) {
            if !sidebarHidden {
                SidebarView(selection: $selection, actions: sidebarActions)
                    .frame(width: clampedSidebarWidth)
                    .overlay(alignment: .trailing) { sidebarResizeHandle }
                    .transition(.move(edge: .leading))
                    .zIndex(1)
            }
            detailArea
        }
        .animation(SidebarLayout.motion, value: sidebarHidden)
        .background(Color(nsColor: TerminalTheme.background))
        // To the very top: there is no title bar to keep clear of.
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .topLeading) {
            WindowButtonsCorner()
                .frame(width: WindowChrome.corner.width, height: WindowChrome.corner.height)
                .allowsHitTesting(false)
                .ignoresSafeArea(.container, edges: .top)
        }
        .background(WindowReader { WindowChrome.shared.adopt($0) })
        .onAppear {
            WindowOpener.opener = { openWindow(id: WindowOpener.mainWindowID) }
            agentSetup.refresh()
            systemAccess.refresh()
            // Before anything is selected: the last run's sessions are put
            // away and each listed project gets a fresh one.
            workspace.prepareSessionsAtLaunch(projects: supervisor.projects)
            applyPendingSelection()
            // A destination sent while this window was closed, such as a
            // project window handing its session back.
            if let pending = workspace.pendingSelection {
                workspace.pendingSelection = nil
                selection = pending
            }
            restoreLastSelection()
            landOnASession()
            syncWorkspaceContext()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            systemAccess.refresh()
        }
        // Back to the main window from a project window: the keyboard
        // commands follow it.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow,
                  window.identifier?.rawValue.contains(WindowOpener.mainWindowID) == true else { return }
            syncWorkspaceContext()
        }
        .onChange(of: appSelection.pending) { applyPendingSelection() }
        .onChange(of: selection) {
            // A project is a place to go, not a page: the window lands on
            // one of its sessions.
            landOnASession()
            // Reaching an archived project from elsewhere (the menu bar lists
            // every server) is using it: it comes back to the sidebar rather
            // than show on screen with no row of its own.
            if let project = currentProject, workspace.isArchived(project.id) {
                workspace.unarchiveProject(project.id)
            }
            // The Talvo panel belongs to one project: leaving it closes it.
            // A project window's panel is that window's business.
            if let open = workspace.talvoPanelProjectID, !workspace.isDetached(open), open != currentProject?.id {
                workspace.talvoPanelProjectID = nil
            }
            // So does the environment editor: another project's secrets
            // have no business over this one's terminal.
            if let open = workspace.envPanelProjectID, !workspace.isDetached(open), open != currentProject?.id {
                workspace.envPanelProjectID = nil
            }
            // The main window's quick terminal follows you from project to
            // project, as it always has.
            if let open = workspace.quickTerminalProjectID, !workspace.isDetached(open),
               let project = currentProject, project.id != open {
                workspace.quickTerminalProjectID = project.id
            }
            syncWorkspaceContext()
            rememberSelection()
        }
        // A session closed, by its cross, by ⌘W on its last terminal or
        // from a menu: the one that slides into its place takes over, as a
        // closed tab hands over to its neighbour.
        .onChange(of: sessionOrder) { before, after in
            guard case .session(let id) = selection, workspace.session(id) == nil else { return }
            selection = SidebarSessions.successor(of: id, before: before, after: after).map { .session($0) }
        }
        .onChange(of: workspace.pendingSelection) {
            guard let pending = workspace.pendingSelection else { return }
            workspace.pendingSelection = nil
            if ProjectWindowCenter.shared.route(pending) { return }
            selection = pending
        }
        .sheet(isPresented: $addingProject) {
            ProjectForm(
                project: nil,
                takenColors: supervisor.projects.map(\.color)
            ) { name, root, icon, color in
                let project = supervisor.addProject(
                    name: name,
                    root: root,
                    icon: icon,
                    color: color
                )
                selection = .project(project.id)
            }
        }
        .sheet(item: $editingProject) { project in
            ProjectForm(
                project: project,
                takenColors: supervisor.projects.filter { $0.id != project.id }.map(\.color)
            ) { name, root, icon, color in
                var updated = project
                updated.name = name
                updated.root = root
                updated.icon = icon
                updated.color = color
                supervisor.updateProject(updated)
            }
        }
        .sheet(item: $editingServer) { editing in
            ServerForm(
                server: editing.server,
                projectID: editing.projectID,
                projectName: editing.projectName,
                projectRoot: editing.projectRoot
            ) { result, memoryLimitMode, memoryLimitBytes in
                supervisor.updateProjectMemoryLimit(
                    projectID: editing.projectID,
                    mode: memoryLimitMode,
                    bytes: memoryLimitBytes
                )
                if let existing = editing.server, existing.id == result.id {
                    supervisor.updateServer(result)
                } else {
                    supervisor.addServer(projectID: editing.projectID, server: result)
                    selection = .server(result.id)
                }
            }
        }
        .font(PortlyTypography.body)
    }

    // MARK: - Sidebar

    private var sidebarActions: SidebarActions {
        SidebarActions(
            addProject: { addingProject = true },
            editProject: { editingProject = $0 },
            addServer: { project in
                editingServer = EditingServer(projectID: project.id, projectName: project.name, projectRoot: project.root, server: nil)
            },
            editServer: { runtime, project in
                editingServer = EditingServer(
                    projectID: project.id, projectName: project.name, projectRoot: project.root, server: runtime.config
                )
            },
            openInWindow: openInWindow
        )
    }

    /// The sidebar's right edge, to drag it wider or narrower. A few points
    /// either side of the line, with nothing drawn.
    private var sidebarResizeHandle: some View {
        Color.clear
            .frame(width: 7)
            .contentShape(Rectangle())
            .offset(x: 3)
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if resizeStartWidth == nil { resizeStartWidth = Double(clampedSidebarWidth) }
                        guard let start = resizeStartWidth else { return }
                        let next = start + Double(value.translation.width)
                        sidebarWidth = min(max(next, SidebarLayout.widthRange.lowerBound), SidebarLayout.widthRange.upperBound)
                    }
                    .onEnded { _ in resizeStartWidth = nil }
            )
            .accessibilityHidden(true)
    }

    /// Give a project a window of its own. It leaves the sidebar; the
    /// window opens on the session or server the main window was showing
    /// of it, if any.
    private func openInWindow(_ project: Project) {
        let showing = selection.flatMap { workspace.projectID(of: $0) == project.id ? $0 : nil }
        // Let go of its terminals first: a terminal lives in one window.
        if showing != nil { selection = nil }
        ProjectWindowCenter.shared.open(projectID: project.id, showing: showing)
    }

    private func storedProject(_ id: String) -> Project? {
        supervisor.projects.first { $0.id == id }
    }

    /// The project the selection points at, wherever it is shown.
    private var selectedProject: Project? {
        switch selection {
        case .project(let id): return storedProject(id)
        case .session(let id): return workspace.session(id).flatMap { storedProject($0.projectID) }
        case .server(let id): return supervisor.project(containing: id)
        case .resources, .ports, .terminal, nil: return nil
        }
    }

    /// The project the detail area is about, for the quick terminal, drops
    /// and ⌘N. None while that project is open in its own window: the main
    /// window only says where it went.
    private var currentProject: Project? {
        guard let project = selectedProject, !workspace.isDetached(project.id) else { return nil }
        return project
    }

    // MARK: - Selection

    /// A project picked as a destination (just added, reached from the menu
    /// bar, remembered from the last run): the window shows its latest
    /// session, and opens one when it has none.
    private func landOnASession() {
        guard case .project(let id) = selection, storedProject(id) != nil, !workspace.isDetached(id) else { return }
        selection = .session(workspace.revealProject(id).id)
    }

    private func rememberSelection() {
        let value: String?
        switch selection {
        case .project(let id): value = "project:\(id)"
        case .session(let id): value = "session:\(id)"
        case .server(let id): value = "server:\(id)"
        case .resources: value = "resources"
        case .ports: value = "ports"
        case .terminal: value = "terminal"
        case nil: value = nil
        }
        UserDefaults.standard.set(value, forKey: Self.lastSelectionKey)
    }

    private func restoreLastSelection() {
        guard selection == nil, let stored = UserDefaults.standard.string(forKey: Self.lastSelectionKey) else { return }
        let parts = stored.split(separator: ":", maxSplits: 1).map(String.init)
        switch parts.first {
        // Something inside an archived project stays in the archive.
        case "project":
            if let id = parts.last, storedProject(id) != nil, !workspace.isArchived(id) { selection = .project(id) }
        case "session":
            if let id = parts.last, let session = workspace.session(id), !workspace.isArchived(session.projectID) {
                selection = .session(id)
            } else if let id = parts.last, let projectID = workspace.projectOfPutAwaySession(id),
                      storedProject(projectID) != nil, !workspace.isArchived(projectID) {
                // Its session was put away at launch: the project's fresh
                // one takes its place.
                selection = .project(projectID)
            }
        case "server":
            if let id = parts.last, let project = supervisor.project(containing: id), !workspace.isArchived(project.id) {
                selection = .server(id)
            }
        case "resources": if Workplace.watchesThisMac { selection = .resources }
        case "ports": if Workplace.watchesThisMac { selection = .ports }
        case "terminal": selection = .terminal
        default: break
        }
    }

    /// The main window's project and session become the targets of the
    /// keyboard commands, unless a project window has the keyboard.
    private func syncWorkspaceContext() {
        var shownSession: String?
        if case .session(let id) = selection, currentProject != nil { shownSession = id }
        // On screen, so its panes count as seen, whichever window is key.
        workspace.setWindowSession(shownSession, forProject: WindowOpener.mainWindowID)
        guard !ProjectWindowCenter.shared.isKeyWindowProjectWindow else { return }
        workspace.activeProjectID = currentProject?.id
        workspace.activeSessionID = shownSession
    }

    private func applyPendingSelection() {
        guard let pending = appSelection.pending else { return }
        appSelection.pending = nil
        if ProjectWindowCenter.shared.route(pending) { return }
        selection = pending
    }

    // MARK: - Detail

    /// Whatever is picked, with the panels that float over it.
    private var detailArea: some View {
        detail
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if Workplace.isRemote {
                        // The agents and their tools are on the host:
                        // all this Mac needs is to know which one.
                        if !remoteHost.isConfigured { RemoteSetupCard() }
                    } else {
                        if !agentOnboardingDismissed {
                            AgentOnboardingCard(setup: agentSetup) {
                                agentOnboardingDismissed = true
                            }
                        }
                        if !systemAccessDismissed, !systemAccess.isComplete {
                            SystemAccessCard(status: systemAccess) {
                                systemAccessDismissed = true
                            }
                        }
                    }
                }
            }
            .projectDropTarget(currentProject)
            .hostNotices()
            .overlay {
                if talvoPresence.isConfigured,
                   let projectID = workspace.talvoPanelProjectID,
                   !workspace.isDetached(projectID),
                   let project = storedProject(projectID),
                   let talvoID = workspace.talvoProjectID(for: projectID) {
                    TalvoPanel(project: project, talvoProjectID: talvoID)
                        .id(talvoID)
                        .padding(10)
                        .transition(.opacity.combined(with: .scale(scale: 0.985)))
                }
            }
            .animation(Motion.banner, value: workspace.talvoPanelProjectID)
            .overlay(alignment: .topTrailing) {
                // A project in its own window keeps its panels there.
                if let projectID = workspace.envPanelProjectID,
                   !workspace.isDetached(projectID),
                   let project = storedProject(projectID) {
                    EnvEditorPanel(project: project)
                        .id(project.id)
                        .padding(.top, 10)
                        .padding(.trailing, floatingTrailingInset)
                } else if let project = currentProject, workspace.quickTerminalProjectID == project.id {
                    QuickTerminalOverlay(project: project)
                        .padding(.top, 10)
                        .padding(.trailing, floatingTrailingInset)
                }
            }
            .animation(Motion.banner, value: workspace.quickTerminalProjectID)
            .animation(Motion.banner, value: workspace.envPanelProjectID)
            // Things to-dos float over the right of whatever the detail
            // shows: opening them never resizes a terminal or a page.
            .overlay(alignment: .trailing) {
                if thingsChrome.isVisible {
                    ThingsPanel()
                        .padding(Self.thingsPanelMargin)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(Motion.panel, value: thingsChrome.isVisible)
            .animation(Motion.panel, value: thingsChrome.width)
            // The terminal's top margin, where no text is: a thin strip to
            // hold the window by when the sidebar is hidden.
            .overlay(alignment: .top) {
                WindowDragArea()
                    .frame(height: 5)
                    .accessibilityHidden(true)
            }
            // The Git readout is one line of the session's menu now: the
            // repository of the project on screen is watched all the same,
            // so the line is right the moment the menu opens.
            .background {
                if Workplace.readsProjectFiles, let root = currentProject?.root, gitCenter.isRepository(root: root) {
                    GitWatch(projectRoot: root)
                        .id(root)
                }
            }
    }

    @ViewBuilder
    private var detail: some View {
        if let project = selectedProject, workspace.isDetached(project.id) {
            DetachedProjectNotice(project: project)
        } else {
            selectionDetail
        }
    }

    @ViewBuilder
    private var selectionDetail: some View {
        switch selection {
        case .resources:
            ResourceDashboard()
        case .ports:
            PortsView()
        case .terminal:
            TerminalWorkspaceView()
        case .server(let id):
            if let runtime = supervisor.runtime(for: id) {
                ServerDetail(runtime: runtime) {
                    if let project = supervisor.project(containing: id) {
                        editingServer = EditingServer(
                            projectID: project.id,
                            projectName: project.name,
                            projectRoot: project.root,
                            server: runtime.config
                        )
                    }
                }
            } else {
                emptyDetail("This server no longer exists.")
            }
        case .session(let id):
            // A new identity per session: its terminals are re-parented and
            // its pane gets the keyboard.
            SessionView(sessionID: id)
                .id(id)
        case .project, nil:
            emptyDetail(supervisor.projects.isEmpty
                ? (Workplace.isRemote ? "Add a project from the host to get started." : "Add a project to get started.")
                : "Click a project to open a session in it.")
        }
    }

    /// Nothing picked: the terminal's own black, and one quiet line.
    private func emptyDetail(_ message: String) -> some View {
        VStack(spacing: 6) {
            Text(message)
                .font(PortlyTypography.body)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.5))
            if sidebarHidden {
                Text("⌃⌘S shows the sidebar")
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.3))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: TerminalTheme.background))
    }

    struct EditingServer: Identifiable {
        let projectID: String
        let projectName: String
        let projectRoot: String
        let server: ServerConfig?
        var id: String { (server?.id ?? "new") + projectID }
    }
}

/// Keeps the Git repository of the project on screen under watch while it is
/// there. It draws nothing.
struct GitWatch: View {
    let projectRoot: String

    var body: some View {
        Color.clear
            .onAppear { GitCenter.shared.monitor(forRoot: projectRoot).activate() }
            .onDisappear { GitCenter.shared.monitor(forRoot: projectRoot).deactivate() }
            .accessibilityHidden(true)
    }
}

/// What the main window shows for a project that is open in a window of its
/// own: where it is, and the two ways to deal with that. One place per
/// project keeps a terminal from being wanted by two windows at once.
private struct DetachedProjectNotice: View {
    let project: Project

    var body: some View {
        VStack(spacing: 12) {
            NucleoIconView(.windowLayout, size: 24)
                .foregroundStyle(Color(hex: project.color))
            VStack(spacing: 4) {
                Text("\(project.name) is open in its own window")
                    .font(PortlyTypography.title)
                    .multilineTextAlignment(.center)
                Text("Close that window to bring the project back to the sidebar.")
                    .font(PortlyTypography.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 8) {
                Button {
                    ProjectWindowCenter.shared.returnToMainWindow(projectID: project.id)
                } label: {
                    NucleoLabel("Bring It Back Here", icon: .arrowDownLeft, size: 11)
                }
                .controlSize(.large)
                Button {
                    ProjectWindowCenter.shared.bringToFront(projectID: project.id)
                } label: {
                    NucleoLabel("Show Window", icon: .arrowUpRight, size: 11)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(project.name)
    }
}
