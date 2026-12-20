import AppKit
import PortlyCore
import SwiftUI

/// What the local app does on this Mac and the remote variant leaves out,
/// because the projects are not here: one place to ask, so a view never
/// offers something that would act on the wrong machine.
enum Workplace {
    static var isRemote: Bool { PortlyVariant.current.isRemote }
    /// Dev servers supervised by the app, their ports, logs and memory.
    static var supervisesServers: Bool { !isRemote }
    /// Anything that reads the project's folder from this Mac's disk: Git,
    /// `.env` files, the Finder.
    static var readsProjectFiles: Bool { !isRemote }
    /// Readings of this Mac itself: resources, listening ports, keeping it
    /// awake while agents work. AI usage is not one of them: it belongs to
    /// an account, the same on this Mac and on the host.
    static var watchesThisMac: Bool { !isRemote }
}

/// The accent of the remote variant: the violet of its icon, used sparingly
/// to say "this is happening on the host".
enum RemoteTint {
    static let color = Color(.sRGB, red: 0.455, green: 0.545, blue: 1.0, opacity: 1)
}

// MARK: - Host status, in the sidebar

/// The host at the foot of the sidebar: a dot that says whether it answers,
/// and its name. A click opens a small card with how the link is doing,
/// rather than the settings: most of the time the question is only "is it
/// there?".
struct RemoteHostButton: View {
    @ObservedObject private var host = RemoteHost.shared
    @State private var showsStatus = false

