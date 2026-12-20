import AppKit
import PortlyCore
import SwiftUI

@main
struct PortlyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var supervisor = Supervisor.shared
    @AppStorage(PortlyPreferences.showMenuBarItemKey) private var showMenuBarItem = true
    @AppStorage(PortlyPreferences.showInDockKey) private var showInDock = true

    var body: some Scene {
        Window(PortlyVariant.current.appName, id: WindowOpener.mainWindowID) {
            MainView()
                .environmentObject(supervisor)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear { WindowOpener.registerCurrentWindow() }
        }
        // No title bar: the sidebar and the terminal run to the top edge, and
        // the window buttons show when the pointer goes to their corner.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 660)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Coding Session") { StudioWorkspace.shared.perform(.newSession) }
                    .keyboardShortcut("n", modifiers: .command)
                Button("New Shell Terminal") { StudioWorkspace.shared.perform(.newPane(.shell)) }
                    .keyboardShortcut("t", modifiers: .command)
            }
            StudioCommands()
            CommandGroup(replacing: .sidebar) {
                Button("Toggle Sidebar") { SidebarLayout.toggle() }
                    .keyboardShortcut("s", modifiers: [.command, .control])
                Button("Find Project…") { SidebarLayout.findProject() }
                    .keyboardShortcut("f", modifiers: .command)
                Button("Things To-dos") { ThingsCenter.shared.toggleVisible() }
                    .keyboardShortcut("t", modifiers: [.command, .option])
            }
        }

        MenuBarExtra(isInserted: $showMenuBarItem) {
            MenuBarContent()
                .environmentObject(supervisor)
        } label: {
            MenuBarLabel(supervisor: supervisor)
        }
        .menuBarExtraStyle(.window)
        .onChange(of: showMenuBarItem) { previous, visible in
            // Command-dragging the extra out writes this binding directly.
            var next = AppPresentation(showInDock: showInDock, showMenuBar: visible)
            next.setShowMenuBar(visible)
            let before = AppPresentation(showInDock: showInDock, showMenuBar: previous)
            guard next != before else { return }
            showInDock = next.showInDock
            showMenuBarItem = next.showMenuBar
            next.apply(activateIfRegular: before.usesAccessoryPolicy && !next.usesAccessoryPolicy)
        }

        Settings {
            SettingsView()
                .environmentObject(supervisor)
        }
    }
}

/// The menu bar glyph: the Portly mark, its process dot filled when something is
/// running, badged when something needs attention.
private struct MenuBarLabel: View {
    @ObservedObject var supervisor: Supervisor
    @ObservedObject private var keepAwake = KeepAwake.shared
    @AppStorage(PortlyPreferences.showMenuBarNameKey) private var showName = false

    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: PortlyGlyph.menuBarImage(active: supervisor.runningCount > 0))
                .renderingMode(.template)

            if keepAwake.isHolding {
                Image.nucleo(.coffee)
                    .resizable()
                    .frame(width: 12, height: 12)
                    .accessibilityLabel("Keeping the Mac awake")
            }

            if showName {
                Text(PortlyVariant.current.isRemote ? "Portly Remote" : "Portly")
            }

            if supervisor.hasProblem {
                NucleoIconView(.warning, size: 10)
            }
        }
        .accessibilityLabel("Portly")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var control: ControlServer?

    func applicationWillFinishLaunching(_ notification: Notification) {
        LoginEnvironment.resolveIfNeeded()
        let presentation = AppPresentation.applyFromUserDefaults()
        WindowOpener.suppressMainWindowAtLaunch = presentation.usesAccessoryPolicy
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        WindowOpener.hideMainWindowIfNeeded()
        PortlyPaths.ensureDirectories()
        Notifications.requestAuthorization()
        let server = ControlServer(supervisor: Supervisor.shared, port: Supervisor.shared.settings.apiPort)
        server.start()
        control = server
        Supervisor.shared.resumeAfterUpdaterRelaunchIfNeeded()
        // The last run's sessions are put away before any window shows one;
        // the main window asks again in case it appeared first.
        StudioWorkspace.shared.prepareSessionsAtLaunch(projects: Supervisor.shared.projects)
        // AI usage: the sidebar section, the menu bar rows and, in the
        // local app, the notch on the screen edge read from the same store.
        // The remote variant leaves the notch to the local app, so the two
        // never draw the same readings twice on one screen.
        UsageCenter.shared.start(showingNotch: !PortlyVariant.current.isRemote)
        if PortlyVariant.current.isRemote {
            RemoteShowCenter.clearOldShownFiles()
            RemoteHost.shared.agentsAreWorking = { StudioWorkspace.shared.workingPaneCount() > 0 }
            RemoteHost.shared.start()
        }
        // Talvo, when a device token was saved on this Mac.
        TalvoCenter.shared.start()
        // The Things panel: to-dos, and the agents' work hanging under them.
        ThingsCenter.shared.start()
        // Private fork: no launch telemetry is sent anywhere.
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The app is the supervisor: quitting takes every server down with it.
        RemoteHost.shared.stop()
        UsageCenter.shared.stop()
        ThingsCenter.shared.stop()
        KeepAwake.shared.shutdown()
        StudioWorkspace.shared.terminateEverything()
        TemporaryJobCenter.shared.terminateAll()
        Supervisor.shared.terminateEverythingSynchronously()
        control?.stop()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

/// Bridges "open the window" requests coming from the menu bar and the control API.
///
/// The opener closure is captured from the menu bar scene, which is always alive,
/// so the window can be recreated even after it was closed.
enum WindowOpener {
    static let mainWindowID = "portly.main"
    static var opener: (() -> Void)?
    /// Accessory launches still instantiate the SwiftUI `Window` scene. Hide it
    /// once so menu-bar-only mode does not flash the main window, then allow
    /// later `Open Portly` requests to show it.
    static var suppressMainWindowAtLaunch = false

    static func registerCurrentWindow() {
        hideMainWindowIfNeeded()
    }

    static func hideMainWindowIfNeeded() {
        guard suppressMainWindowAtLaunch else { return }
        hideMainWindow()
    }

    static func openMainWindow() {
        DispatchQueue.main.async {
            suppressMainWindowAtLaunch = false
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains(mainWindowID) == true }) {
                window.makeKeyAndOrderFront(nil)
                return
            }
            opener?()
        }
    }

    private static func hideMainWindow() {
        guard let window = NSApp.windows.first(where: {
            $0.identifier?.rawValue.contains(mainWindowID) == true
        }) else {
            return
        }
        window.orderOut(nil)
    }
}
