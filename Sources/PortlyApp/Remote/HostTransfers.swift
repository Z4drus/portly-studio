import AppKit
import Combine
import Foundation
import PortlyCore

/// Something travelling between this Mac and the host: files dropped on a
/// project on their way there, or what an agent asked to show on its way here.
struct HostTransfer: Identifiable, Equatable {
    enum Direction: Equatable {
        case toHost
        case fromHost
    }

    enum State: Equatable {
        /// Being measured: its size is not known yet.
        case preparing
        case running
        case done
        case failed(String)
        case cancelled

        var isFinished: Bool {
            switch self {
            case .preparing, .running: return false
            case .done, .failed, .cancelled: return true
            }
        }
    }

    let id: String
    var direction: Direction
    /// The project it belongs to: the one files were dropped on, or the one
    /// whose agent asked to show something. Nil for what no project asked
    /// for, a free terminal's business.
    var projectID: String?
    /// What travels: a file's name, or how many items.
    var title: String
    /// Where it goes.
    var destination: String
    var total: Int64 = 0
    var moved: Int64 = 0
    var state: State = .preparing
    var startedAt = Date()

    /// From 0 to 1; nil while the size is unknown.
    var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, Double(moved) / Double(total))
    }
}

/// Which transfers and shown things a list is about: one project's, or what
/// belongs to none (the free terminal). Each project sees its own, so the
/// picture asked for three days ago somewhere else is not in the way here.
enum TransferScope: Hashable {
    case project(String)
    /// Whatever no project of this app asked for.
    case unfiled

    /// The key a scope's history is kept under.
    var key: String {
        switch self {
        case .project(let id): return id
        case .unfiled: return "_unfiled"
        }
    }

    func contains(projectID: String?) -> Bool {
        switch self {
        case .project(let id): return projectID == id
        case .unfiled: return projectID == nil
        }
    }

    /// The project a folder of the host belongs to: the one whose root it
    /// is, or is inside of. The deepest root wins when projects nest.
    static func projectID(forPath path: String, projects: [Project]) -> String? {
        projects
            .filter { project in
                let root = project.root.hasSuffix("/") && project.root.count > 1 ? String(project.root.dropLast()) : project.root
                return !root.isEmpty && (path == root || path.hasPrefix(root + "/"))
            }
            .max { $0.root.count < $1.root.count }?
            .id
    }
}

/// Every transfer under way. Main thread only.
///
/// A transfer never holds the window: files dropped on a project start
/// travelling and the terminal stays yours, so the prompt that speaks of them
/// can be written while they go.
final class HostTransfers: ObservableObject {
    static let shared = HostTransfers()

    @Published private(set) var items: [HostTransfer] = []
    /// A drop that finished, by project, until its window has said so.
    @Published private(set) var finishedDrops: [String: DropOutcome] = [:]

    private var cancellations: [String: () -> Void] = [:]
    private var lastPublished: [String: Date] = [:]

    func items(in scope: TransferScope) -> [HostTransfer] {
        items.filter { scope.contains(projectID: $0.projectID) }
    }

    func active(in scope: TransferScope) -> [HostTransfer] {
        items(in: scope).filter { !$0.state.isFinished }
    }

    /// The progress of everything under way in a scope as one number; nil
    /// when nothing is, or nothing has a known size yet.
    func overallFraction(in scope: TransferScope) -> Double? {
        let running = active(in: scope).filter { $0.total > 0 }
        guard !running.isEmpty else { return nil }
        let total = running.reduce(Int64(0)) { $0 + $1.total }
        let moved = running.reduce(Int64(0)) { $0 + min($1.moved, $1.total) }
        return total > 0 ? Double(moved) / Double(total) : nil
    }

    // MARK: Bookkeeping

