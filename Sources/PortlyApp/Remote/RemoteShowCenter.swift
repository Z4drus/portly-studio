import AppKit
import Combine
import Foundation
import PortlyCore

/// Something the host had this Mac show, said once at the foot of the window.
struct HostNotice: Identifiable, Equatable {
    let id: String
    var headline: String
    var detail: String
    /// What to point at in the Finder, when there is something.
    var files: [URL]
    var isProblem: Bool
}

/// Acts on what the host asks to show: fetches it, opens it or leaves it in
/// Downloads, and tells the host's command what happened.
///
/// The fetching itself runs off the main thread; everything else is here.
@MainActor
final class RemoteShowCenter: ObservableObject {
    static let shared = RemoteShowCenter()

    @Published private(set) var notice: HostNotice?
    /// What agents on the host showed lately, here or on a phone, as the
    /// host last listed it for each scope (a project, or none); missing
    /// until it was asked once.
    @Published private(set) var histories: [String: ShowHistory.Listing] = [:]
    @Published private(set) var loadingHistories: Set<String> = []
    /// Why the host could not list a scope, the last time it was asked.
    @Published private(set) var historyFailures: [String: RemoteFailure] = [:]

    /// Requests already taken in this run: the host lists one until its
    /// answer is written, which a slow link may delay past the next look.
    private var taken: Set<String> = []
    private var noticeWork: DispatchWorkItem?
    private let host: RemoteHost
    private let transfers: HostTransfers

    init(host: RemoteHost = .shared, transfers: HostTransfers = .shared) {
        self.host = host
        self.transfers = transfers
    }

    // MARK: Where things land on this Mac

