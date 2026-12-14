import AppKit
import PortlyCore
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    enum Selection: Hashable {
        case resources
        case ports
        /// The free terminal and its tabs.
        case terminal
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
    @State private var selection: Selection?
    @State private var editingProject: Project?
    @State private var editingServer: EditingServer?
    @State private var addingProject = false
    @State private var search = ""
    @State private var doubleClickMonitor: Any?
    /// The project being dragged to a new place in the sidebar.
    @State private var draggingProjectID: String?
    @FocusState private var searchFocused: Bool

    private static let lastSelectionKey = "lastSelection"
    private static let thingsPanelMargin: CGFloat = 10

    /// The env editor and the quick terminal sit left of the Things panel
    /// when it is open, so it never hides them.
    private var floatingTrailingInset: CGFloat {
        thingsChrome.isVisible ? thingsChrome.width + Self.thingsPanelMargin * 2 + 2 : 12
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            detail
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
                    if Workplace.readsProjectFiles,
                       let projectID = workspace.envPanelProjectID,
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
        }
        .toolbar {
            // Talvo at the left: the project this one mirrors, when a Talvo
            // token is set on this Mac.
            if let project = currentProject, talvoPresence.isConfigured {
                ToolbarItem(placement: .navigation) {
                    TalvoToolbarButton(project: project)
                        .id(project.id)
                }
            }
            // The Git readout belongs to the project on screen, whatever the
            // screen: its servers, a coding session, or the project itself.
            if Workplace.readsProjectFiles, let root = currentProject?.root, gitCenter.isRepository(root: root) {
                ToolbarItem(placement: .primaryAction) {
                    GitToolbarButton(projectRoot: root)
                        .id(root)
                }
            }
            if Workplace.watchesThisMac {
                ToolbarItem(placement: .primaryAction) {
                    KeepAwakeToolbarButton()
                }
            }
            if Workplace.isRemote {
                ToolbarItem(placement: .primaryAction) {
                    HostTransfersToolbarButton()
                }
            }
            ToolbarItem(placement: .primaryAction) {
                ThingsToolbarButton()
            }
        }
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
                revealInSidebar(pending)
                selection = pending
            }
            restoreLastSelection()
            syncWorkspaceContext()
            installDoubleClickMonitor()
        }
        .onDisappear {
            if let doubleClickMonitor { NSEvent.removeMonitor(doubleClickMonitor) }
            doubleClickMonitor = nil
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
            // The main window's quick terminal follows you from project to
            // project, as it always has.
            if let open = workspace.quickTerminalProjectID, !workspace.isDetached(open),
               let project = currentProject, project.id != open {
                workspace.quickTerminalProjectID = project.id
            }
            syncWorkspaceContext()
            rememberSelection()
        }
        .onChange(of: workspace.pendingSelection) {
            guard let pending = workspace.pendingSelection else { return }
            workspace.pendingSelection = nil
            if ProjectWindowCenter.shared.route(pending) { return }
            revealInSidebar(pending)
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

    private var sidebar: some View {
        List(selection: $selection) {
            ForEach(searchResults.listed) { project in
                projectSection(project, isArchived: false, leadsArchive: false)
            }
            // A search reaches into the archive too: its matches follow the
            // listed ones under a heading, and picking one brings it back.
            ForEach(Array(searchResults.archived.enumerated()), id: \.element.id) { index, project in
                projectSection(project, isArchived: true, leadsArchive: index == 0)
            }
            // Projects open in their own window are out of the sidebar; a
            // search still finds them, to say where they are.
            ForEach(Array(searchResults.detached.enumerated()), id: \.element.id) { index, project in
                detachedSection(project, leads: index == 0)
            }
        }
        .listStyle(.sidebar)
        .animation(Motion.state, value: workspace.collapsedProjects)
        .overlay {
            if showEmptySearch {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
            } else if showAllPutAway {
                let inWindows = !workspace.detachedProjects.isEmpty
                VStack(spacing: 6) {
                    NucleoIconView(inWindows ? .windowLayout : .archive, size: 22)
                        .foregroundStyle(.tertiary)
                    Text(inWindows ? "Every project is elsewhere" : "Every project is archived")
                        .font(PortlyTypography.bodyMedium)
                    Text(inWindows
                        ? "Close a project's own window to bring it back here, or restore one from the archive button."
                        : "Bring one back from the archive button next to the search field.")
                        .font(PortlyTypography.metadata)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // A starting server sends its project to the top, so rows change place
        // on their own. Letting them travel keeps the list readable.
        .animation(Motion.reorder, value: workspace.config.projectOrder)
        .animation(Motion.reorder, value: workspace.config.archivedProjects)
        .animation(Motion.reorder, value: workspace.detachedProjects)
        .safeAreaInset(edge: .top, spacing: 0) { sidebarSearch }
        .safeAreaInset(edge: .bottom) { sidebarActions }
        .onExitCommand {
            if SidebarSearch.isActive(search) { search = "" }
        }
    }

    /// One project's rows: its header, then its servers and sessions.
    @ViewBuilder
    private func projectSection(_ project: Project, isArchived: Bool, leadsArchive: Bool) -> some View {
        let sessions = workspace.sessions(for: project.id)
        let childCount = project.servers.count + sessions.count
        // A search is a request to see matches: never hide them.
        let isCollapsed = workspace.collapsedProjects.contains(project.id) && !SidebarSearch.isActive(search)
        Section {
            ProjectHeader(
                project: project,
                childCount: childCount,
                isCollapsed: isCollapsed,
                isArchived: isArchived,
                agentName: workspace.config.defaultAgent.shortName
            ) {
                toggleCollapsed(project.id)
            } onNewSession: {
                if let project = storedProject(project.id) { startSession(in: project) }
            } onOpenWindow: {
                if let project = storedProject(project.id) { openInWindow(project) }
            }
            .tag(Selection.project(project.id))
            .onDrag {
                draggingProjectID = project.id
                return ProjectReorderDropDelegate.itemProvider(for: project.id)
            }
            .onDrop(
                of: [ProjectReorderDropDelegate.dragType],
                delegate: ProjectReorderDropDelegate(
                    targetID: project.id,
                    dragging: $draggingProjectID
                ) { dragged, target in
                    workspace.moveProject(dragged, onto: target)
                }
            )
            .contextMenu {
                if let project = storedProject(project.id) { projectMenu(project) }
            }

            if !isCollapsed {
                ForEach(Array(project.servers.enumerated()), id: \.element.id) { index, server in
                    if let runtime = supervisor.runtime(for: server.id) {
                        SidebarTreeRow(isLast: index == childCount - 1) {
                            ServerRow(runtime: runtime)
                        }
                        .tag(Selection.server(server.id))
                        .contextMenu {
                            if let project = storedProject(project.id) {
                                serverMenu(runtime, project: project)
                            }
                        }
                    }
                }

                ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                    SidebarTreeRow(isLast: project.servers.count + index == childCount - 1) {
                        SessionRow(session: session) {
                            workspace.removeSession(session.id)
                            if selection == .session(session.id) { selection = .project(session.projectID) }
                        }
                    }
                    .tag(Selection.session(session.id))
                }
            }
        } header: {
            if leadsArchive {
                Text("Archived")
                    .font(PortlyTypography.label)
                    .foregroundStyle(.tertiary)
                    .kerning(0.4)
                    .textCase(.uppercase)
                    .padding(.top, 6)
            }
        }
    }

    /// A project open in its own window, found by a search: one row that
    /// says so, and leads to the window.
    private func detachedSection(_ project: Project, leads: Bool) -> some View {
        Section {
            DetachedProjectRow(project: project)
                .tag(Selection.project(project.id))
                .contextMenu {
                    Button("Show Its Window") { ProjectWindowCenter.shared.bringToFront(projectID: project.id) }
                    Button("Close Its Window") { ProjectWindowCenter.shared.close(projectID: project.id) }
                }
        } header: {
            if leads {
                Text("In Their Own Window")
                    .font(PortlyTypography.label)
                    .foregroundStyle(.tertiary)
                    .kerning(0.4)
                    .textCase(.uppercase)
                    .padding(.top, 6)
            }
        }
    }

    /// The projects the sidebar lists, in the order you gave them. A server
    /// starting moves its project to the top; stopping leaves it there.
    private var listedProjects: [Project] {
        workspace.sidebarProjects(supervisor.projects)
    }

    private var archivedProjects: [Project] {
        workspace.archivedProjects(supervisor.projects)
    }

    /// What the list shows: everything listed when there is no search, the
    /// listed, archived and windowed matches when there is.
    private var searchResults: SidebarSearchResults {
        SidebarSearch.results(
            listed: listedProjects,
            archived: archivedProjects,
            detached: workspace.detachedProjects(supervisor.projects),
            query: search
        )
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

    private var showEmptySearch: Bool {
        SidebarSearch.isActive(search) && searchResults.isEmpty
    }

    /// Every project is archived: say so, rather than show an empty column.
    private var showAllPutAway: Bool {
        !SidebarSearch.isActive(search) && listedProjects.isEmpty && !supervisor.projects.isEmpty
    }

    /// Back in the sidebar, expanded so its servers show (none is started),
    /// with a coding session open on it.
    private func bringBack(_ project: Project) {
        if workspace.collapsedProjects.contains(project.id) { workspace.collapsedProjects.remove(project.id) }
        search = ""
        let session = workspace.revealProject(project.id)
        selection = .session(session.id)
    }

    /// Put a project in the archive. The detail area leaves it too, so it does
    /// not linger on screen after disappearing from the sidebar.
    private func archive(_ project: Project) {
        if currentProject?.id == project.id { selection = nil }
        workspace.archiveProject(project.id)
    }

    /// Search returns truncated `Project` copies. Mutations and "open" must use
    /// the store value so a filter cannot delete sibling servers on save.
    private func storedProject(_ id: String) -> Project? {
        supervisor.projects.first { $0.id == id }
    }

    private func activateFirstMatch() {
        switch searchResults.first {
        case .server(let id):
            selection = .server(id)
        case .project(let id):
            selection = .project(id)
        case nil:
            break
        }
    }

    private func projectIsRunning(_ project: Project) -> Bool {
        project.servers.contains { server in
            supervisor.runtime(for: server.id)?.isRunning == true
        }
    }

    private func openProject(_ project: Project) {
        guard let url = project.servers
            .compactMap({ supervisor.runtime(for: $0.id)?.url })
            .first,
            let link = URL(string: url)
        else { return }

        NSWorkspace.shared.open(link)
    }

    private var sidebarSearch: some View {
        SidebarSearchField(
            text: $search,
            focused: $searchFocused,
            onSubmit: activateFirstMatch
        ) {
            ArchivedProjectsButton(
                archived: archivedProjects,
                listed: listedProjects,
                lastActivity: { workspace.lastActivity(forProject: $0) },
                isRunning: projectIsRunning,
                onOpen: bringBack,
                onRestore: { workspace.unarchiveProject($0.id) },
                onArchive: archive
            )
        }
    }

    private var sidebarActions: some View {
        VStack(spacing: 6) {
            // AI usage is an account's, not a machine's: the readings are
            // the same wherever the agents run.
            UsageSidebarSection()
            if Workplace.isRemote { RemoteHostStatusRow() }

            sidebarDestinationButton(
                title: "Terminal",
                icon: .terminalSquare,
                selection: .terminal,
                hint: Workplace.isRemote
                    ? "A free terminal with tabs on the host, starting at its home folder, for anything that is not a project's business"
                    : "A free terminal with tabs, starting at your home folder, for anything that is not a project's business",
                count: workspace.terminalTabs.count,
                isBusy: workspace.isTerminalWorkspaceWorking
            )

            // Memory and ports are this Mac's: they would say nothing of
            // the host the remote variant works on.
            if Workplace.watchesThisMac {
                sidebarDestinationButton(
                    title: "Resources",
                    icon: .chartLine,
                    selection: .resources,
                    hint: "Shows live memory, smart diagnostics, safe fixes, and heavy processes inside or outside Portly"
                )

                sidebarDestinationButton(
                    title: "View Ports",
                    icon: .network,
                    selection: .ports,
                    hint: "Shows every listening TCP port on this Mac"
                )
            }

            Button {
                addingProject = true
            } label: {
                NucleoLabel("Add Project", icon: .plus)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(Workplace.isRemote && !remoteHost.isConfigured)
            .help(Workplace.isRemote ? "Add a folder of the host as a project" : "Add a folder as a project")
            .accessibilityLabel("Add project")

        }
        .font(PortlyTypography.bodyMedium)
        .padding(10)
        .background(.bar)
    }

    private func sidebarDestinationButton(
        title: String,
        icon: AppIcon,
        selection destination: Selection,
        hint: String,
        count: Int = 0,
        isBusy: Bool = false
    ) -> some View {
        Button {
            selection = destination
        } label: {
            HStack(spacing: 6) {
                NucleoLabel(title, icon: icon)
                Spacer()
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 12, height: 12)
                        .transition(.opacity)
                        .accessibilityLabel("Working")
                }
                if count > 0 {
                    Text("\(count)")
                        .font(PortlyTypography.metadata)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                        .transition(.opacity)
                }
                NucleoIconView(.chevronRight, size: 10)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(self.selection == destination ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055))
        }
        .animation(Motion.state, value: isBusy)
        .accessibilityHint(hint)
        .accessibilityLabel(title)
        .accessibilityValue(count > 0 ? "\(count) tab\(count == 1 ? "" : "s")" : "")
    }

    @ViewBuilder
    private func projectMenu(_ project: Project) -> some View {
        Button("Open in Separate Window") { openInWindow(project) }
        Divider()
        Button("New Coding Session") { startSession(in: project) }
        if Workplace.readsProjectFiles {
            Button("Environment Files…") {
                selection = .project(project.id)
                workspace.toggleEnvPanel(projectID: project.id)
            }
        }
        Button("Quick Terminal") {
            selection = .project(project.id)
            if let env = workspace.envPanelProjectID, !workspace.isDetached(env) {
                workspace.envPanelProjectID = nil
            }
            workspace.quickTerminalProjectID = project.id
        }
        Divider()
        if Workplace.supervisesServers {
            Button("Start All") { supervisor.startProject(project.id) }
            Button("Stop All") { supervisor.stopProject(project.id) }
            if project.servers.contains(where: { supervisor.runtime(for: $0.id)?.url != nil }) {
                Button("Open in Browser") { openProject(project) }
            }
            Divider()
            Button("Add Server…") {
                editingServer = EditingServer(projectID: project.id, projectName: project.name, projectRoot: project.root, server: nil)
            }
        }
        Button("Edit Project…") { editingProject = project }
        if Workplace.readsProjectFiles {
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: NSString(string: project.root).expandingTildeInPath)
            }
        }
        Divider()
        let visible = listedProjects.map(\.id)
        if let index = visible.firstIndex(of: project.id) {
            Button("Move to Top") { workspace.moveProjectToTop(project.id) }
                .disabled(index == 0)
            Button("Move Up") { workspace.moveProject(project.id, by: -1, among: visible) }
                .disabled(index == 0)
            Button("Move Down") { workspace.moveProject(project.id, by: 1, among: visible) }
                .disabled(index == visible.count - 1)
        }
        Button("Archive Project") { archive(project) }
        Divider()
        Button("Remove Project") {
            workspace.removeSessions(inProject: project.id)
            supervisor.removeProject(id: project.id)
        }
    }

    private func startSession(in project: Project) {
        let session = workspace.createSession(projectID: project.id)
        selection = .session(session.id)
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

    // MARK: - Collapsed projects

    private func toggleCollapsed(_ projectID: String) {
        if workspace.collapsedProjects.contains(projectID) {
            workspace.collapsedProjects.remove(projectID)
        } else {
            workspace.collapsedProjects.insert(projectID)
        }
    }

    // MARK: - Selection memory & sidebar double-click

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
                // Its session was put away at launch: back on the project,
                // where nothing starts until a session is opened.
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

    /// The list selects on the first click as usual; the second click of a
    /// double-click acts on whatever is selected. Gestures on the rows would
    /// steal the first click from the list, so this watches the raw event.
    private func installDoubleClickMonitor() {
        guard doubleClickMonitor == nil else { return }
        doubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            guard event.clickCount == 2,
                  let window = event.window,
                  window.identifier?.rawValue.contains(WindowOpener.mainWindowID) == true,
                  let content = window.contentView,
                  let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)),
                  Self.isInSidebar(hit)
            else { return event }
            DispatchQueue.main.async { handleSidebarDoubleClick() }
            return event
        }
    }

    /// True when the view sits in a table inside the split view's first pane.
    private static func isInSidebar(_ view: NSView) -> Bool {
        var sawTable = false
        var current: NSView? = view
        while let node = current {
            if node is NSTableView { sawTable = true }
            if let split = node as? NSSplitView {
                guard sawTable, let first = split.arrangedSubviews.first else { return false }
                return view.isDescendant(of: first)
            }
            current = node.superview
        }
        return false
    }

    private func handleSidebarDoubleClick() {
        switch selection {
        case .session(let id):
            workspace.renameRequest = id
        case .project(let id):
            if let project = storedProject(id) { openProject(project) }
        default:
            break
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

    @ViewBuilder
    private func serverMenu(_ runtime: ServerRuntime, project: Project) -> some View {
        if runtime.isRunning {
            Button("Stop") { runtime.stop() }
            Button("Restart") { runtime.restart() }
        } else {
            Button("Start") { runtime.start() }
        }
        Divider()
        if let url = runtime.url {
            Button("Open \(url)") {
                if let link = URL(string: url) { NSWorkspace.shared.open(link) }
            }
        }
        Button("Edit…") {
            editingServer = EditingServer(projectID: project.id, projectName: project.name, projectRoot: project.root, server: runtime.config)
        }
        Divider()
        Button("Remove Server") { supervisor.removeServer(id: runtime.id) }
    }

    // MARK: - Detail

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
            SessionView(sessionID: id)
        case .project(let id):
            if let project = supervisor.projects.first(where: { $0.id == id }) {
                ProjectDetail(project: project) {
                    editingServer = EditingServer(projectID: project.id, projectName: project.name, projectRoot: project.root, server: nil)
                } onEdit: {
                    editingProject = project
                } onSelectServer: { serverID in
                    selection = .server(serverID)
                } onNewSession: {
                    startSession(in: project)
                } onSelectSession: { sessionID in
                    selection = .session(sessionID)
                }
            } else {
                emptyDetail("This project no longer exists.")
            }
        case nil:
            emptyDetail(supervisor.projects.isEmpty
                ? (Workplace.isRemote ? "Add a project from the host to get started." : "Add a project to get started.")
                : (Workplace.isRemote
                    ? "Open a coding session on a project."
                    : "Select a server, or open a coding session on a project."))
        }
    }

    private func emptyDetail(_ message: String) -> some View {
        VStack(spacing: 8) {
            NucleoIconView(.bolt, size: 33)
                .foregroundStyle(.tertiary)
            Text(message)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A session or server shown from elsewhere gets its row in view: its
    /// project unfolds if it was collapsed.
    private func revealInSidebar(_ destination: Selection) {
        switch destination {
        case .session, .server:
            if let projectID = workspace.projectID(of: destination), workspace.collapsedProjects.contains(projectID) {
                workspace.collapsedProjects.remove(projectID)
            }
        default:
            break
        }
    }

    private func applyPendingSelection() {
        guard let pending = appSelection.pending else { return }
        appSelection.pending = nil
        if ProjectWindowCenter.shared.route(pending) { return }
        selection = pending
    }

    struct EditingServer: Identifiable {
        let projectID: String
        let projectName: String
        let projectRoot: String
        let server: ServerConfig?
        var id: String { (server?.id ?? "new") + projectID }
    }
}

// MARK: - Sidebar rows

private struct ProjectHeader: View {
    let project: Project
    let childCount: Int
    let isCollapsed: Bool
    /// Shown by a search reaching into the archive: a small mark says so.
    var isArchived = false
    /// The default agent's short name, for the new-session button's help.
    let agentName: String
    let onToggle: () -> Void
    let onNewSession: () -> Void
    let onOpenWindow: () -> Void

    @State private var hoveringToggle = false
    @State private var hoveringNewSession = false
    @State private var hoveringOpenWindow = false

    var body: some View {
        HStack(spacing: 8) {
            NucleoIconView(LegacyProjectIcons.resolve(project.icon), size: 12)
                .foregroundStyle(Color(hex: project.color))
                .frame(width: 20, height: 20)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(hex: project.color).opacity(0.12))
                }
            Text(project.name)
                .font(PortlyTypography.project)
                .lineLimit(1)
            if isArchived {
                NucleoIconView(.archive, size: 9)
                    .foregroundStyle(.tertiary)
                    .help("In the archive. Selecting it brings it back to the sidebar.")
                    .accessibilityLabel("Archived")
            }
            Spacer()
            HStack(spacing: 2) {
                if childCount > 0, isCollapsed {
                    Text("\(childCount)")
                        .font(PortlyTypography.metadata)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                        .padding(.trailing, 2)
                        .transition(.opacity)
                }
                Button(action: onOpenWindow) {
                    NucleoIconView(.arrowUpRight, size: 9, monochrome: true)
                        .foregroundStyle(hoveringOpenWindow ? Color.primary : Color.secondary)
                        .frame(width: 20, height: 20)
                        .background {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(hoveringOpenWindow ? 0.08 : 0))
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open in a separate window")
                .accessibilityLabel("Open \(project.name) in a separate window")
                .onHover { hoveringOpenWindow = $0 }
                Button(action: onNewSession) {
                    NucleoIconView(.plus, size: 9)
                        .foregroundStyle(hoveringNewSession ? Color.primary : Color.secondary)
                        .frame(width: 20, height: 20)
                        .background {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(hoveringNewSession ? 0.08 : 0))
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New coding session with \(agentName)")
                .accessibilityLabel("New coding session in \(project.name)")
                .onHover { hoveringNewSession = $0 }
                if childCount > 0 {
                    Button(action: onToggle) {
                        NucleoIconView(.chevronDown, size: 9)
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                            .frame(width: 20, height: 20)
                            .background {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(Color.primary.opacity(hoveringToggle ? 0.08 : 0))
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isCollapsed ? "Show servers and sessions" : "Hide servers and sessions")
                    .accessibilityLabel(isCollapsed ? "Expand \(project.name)" : "Collapse \(project.name)")
                    .onHover { hoveringToggle = $0 }
                }
            }
        }
        .padding(.vertical, 2)
        .animation(Motion.state, value: isCollapsed)
        .animation(Motion.hover, value: hoveringNewSession)
        .animation(Motion.hover, value: hoveringToggle)
        .animation(Motion.hover, value: hoveringOpenWindow)
    }
}

/// A search result for a project open in its own window.
private struct DetachedProjectRow: View {
    let project: Project

    var body: some View {
        HStack(spacing: 8) {
            NucleoIconView(LegacyProjectIcons.resolve(project.icon), size: 12)
                .foregroundStyle(Color(hex: project.color))
                .frame(width: 20, height: 20)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(hex: project.color).opacity(0.12))
                }
            Text(project.name)
                .font(PortlyTypography.project)
                .lineLimit(1)
            Spacer()
            NucleoIconView(.windowLayout, size: 10)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .help("Open in its own window")
        .accessibilityLabel("\(project.name), open in its own window")
    }
}

/// What the main window shows for a project that is open in a window of its
/// own: where it is, and the two ways to deal with that. One place per
/// project keeps a terminal from being wanted by two windows at once.
private struct DetachedProjectNotice: View {
    let project: Project

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(hex: project.color).opacity(0.14))
                NucleoIconView(LegacyProjectIcons.resolve(project.icon), size: 22)
                    .foregroundStyle(Color(hex: project.color))
            }
            .frame(width: 46, height: 46)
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