    @discardableResult
    func begin(
        direction: HostTransfer.Direction,
        projectID: String?,
        title: String,
        destination: String,
        cancel: (() -> Void)? = nil
    ) -> String {
        let id = UUID().uuidString
        items.insert(
            HostTransfer(id: id, direction: direction, projectID: projectID, title: title, destination: destination),
            at: 0
        )
        if let cancel { cancellations[id] = cancel }
        // The list is a glance at what happened lately, not a history.
        let finished = items.filter(\.state.isFinished)
        if finished.count > 40 {
            let dropped = Set(finished.suffix(finished.count - 40).map(\.id))
            items.removeAll { dropped.contains($0.id) }
        }
        return id
    }

    func setCancellation(_ id: String, _ cancel: @escaping () -> Void) {
        guard index(of: id) != nil else { return }
        cancellations[id] = cancel
    }

    func setTotal(_ id: String, _ total: Int64) {
        guard let index = index(of: id) else { return }
        items[index].total = total
        if items[index].state == .preparing { items[index].state = .running }
    }

    /// Progress arrives at every chunk: the toolbar hears of it a few times a
    /// second.
    func setMoved(_ id: String, _ moved: Int64) {
        guard let index = index(of: id), !items[index].state.isFinished else { return }
        let now = Date()
        if let last = lastPublished[id], now.timeIntervalSince(last) < 0.2, moved < items[index].total { return }
        lastPublished[id] = now
        items[index].moved = moved
        if items[index].state == .preparing { items[index].state = .running }
    }

    func finish(_ id: String, _ state: HostTransfer.State) {
        guard let index = index(of: id), !items[index].state.isFinished else { return }
        if state == .done, items[index].total > 0 { items[index].moved = items[index].total }
        items[index].state = state
        cancellations[id] = nil
        lastPublished[id] = nil
    }

    func cancel(_ id: String) {
        guard let index = index(of: id), !items[index].state.isFinished else { return }
        cancellations[id]?()
        finish(id, .cancelled)
    }

    func clearFinished(in scope: TransferScope) {
        items.removeAll { $0.state.isFinished && scope.contains(projectID: $0.projectID) }
    }

    private func index(of id: String) -> Int? {
        items.firstIndex { $0.id == id }
    }

    // MARK: Files dropped on a project

    /// Send dropped files and folders to the project's root on the host.
    /// Returns at once: the outcome is published when the last one is there.
    func send(urls: [URL], to project: Project, on host: RemoteHost = .shared) {
        guard !urls.isEmpty else { return }
        let title = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        let flag = CancelFlag()
        let id = begin(direction: .toHost, projectID: project.id, title: title, destination: project.name) { flag.cancel() }
        let alias = host.alias
        let root = project.root
        let projectID = project.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let sizes = urls.map { HostCopy.size(of: $0, isCancelled: { flag.isCancelled }) }
            let total = sizes.reduce(0, +)
            DispatchQueue.main.async { self?.setTotal(id, max(total, 1)) }
            var outcome = DropOutcome(copied: [], skipped: [], failed: [])
            var sent: Int64 = 0
            var failure: String?
            for (url, size) in zip(urls, sizes) where !flag.isCancelled {
                let before = sent
                let result = HostCopy.send(url, toRoot: root, alias: alias, flag: flag) { moved in
                    // An archive is a little more than its files: never past
                    // this item's share of the whole.
                    let now = before + min(moved, size)
                    DispatchQueue.main.async { self?.setMoved(id, now) }
                }
                sent = before + size
                switch result {
                case .success(let names):
                    outcome.copied += names
                case .failure(let problem):
                    outcome.failed.append(url.lastPathComponent)
                    failure = problem.message
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if flag.isCancelled {
                    self.finish(id, .cancelled)
                } else if outcome.copied.isEmpty, let failure {
                    self.finish(id, .failed(failure))
                } else {
                    self.finish(id, .done)
                }
                if !flag.isCancelled || !outcome.copied.isEmpty {
                    self.finishedDrops[projectID] = outcome
                }
            }
        }
    }

    /// The project's window has shown the outcome of its last drop.
    func acknowledgeDrop(projectID: String) {
        finishedDrops.removeValue(forKey: projectID)
    }
}

