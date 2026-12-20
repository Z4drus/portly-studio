import SwiftUI

/// The Terminal menu: every session shortcut, routed to the session on screen.
struct StudioCommands: Commands {
    var body: some Commands {
        CommandMenu("Terminal") {
            Button("Split Right") { StudioWorkspace.shared.perform(.splitRight) }
                .keyboardShortcut("d", modifiers: .command)
            Button("Split Left") { StudioWorkspace.shared.perform(.splitLeft) }
                .keyboardShortcut("d", modifiers: [.command, .option])
            Button("Split Down") { StudioWorkspace.shared.perform(.splitDown) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button("New Agent Terminal") { StudioWorkspace.shared.perform(.newPane(.agent)) }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Close Terminal") { StudioWorkspace.shared.perform(.closePane) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Divider()
            Button("Zoom Terminal") { StudioWorkspace.shared.perform(.toggleZoom) }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            Button("Next Terminal") { StudioWorkspace.shared.perform(.focusNext) }
                .keyboardShortcut("]", modifiers: .command)
            Button("Previous Terminal") { StudioWorkspace.shared.perform(.focusPrevious) }
                .keyboardShortcut("[", modifiers: .command)
            Divider()
            // ⌘1…⌘9 jump straight to a session; these two walk the sidebar.
            Button("Next Session") { StudioWorkspace.shared.perform(.nextSession) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Session") { StudioWorkspace.shared.perform(.previousSession) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            Button("Start Over (New Chat)") { StudioWorkspace.shared.perform(.resetPane) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Clear Terminal") { StudioWorkspace.shared.perform(.clearTerminal) }
                .keyboardShortcut("k", modifiers: .command)
            Button("Quick Terminal") { StudioWorkspace.shared.perform(.toggleQuickTerminal) }
                .keyboardShortcut("j", modifiers: .command)
            Button("Environment Files…") { StudioWorkspace.shared.perform(.editEnvironment) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            if Workplace.isRemote {
                Divider()
                Button("Write Prompt on This Mac") { StudioWorkspace.shared.perform(.draftPrompt) }
                    .keyboardShortcut("i", modifiers: .command)
            }
        }
    }
}