/// Reorders the sidebar while a project is dragged: each header it passes over
/// trades places with it, so the list shows the result before the drop.
/// The drag carries a type of Portly's own, visible to this process only, so
/// text or files dragged in from elsewhere never move a project.
private struct ProjectReorderDropDelegate: DropDelegate {
    static let dragType = UTType(exportedAs: "dev.portly.project-reference")

    let targetID: String
    @Binding var dragging: String?
    let onMove: (_ dragged: String, _ target: String) -> Void

    static func itemProvider(for projectID: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: dragType.identifier, visibility: .ownProcess) { completion in
            completion(Data(projectID.utf8), nil)
            return nil
        }
        return provider
    }

    func validateDrop(info: DropInfo) -> Bool {
        dragging != nil && info.hasItemsConforming(to: [Self.dragType])
    }

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != targetID else { return }
        withAnimation(Motion.reorder) { onMove(dragging, targetID) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

/// Indents a child row and draws the tree guide that ties it to the project
/// icon above: a vertical rail, a short tick, and a corner on the last row.
private struct SidebarTreeRow<Content: View>: View {
    let isLast: Bool
    @ViewBuilder let content: Content

    private let railX: CGFloat = 10
    private let tick: CGFloat = 7

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { proxy in
                Path { path in
                    let midY = proxy.size.height / 2
                    // Overshoot the row so consecutive rails meet.
                    path.move(to: CGPoint(x: railX, y: -6))
                    path.addLine(to: CGPoint(x: railX, y: isLast ? midY : proxy.size.height + 6))
                    path.move(to: CGPoint(x: railX, y: midY))
                    path.addLine(to: CGPoint(x: railX + tick, y: midY))
                }
                .stroke(Color.primary.opacity(0.16), lineWidth: 1)
            }
            .frame(width: railX + tick + 6)
            .accessibilityHidden(true)
            content
        }
    }
}