/// Set from the main thread to stop a transfer that runs on another.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancel: (() -> Void)?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let handler = onCancel
        lock.unlock()
        handler?()
    }

    /// What stops the work in hand right now (ending a process, mostly).
    func whenCancelled(_ handler: (() -> Void)?) {
        lock.lock()
        onCancel = handler
        let already = cancelled
        lock.unlock()
        if already { handler?() }
    }
}

/// Waits for a process to end from any thread, with a look at its progress
/// a few times a second.
///
/// `Process.waitUntilExit()` only returns on the thread that started the
/// process: called from another, it waits for ever. The end is heard through
/// the termination handler instead, which no thread owns.
final class ProcessExit: @unchecked Sendable {
    private let ended = DispatchSemaphore(value: 0)

    /// To be made before the process is started.
    init(_ process: Process) {
        process.terminationHandler = { [ended] _ in ended.signal() }
    }

    /// Returns once the process has ended and its errors have been read to
    /// the end; `glance` is called meanwhile. What it wrote to `errors`
    /// comes back.
    func wait(readingErrorsFrom errors: Pipe, glance: () -> Void) -> Data {
        var complaints = Data()
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            complaints = errors.fileHandleForReading.readDataToEndOfFile()
            read.signal()
        }
        while ended.wait(timeout: .now() + 0.25) == .timedOut { glance() }
        glance()
        read.wait()
        return complaints
    }
}

