import AppKit
import PortlyCore
import SwiftUI
import UniformTypeIdentifiers

/// The free terminal: a thin strip of tabs along the top, iTerm-style, each a
/// login shell that belongs to no project and starts in your home folder.
/// The place for whatever is not a project's business: a quick look at a
/// folder, a `brew upgrade`, a Claude Code chat about nothing in particular.
///
/// Like a session it has no header and no toolbar: the strip holds the tabs,
/// and at its right end the same three round buttons a session has.
struct TerminalWorkspaceView: View {
    @ObservedObject private var workspace = StudioWorkspace.shared
    @State private var draggingTabID: String?

    var body: some View {
        VStack(spacing: 0) {
            TerminalTabStrip(dragging: $draggingTabID)
            if let tab = workspace.activeTerminalTab {
                // One surface for every tab: switching swaps the shell's view
                // inside it, so nothing is torn down, resized or redrawn.
                TerminalTabContent(tab: tab, runtime: workspace.terminalTabRuntime(for: tab))
            } else {
                emptyState
            }
        }
        .background(Color(nsColor: TerminalTheme.background))
        .onAppear {
            workspace.terminalWorkspaceVisible = true
            if workspace.terminalTabs.isEmpty {
                workspace.createTerminalTab()
            }
            workspace.warmTerminalTabs()
            focusActiveTab()
        }
        .onDisappear {
            workspace.terminalWorkspaceVisible = false
        }
        .onChange(of: workspace.config.activeTerminalTabID) { focusActiveTab() }
    }