    var body: some View {
        SidebarFootButton(isOn: showsStatus, help: "\(host.isConfigured ? host.alias : "No host yet"): \(host.statusLabel)") {
            showsStatus.toggle()
        } label: {
            HStack(spacing: 5) {
                RemoteHostDot(size: 6)
                Text(host.isConfigured ? host.alias : "No host")
                    .font(PortlyTypography.sidebarLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .popover(isPresented: $showsStatus, arrowEdge: .top) {
            RemoteHostStatusCard { showsStatus = false }
        }
        .animation(Motion.state, value: host.reachability)
        .animation(Motion.state, value: host.linkIsSlow)
        .accessibilityLabel("Host \(host.isConfigured ? host.alias : "not set"), \(host.statusLabel)")
    }
}

/// Green when the host answers, yellow when it answers late, orange when it
/// does not, a ring when none is set.
struct RemoteHostDot: View {
    var size: CGFloat = 8

    @ObservedObject private var host = RemoteHost.shared

    var body: some View {
        switch host.reachability {
        case .checking:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(size / 10)
                .frame(width: size, height: size)
        case .online:
            Circle().fill(host.linkIsSlow ? Color.yellow : Color.green).frame(width: size, height: size)
        case .offline:
            Circle().fill(Color.orange).frame(width: size, height: size)
        case .notConfigured:
            Circle().strokeBorder(Color.secondary, lineWidth: 1.5).frame(width: size, height: size)
        }
    }
}

/// How the link to the host is doing, in a few lines: whether it answers,
/// how well, what runs there. The settings are one click further.
private struct RemoteHostStatusCard: View {
    let onDismiss: () -> Void

    @ObservedObject private var host = RemoteHost.shared
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                RemoteHostDot()
                Text(host.isConfigured ? host.alias : "No host yet")
                    .font(PortlyTypography.bodyMedium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(headline)
                    .font(PortlyTypography.label)
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .frame(height: 18)
                    .background(tint.opacity(0.14), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(facts, id: \.self) { fact in
                    Text(fact)
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }

            HStack(spacing: 8) {
                Button("Check Now") { host.refresh() }
                    .disabled(!host.isConfigured)
                Spacer(minLength: 8)
                Button("Host Settings…") {
                    onDismiss()
                    RemoteSettingsRoute.shared.requested = true
                    openSettings()
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 280)
        .accessibilityElement(children: .contain)
    }

    private var headline: String {
        switch host.reachability {
        case .notConfigured: return "NOT SET"
        case .checking: return "CONNECTING"
        case .online: return host.linkIsSlow ? "SLOW LINK" : "CONNECTED"
        case .offline: return "UNREACHABLE"
        }
    }

    private var tint: Color {
        switch host.reachability {
        case .notConfigured, .checking: return .secondary
        case .online: return host.linkIsSlow ? .yellow : .green
        case .offline: return .orange
        }
    }

    private var facts: [String] {
        switch host.reachability {
        case .notConfigured:
            return ["Choose the machine your projects live on: every terminal of this app runs there."]
        case .checking:
            return ["Asking the host…"]
        case .online:
            var lines: [String] = []
            let running = host.sessions.count
            lines.append(running == 0
                ? "No terminal is running there right now."
                : (running == 1 ? "1 terminal is running there." : "\(running) terminals are running there."))
            if host.linkIsSlow {
                lines.append("The host answers late. Terminals keep working; ⌘I writes a prompt on this Mac and sends it whole.")
            }
            if !host.hasTmux {
                lines.append("tmux is missing on the host: terminals end with their connection.")
            }
            return lines
        case .offline(let reason):
            return [reason, "Portly keeps trying every few seconds. Terminals there keep running meanwhile."]
        }
    }
}

/// Lets the sidebar ask the settings window to open on the host tab.
final class RemoteSettingsRoute: ObservableObject {
    static let shared = RemoteSettingsRoute()
    @Published var requested = false
}

// MARK: - Choosing a folder on the host

/// The remote variant's folder chooser: the Finder cannot browse the host, so
/// this lists its folders over the same connection the terminals use.
struct RemoteFolderPicker: View {
    /// Where to open. Empty: the host's projects folder, or its home.
    var startingAt: String = ""
    let onChoose: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var host = RemoteHost.shared
    @State private var listing: RemoteDirectoryListing?
    @State private var selected: String?
    @State private var loading = false
    @State private var failure: RemoteFailure?
    @State private var request = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 560, height: 460)
        .task { await load(startingAt.isEmpty ? host.projectsRoot : startingAt) }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                if let parent = listing?.parent { Task { await load(parent) } }
            } label: {
                NucleoIconView(.arrowUp, size: 12)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(listing?.parent == nil || loading)
            .help("Go to the enclosing folder (⌘↑)")
            .keyboardShortcut(.upArrow, modifiers: .command)
            .accessibilityLabel("Enclosing folder")

            Button {
                Task { await load("") }
            } label: {
                NucleoIconView(.house, size: 12)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(loading)
            .help("Go to the home folder of the host")
            .accessibilityLabel("Home folder")

            VStack(alignment: .leading, spacing: 1) {
                Text("On \(host.alias)")
                    .font(PortlyTypography.label)
                    .foregroundStyle(RemoteTint.color)
                    .textCase(.uppercase)
                    .kerning(0.4)
                Text(listing?.path ?? " ")
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if loading {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let failure, listing == nil || !loading {
            VStack(spacing: 8) {
                NucleoIconView(failure.hostUnreachable ? .networkOff : .warning, size: 24)
                    .foregroundStyle(.tertiary)
                Text(failure.hostUnreachable ? "The host is unreachable" : "This folder could not be listed")
                    .font(PortlyTypography.bodyMedium)
                Text(failure.message)
                    .font(PortlyTypography.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Button("Try Again") { Task { await load(listing?.path ?? startingAt) } }
                    .controlSize(.small)
            }
            .padding(24)
        } else if let listing {
            if listing.folders.isEmpty {
                VStack(spacing: 6) {
                    NucleoIconView(.folderOpen, size: 22)
                        .foregroundStyle(.tertiary)
                    Text("No folders in here")
                        .font(PortlyTypography.bodyMedium)
                    Text("This folder itself can still be chosen.")
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                List(listing.folders, selection: $selected) { folder in
                    RemoteFolderRow(folder: folder)
                        .tag(folder.name)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { Task { await load(child(folder.name)) } }
                        .onTapGesture { selected = folder.name }
                }
                .listStyle(.inset)
            }
        } else {
            ProgressView()
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if let listing {
                Text("\(listing.folders.count) folder\(listing.folders.count == 1 ? "" : "s")")
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if let selected {
                // Return chooses, as the blue button says; going inside is a
                // double-click, this button, or ⌘↓ as in the Finder.
                Button("Open") { Task { await load(child(selected)) } }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                    .help("Look inside this folder (⌘↓)")
            }
            Button(chooseTitle) {
                guard let path = chosenPath else { return }
                onChoose(path)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(chosenPath == nil || loading)
        }
        .padding(14)
    }

    private var chosenPath: String? {
        guard let listing else { return nil }
        return selected.map(child) ?? listing.path
    }

    private var chooseTitle: String {
        guard let path = chosenPath else { return "Choose" }
        return "Choose “\((path as NSString).lastPathComponent)”"
    }

    private func child(_ name: String) -> String {
        guard let base = listing?.path else { return name }
        return base == "/" ? "/" + name : base + "/" + name
    }

    private func load(_ path: String) async {
        request += 1
        let mine = request
        loading = true
        failure = nil
        let result = await RemoteFiles.list(path)
        // A slower answer to an earlier click must not undo a later one.
        guard mine == request else { return }
        loading = false
        switch result {
        case .success(let fresh):
            listing = fresh
            selected = nil
        case .failure(let problem):
            failure = problem
        }
    }
}

private struct RemoteFolderRow: View {
    let folder: RemoteFolder

    var body: some View {
        HStack(spacing: 8) {
            NucleoIconView(.folder, size: 14)
                .foregroundStyle(.secondary)
            Text(folder.name)
                .font(PortlyTypography.body)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if folder.isRepository {
                NucleoIconView(.gitBranch, size: 11)
                    .foregroundStyle(.tertiary)
                    .help("A Git repository")
                    .accessibilityLabel("Git repository")
            }
        }
        .frame(height: 24)
    }
}

// MARK: - Host settings

/// The "Host" tab of the settings window, in the remote variant only.
struct RemoteHostSettingsView: View {
    @ObservedObject private var host = RemoteHost.shared
    @State private var alias = ""
    @State private var projectsRoot = ""
    @State private var choosingRoot = false

    private var draft: RemoteHostSettings {
        RemoteHostSettings(
            sshAlias: alias.trimmingCharacters(in: .whitespaces),
            projectsRoot: projectsRoot.trimmingCharacters(in: .whitespaces),
            showsFromHost: host.settings.showsFromHost
        )
    }

    /// Applied at once, like any switch: the host gets the command, or
    /// loses it.
    private var showsFromHost: Binding<Bool> {
        Binding(
            get: { host.settings.showsFromHost },
            set: { allowed in
                var next = host.settings
                next.showsFromHost = allowed
                host.update(next)
                if !allowed { Task { await RemoteShowCenter.shared.uninstall() } }
            }
        )
    }

    private var aliasIsValid: Bool {
        draft.sshAlias.isEmpty || RemoteHostSettings.isValidAlias(draft.sshAlias)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("SSH host") {
                    TextField("", text: $alias, prompt: Text("my-server"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .autocorrectionDisabled()
                        .onSubmit(save)
                        .frame(maxWidth: 260)
                        .accessibilityLabel("SSH host")
                }
                LabeledContent("Projects folder") {
                    HStack(spacing: 8) {
                        TextField("", text: $projectsRoot, prompt: Text("The host's home folder"))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .autocorrectionDisabled()
                            .onSubmit(save)
                            .frame(maxWidth: 260)
                            .accessibilityLabel("Projects folder on the host")
                        Button("Choose…") { choosingRoot = true }
                            .disabled(!host.reachability.isOnline)
                    }
                }
                if !aliasIsValid {
                    Text("A host name here is what you would type after `ssh`: letters, digits, dots, dashes, and an optional `user@`.")
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Save", action: save)
                        .disabled(draft == host.settings || !aliasIsValid)
                        .keyboardShortcut(.defaultAction)
                }
            } header: {
                Text("Host")
            } footer: {
                Text("Portly Remote runs every terminal on this machine, over SSH. Use a `Host` from your `~/.ssh/config`, or `user@host`; signing in is whatever `ssh` already does for it. The projects folder is where “Add Project” starts looking.")
                    .font(PortlyTypography.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Connection") {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        statusDot
                        Text(statusText)
                            .foregroundStyle(.secondary)
                    }
                }
                if case .offline(let reason) = host.reachability {
                    Text(reason)
                        .font(PortlyTypography.metadata)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if host.reachability.isOnline, !host.hasTmux {
                    NucleoLabel("tmux is missing on the host: terminals will end with their connection.", icon: .warning, size: 12)
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Check Now") { host.refresh() }
                        .disabled(!host.isConfigured)
                }
            }

            Section {
                Toggle("Let agents on the host show things on this Mac", isOn: showsFromHost)
                    .disabled(!host.isConfigured)
            } header: {
                Text("From the host to this Mac")
            } footer: {
                Text("An agent there has no screen you look at. With this on, Portly Remote puts a `portly-show` command on the host (and tells Claude Code about it with a skill): the agent can then open a picture, a PDF, a folder or a page of a local server here, or leave files in your Downloads. This Mac fetches what is named; nothing on the host connects to it. Pictures, PDFs, films and text open; anything that could run is only delivered and pointed at in the Finder. Each time is said at the foot of the window.")
                    .font(PortlyTypography.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Storage") {
                LabeledContent("Settings file") {
                    Text(NSString(string: RemoteHostSettings.defaultURL.path).abbreviatingWithTildeInPath)
                        .font(PortlyTypography.metadata)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Text("Kept on this Mac only. It names the host; it holds no key and no password.")
                    .font(PortlyTypography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            alias = host.settings.sshAlias
            projectsRoot = host.settings.projectsRoot
        }
        .sheet(isPresented: $choosingRoot) {
            RemoteFolderPicker(startingAt: projectsRoot) { projectsRoot = $0; save() }
        }
    }

    private func save() {
        guard aliasIsValid else { return }
        host.update(draft)
    }

    private var statusText: String {
        switch host.reachability {
        case .notConfigured: return "No host set"
        case .checking: return "Connecting…"
        case .online: return host.homeDirectory.map { "Connected · home is \($0)" } ?? "Connected"
        case .offline: return "Unreachable, retrying every few seconds"
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        switch host.reachability {
        case .online: Circle().fill(Color.green).frame(width: 8, height: 8)
        case .offline: Circle().fill(Color.orange).frame(width: 8, height: 8)
        case .checking: ProgressView().controlSize(.mini)
        case .notConfigured: Circle().strokeBorder(Color.secondary, lineWidth: 1.5).frame(width: 8, height: 8)
        }
    }
}

// MARK: - First run

/// The banner over the detail area until a host is named.
struct RemoteSetupCard: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 12) {
            NucleoIconView(.server, size: 22)
                .foregroundStyle(RemoteTint.color)
            VStack(alignment: .leading, spacing: 2) {
                Text("Tell Portly Remote which machine to work on")
                    .font(PortlyTypography.bodyMedium)
                Text("Its terminals, agents and projects all live there. This Mac only shows them.")
                    .font(PortlyTypography.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Set Up Host…") {
                RemoteSettingsRoute.shared.requested = true
                openSettings()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(RemoteTint.color.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Host setup")
    }
}