private struct ServerRow: View {
    @ObservedObject var runtime: ServerRuntime

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(state: runtime.state)
            VStack(alignment: .leading, spacing: 1) {
                Text(runtime.config.name)
                    .font(PortlyTypography.bodyMedium)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if let port = runtime.effectivePort {
                        Text("localhost:\(String(port))")
                            .foregroundStyle(runtime.portFallback == nil ? Color.secondary : Color.orange)
                            .help(runtime.portFallback.map { "Port \($0.requestedPort) was busy, running on \($0.usedPort)" } ?? "")
                    }
                    ForEach(runtime.extraPorts, id: \.self) { port in
                        Text(":\(String(port))")
                            .help("Also listening on port \(port)")
                    }
                    if let action = runtime.runningAction {
                        Text(action.name)
                            .foregroundStyle(Color.accentColor)
                            .help("Running the \(action.name) action beside the server")
                    }
                    if let metrics = runtime.processMetrics {
                        Spacer(minLength: 4)
                        NucleoIconView(.memory, size: 11)
                            .foregroundStyle(metrics.memoryPressure.color)
                            .help(
                                "Footprint: \(memoryText(metrics)) — \(metrics.memoryPressure.label). "
                                    + "Open the server for full resource details."
                            )
                            .accessibilityLabel(
                                "Memory footprint \(memoryText(metrics)), \(metrics.memoryPressure.label) use"
                            )
                    }
                }
                .font(PortlyTypography.metadata)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if let startedAt = runtime.startedAt, runtime.isRunning {
                Text(startedAt.compactUptime)
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 1)
    }

    private func memoryText(_ metrics: ProcessMetrics) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(metrics.memoryBytes), countStyle: .memory)
    }
}

