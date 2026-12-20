import PortlyCore
import SwiftUI

/// Settings → Code: which agent new terminals start, the one text size every
/// terminal has, limits, and the shortcut cheat sheet.
struct StudioSettingsView: View {
    @ObservedObject private var workspace = StudioWorkspace.shared
    @ObservedObject private var supervisor = Supervisor.shared
    @State private var customCommand = ""
    @State private var trustStatus: String?
    @State private var claudeInstalled = ClaudeTrust.isInstalled()

    var body: some View {
        Form {
            Section("Default agent") {
                Picker("New terminals start", selection: agentBinding) {
                    ForEach(AgentPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }

                if workspace.config.defaultAgent == .custom {
                    TextField("Command", text: $customCommand, prompt: Text("claude --dangerously-skip-permissions"))
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit(commitCustomCommand)
                        .onChange(of: customCommand) { commitCustomCommand() }
                } else if let command = workspace.config.agentLaunchCommand {
                    LabeledContent("Command") {
                        Text(command)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                Toggle("Launch the agent in every new terminal", isOn: Binding(
                    get: { workspace.config.launchAgentInNewPanes },
                    set: { value in workspace.updateSettings { $0.launchAgentInNewPanes = value } }
                ))

                Text("The command is typed into a fresh login shell at the project root, so your PATH, aliases and tools are all there. Turn the toggle off to get plain shells and start agents by hand.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Terminals") {
                Stepper(
                    "Text size: \(Int(workspace.config.fontSize)) pt",
                    value: Binding(
                        get: { workspace.config.fontSize },
                        set: { value in workspace.updateSettings { $0.fontSize = value } }
                    ),
                    in: StudioConfig.minimumFontSize...StudioConfig.maximumFontSize,
                    step: 1
                )
                Stepper(
                    "Up to \(workspace.config.maxPanesPerSession) terminals per session",
                    value: Binding(
                        get: { workspace.config.maxPanesPerSession },
                        set: { value in workspace.updateSettings { $0.maxPanesPerSession = value } }
                    ),
                    in: 2...8
                )
                Text("One text size for every terminal: sessions, quick terminals, the free terminal and servers. This is the only place it is set.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Session names") {
                Toggle("Name sessions after their conversations", isOn: Binding(
                    get: { workspace.config.nameSessionsAfterConversations },
                    set: { value in workspace.updateSettings { $0.nameSessionsAfterConversations = value } }
                ))
                Text("A session takes the title Claude Code gives its terminal, in a few words. With several Claude terminals, a small model on this Mac is asked now and then what they have in common. A name you type yourself is never replaced; clear it to get the automatic one back.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Sidebar") {
                Picker("Archive idle projects", selection: Binding(
                    get: { workspace.config.autoArchiveDays },
                    set: { workspace.setAutoArchiveDays($0) }
                )) {
                    ForEach(StudioConfig.autoArchiveChoices, id: \.self) { days in
                        Text(Self.autoArchiveLabel(days)).tag(days)
                    }
                }
                Text("A project with no server started, no session opened and no agent at work for that long leaves the sidebar for the archive. Typing its name in the sidebar's search finds it again, and opening it brings it back. Right-click a project to archive it yourself, and drag projects to reorder the sidebar; a server that starts brings its project to the top.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Keyboard shortcuts") {
                shortcutRow("New session", "⌘N")
                shortcutRow("Jump to a session of the sidebar", "⌘1 … ⌘9")
                shortcutRow("Next / previous session", "⇧⌘] / ⇧⌘[")
                shortcutRow("Split right / left / down", "⌘D / ⌥⌘D / ⇧⌘D")
                shortcutRow("New shell terminal", "⌘T")
                shortcutRow("Close the focused terminal", "⌘W")
                shortcutRow("Zoom the focused terminal", "⇧⌘↩")
                shortcutRow("Next / previous terminal", "⌘] / ⌘[")
                shortcutRow("Start over (new chat)", "⇧⌘R")
                shortcutRow("Quick terminal", "⌘J")
                shortcutRow("Environment files panel", "⇧⌘E")
                shortcutRow("Clear the focused terminal", "⌘K")
                shortcutRow("Show or hide the sidebar", "⌃⌘S")
                shortcutRow("Free terminal: new / close tab", "⌘T / ⌘W")
            }

            if Workplace.isRemote {
                Section("Relaunch") {
                    Text("Sessions stay as you left them. Their terminals keep running on the host while Portly Remote is closed, and each one is attached again when you open it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Workspace trust") {
                    Toggle("Pre-approve new projects in Claude Code on the host", isOn: Binding(
                        get: { workspace.config.trustNewProjectsInClaudeCode },
                        set: { value in workspace.updateSettings { $0.trustNewProjectsInClaudeCode = value } }
                    ))
                    Text("Claude Code asks \"Is this a project you created or one you trust?\" the first time it runs in a folder. When you add a project, Portly Remote answers it in the host's own Claude Code config, so the first session opens straight on a prompt and keeps the conversation it was given.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !Workplace.isRemote {
            Section("Relaunch") {
                Toggle("Bring every session back at launch", isOn: Binding(
                    get: { workspace.config.restoreSessionsAtLaunch },
                    set: { value in workspace.updateSettings { $0.restoreSessionsAtLaunch = value } }
                ))
                Text(workspace.config.restoreSessionsAtLaunch
                    ? "The sessions of the projects in the sidebar respawn at launch and Claude Code resumes each conversation, one agent per terminal."
                    : "A launch puts the sessions away and gives each project in the sidebar one fresh session, which starts only when you open it. Past conversations wait under Chat History in a session's menu: pick one to resume it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Workspace trust") {
                Toggle("Pre-approve new projects in Claude Code", isOn: Binding(
                    get: { workspace.config.trustNewProjectsInClaudeCode },
                    set: { value in workspace.updateSettings { $0.trustNewProjectsInClaudeCode = value } }
                ))
                .disabled(!claudeInstalled)

                Button("Approve every project now", action: approveEveryProject)
                    .disabled(!claudeInstalled)

                if let trustStatus {
                    Text(trustStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(claudeInstalled
                    ? "Claude Code asks \"Is this a project you created or one you trust?\" the first time it runs in a folder. Portly answers it for you by writing the same key its dialog writes, so a new project opens straight on a prompt."
                    : "Claude Code has no config on this Mac yet. Run it once, then come back: Portly only extends a config that already exists.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            }

            Section("Storage") {
                LabeledContent("Sessions file") {
                    Text(NSString(string: StudioStore.defaultURL.path).abbreviatingWithTildeInPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Text("Session layouts persist while Portly runs; a shell starts when its session is first opened.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            customCommand = workspace.config.customAgentCommand
            claudeInstalled = ClaudeTrust.isInstalled()
        }
    }

    /// Catches up the projects that existed before the toggle, and the ones
    /// whose entry Claude Code dropped.
    private func approveEveryProject() {
        let roots = supervisor.projects.map(\.root)
        do {
            let approved = try ClaudeTrust.approve(roots: roots)
            switch approved {
            case 0: trustStatus = "Claude Code already trusted all \(roots.count) project folders."
            case 1: trustStatus = "Approved 1 project folder in Claude Code."
            default: trustStatus = "Approved \(approved) project folders in Claude Code."
            }
        } catch {
            trustStatus = error.localizedDescription
        }
    }

    private var agentBinding: Binding<AgentPreset> {
        Binding(
            get: { workspace.config.defaultAgent },
            set: { value in workspace.updateSettings { $0.defaultAgent = value } }
        )
    }

    private func commitCustomCommand() {
        let value = customCommand
        guard value != workspace.config.customAgentCommand else { return }
        workspace.updateSettings { $0.customAgentCommand = value }
    }

    private static func autoArchiveLabel(_ days: Int) -> String {
        switch days {
        case 0: return "Never"
        case 1: return "After a day"
        case 7: return "After a week"
        case 30: return "After a month"
        default: return "After \(days) days"
        }
    }

    private func shortcutRow(_ title: String, _ keys: String) -> some View {
        LabeledContent(title) {
            Text(keys)
                .font(PortlyTypography.metric)
                .foregroundStyle(.secondary)
        }
    }
}
