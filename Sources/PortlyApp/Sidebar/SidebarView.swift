import AppKit
import PortlyCore
import SwiftUI
import UniformTypeIdentifiers

/// What the sidebar asks the window that holds it to do.
struct SidebarActions {
    var addProject: () -> Void
    var editProject: (Project) -> Void
    var addServer: (Project) -> Void
    var editServer: (ServerRuntime, Project) -> Void
    var openInWindow: (Project) -> Void
}

/// The main window's sidebar, drawn by hand in the terminal's own colours
/// rather than as a system list: every session of every project as one
/// column to glance down, iTerm's tabs turned on their side.
///
/// A project is a faintly tinted band: its name, then its servers and its
/// sessions, with a hairline between one project and the next. Nothing is
/// indented and nothing has an icon. The session on screen is cut from the
/// terminal's black and the line between sidebar and terminal opens there,
/// so the two read as one piece. ⌘1…⌘9 jump to the first nine, top to bottom.
struct SidebarView: View {
    @Binding var selection: MainView.Selection?
    let actions: SidebarActions

    @EnvironmentObject private var supervisor: Supervisor
    @ObservedObject private var workspace = StudioWorkspace.shared
    @ObservedObject private var chrome = WindowChrome.shared
    @ObservedObject private var remoteHost = RemoteHost.shared
    @ObservedObject private var searchRequest = SidebarSearchRequest.shared
    @State private var search = ""
    /// The project or the session being dragged to a new place.
    @State private var draggingProjectID: String?
    @State private var draggingSessionID: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let results = searchResults
        let numbers = sessionNumbers
        VStack(spacing: 0) {
            searchBar
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(results.listed) { project in
                        group(project, isArchived: false, numbers: numbers)
                    }
                    // A search reaches into the archive too, the only way
                    // there: picking one brings it back.
                    ForEach(results.archived) { project in
                        group(project, isArchived: true, numbers: numbers)
                    }
                    // Projects open in their own window are out of the
                    // sidebar; a search still finds them, to say where.
                    ForEach(results.detached) { project in
                        SidebarHairline()
                        SidebarDetachedRow(project: project)
                    }
                    if !results.isEmpty { SidebarHairline() }
                }
            }
            .scrollIndicators(.hidden)
            .overlay { emptyState(results) }
            footBar
        }
        .background {
            ZStack(alignment: .trailing) {
                SidebarGround()
                // With no title bar, the sidebar's bare patches are what
                // the window is dragged by.
                WindowDragArea()
                // The edge shared with the terminal. Rows are drawn over
                // it: the one on screen, opaque, is where it opens.
                SidebarHairline(vertical: true)
            }
        }
        .environment(\.colorScheme, .dark)
        .font(PortlyTypography.sidebarRow)
        // A starting server sends its project to the top, so bands change
        // place on their own. Letting them travel keeps the list readable.
        .animation(Motion.reorder, value: workspace.config.projectOrder)
        .animation(Motion.reorder, value: workspace.config.archivedProjects)
        .animation(Motion.reorder, value: workspace.detachedProjects)
        .onExitCommand {
            leaveSearch()
            workspace.focusTerminalOnScreen()
        }
        .onAppear(perform: answerSearchRequest)
        .onChange(of: searchRequest.isPending) { answerSearchRequest() }
    }

    // MARK: - Search

    /// ⌘F was pressed, perhaps while the sidebar was hidden: the field takes
    /// the keyboard now that it is on screen.
    private func answerSearchRequest() {
        guard searchRequest.isPending else { return }
        searchRequest.isPending = false
        DispatchQueue.main.async { searchFocused = true }
    }

    private var searchBar: some View {
        SidebarSearchField(text: $search, focused: $searchFocused, onSubmit: activateFirstMatch)
            // The window buttons live in this corner and only show when the
            // pointer comes for them: the field steps aside as they do.
            .padding(.leading, chrome.showsWindowButtons ? WindowChrome.buttonsWidth + 6 : 8)
            .padding(.trailing, 8)
            // On the buttons' own line, so they and the field read as one row.
            .padding(.top, WindowChrome.buttonsCentre - SidebarSearchField.height / 2)
            .padding(.bottom, 6)
            .animation(.easeOut(duration: 0.14), value: chrome.showsWindowButtons)
    }

    /// What the list shows: everything listed when there is no search, the
    /// listed, archived and windowed matches when there is.
    private var searchResults: SidebarSearchResults {
        SidebarSearch.results(
            listed: workspace.sidebarProjects(supervisor.projects),
            archived: workspace.archivedProjects(supervisor.projects),
            detached: workspace.detachedProjects(supervisor.projects),
            query: search
        )
    }

    /// The place of each of the first nine sessions, as ⌘1…⌘9 count them.
    private var sessionNumbers: [String: Int] {
        Dictionary(
            uniqueKeysWithValues: workspace.orderedSidebarSessionIDs().prefix(9).enumerated().map { ($1, $0 + 1) }
        )
    }

    /// Return opens the first match: a server when the search was for one,
    /// else the project.
    private func activateFirstMatch() {
        switch searchResults.first {
        case .server(let id):
            show(.server(id))
        case .project(let id):
            if let project = storedProject(id) { open(project) }
        case nil:
            break
        }
    }

    /// Whatever was picked, the search has served: the field empties and
    /// the whole list comes back.
    private func leaveSearch() {
        if SidebarSearch.isActive(search) { search = "" }
        searchFocused = false
    }

    // MARK: - Projects

    /// One project's band: its name, then its servers and sessions.
    @ViewBuilder
    private func group(_ project: Project, isArchived: Bool, numbers: [String: Int]) -> some View {
        let sessions = workspace.sessions(for: project.id)
        let reorders = !isArchived && !SidebarSearch.isActive(search)
        VStack(spacing: 0) {
            SidebarHairline()
            VStack(spacing: 0) {
                SidebarProjectHeader(project: project, isArchived: isArchived) {
                    if let project = storedProject(project.id) { open(project) }
                }
                .onDrag {
                    draggingProjectID = project.id
                    return SidebarReorderDropDelegate.itemProvider(for: project.id, type: SidebarReorderDropDelegate.projectType)
                }
                .onDrop(
                    of: [SidebarReorderDropDelegate.projectType],
                    delegate: SidebarReorderDropDelegate(
                        type: SidebarReorderDropDelegate.projectType,
                        targetID: project.id,
                        dragging: $draggingProjectID
                    ) { dragged, target in
                        if reorders { workspace.moveProject(dragged, onto: target) }
                    }
                )
                .contextMenu {
                    if let project = storedProject(project.id) { projectMenu(project) }
                }

                ForEach(project.servers) { server in
                    if let runtime = supervisor.runtime(for: server.id) {
                        SidebarServerRow(runtime: runtime, isSelected: selection == .server(server.id)) {
                            show(.server(server.id))
                        }
                        .contextMenu {
                            if let project = storedProject(project.id) { serverMenu(runtime, project: project) }
                        }
                    }
                }

                ForEach(sessions) { session in
                    SidebarSessionRow(
                        session: session,
                        isActive: selection == .session(session.id),
                        number: numbers[session.id],
                        onSelect: { show(.session(session.id)) },
                        onClose: { workspace.removeSession(session.id) }
                    )
                    .onDrag {
                        draggingSessionID = session.id
                        return SidebarReorderDropDelegate.itemProvider(for: session.id, type: SidebarReorderDropDelegate.sessionType)
                    }
                    .onDrop(
                        of: [SidebarReorderDropDelegate.sessionType],
                        delegate: SidebarReorderDropDelegate(
                            type: SidebarReorderDropDelegate.sessionType,
                            targetID: session.id,
                            dragging: $draggingSessionID
                        ) { dragged, target in
                            // Within its project only: a session never
                            // changes project by being dragged.
                            if workspace.session(dragged)?.projectID == session.projectID {
                                workspace.moveSession(dragged, onto: target)
                            }
                        }
                    )
                }
            }
            .background(SidebarTheme.wash(project.color))
        }
    }

    /// Search returns truncated `Project` copies. Anything that acts on a
    /// project must use the store value, so a filter cannot delete sibling
    /// servers on save.
    private func storedProject(_ id: String) -> Project? {
        supervisor.projects.first { $0.id == id }
    }

    /// A click on a project's name: straight into a session of it, ready to
    /// type in. An archived project comes back to the sidebar as it does.
    private func open(_ project: Project) {
        let session = workspace.freshSession(projectID: project.id)
        show(.session(session.id))
    }

    private func show(_ destination: MainView.Selection) {
        leaveSearch()
        guard selection != destination else {
            // Already on screen: nothing appears, so nothing would take the
            // keyboard back from the search field on its own.
            workspace.focusTerminalOnScreen()
            return
        }
        selection = destination
    }

    /// The project the detail area is about, if any.
    private var selectedProjectID: String? {
        selection.flatMap { workspace.projectID(of: $0) }
    }

    /// Put a project in the archive. The detail area leaves it too, so it
    /// does not linger on screen after disappearing from the sidebar.
    private func archive(_ project: Project) {
        if selectedProjectID == project.id { selection = nil }
        workspace.archiveProject(project.id)
    }

    private func projectIsOpenable(_ project: Project) -> Bool {
        project.servers.contains { supervisor.runtime(for: $0.id)?.url != nil }
    }

    private func openInBrowser(_ project: Project) {
        guard let url = project.servers.compactMap({ supervisor.runtime(for: $0.id)?.url }).first,
              let link = URL(string: url) else { return }
        NSWorkspace.shared.open(link)
    }

    // MARK: - Menus

    @ViewBuilder
    private func projectMenu(_ project: Project) -> some View {
        Button("New Session") { open(project) }
        Button("Open in Separate Window") { actions.openInWindow(project) }
        Divider()
        Button("Environment Files…") {
            // Over one of its sessions, the latest: the editor belongs to
            // the project on screen.
            if selectedProjectID != project.id { show(.project(project.id)) }
            if workspace.envPanelProjectID != project.id { workspace.toggleEnvPanel(projectID: project.id) }
        }
        Divider()
        if Workplace.supervisesServers {
            Button("Start All") { supervisor.startProject(project.id) }
            Button("Stop All") { supervisor.stopProject(project.id) }
            if projectIsOpenable(project) {
                Button("Open in Browser") { openInBrowser(project) }
            }
            Divider()
            Button("Add Server…") { actions.addServer(project) }
        }
        Button("Edit Project…") { actions.editProject(project) }
        if Workplace.readsProjectFiles {
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: NSString(string: project.root).expandingTildeInPath)
            }
        }
        Divider()
        let visible = workspace.sidebarProjects(supervisor.projects).map(\.id)
        if let index = visible.firstIndex(of: project.id) {
            Button("Move to Top") { workspace.moveProjectToTop(project.id) }
                .disabled(index == 0)
            Button("Move Up") { workspace.moveProject(project.id, by: -1, among: visible) }
                .disabled(index == 0)
            Button("Move Down") { workspace.moveProject(project.id, by: 1, among: visible) }
                .disabled(index == visible.count - 1)
        }
        if workspace.isArchived(project.id) {
            Button("Bring Back to the Sidebar") { workspace.unarchiveProject(project.id) }
        } else {
            Button("Archive Project") { archive(project) }
        }
        Divider()
        Button("Remove Project") {
            if selectedProjectID == project.id { selection = nil }
            workspace.removeSessions(inProject: project.id)
            supervisor.removeProject(id: project.id)
        }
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
        Button("Edit…") { actions.editServer(runtime, project) }
        Divider()
        Button("Remove Server") { supervisor.removeServer(id: runtime.id) }
    }

    // MARK: - Empty states

    @ViewBuilder
    private func emptyState(_ results: SidebarSearchResults) -> some View {
        if SidebarSearch.isActive(search), results.isEmpty {
            hint("No project matches", "Nothing in the sidebar or the archive is called “\(search.trimmingCharacters(in: .whitespaces))”.")
        } else if supervisor.projects.isEmpty {
            hint("No project yet", Workplace.isRemote ? "Add a folder of the host with the + below." : "Add a folder with the + below.")
        } else if !SidebarSearch.isActive(search), results.isEmpty {
            hint(
                workspace.detachedProjects.isEmpty ? "Every project is archived" : "Every project is elsewhere",
                workspace.detachedProjects.isEmpty
                    ? "Search a project by its name to bring it back."
                    : "Close a project's own window to bring it back here, or search one by its name."
            )
        }
    }

    private func hint(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(PortlyTypography.sidebarRowActive)
                .foregroundStyle(SidebarTheme.ink.opacity(0.8))
            Text(detail)
                .font(PortlyTypography.sidebarLabel)
                .foregroundStyle(SidebarTheme.ink.opacity(0.45))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    // MARK: - Foot

    /// What used to be a stack of wide rows: small buttons side by side.
    /// AI usage and the host open a card above themselves; the terminal and
    /// the Mac's own pages take over the detail area; the + adds a project.
    private var footBar: some View {
        VStack(spacing: 0) {
            SidebarHairline()
            HStack(spacing: 4) {
                UsageSidebarButton()
                if Workplace.isRemote { RemoteHostButton() }
                terminalButton
                // Memory and ports are this Mac's: they would say nothing
                // of the host the remote variant works on.
                if Workplace.watchesThisMac {
                    SidebarFootButton(
                        isOn: selection == .resources,
                        help: "Resources: live memory, diagnostics and heavy processes"
                    ) {
                        show(.resources)
                    } label: {
                        NucleoIconView(.chartLine, size: 11)
                    }
                    .accessibilityLabel("Resources")
                    SidebarFootButton(isOn: selection == .ports, help: "Ports: every listening TCP port on this Mac") {
                        show(.ports)
                    } label: {
                        NucleoIconView(.network, size: 11)
                    }
                    .accessibilityLabel("Ports")
                }
                Spacer(minLength: 0)
                SidebarFootButton(help: Workplace.isRemote ? "Add a folder of the host as a project" : "Add a folder as a project") {
                    actions.addProject()
                } label: {
                    NucleoIconView(.plus, size: 9)
                }
                .disabled(Workplace.isRemote && !remoteHost.isConfigured)
                .accessibilityLabel("Add project")
            }
            .padding(8)
        }
    }

    private var terminalButton: some View {
        let count = workspace.terminalTabs.count
        return SidebarFootButton(
            isOn: selection == .terminal,
            help: Workplace.isRemote
                ? "Free terminals on the host, starting at its home folder, for anything that is not a project's business"
                : "Free terminals, starting at your home folder, for anything that is not a project's business"
        ) {
            show(.terminal)
        } label: {
            HStack(spacing: 5) {
                NucleoIconView(.terminal, size: 11)
                if workspace.isTerminalWorkspaceWorking {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 9, height: 9)
                        .transition(.opacity)
                } else if count > 0 {
                    Text("\(count)")
                        .font(PortlyTypography.sidebarKey)
                        .monospacedDigit()
                        .transition(.opacity)
                }
            }
        }
        .animation(Motion.state, value: workspace.isTerminalWorkspaceWorking)
        .accessibilityLabel("Terminal")
        .accessibilityValue(count > 0 ? "\(count) tab\(count == 1 ? "" : "s")" : "")
    }
}