    /// Opened files are kept here, out of the way, for as long as a viewer
    /// may still have them open.
    nonisolated static var shownFolder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent(PortlyVariant.current.bundleIdentifier, isDirectory: true)
            .appendingPathComponent("shown", isDirectory: true)
    }

    nonisolated static var downloadsFolder: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// How long an opened file is kept.
    nonisolated static let shownLifetime: TimeInterval = 7 * 24 * 3600

    /// Forget what was opened more than a week ago. Called at launch.
    nonisolated static func clearOldShownFiles(in folder: URL = shownFolder, now: Date = Date()) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            if now.timeIntervalSince(modified) > shownLifetime { try? fm.removeItem(at: entry) }
        }
    }

    /// `shot.png`, then `shot-2.png`… in `folder`.
    nonisolated static func freeURL(named name: String, in folder: URL) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)")
            counter += 1
        }
        return candidate
    }

    /// Marks a file as come from elsewhere, as a browser does for a
    /// download: should it ever be a program, macOS checks it before it runs.
    nonisolated static func quarantine(_ url: URL) {
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
            kLSQuarantineAgentNameKey as String: PortlyVariant.current.appName,
        ]
        var target = url
        try? target.setResourceValues(values)
    }

    // MARK: Requests

    /// The host's poll listed these as waiting. Each is taken once.
    func received(_ requests: [ShowRequest], hostNow: TimeInterval) {
        for request in requests where !taken.contains(request.id) {
            taken.insert(request.id)
            guard host.settings.showsFromHost else {
                answer(request.id, status: "failed", message: "The user's Mac does not let this host show things there (Portly Remote, Settings, Host).")
                continue
            }
            if let problem = request.problem(hostNow: hostNow) {
                // An id that cannot be trusted is not handed to a shell.
                if ShowRequest.isSafeIdentifier(request.id) { answer(request.id, status: "failed", message: problem) }
                continue
            }
            Task { [weak self] in await self?.perform(request) }
        }
        // Ids of requests long answered are not kept for ever.
        if taken.count > 500 { taken = Set(requests.map(\.id)) }
    }

    private func answer(_ id: String, status: String, message: String) {
        Task { [host] in
            _ = await host.run(script: RemoteShowScripts.answer, arguments: [id, status], input: Data(message.utf8), timeout: 15)
        }
    }

    /// This Mac's name, for the line the agent reads: it tells the user
    /// where to look.
    private static let deviceName = Host.current().localizedName ?? "the user's Mac"
    private var deviceName: String { Self.deviceName }

    /// `answersHost` is false for a request made on this Mac out of the
    /// journal: no command on the host waits to hear what became of it.
    private func perform(_ request: ShowRequest, answersHost: Bool = true) async {
        let action = ShowRequest.Action(rawValue: request.action) ?? .open
        if answersHost {
            _ = await host.run(
                script: RemoteShowScripts.answer,
                arguments: [request.id, "claimed"],
                input: Data("Taken by Portly Remote on \(deviceName); still on its way.".utf8),
                timeout: 15
            )
        }

        var shown: [String] = []
        var problems: [String] = []
        var landed: [URL] = []
        for item in request.items {
            switch item.kind {
            case "url":
                guard let url = item.url.flatMap(ShowPolicy.webURL) else { continue }
                if await open(page: url) {
                    shown.append(url.absoluteString)
                } else {
                    problems.append("\(url.absoluteString) could not be opened")
                }
            default:
                guard let path = item.path, let name = item.name else { continue }
                switch await fetch(
                    path: path, name: name, isFolder: item.kind == "folder", size: item.size ?? 0,
                    action: action, requestID: request.id, projectID: projectID(of: request)
                ) {
                case .success(let local):
                    landed.append(local)
                    shown.append(describe(local, isFolder: item.kind == "folder", action: action))
                case .failure(let failure):
                    problems.append("\(name): \(failure.message)")
                }
            }
        }

        if !landed.isEmpty { present(landed, action: action) }
        if answersHost {
            let place = action == .download ? "In the Downloads of \(deviceName)" : "Shown on \(deviceName)"
            let status = shown.isEmpty ? "failed" : "done"
            var message = shown.isEmpty ? "" : "\(place): \(shown.joined(separator: ", "))."
            if !problems.isEmpty { message += (message.isEmpty ? "" : " ") + "Not shown: \(problems.joined(separator: "; "))." }
            _ = await host.run(script: RemoteShowScripts.answer, arguments: [request.id, status], input: Data(message.utf8), timeout: 15)
        }
        say(shown: shown, problems: problems, landed: landed, action: action)
    }

    // MARK: What was shown before

    /// The project a request speaks for: the one whose folder the agent
    /// worked in, else the one whose terminal it ran in.
    private func projectID(of request: ShowRequest) -> String? {
        let projects = Supervisor.shared.projects
        if let cwd = request.cwd, let found = TransferScope.projectID(forPath: cwd, projects: projects) {
            return found
        }
        return StudioWorkspace.shared.projectID(ofHostSession: request.session)
    }

    /// Asks the host for its journal again, for one project or for what
    /// belongs to none. The list on screen stays until the answer is in.
    func loadHistory(scope: TransferScope) async {
        let key = scope.key
        guard host.isConfigured, !loadingHistories.contains(key) else { return }
        loadingHistories.insert(key)
        defer { loadingHistories.remove(key) }
        switch await ShowHistory.list(scope: scope, projects: Supervisor.shared.projects, on: host) {
        case .success(let listing):
            histories[key] = listing
            historyFailures[key] = nil
        case .failure(let failure):
            historyFailures[key] = failure
        }
    }

    /// Opens here what an entry of the journal names, whichever device it
    /// was first shown on. It is the user asking, on this Mac, so the switch
    /// that lets the host show things by itself is not consulted; what the
    /// entry says is still the host's word, and is checked as any request is.
    func showAgain(_ entry: ShownEntry, hostNow: TimeInterval) {
        let request = entry.request(
            id: "again-" + UUID().uuidString.prefix(8).lowercased(),
            hostNow: hostNow
        )
        if let problem = request.problem(hostNow: request.createdAt) {
            say(shown: [], problems: [problem], landed: [], action: .open)
            return
        }
        Task { await perform(request, answersHost: false) }
    }

    /// What the answer says of one item, so the agent knows what the user
    /// actually has in front of them.
    private func describe(_ local: URL, isFolder: Bool, action: ShowRequest.Action) -> String {
        let name = local.lastPathComponent
        if action == .download { return name }
        if isFolder { return "\(name) (in the Finder)" }
        return ShowPolicy.opensDirectly(local) ? name : "\(name) (delivered and pointed at in the Finder, not opened: it could run)"
    }

    // MARK: Pages

    /// Opens a page in the user's browser. An address of the host itself is
    /// first made to answer on this Mac under the same name.
    private func open(page url: URL) async -> Bool {
        if let port = ShowPolicy.hostLocalPort(of: url) {
            guard await host.forward(port: port) else { return false }
        }
        return NSWorkspace.shared.open(url)
    }

    // MARK: Files

    private func fetch(
        path: String,
        name: String,
        isFolder: Bool,
        size: Int64,
        action: ShowRequest.Action,
        requestID: String,
        projectID: String?
    ) async -> Result<URL, RemoteFailure> {
        let fm = FileManager.default
        let folder = action == .download
            ? Self.downloadsFolder
            : Self.shownFolder.appendingPathComponent(requestID, isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(RemoteFailure(message: error.localizedDescription, hostUnreachable: false))
        }
        let destination = Self.freeURL(named: name, in: folder)
        let flag = CancelFlag()
        let id = transfers.begin(
            direction: .fromHost,
            projectID: projectID,
            title: name,
            destination: action == .download ? "Downloads" : "This Mac"
        ) { flag.cancel() }
        transfers.setTotal(id, max(size, 1))
        let alias = host.alias
        let result: Result<Void, RemoteFailure> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let progress: (Int64) -> Void = { moved in
                    Task { @MainActor [weak self] in self?.transfers.setMoved(id, moved) }
                }
                let outcome = isFolder
                    ? HostCopy.fetchFolder(path: path, to: destination, alias: alias, flag: flag, progress: progress)
                    : HostCopy.fetchFile(path: path, to: destination, alias: alias, flag: flag, progress: progress)
                continuation.resume(returning: outcome)
            }
        }
        switch result {
        case .success:
            Self.quarantine(destination)
            transfers.finish(id, .done)
            return .success(destination)
        case .failure(let failure):
            transfers.finish(id, flag.isCancelled ? .cancelled : .failed(failure.message))
            return .failure(failure)
        }
    }

    /// Put what arrived in front of the user: documents open, everything
    /// else is pointed at in the Finder.
    private func present(_ landed: [URL], action: ShowRequest.Action) {
        if action == .download {
            NSWorkspace.shared.activateFileViewerSelecting(landed)
            return
        }
        var pointedAt: [URL] = []
        for url in landed {
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
            if isFolder.boolValue {
                NSWorkspace.shared.open(url)
            } else if ShowPolicy.opensDirectly(url) {
                NSWorkspace.shared.open(url)
            } else {
                pointedAt.append(url)
            }
        }
        if !pointedAt.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(pointedAt) }
    }

    // MARK: Saying so

    private func say(shown: [String], problems: [String], landed: [URL], action: ShowRequest.Action) {
        let alias = host.alias
        let headline: String
        if shown.isEmpty {
            headline = "\(alias) could not show what it meant to"
        } else if action == .download {
            headline = shown.count == 1 ? "\(alias) put 1 item in Downloads" : "\(alias) put \(shown.count) items in Downloads"
        } else {
            headline = shown.count == 1 ? "\(alias) opened 1 item here" : "\(alias) opened \(shown.count) items here"
        }
        var parts = shown
        if !problems.isEmpty { parts.append("not shown: " + problems.joined(separator: "; ")) }
        notice = HostNotice(
            id: UUID().uuidString,
            headline: headline,
            detail: parts.joined(separator: " · "),
            files: landed,
            isProblem: shown.isEmpty
        )
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.dismissNotice() }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    func dismissNotice() {
        noticeWork?.cancel()
        noticeWork = nil
        notice = nil
    }

    // MARK: The command on the host

    /// Puts the command, and the skill that tells Claude Code about it, on
    /// the host. Safe to repeat: a file that is already right is left alone.
    @discardableResult
    func install() async -> Bool {
        let command = await host.run(
            script: RemoteShowScripts.install,
            arguments: ["command"],
            input: Data((RemoteShowScripts.command + "\n").utf8)
        )
        let skill = await host.run(
            script: RemoteShowScripts.install,
            arguments: ["skill"],
            input: Data((RemoteShowScripts.skill + "\n").utf8)
        )
        return command.succeeded && skill.succeeded
    }

    func uninstall() async {
        _ = await host.run(script: RemoteShowScripts.uninstall)
    }
}
