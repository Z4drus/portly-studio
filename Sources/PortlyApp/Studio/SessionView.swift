import AppKit
import PortlyCore
import SwiftUI

/// A coding session: one to five terminals, split any way you like.
///
/// This outer view observes nothing, on purpose. It is the one that carries the
/// window toolbar, and SwiftUI rewrites the toolbar every time the view that
/// declares it is re-evaluated. Declared next to the session state, the toolbar
/// was rebuilt on every title, focus and activity change, which on macOS 27
/// shows as a dark flicker across the whole bar. The items observe what they
/// need themselves, so only an item whose own state moved is redrawn.
struct SessionView: View {
    let sessionID: String
    /// In a project window the tab strip names the session, so the bar
    /// under the toolbar goes and the terminals sit straight on black.
    var showsSessionBar = true

    var body: some View {
        SessionContentView(sessionID: sessionID, showsSessionBar: showsSessionBar)
            .toolbar { SessionToolbar(sessionID: sessionID) }
    }
}

private struct SessionContentView: View {
    let sessionID: String
    let showsSessionBar: Bool

    @ObservedObject private var workspace = StudioWorkspace.shared
    @State private var renaming = false
    @State private var draftName = ""
    @FocusState private var nameFocused: Bool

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
        return VStack(spacing: 0) {
            if showsSessionBar {
                sessionBar(session, project: project)
                Divider()
            }
            SplitLayoutView(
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
                            canSplit: workspace.canAddPane(to: session.id),
                            alwaysOutlinesFocus: showsSessionBar
                        )
                    )
                }
            )
            .animation(Motion.paneSwap, value: session.layout.paneIDs)
            .animation(Motion.paneSwap, value: session.zoomedPaneID)
        }
        .background(Color(nsColor: TerminalTheme.background))
        .navigationTitle(session.name)
        .navigationSubtitle(project?.name ?? "")
        .onChange(of: workspace.sessionBarRenameRequest) {
            guard workspace.sessionBarRenameRequest == session.id else { return }
            workspace.sessionBarRenameRequest = nil
            beginRename(session)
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

    // MARK: - Session bar

    private func sessionBar(_ session: TerminalSession, project: Project?) -> some View {
        HStack(spacing: 10) {
            if let project {
                NucleoIconView(LegacyProjectIcons.resolve(project.icon), size: 13)
                    .foregroundStyle(Color(hex: project.color))
            }

            if renaming {
                TextField("Session name", text: $draftName)
                    .textFieldStyle(.plain)
                    .font(PortlyTypography.bodyMedium)
                    .focused($nameFocused)
                    .frame(maxWidth: 240)
                    .onSubmit { commitRename(session) }
                    .onExitCommand { renaming = false }
            } else {
                Text(session.name)
                    .font(PortlyTypography.bodyMedium)
                    .onTapGesture(count: 2) { beginRename(session) }
                    .help("Double-click to rename")
            }

            Text("\(session.panes.count)/\(workspace.config.maxPanesPerSession) terminals")
                .font(PortlyTypography.metadata)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            if session.zoomedPaneID != nil {
                Text("ZOOMED")
                    .font(PortlyTypography.label)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .transition(.opacity)
            }

            Spacer()

            HStack(spacing: 4) {
                barButton(.textSmaller, help: "Smaller text (⌘−)") {
                    workspace.adjustFontSize(sessionID: session.id, by: -1)
                }
                Text("\(Int(workspace.fontSize(for: session)))")
                    .font(PortlyTypography.metric)
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                    .monospacedDigit()
                barButton(.textBigger, help: "Bigger text (⌘+)") {
                    workspace.adjustFontSize(sessionID: session.id, by: 1)
                }
            }

            if let root = project?.root {
                Text(NSString(string: root).abbreviatingWithTildeInPath)
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.regularMaterial)
        .animation(Motion.state, value: session.zoomedPaneID)
    }

    private func barButton(_ icon: AppIcon, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            NucleoIconView(icon, size: 12)
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func beginRename(_ session: TerminalSession) {
        draftName = session.name
        renaming = true
        DispatchQueue.main.async { nameFocused = true }
    }

    private func commitRename(_ session: TerminalSession) {
        workspace.renameSession(session.id, to: draftName)
        renaming = false
        focusCurrentPane(session)
    }
}

// MARK: - Toolbar

/// The session's window toolbar. Every item is its own small view, so a change
/// in the workspace redraws the one button it concerns and leaves the rest of
/// the bar alone.
private struct SessionToolbar: ToolbarContent {
    let sessionID: String

    var body: some ToolbarContent {
        ToolbarItemGroup {
            ShortcutsToolbarButton()
            // Splitting and zooming live in each terminal's own header.
            ChatsToolbarButton(sessionID: sessionID)
            SessionMoreMenu(sessionID: sessionID)
            if Workplace.readsProjectFiles {
                EnvironmentToolbarButton(sessionID: sessionID)
            }

            Button {
                StudioWorkspace.shared.toggleQuickTerminal()
            } label: {
                NucleoLabel("Quick Terminal", icon: .terminalSquare)
            }
            .help("Toggle the project's quick terminal (⌘J)")
        }
    }
}

/// Opens the cheat sheet through `ToolbarPopover`, so no state lives in the
/// toolbar item: a `.popover` binding here flashed the whole bar on macOS 27.
private struct ShortcutsToolbarButton: View {
    var body: some View {
        Button {
            ToolbarPopover.toggle(id: "shortcuts") { ShortcutsHelpPopover() }
        } label: {
            NucleoLabel("Shortcuts", icon: .info)
        }
        .help("Keyboard shortcuts")
    }
}

/// The project's past Claude conversations, through `ToolbarPopover` like
/// the cheat sheet: picking one resumes it in the focused terminal.
private struct ChatsToolbarButton: View {
    let sessionID: String

    var body: some View {
        Button {
            ToolbarPopover.toggle(id: "chats") { ChatHistoryPopover(sessionID: sessionID) }
        } label: {
            NucleoLabel("Chats", icon: .chats)
        }
        .help("Past chats of this project: pick one to resume it")
    }
}

private struct SessionMoreMenu: View {
    let sessionID: String

    var body: some View {
        Menu {
            Button("New Agent Terminal") {
                StudioWorkspace.shared.split(sessionID: sessionID, axis: .horizontal, kind: .agent)
            }
            Button("New Shell Terminal") {
                StudioWorkspace.shared.split(sessionID: sessionID, axis: .horizontal, kind: .shell)
            }
            Button("New Terminal on the Left") {
                StudioWorkspace.shared.split(sessionID: sessionID, axis: .horizontal, before: true)
            }
            Divider()
            Button("Rename Session…") {
                let workspace = StudioWorkspace.shared
                // In a project window the tab carries the name.
                if let projectID = workspace.session(sessionID)?.projectID, workspace.isDetached(projectID) {
                    workspace.renameRequest = sessionID
                } else {
                    workspace.sessionBarRenameRequest = sessionID
                }
            }
            Button("Close Session", role: .destructive) {
                let workspace = StudioWorkspace.shared
                guard let projectID = workspace.session(sessionID)?.projectID else { return }
                workspace.removeSession(sessionID)
                workspace.navigate(to: .project(projectID))
            }
        } label: {
            NucleoLabel("More", icon: .dots)
        }
        .help("More session actions")
    }
}

private struct EnvironmentToolbarButton: View {
    let sessionID: String

    var body: some View {
        Button {
            let workspace = StudioWorkspace.shared
            guard let projectID = workspace.session(sessionID)?.projectID else { return }
            workspace.toggleEnvPanel(projectID: projectID)
        } label: {
            NucleoLabel("Environment", icon: .key)
        }
        .help("Edit the project's .env files (⇧⌘E)")
    }
}

// MARK: - Pane

/// One terminal with its header. The header shows the process title (Claude
/// Code names its sessions) and the working directory, and reveals the pane
/// actions on hover so the chrome stays quiet while you work.
private struct PaneView: View {
    let session: TerminalSession
    let pane: TerminalPaneConfig
    @ObservedObject var runtime: TerminalPaneRuntime
    let isFocused: Bool
    let isZoomed: Bool
    let canSplit: Bool
    /// The main window always outlines the terminal you type in. A project
    /// window, whose tab strip already names the session, outlines it only
    /// when there is a choice.
    var alwaysOutlinesFocus = false

    @ObservedObject private var workspace = StudioWorkspace.shared
    @State private var hovering = false
    @State private var confirmingReset = false

    /// Terminals sit edge to edge, square, with no margin around them: focus
    /// is a hairline of accent drawn on the terminal's own edge.
    private var outline: Color {
        guard isFocused else { return .clear }
        if alwaysOutlinesFocus { return Color.accentColor.opacity(0.5) }
        return session.panes.count > 1 && !isZoomed ? Color.accentColor.opacity(0.38) : .clear
    }

    var body: some View {
        VStack(spacing: 0) {
            header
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
        .animation(Motion.state, value: workspace.activity(for: pane.id))
        .onHover { hovering = $0 }
        .contextMenu { paneMenu }
        .confirmationDialog(
            "Start a new chat in this terminal?",
            isPresented: $confirmingReset,
            titleVisibility: .visible
        ) {
            Button("Reset", role: .destructive) {
                workspace.resetPane(sessionID: session.id, paneID: pane.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(pane.agentSessionID == nil
                ? "The shell restarts from the project root."
                : "The current conversation ends and \(workspace.config.defaultAgent.shortName) starts fresh. The old one stays available through the agent's own resume.")
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            NucleoIconView(kindIcon, size: 11)
                .foregroundStyle(isFocused ? Color.accentColor : Color(nsColor: TerminalTheme.foreground).opacity(0.55))

            Text(runtime.title)
                .font(PortlyTypography.bodyMedium)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(isFocused ? 0.95 : 0.7))
                .lineLimit(1)
                .truncationMode(.tail)

            if workspace.activity(for: pane.id) == .working {
                ProgressView()
                    .controlSize(.mini)
                    .colorScheme(.dark)
                    .transition(.opacity)
                    .accessibilityLabel("Working")
            }

            if let directory = runtime.currentDirectory, directory != runtime.projectRoot {
                Text(NSString(string: directory).abbreviatingWithTildeInPath)
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.45))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 220, alignment: .leading)
            }

            Spacer(minLength: 6)

            if linkIsLost {
                Text("offline")
                    .font(PortlyTypography.label)
                    .foregroundStyle(.orange)
            } else if !runtime.isRunning {
                Text(runtime.remote == nil ? "exited" : "ended")
                    .font(PortlyTypography.label)
                    .foregroundStyle(.orange)
            } else if runtime.isSyncing {
                // Keys are on their way over a slow link: said in one word,
                // where the eye already is, and gone when they land.
                Text("syncing…")
                    .font(PortlyTypography.label)
                    .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.5))
                    .transition(.opacity)
                    .help("What you typed is on its way to the host. Nothing is lost; ⌘I writes a prompt on this Mac instead.")
            }

            HStack(spacing: 2) {
                if let composer = runtime.composer {
                    headerButton(.pen, help: "Write a prompt on this Mac and send it whole (⌘I)") {
                        if composer.toggle() { runtime.focus() }
                    }
                }
                headerButton(.splitRight, mirrored: true, help: "Split left") {
                    workspace.split(sessionID: session.id, paneID: pane.id, axis: .horizontal, before: true)
                }
                .disabled(!canSplit)
                headerButton(.splitRight, help: "Split right") {
                    workspace.split(sessionID: session.id, paneID: pane.id, axis: .horizontal)
                }
                .disabled(!canSplit)
                headerButton(.splitDown, help: "Split down") {
                    workspace.split(sessionID: session.id, paneID: pane.id, axis: .vertical)
                }
                .disabled(!canSplit)
                headerButton(.fullscreen, help: isZoomed ? "Unzoom" : "Zoom this terminal") {
                    workspace.toggleZoom(sessionID: session.id, paneID: pane.id)
                }
                .disabled(session.panes.count < 2 && !isZoomed)
                headerButton(.restart, help: "Reset: new chat in this terminal") {
                    confirmingReset = true
                }
                headerButton(.xmark, help: "Close this terminal (⌘W)") {
                    workspace.closePane(sessionID: session.id, paneID: pane.id)
                }
            }
            .opacity(hovering || isFocused ? 1 : 0)
            .animation(Motion.hover, value: hovering)
        }
        .padding(.leading, 11)
        .padding(.trailing, 6)
        .frame(height: 28)
        .background(Color.white.opacity(isFocused ? 0.045 : 0.025))
        .contentShape(Rectangle())
        .onTapGesture { runtime.focus() }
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

    /// `mirrored` flips the glyph: the split-right icon read backwards is
    /// the split to the left.
    private func headerButton(
        _ icon: AppIcon,
        mirrored: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            NucleoIconView(icon, size: 11)
                .scaleEffect(x: mirrored ? -1 : 1, y: 1)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.7))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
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
        Button("Clear") { runtime.clear() }
        Button("Reset (new chat)…") { confirmingReset = true }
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