// MARK: - Lines

/// A hairline of the sidebar: one device pixel, across or down.
struct SidebarHairline: View {
    var vertical = false

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let thickness = 1 / max(displayScale, 1)
        Rectangle()
            .fill(SidebarTheme.line)
            .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
            .accessibilityHidden(true)
    }
}

// MARK: - Rows

/// A project's name, at the head of its band. A click opens a session in it;
/// the rest (servers, editing, archiving) is under a right-click.
private struct SidebarProjectHeader: View {
    let project: Project
    /// Shown by a search reaching into the archive: a small mark says so.
    var isArchived = false
    let onOpen: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(project.name)
                .font(PortlyTypography.sidebarProject)
                .foregroundStyle(SidebarTheme.name(project.color))
                .lineLimit(1)
                .truncationMode(.tail)
            if isArchived {
                NucleoIconView(.archive, size: 9)
                    .foregroundStyle(SidebarTheme.ink.opacity(0.45))
                    .help("In the archive. Opening it brings it back to the sidebar.")
                    .accessibilityLabel("Archived")
            }
            Spacer(minLength: 4)
            NucleoIconView(.plus, size: 8.5)
                .foregroundStyle(SidebarTheme.ink.opacity(0.75))
                .opacity(hovering ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .frame(height: 24)
        .background(Color.white.opacity(hovering ? 0.05 : 0))
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .help("New session in \(project.name)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isArchived ? "\(project.name), archived" : project.name)
        .accessibilityHint("Opens a new session in this project")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, onOpen)
    }
}