private struct SessionRow: View {
    let session: TerminalSession
    let onClose: () -> Void

    @ObservedObject private var workspace = StudioWorkspace.shared
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let activity = workspace.activity(for: session)
        let focused = session.focusedPaneID.flatMap { workspace.existingRuntime(paneID: $0) }
        HStack(spacing: 8) {
            NucleoIconView(session.panes.first?.kind == .agent ? workspace.config.defaultAgent.iconID : AppIcon.terminal.rawValue, size: 12)
                .foregroundStyle(activity == .idle ? Color.secondary : Color.accentColor)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                if editing {
                    TextField("Session name", text: $draft)
                        .textFieldStyle(.plain)
                        .font(PortlyTypography.bodyMedium)
                        .focused($nameFocused)
                        .onSubmit(commit)
                        .onExitCommand { editing = false }
                        .onChange(of: nameFocused) { if !nameFocused, editing { commit() } }
                } else {
                    Text(session.name)
                        .font(PortlyTypography.bodyMedium)
                        .lineLimit(1)
                        .help("Double-click to rename")
                }
                Text(workspace.hasStarted(session)
                    ? subtitle(focusedTitle: focused?.title)
                    // Not attached in this run, yet still going on its host.
                    : Workplace.isRemote && workspace.isLive(session) ? "Running on the host" : "Starts when opened")
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            // A spinner while the agent works; a dot once it has finished and
            // you have not looked yet. Nothing when there is nothing to tell.
            switch activity {
            case .working:
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 12, height: 12)
                    .transition(.opacity)
                    .accessibilityLabel("Working")
            case .finished:
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: Color.accentColor.opacity(0.5), radius: 3)
                    .transition(.opacity.combined(with: .scale(scale: 0.4)))
                    .accessibilityLabel("Finished, not seen yet")
            case .idle:
                EmptyView()
            }
        }
        .padding(.vertical, 1)
        .animation(Motion.state, value: activity)
        .onChange(of: workspace.renameRequest) {
            guard workspace.renameRequest == session.id else { return }
            workspace.renameRequest = nil
            beginRename()
        }
        .contextMenu {
            Button("Rename…", action: beginRename)
            Divider()
            Button("Split Left") { workspace.split(sessionID: session.id, axis: .horizontal, before: true) }
            Button("Split Right") { workspace.split(sessionID: session.id, axis: .horizontal) }
            Button("Split Down") { workspace.split(sessionID: session.id, axis: .vertical) }
            Divider()
            Button("Close Session", action: onClose)
        }
    }

    private func beginRename() {
        draft = session.name
        editing = true
        DispatchQueue.main.async { nameFocused = true }
    }

    private func commit() {
        workspace.renameSession(session.id, to: draft)
        editing = false
    }

    private func subtitle(focusedTitle: String?) -> String {
        let count = session.panes.count
        let panes = count == 1 ? "1 terminal" : "\(count) terminals"
        if let focusedTitle, !focusedTitle.isEmpty {
            return "\(focusedTitle) · \(panes)"
        }
        return panes
    }
}