/// Moves files between this Mac and the host over the shared `ssh`
/// connection, counting the bytes as they go. Off the main thread only.
enum HostCopy {
    /// Runs on the host with a `tar` archive on its standard input and the
    /// project's root as its argument. Unpacked aside first, then moved into
    /// place in one step: an agent listing the project never finds half a
    /// folder. A name already taken gets a number, as on this Mac. Prints the
    /// names given, one per line.
    static let receiveScript = #"""
    ROOT=$1
    [ -d "$ROOT" ] || { echo "Not a folder on the host: $ROOT" >&2; exit 2; }
    ASIDE=$(mktemp -d "${TMPDIR:-/tmp}/portly-upload.XXXXXX") || exit 1
    trap 'rm -rf "$ASIDE"' EXIT
    tar -xf - -C "$ASIDE" || exit 1
    for entry in "$ASIDE"/* "$ASIDE"/.[!.]*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      base=${entry##*/}; name=$base; n=2
      while [ -e "$ROOT/$name" ] || [ -L "$ROOT/$name" ]; do
        case "$base" in
          [!.]*.*) name="${base%.*}-$n.${base##*.}" ;;
          *) name="$base-$n" ;;
        esac
        n=$((n + 1))
      done
      mv "$entry" "$ROOT/$name" || exit 1
      printf '%s\n' "$name"
    done
    """#

    /// What an item weighs on disk, folders walked through.
    static func size(of url: URL, isCancelled: () -> Bool = { false }) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        guard values?.isDirectory == true else { return Int64(values?.fileSize ?? 0) }
        var total: Int64 = 0
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let file = walker?.nextObject() as? URL {
            if isCancelled() { break }
            let entry = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if entry?.isRegularFile == true { total += Int64(entry?.fileSize ?? 0) }
        }
        return total
    }

    /// How much of a file being received is there right now. Asked of the
    /// file system each time: a `URL` keeps the size it was first told, on a
    /// thread with no run loop to forget it, and the progress would stop at
    /// the first reading.
    private static func sizeOnDisk(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func sshArguments(alias: String, command: String) -> [String] {
        RemoteSSH.helperOptions() + [alias, command]
    }

    private static func lastLine(_ data: Data, fallback: String) -> String {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.last { !$0.isEmpty } ?? fallback
    }

    /// Sends one file or folder to `root` on the host. `progress` gets the
    /// bytes handed to `ssh` so far. The names it was given there come back.
    static func send(
        _ url: URL,
        toRoot root: String,
        alias: String,
        flag: CancelFlag,
        progress: @escaping (Int64) -> Void
    ) -> Result<[String], RemoteFailure> {
        guard RemoteHostSettings.isValidAlias(alias) else {
            return .failure(RemoteFailure(message: "No host is configured.", hostUnreachable: true))
        }
        let pack = Process()
        pack.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        pack.arguments = ["-cf", "-", "-C", url.deletingLastPathComponent().path, "--", url.lastPathComponent]
        // No `._name` companions: the host may not be a Mac, and a project
        // has no use for Finder's notes about a file.
        var environment = ProcessInfo.processInfo.environment
        environment["COPYFILE_DISABLE"] = "1"
        pack.environment = environment
        let archive = Pipe()
        pack.standardOutput = archive
        pack.standardError = FileHandle.nullDevice

        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: RemoteSSH.executable)
        ssh.arguments = sshArguments(
            alias: alias,
            command: RemoteSSH.command(interpreter: "/bin/sh -c " + RemoteSSH.quoted(receiveScript) + " portly", arguments: [root])
        )
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        ssh.standardInput = input
        ssh.standardOutput = output
        ssh.standardError = errors
        do {
            try ssh.run()
            try pack.run()
        } catch {
            if ssh.isRunning { ssh.terminate() }
            return .failure(RemoteFailure(message: error.localizedDescription, hostUnreachable: false))
        }
        flag.whenCancelled {
            pack.terminate()
            ssh.terminate()
        }
        defer { flag.whenCancelled(nil) }

        var names = Data()
        var complaints = Data()
        let readers = DispatchGroup()
        let queue = DispatchQueue(label: "dev.portly.remote.copy", attributes: .concurrent)
        readers.enter()
        queue.async {
            names = output.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }
        readers.enter()
        queue.async {
            complaints = errors.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }

        // The archive goes through this process so its bytes can be counted.
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let reader = archive.fileHandleForReading
        var moved: Int64 = 0
        var broken = false
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            do {
                try writer.write(contentsOf: chunk)
            } catch {
                broken = true
                break
            }
            moved += Int64(chunk.count)
            progress(moved)
        }
        try? writer.close()
        if broken { pack.terminate() }
        pack.waitUntilExit()
        ssh.waitUntilExit()
        readers.wait()

        if flag.isCancelled {
            return .failure(RemoteFailure(message: "Cancelled.", hostUnreachable: false))
        }
        guard pack.terminationStatus == 0, ssh.terminationStatus == 0 else {
            let reason = lastLine(complaints, fallback: pack.terminationStatus == 0
                ? "ssh exited with status \(ssh.terminationStatus)"
                : "This item could not be read.")
            return .failure(RemoteFailure(message: reason, hostUnreachable: ssh.terminationStatus == 255))
        }
        let given = String(decoding: names, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        return .success(given)
    }

    /// Fetches a file of the host into `destination`, which must not exist.
    static func fetchFile(
        path: String,
        to destination: URL,
        alias: String,
        flag: CancelFlag,
        progress: @escaping (Int64) -> Void
    ) -> Result<Void, RemoteFailure> {
        guard RemoteHostSettings.isValidAlias(alias) else {
            return .failure(RemoteFailure(message: "No host is configured.", hostUnreachable: true))
        }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let file = try? FileHandle(forWritingTo: destination) else {
            return .failure(RemoteFailure(message: "\(destination.lastPathComponent) could not be written on this Mac.", hostUnreachable: false))
        }
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: RemoteSSH.executable)
        ssh.arguments = sshArguments(alias: alias, command: RemoteSSH.command(interpreter: "cat --", arguments: [path]))
        ssh.standardInput = FileHandle.nullDevice
        // Straight into the file: nothing of a large one is held in memory.
        ssh.standardOutput = file
        let errors = Pipe()
        ssh.standardError = errors
        let exit = ProcessExit(ssh)
        do {
            try ssh.run()
        } catch {
            try? file.close()
            try? FileManager.default.removeItem(at: destination)
            return .failure(RemoteFailure(message: error.localizedDescription, hostUnreachable: false))
        }
        flag.whenCancelled { ssh.terminate() }
        defer { flag.whenCancelled(nil) }

        let complaints = exit.wait(readingErrorsFrom: errors) {
            progress(Self.sizeOnDisk(destination))
        }
        try? file.close()
        guard !flag.isCancelled, ssh.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: destination)
            let reason = flag.isCancelled ? "Cancelled." : lastLine(complaints, fallback: "ssh exited with status \(ssh.terminationStatus)")
            return .failure(RemoteFailure(message: reason, hostUnreachable: ssh.terminationStatus == 255))
        }
        return .success(())
    }

    /// Fetches a folder of the host as `destination`, which must not exist:
    /// packed there, brought here as one archive, unpacked aside and moved
    /// into place whole.
    static func fetchFolder(
        path: String,
        to destination: URL,
        alias: String,
        flag: CancelFlag,
        progress: @escaping (Int64) -> Void
    ) -> Result<Void, RemoteFailure> {
        let fm = FileManager.default
        let aside = fm.temporaryDirectory.appendingPathComponent("portly-fetch-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: aside) }
        do {
            try fm.createDirectory(at: aside, withIntermediateDirectories: true)
        } catch {
            return .failure(RemoteFailure(message: error.localizedDescription, hostUnreachable: false))
        }
        let folder = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        let archive = aside.appendingPathComponent("archive.tar")
        guard fm.createFile(atPath: archive.path, contents: nil), let file = try? FileHandle(forWritingTo: archive) else {
            return .failure(RemoteFailure(message: "No room to receive \(folder) on this Mac.", hostUnreachable: false))
        }
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: RemoteSSH.executable)
        ssh.arguments = sshArguments(
            alias: alias,
            command: RemoteSSH.command(interpreter: "tar -cf - -C", arguments: [parent.isEmpty ? "/" : parent, "--", folder])
        )
        ssh.standardInput = FileHandle.nullDevice
        ssh.standardOutput = file
        let errors = Pipe()
        ssh.standardError = errors
        let exit = ProcessExit(ssh)
        do {
            try ssh.run()
        } catch {
            try? file.close()
            return .failure(RemoteFailure(message: error.localizedDescription, hostUnreachable: false))
        }
        flag.whenCancelled { ssh.terminate() }
        defer { flag.whenCancelled(nil) }

        let complaints = exit.wait(readingErrorsFrom: errors) {
            progress(Self.sizeOnDisk(archive))
        }
        try? file.close()
        guard !flag.isCancelled, ssh.terminationStatus == 0 else {
            let reason = flag.isCancelled ? "Cancelled." : lastLine(complaints, fallback: "ssh exited with status \(ssh.terminationStatus)")
            return .failure(RemoteFailure(message: reason, hostUnreachable: ssh.terminationStatus == 255))
        }

        // The archive comes from the host: `tar` refuses, unless told
        // otherwise, any entry that would land outside the folder it
        // unpacks in, and it unpacks in one made for this.
        let unpacked = aside.appendingPathComponent("unpacked", isDirectory: true)
        try? fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        unpack.arguments = ["-xf", archive.path, "-C", unpacked.path]
        unpack.standardOutput = FileHandle.nullDevice
        unpack.standardError = FileHandle.nullDevice
        do {
            try unpack.run()
            unpack.waitUntilExit()
        } catch {
            return .failure(RemoteFailure(message: error.localizedDescription, hostUnreachable: false))
        }
        let arrived = unpacked.appendingPathComponent(folder, isDirectory: true)
        guard unpack.terminationStatus == 0, fm.fileExists(atPath: arrived.path) else {
            return .failure(RemoteFailure(message: "\(folder) arrived but could not be unpacked.", hostUnreachable: false))
        }
        do {
            try fm.moveItem(at: arrived, to: destination)
        } catch {
            return .failure(RemoteFailure(message: error.localizedDescription, hostUnreachable: false))
        }
        return .success(())
    }
}