/// A session: its name on one line, what its agent is up to, and its place
/// under ⌘1…⌘9. The cross takes the number's place under the pointer.
private struct SidebarSessionRow: View {
    let session: TerminalSession
    let isActive: Bool
    /// 1…9 for the sessions ⌘1…⌘9 reach, nil past the ninth.
    let number: Int?
    let onSelect: () -> Void
    let onClose: () -> Void

    @ObservedObject private var workspace = StudioWorkspace.shared
    @State private var hovering = false
    @State private var hoveringClose = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var nameFocused: Bool

    private var activity: PaneActivity { workspace.activity(for: session) }

    var body: some View {
        row
            .contentShape(Rectangle())
            .onTapGesture(perform: handleClick)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
            .animation(Motion.state, value: activity)
            .onChange(of: workspace.renameRequest) { answerRenameRequest() }
            .contextMenu { menu }
            .help(number.map { "\(session.name) (⌘\($0))" } ?? session.name)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(session.name) session")
            .accessibilityValue(activity == .working ? "Working" : activity == .finished ? "Finished, not seen yet" : "")
            .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : [.isButton])
            .accessibilityAction(.default, onSelect)
            .accessibilityAction(named: "Close session", onClose)
            .accessibilityAction(named: "Rename session") { beginRename() }
    }

    private var nameInk: Color {
        SidebarTheme.ink.opacity(isActive ? 1 : activity == .finished ? 0.9 : 0.66)
    }

    private var row: some View {
        HStack(spacing: 6) {
            if editing {
                TextField("Session name", text: $draft)
                    .textFieldStyle(.plain)
                    .font(PortlyTypography.sidebarRowActive)
                    .foregroundStyle(SidebarTheme.ink)
                    .focused($nameFocused)
                    .onSubmit(commit)
                    .onExitCommand { editing = false }
                    .onChange(of: nameFocused) { if !nameFocused, editing { commit() } }
            } else {
                Text(session.name)
                    .font(isActive ? PortlyTypography.sidebarRowActive : PortlyTypography.sidebarRow)
                    .foregroundStyle(nameInk)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 2)
            if session.panes.count > 1 {
                Text("\(session.panes.count)")
                    .font(PortlyTypography.sidebarKey)
                    .foregroundStyle(SidebarTheme.ink.opacity(0.4))
                    .monospacedDigit()
                    .help("\(session.panes.count) terminals")
            }
            activityMark(activity)
            trailingSlot
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(height: 26)
        .background(isActive ? SidebarTheme.terminal : Color.white.opacity(hovering ? 0.05 : 0))
        // The session on screen is a tab let into the terminal: a hairline
        // over and under it, none on the side where the two meet.
        .overlay(alignment: .top) { if isActive { SidebarHairline() } }
        .overlay(alignment: .bottom) { if isActive { SidebarHairline() } }
    }

    @ViewBuilder
    private var menu: some View {
        Button("Rename…", action: beginRename)
        Divider()
        Button("Split Left") { workspace.split(sessionID: session.id, axis: .horizontal, before: true) }
        Button("Split Right") { workspace.split(sessionID: session.id, axis: .horizontal) }
        Button("Split Down") { workspace.split(sessionID: session.id, axis: .vertical) }
        Divider()
        Button("Move Up") { workspace.moveSession(session.id, by: -1) }
        Button("Move Down") { workspace.moveSession(session.id, by: 1) }
        Divider()
        Button("Close Session", action: onClose)
    }

    /// The session's menu, or a project window's, asked for its name to be
    /// edited where it shows.
    private func answerRenameRequest() {
        guard workspace.renameRequest == session.id else { return }
        workspace.renameRequest = nil
        beginRename()
    }

    /// The first click shows the session at once; the second click of a
    /// double-click is read off the event, so single clicks are never held
    /// back waiting to see whether another follows.
    private func handleClick() {
        guard !editing else { return }
        onSelect()
        if NSApp.currentEvent?.clickCount == 2 { beginRename() }
    }

    /// A spinner while the agent works; a dot once it has finished and you
    /// have not looked yet. Nothing when there is nothing to tell.
    @ViewBuilder
    private func activityMark(_ activity: PaneActivity) -> some View {
        switch activity {
        case .working:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(width: 10, height: 10)
                .transition(.opacity)
                .accessibilityHidden(true)
        case .finished:
            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
                .shadow(color: Color.accentColor.opacity(0.5), radius: 3)
                .transition(.opacity.combined(with: .scale(scale: 0.4)))
                .accessibilityHidden(true)
        case .idle:
            EmptyView()
        }
    }

    /// One fixed slot at the right end: the shortcut at rest, the cross
    /// under the pointer. Nothing shifts as one gives way to the other.
    private var trailingSlot: some View {
        ZStack {
            if let number {
                Text("⌘\(number)")
                    .font(PortlyTypography.sidebarKey)
                    .foregroundStyle(SidebarTheme.ink.opacity(isActive ? 0.5 : 0.32))
                    .opacity(hovering ? 0 : 1)
                    .accessibilityHidden(true)
            }
            Button(action: onClose) {
                NucleoIconView(.xmark, size: 7.5)
                    .foregroundStyle(SidebarTheme.ink.opacity(hoveringClose ? 1 : 0.6))
                    .frame(width: 18, height: 18)
                    .background {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.white.opacity(hoveringClose ? 0.14 : 0))
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .onHover { hoveringClose = $0 }
            .animation(Motion.hover, value: hoveringClose)
            .help("Close session")
            .accessibilityLabel("Close \(session.name)")
        }
        .frame(width: 22, height: 18)
    }

    private func beginRename() {
        draft = session.name
        editing = true
        DispatchQueue.main.async { nameFocused = true }
    }

    private func commit() {
        guard editing else { return }
        editing = false
        workspace.renameSession(session.id, to: draft)
    }
}

/// A dev server of the project: its state as a dot, its name, its port.
private struct SidebarServerRow: View {
    @ObservedObject var runtime: ServerRuntime
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var hovering = false

    /// What the port's tooltip says: where the server answers, or why it is
    /// not on the port it was given.
    private func portHelp(_ port: Int) -> String {
        if let fallback = runtime.portFallback {
            return "Port \(fallback.requestedPort) was busy, running on \(fallback.usedPort)"
        }
        return "localhost:\(port)"
    }

    private var portInk: Color {
        runtime.portFallback == nil ? SidebarTheme.ink.opacity(0.4) : Color.orange
    }

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(state: runtime.state, size: 6)
            Text(runtime.config.name)
                .font(isSelected ? PortlyTypography.sidebarRowActive : PortlyTypography.sidebarRow)
                .foregroundStyle(SidebarTheme.ink.opacity(isSelected ? 1 : 0.66))
                .lineLimit(1)
            if let action = runtime.runningAction {
                Text(action.name)
                    .font(PortlyTypography.sidebarKey)
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .help("Running the \(action.name) action beside the server")
            }
            Spacer(minLength: 2)
            if let port = runtime.effectivePort {
                Text(verbatim: ":\(port)")
                    .font(PortlyTypography.sidebarKey)
                    .monospacedDigit()
                    .foregroundStyle(portInk)
                    .help(portHelp(port))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .frame(height: 26)
        .background(Color.white.opacity(isSelected ? 0.11 : hovering ? 0.05 : 0))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(runtime.config.name) server, \(runtime.state.label)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction(.default, onSelect)
    }
}

/// A search result for a project open in its own window: one line that says
/// so, and leads to the window.
private struct SidebarDetachedRow: View {
    let project: Project

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(project.name)
                .font(PortlyTypography.sidebarProject)
                .foregroundStyle(SidebarTheme.name(project.color))
                .lineLimit(1)
            Spacer(minLength: 4)
            NucleoIconView(.windowLayout, size: 10)
                .foregroundStyle(SidebarTheme.ink.opacity(0.45))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(SidebarTheme.wash(project.color))
        .background(Color.white.opacity(hovering ? 0.05 : 0))
        .contentShape(Rectangle())
        .onTapGesture { ProjectWindowCenter.shared.bringToFront(projectID: project.id) }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Show Its Window") { ProjectWindowCenter.shared.bringToFront(projectID: project.id) }
            Button("Close Its Window") { ProjectWindowCenter.shared.close(projectID: project.id) }
        }
        .help("Open in its own window: click to show it")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(project.name), open in its own window")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Reordering

/// Reorders the sidebar while a project or a session is dragged: each row it
/// passes over trades places with it, so the list shows the result before
/// the drop. The drag carries a type of Portly's own, visible to this process
/// only, so text or files dragged in from elsewhere never move anything.
private struct SidebarReorderDropDelegate: DropDelegate {
    static let projectType = UTType(exportedAs: "dev.portly.project-reference")
    static let sessionType = UTType(exportedAs: "dev.portly.session-tab")

    let type: UTType
    let targetID: String
    @Binding var dragging: String?
    let onMove: (_ dragged: String, _ target: String) -> Void

    static func itemProvider(for id: String, type: UTType) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { completion in
            completion(Data(id.utf8), nil)
            return nil
        }
        return provider
    }

    func validateDrop(info: DropInfo) -> Bool {
        dragging != nil && info.hasItemsConforming(to: [type])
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