    private func focusActiveTab() {
        guard let tab = workspace.activeTerminalTab else { return }
        DispatchQueue.main.async {
            workspace.existingTerminalTabRuntime(tab.id)?.focus()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            NucleoIconView(.terminalSquare, size: 28)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.35))
            Text("No terminal open")
                .font(PortlyTypography.bodyMedium)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.85))
            Text("A tab is a login shell starting in your home folder.")
                .font(PortlyTypography.metadata)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.5))
            Button("New Tab") { workspace.createTerminalTab() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What the third round button lists over the free terminal.
@MainActor
enum TerminalWorkspaceMenu {
    static func items() -> [ControlsMenuItem] {
        let workspace = StudioWorkspace.shared
        var items: [ControlsMenuItem] = [
            .action("New Tab", shortcut: .command("t")) { workspace.createTerminalTab() },
            .action("Clear Terminal", shortcut: .command("k")) { workspace.perform(.clearTerminal) },
        ]
        if Workplace.isRemote {
            items.append(.action("Write Prompt on This Mac", shortcut: .command("i")) { workspace.perform(.draftPrompt) })
        }
        items.append(.separator)
        if Workplace.isRemote {
            items.append(SessionMenu.transfers(scope: .unfiled))
        }
        items.append(SessionMenu.things())
        if Workplace.watchesThisMac {
            items.append(KeepAwakeMenu.item())
        }
        items.append(.separator)
        items.append(contentsOf: SessionMenu.common())
        return items
    }
}

// MARK: - Tab strip

/// The tabs, equal in width and shrinking together as more open, shoulder
/// to shoulder with the `+` at the end; past a dozen the strip scrolls
/// rather than crush them. The active tab is cut from the terminal's own
/// black and runs straight into it, with no gap below. The round buttons sit
/// at the right end of the strip, clear of the tabs.
private struct TerminalTabStrip: View {
    @Binding var dragging: String?

    @ObservedObject private var workspace = StudioWorkspace.shared

    private static let height: CGFloat = 30
    private static let edgePadding: CGFloat = 6
    private static let minimumWidth: CGFloat = 96
    private static let maximumWidth: CGFloat = 196
    private static let newTabWidth: CGFloat = 28

    var body: some View {
        HStack(spacing: 0) {
            tabs
            HStack(spacing: 5) {
                if Workplace.isRemote {
                    TransfersIndicator(scope: .unfiled)
                }
                TerminalControls(
                    closeHelp: "Close this tab (⌘W)",
                    restartHelp: "New shell in this tab",
                    onClose: { workspace.perform(.closePane) },
                    onRestart: { workspace.perform(.resetPane) },
                    menu: { TerminalWorkspaceMenu.items() }
                )
            }
            .padding(.leading, 6)
            .padding(.trailing, 9)
        }
        .frame(height: Self.height)
        .background {
            ZStack {
                SidebarTheme.ground
                // With no title bar, the strip's bare stretch moves the window.
                WindowDragArea()
            }
        }
        .environment(\.colorScheme, .dark)
        .contextMenu {
            Button("New Tab") { workspace.createTerminalTab() }
        }
    }

    private var tabs: some View {
        GeometryReader { proxy in
            let tabs = workspace.terminalTabs
            let activeID = workspace.activeTerminalTab?.id
            let available = proxy.size.width - Self.newTabWidth - Self.edgePadding * 2
            let fitted = tabs.isEmpty ? Self.maximumWidth : available / CGFloat(tabs.count)
            let width = min(max(fitted, Self.minimumWidth), Self.maximumWidth)
            ScrollViewReader { scroller in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                            let next = index + 1 < tabs.count ? tabs[index + 1].id : nil
                            TerminalTabButton(
                                tab: tab,
                                index: index,
                                count: tabs.count,
                                isActive: activeID == tab.id,
                                // A hairline parts two resting tabs; the active one is its own edge.
                                showsSeparator: next != nil && next != activeID && activeID != tab.id,
                                width: width,
                                height: Self.height
                            )
                            .id(tab.id)
                            .onDrag {
                                dragging = tab.id
                                return TabReorderDropDelegate.itemProvider(for: tab.id)
                            }
                            .onDrop(
                                of: [TabReorderDropDelegate.dragType],
                                delegate: TabReorderDropDelegate(targetID: tab.id, dragging: $dragging) { moved, target in
                                    workspace.moveTerminalTab(moved, onto: target)
                                }
                            )
                        }
                        newTabButton
                    }
                    .padding(.horizontal, Self.edgePadding)
                    .frame(minWidth: proxy.size.width, alignment: .leading)
                    .animation(Motion.tabs, value: tabs.map(\.id))
                }
                .onChange(of: workspace.config.activeTerminalTabID) {
                    guard let id = workspace.config.activeTerminalTabID else { return }
                    withAnimation(Motion.tabs) { scroller.scrollTo(id) }
                }
            }
        }
        .frame(height: Self.height)
    }

    private var newTabButton: some View {
        Button {
            workspace.createTerminalTab()
        } label: {
            NucleoIconView(.plus, size: 9.5)
                .foregroundStyle(SidebarTheme.ink.opacity(0.6))
                .frame(width: Self.newTabWidth, height: Self.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("New tab (⌘T)")
        .accessibilityLabel("New tab")
    }
}

/// One tab, on one line: the folder it is in, and a dot or a spinner for
/// what the shell is up to, which gives way to the cross under the pointer.
/// A click switches on the spot; a double-click renames.
private struct TerminalTabButton: View {
    let tab: TerminalTab
    let index: Int
    let count: Int
    let isActive: Bool
    let showsSeparator: Bool
    let width: CGFloat
    let height: CGFloat

    @ObservedObject private var workspace = StudioWorkspace.shared
    @ObservedObject private var runtime: TerminalPaneRuntime
    @State private var hovering = false
    @State private var hoveringClose = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var nameFocused: Bool

    /// Rounded at the top only: the bottom edge meets the terminal.
    private static let shape = UnevenRoundedRectangle(
        topLeadingRadius: 6, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 6,
        style: .continuous
    )

    init(tab: TerminalTab, index: Int, count: Int, isActive: Bool, showsSeparator: Bool, width: CGFloat, height: CGFloat) {
        self.tab = tab
        self.index = index
        self.count = count
        self.isActive = isActive
        self.showsSeparator = showsSeparator
        self.width = width
        self.height = height
        _runtime = ObservedObject(wrappedValue: StudioWorkspace.shared.terminalTabRuntime(for: tab))
    }

    private var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    private var directory: String { runtime.currentDirectory ?? tab.lastDirectory ?? runtime.projectRoot }

    /// The folder's name, "Home" for the home folder itself.
    private var automaticTitle: String {
        directory == home ? "Home" : (directory as NSString).lastPathComponent
    }

    private var title: String { tab.name ?? automaticTitle }

    /// A remote tab whose link dropped has not exited: it runs on, on its host.
    private var hasExited: Bool {
        if case .lost = runtime.remoteLink { return false }
        return runtime.hasStarted && !runtime.isRunning
    }

    /// What the shell says it is doing when it says something, else where it is.
    private var subtitle: String {
        if hasExited { return "exited" }
        let path = NSString(string: directory).abbreviatingWithTildeInPath
        let reported = runtime.title
        if reported != "Terminal", !reported.isEmpty, reported != path, reported != directory {
            return reported
        }
        return path
    }

    private var activity: PaneActivity { workspace.activity(for: tab.id) }

    private var ink: Color {
        SidebarTheme.ink.opacity(isActive ? 1 : 0.66)
    }

    private var dimInk: Color {
        SidebarTheme.ink.opacity(isActive ? 0.55 : 0.4)
    }

    var body: some View {
        HStack(spacing: 6) {
            if editing {
                TextField("Tab name", text: $draft)
                    .textFieldStyle(.plain)
                    .font(PortlyTypography.sidebarRowActive)
                    .foregroundStyle(ink)
                    .focused($nameFocused)
                    .onSubmit(commitRename)
                    .onExitCommand { editing = false }
                    .onChange(of: nameFocused) { if !nameFocused, editing { commitRename() } }
            } else {
                Text(title)
                    .font(isActive ? PortlyTypography.sidebarRowActive : PortlyTypography.sidebarRow)
                    .foregroundStyle(hasExited ? Color.orange : ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 2)
            trailingSlot
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(width: width, height: height)
        .background {
            Self.shape.fill(
                isActive ? Color(nsColor: TerminalTheme.background) : Color.white.opacity(hovering ? 0.05 : 0)
            )
        }
        .overlay(alignment: .trailing) {
            if showsSeparator {
                Rectangle()
                    .fill(Color.white.opacity(0.1))
                    .frame(width: 1, height: 12)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: handleClick)
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .animation(Motion.state, value: activity)
        .contextMenu { menu }
        .help(subtitle)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) tab")
        .accessibilityValue(subtitle)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityAction(named: "Close tab") { workspace.closeTerminalTab(tab.id) }
        .accessibilityAction(named: "Rename tab") { beginRename() }
    }

    /// The first click switches at once. A double-click gesture on top of
    /// it would make SwiftUI hold every single click back until the
    /// double-click window had passed, so the second click is read off the
    /// event instead.
    private func handleClick() {
        guard !editing else { return }
        workspace.selectTerminalTab(tab.id)
        if NSApp.currentEvent?.clickCount == 2 {
            beginRename()
        }
    }

    /// One fixed square at the right end: what the shell is up to at rest,
    /// the cross under the pointer. Nothing shifts as one gives way.
    private var trailingSlot: some View {
        ZStack {
            statusIndicator
                .opacity(hovering ? 0 : 1)
            closeButton
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
        }
        .frame(width: 18, height: 18)
    }

    private var closeButton: some View {
        Button {
            workspace.closeTerminalTab(tab.id)
        } label: {
            NucleoIconView(.xmark, size: 7.5)
                .foregroundStyle(hoveringClose ? ink : dimInk)
                .frame(width: 18, height: 18)
                .background {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white.opacity(hoveringClose ? 0.14 : 0))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveringClose = $0 }
        .animation(Motion.hover, value: hoveringClose)
        .help("Close tab (⌘W)")
        .accessibilityLabel("Close \(title)")
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch activity {
        case .working:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(width: 10, height: 10)
                .transition(.opacity)
                .accessibilityLabel("Working")
        case .finished:
            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
                .shadow(color: Color.accentColor.opacity(0.5), radius: 3)
                .transition(.opacity.combined(with: .scale(scale: 0.4)))
                .accessibilityLabel("Finished, not seen yet")
        case .idle:
            if hasExited {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        Button("Rename…", action: beginRename)
        if tab.name != nil {
            Button("Use the Folder Name") { workspace.renameTerminalTab(tab.id, to: nil) }
        }
        Divider()
        Button("New Tab") { workspace.createTerminalTab() }
        Button("New Tab Here") { workspace.createTerminalTab(directory: directory) }
        Divider()
        Button("Move Left") { workspace.moveTerminalTab(tab.id, by: -1) }
            .disabled(index == 0)
        Button("Move Right") { workspace.moveTerminalTab(tab.id, by: 1) }
            .disabled(index == count - 1)
        Divider()
        if hasExited {
            Button("New Shell") { runtime.restart() }
        }
        if Workplace.readsProjectFiles {
            Button("Reveal Folder in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory)
            }
        }
        Divider()
        Button("Close Tab") { workspace.closeTerminalTab(tab.id) }
        Button("Close Other Tabs") { workspace.closeOtherTerminalTabs(tab.id) }
            .disabled(count < 2)
    }

    private func beginRename() {
        draft = tab.name ?? automaticTitle
        editing = true
        DispatchQueue.main.async { nameFocused = true }
    }

    private func commitRename() {
        guard editing else { return }
        editing = false
        workspace.renameTerminalTab(tab.id, to: draft == automaticTitle ? nil : draft)
        workspace.selectTerminalTab(tab.id)
    }
}

/// Lets a dragged tab take the place of the one it passes over, the way the
/// sidebar's projects do. The type is Portly's own, so text or files dragged
/// in from elsewhere never move a tab.
private struct TabReorderDropDelegate: DropDelegate {
    static let dragType = UTType(exportedAs: "dev.portly.terminal-tab")

    let targetID: String
    @Binding var dragging: String?
    let onMove: (_ dragged: String, _ target: String) -> Void

    static func itemProvider(for tabID: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: dragType.identifier, visibility: .ownProcess) { completion in
            completion(Data(tabID.utf8), nil)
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

// MARK: - Tab content

/// The active tab's shell, full bleed under the strip the way iTerm shows
/// it, with the "shell exited" card when it is gone. The surface itself
/// never changes identity: a tab switch only swaps the view it holds.
private struct TerminalTabContent: View {
    let tab: TerminalTab
    let runtime: TerminalPaneRuntime

    var body: some View {
        ZStack {
            StudioTerminalHost(runtime: runtime)
            ShellExitedCard(tab: tab, runtime: runtime)
                .id(tab.id)
        }
        .overlay(alignment: .bottom) { RemotePaneFooter(runtime: runtime) }
        // Kept to its own frame: a background that reached for the window's
        // top edge, as they do by default, would paint over the tab strip.
        .background(Color(nsColor: TerminalTheme.background), ignoresSafeAreaEdges: [])
    }
}

/// Fades in when this tab's shell exits; swapping to another tab shows or
/// hides it outright, since the card belongs to the tab, not the surface.
private struct ShellExitedCard: View {
    let tab: TerminalTab
    @ObservedObject var runtime: TerminalPaneRuntime

    @ObservedObject private var workspace = StudioWorkspace.shared

    var body: some View {
        ZStack {
            // A remote tab whose link dropped has not exited; the line
            // under the terminal says what is going on.
            if !runtime.isRunning, !linkIsLost {
                card.transition(.opacity)
            }
        }
        .animation(Motion.paneSwap, value: runtime.isRunning)
        .animation(Motion.paneSwap, value: runtime.remoteLink)
    }

    private var linkIsLost: Bool {
        if case .lost = runtime.remoteLink { return true }
        return false
    }

    private var card: some View {
        VStack(spacing: 10) {
            NucleoIconView(.power, size: 26)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.5))
            Text(runtime.exitCode.map { "Shell exited with code \($0)" } ?? "Shell exited")
                .font(PortlyTypography.body)
                .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(0.75))
            HStack(spacing: 8) {
                Button("New Shell") { runtime.restart() }
                    .buttonStyle(.borderedProminent)
                Button("Close Tab") { workspace.closeTerminalTab(tab.id) }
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
}