// MARK: - Project detail

private struct ProjectDetail: View {
    let project: Project
    let onAddServer: () -> Void
    let onEdit: () -> Void
    let onSelectServer: (String) -> Void
    let onNewSession: () -> Void
    let onSelectSession: (String) -> Void

    @EnvironmentObject private var supervisor: Supervisor
    @ObservedObject private var workspace = StudioWorkspace.shared
    @State private var envFiles: [EnvFile] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(hex: project.color).opacity(0.14))
                    NucleoIconView(LegacyProjectIcons.resolve(project.icon), size: 22)
                        .foregroundStyle(Color(hex: project.color))
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name)
                        .font(PortlyTypography.title)
                    HStack(spacing: 6) {
                        if Workplace.isRemote {
                            NucleoIconView(.server, size: 10)
                                .foregroundStyle(RemoteTint.color)
                                .help("A folder on \(RemoteHost.shared.alias)")
                                .accessibilityLabel("On the host")
                        }
                        Text(Workplace.isRemote ? project.root : NSString(string: project.root).abbreviatingWithTildeInPath)
                            .font(PortlyTypography.metadata)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Spacer()
                Button(action: onNewSession) {
                    NucleoLabel("New Session", icon: .sparkle, size: 12)
                }
                .buttonStyle(.borderedProminent)
                .help("Open a coding session with \(workspace.config.defaultAgent.shortName) (⌘N)")
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    sessionsSection
                    if Workplace.supervisesServers { serversSection }
                    if Workplace.readsProjectFiles { environmentSection }
                    dropSection
                }
                .padding(16)
            }
        }
        .toolbar {
            ToolbarItemGroup {
                if Workplace.supervisesServers {
                    Button {
                        supervisor.startProject(project.id)
                    } label: {
                        NucleoLabel("Start All", icon: .play)
                    }
                    .help("Start every server in this project")

                    Button {
                        supervisor.stopProject(project.id)
                    } label: {
                        NucleoLabel("Stop All", icon: .stop)
                    }
                    .help("Stop every server in this project")

                    Button(action: onAddServer) {
                        NucleoLabel("Add Server", icon: .plus)
                    }
                }

                if Workplace.readsProjectFiles {
                    Button {
                        workspace.toggleEnvPanel(projectID: project.id)
                    } label: {
                        NucleoLabel("Environment", icon: .key)
                    }
                    .help("Edit the project's .env files (⇧⌘E)")
                }

                Button {
                    workspace.toggleQuickTerminal()
                } label: {
                    NucleoLabel("Quick Terminal", icon: .terminalSquare)
                }
                .help("Toggle the project's quick terminal (⌘J)")

                Button(action: onEdit) {
                    NucleoLabel("Edit Project", icon: .sliders)
                }
            }
        }
        .navigationTitle(project.name)
        .onAppear(perform: refreshEnv)
        .onChange(of: workspace.envPanelProjectID) { refreshEnv() }
    }

    private func refreshEnv() {
        // The project's files are on the host: nothing of that name on this
        // Mac's disk may be shown as if it were the project's.
        guard Workplace.readsProjectFiles else { return }
        envFiles = EnvFile.scan(root: project.root)
    }

    // MARK: Sections

    private func sectionHeader(_ title: String, icon: AppIcon, trailing: (() -> AnyView)? = nil) -> some View {
        HStack(spacing: 7) {
            NucleoIconView(icon, size: 12)
                .foregroundStyle(.secondary)
            Text(title)
                .font(PortlyTypography.bodyMedium)
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing { trailing() }
        }
    }

    private var sessionsSection: some View {
        let sessions = workspace.sessions(for: project.id)
        return VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Coding sessions", icon: .chats)
            if sessions.isEmpty {
                card {
                    HStack(spacing: 12) {
                        NucleoIconView(workspace.config.defaultAgent.iconID, size: 20)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No session yet")
                                .font(PortlyTypography.bodyMedium)
                            Text("A session is a set of terminals on this project. New ones start \(workspace.config.defaultAgent.shortName) at the root.")
                                .font(PortlyTypography.metadata)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Start coding", action: onNewSession)
                            .controlSize(.small)
                    }
                }
            } else {
                card {
                    VStack(spacing: 0) {
                        ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                            sessionLine(session)
                            if index < sessions.count - 1 { Divider().padding(.leading, 30) }
                        }
                    }
                }
            }
        }
    }

    private func sessionLine(_ session: TerminalSession) -> some View {
        let live = workspace.isLive(session)
        let activity = workspace.activity(for: session)
        return HStack(spacing: 10) {
            NucleoIconView(session.panes.first?.kind == .agent ? workspace.config.defaultAgent.iconID : AppIcon.terminal.rawValue, size: 13)
                .foregroundStyle(live ? Color.accentColor : Color.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name)
                    .font(PortlyTypography.bodyMedium)
                Text(session.panes.map { $0.title ?? "Terminal" }.joined(separator: " · "))
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if activity == .working {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 12, height: 12)
            }
            Text(activity == .working ? "Agent working…" : activity == .finished ? "Done" : live ? "Live" : "Idle")
                .font(PortlyTypography.label)
                .foregroundStyle(activity == .idle && !live ? Color.secondary : Color.accentColor)
            Button {
                onSelectSession(session.id)
            } label: {
                NucleoIconView(.arrowUpRight, size: 11)
            }
            .buttonStyle(.borderless)
            .help("Open this session")
            .accessibilityLabel("Open \(session.name)")
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onSelectSession(session.id) }
    }

    private var serversSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Servers", icon: .server)
            if project.servers.isEmpty {
                card {
                    HStack(spacing: 12) {
                        Text("No servers in this project yet.")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Add Server…", action: onAddServer)
                            .controlSize(.small)
                    }
                }
            } else {
                card {
                    VStack(spacing: 0) {
                        ForEach(Array(project.servers.enumerated()), id: \.element.id) { index, server in
                            if let runtime = supervisor.runtime(for: server.id) {
                                ProjectServerRow(runtime: runtime) { onSelectServer(server.id) }
                                if index < project.servers.count - 1 { Divider().padding(.leading, 30) }
                            }
                        }
                    }
                }
            }
        }
    }

    private var environmentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Environment files", icon: .key) {
                AnyView(
                    Button("Open editor") {
                        workspace.toggleEnvPanel(projectID: project.id)
                    }
                    .buttonStyle(.plain)
                    .font(PortlyTypography.body)
                    .foregroundStyle(Color.accentColor)
                )
            }
            card {
                if envFiles.isEmpty {
                    HStack {
                        Text("No .env files at the root. The editor can create one.")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                } else {
                    FlowLayout(spacing: 8) {
                        ForEach(envFiles) { file in
                            Button {
                                workspace.toggleEnvPanel(projectID: project.id)
                            } label: {
                                HStack(spacing: 6) {
                                    NucleoIconView(file.isExample ? .file : .key, size: 11)
                                        .foregroundStyle(file.isExample ? Color.secondary : Color(hex: project.color))
                                    Text(file.name)
                                        .font(.system(size: 12, design: .monospaced))
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Open \(file.name)")
                        }
                    }
                }
            }
        }
    }

    private var dropSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Drop zone", icon: .dropZone)
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
                    .foregroundStyle(Color.primary.opacity(0.18))
                VStack(spacing: 6) {
                    NucleoIconView(.importFiles, size: 22)
                        .foregroundStyle(.secondary)
                    Text("Drop images, videos or any file anywhere on this screen")
                        .font(PortlyTypography.body)
                    Text(Workplace.isRemote
                        ? "They are sent to the project root on the host, then you can hand the list to the agent."
                        : "They are copied to the project root, then you can hand the list to the agent.")
                        .font(PortlyTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                .padding(18)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06))
            }
    }
}

/// Wraps chips onto as many lines as needed.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct ProjectServerRow: View {
    @ObservedObject var runtime: ServerRuntime
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(state: runtime.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(runtime.config.name)
                    .font(PortlyTypography.bodyMedium)
                Text(runtime.config.command)
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(runtime.state.label)
                .font(PortlyTypography.label)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
                .animation(Motion.state, value: runtime.state)
            StartStopButton(runtime: runtime)
                .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onSelect)
    }
}
