import AppKit
import XCTest
@testable import PortlyApp
@testable import PortlyCore

/// What the host asks this Mac to show, and what travels between the two.
///
/// The scripts that run on the host are run here, with `sh` and `python3` as
/// a host has them, in folders of the test's own: what they write is what the
/// app reads.
final class RemoteShowTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("portly-show-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Running a host script here

    private struct Ran {
        var status: Int32
        var output: String
        var errors: String
    }

    private func run(
        _ executable: String,
        _ arguments: [String],
        input: Data = Data(),
        environment: [String: String] = [:],
        directory: URL? = nil
    ) throws -> Ran {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var merged = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin", "HOME": folder.path]
        for (key, value) in environment { merged[key] = value }
        process.environment = merged
        if let directory { process.currentDirectoryURL = directory }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        stdin.fileHandleForWriting.write(input)
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errors = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Ran(status: process.terminationStatus, output: String(decoding: output, as: UTF8.self), errors: String(decoding: errors, as: UTF8.self))
    }

    private func shell(_ script: String, _ arguments: [String] = [], input: Data = Data(), environment: [String: String] = [:]) throws -> Ran {
        try run("/bin/sh", ["-c", script, "portly"] + arguments, input: input, environment: environment)
    }

    /// The command, installed as the app installs it, in this test's home.
    private func installedCommand() throws -> String {
        let installed = try shell(RemoteShowScripts.install, ["command"], input: Data((RemoteShowScripts.command + "\n").utf8))
        XCTAssertEqual(installed.status, 0, installed.errors)
        return folder.appendingPathComponent(".local/bin/portly-show").path
    }

    private func write(_ text: String, to name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: The command on the host

    func testTheCommandIsInstalledOnceAndRunsAsItIs() throws {
        let path = try installedCommand()
        let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.int16Value, 0o755)
        let modified = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date

        // Installing again leaves a file that is already right alone.
        _ = try installedCommand()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date, modified)

        let help = try run(path, ["--help"])
        XCTAssertEqual(help.status, 0, help.errors)
        XCTAssertTrue(help.output.contains("portly-show open"))
    }

    func testTheSkillGoesOnlyWhereClaudeCodeIsSetUp() throws {
        let skill = folder.appendingPathComponent(".claude/skills/portly-show/SKILL.md")
        _ = try shell(RemoteShowScripts.install, ["skill"], input: Data(RemoteShowScripts.skill.utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: skill.path))

        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let installed = try shell(RemoteShowScripts.install, ["skill"], input: Data(RemoteShowScripts.skill.utf8))
        XCTAssertEqual(installed.status, 0, installed.errors)
        let text = try String(contentsOf: skill, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("---\nname: portly-show\ndescription: "))

        _ = try installedCommand()
        _ = try shell(RemoteShowScripts.uninstall)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skill.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".local/bin/portly-show").path))
    }

    func testASessionNobodyWatchesHasNoOneToShowTo() throws {
        let path = try installedCommand()
        let ran = try run(path, ["--wait", "0", "open", "3000"])
        XCTAssertEqual(ran.status, 3)
        XCTAssertTrue(ran.errors.contains("nobody is watching"))
    }

    func testWhatTheAgentAsksIsWhatThisMacReads() throws {
        let path = try installedCommand()
        let picture = try write("png", to: "project/shot final.png")
        _ = try write("a", to: "project/exports/a.txt")
        _ = try write("bb", to: "project/exports/deep/b.txt")
        let cache = folder.appendingPathComponent("cache")
        let environment = ["PORTLY_REMOTE": "1", "XDG_CACHE_HOME": cache.path]

        let asked = try run(
            path, ["--wait", "0", "open", "shot final.png", "exports", "3020", "localhost:5173/tarifs", "https://example.com/a?b=1"],
            environment: environment, directory: picture.deletingLastPathComponent()
        )
        XCTAssertEqual(asked.status, 0, asked.errors)
        XCTAssertTrue(asked.output.contains("No answer yet"))

        // The host's poll lists it; the app decodes it.
        let listed = try shell(RemoteShowScripts.pendingLines, environment: environment)
        let answer = RemoteHost.parsePoll("now\t100\n" + listed.output)
        let request = try XCTUnwrap(answer.showRequests.first)
        XCTAssertEqual(answer.showRequests.count, 1)
        XCTAssertEqual(request.action, "open")
        XCTAssertEqual(request.items.map(\.kind), ["file", "folder", "url", "url", "url"])
        XCTAssertEqual(request.items[0].name, "shot final.png")
        XCTAssertEqual(request.items[0].size, 3)
        // An absolute path with every link resolved, as the host sees it.
        let resolved = try XCTUnwrap(request.items[0].path)
        XCTAssertTrue(resolved.hasPrefix("/") && resolved.hasSuffix("/project/shot final.png"), resolved)
        XCTAssertEqual(request.items[1].size, 3)
        XCTAssertEqual(request.items[2].url, "http://localhost:3020")
        XCTAssertEqual(request.items[3].url, "http://localhost:5173/tarifs")
        XCTAssertEqual(request.items[4].url, "https://example.com/a?b=1")
        XCTAssertNil(request.problem(hostNow: request.createdAt + 5))

        // Answering takes it off the pile, and the command reads the answer.
        let answered = try shell(
            RemoteShowScripts.answer, [request.id, "done"],
            input: Data("Shown on the user's Mac: \"shot final.png\", it's there.".utf8), environment: environment
        )
        XCTAssertEqual(answered.status, 0, answered.errors)
        XCTAssertEqual(try shell(RemoteShowScripts.pendingLines, environment: environment).output, "")
        let result = cache.appendingPathComponent("portly/show/results/\(request.id).json")
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: result)) as? [String: String]
        XCTAssertEqual(written, ["status": "done", "message": "Shown on the user's Mac: \"shot final.png\", it's there."])
    }

    func testTheCommandSaysWhatTheAppAnswered() throws {
        let path = try installedCommand()
        let cache = folder.appendingPathComponent("cache")
        let environment = ["PORTLY_SHOW_SPOOL": cache.path, "PORTLY_SHOW_SESSION": "chat-42"]
        let requests = cache.appendingPathComponent("requests")

        // Answer as an app would, as soon as the request shows up.
        let answering = expectation(description: "the request was answered")
        DispatchQueue.global().async {
            for _ in 0..<100 {
                if let name = (try? FileManager.default.contentsOfDirectory(atPath: requests.path))?.first(where: { $0.hasSuffix(".json") }) {
                    let id = String(name.dropLast(5))
                    let results = cache.appendingPathComponent("results")
                    try? FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
                    try? Data(#"{"status": "failed", "message": "The phone is off."}"#.utf8).write(to: results.appendingPathComponent("\(id).json"))
                    answering.fulfill()
                    return
                }
                usleep(50_000)
            }
        }
        let ran = try run(path, ["--wait", "8", "open", "8080"], environment: environment)
        wait(for: [answering], timeout: 10)
        XCTAssertEqual(ran.status, 1)
        XCTAssertTrue(ran.errors.contains("The phone is off."))

        // The session it speaks for is the one its starter named.
        let name = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: requests.path).first { $0.hasSuffix(".json") })
        let request = try XCTUnwrap(ShowRequest.decode(Data(contentsOf: requests.appendingPathComponent(name))))
        XCTAssertEqual(request.session, "chat-42")
    }

    func testWhatCannotBeShownIsRefusedBeforeAnythingIsWritten() throws {
        let path = try installedCommand()
        let environment = ["PORTLY_SHOW_SPOOL": folder.appendingPathComponent("spool").path]
        XCTAssertEqual(try run(path, ["--wait", "0", "open", "nowhere.png"], environment: environment).status, 2)
        XCTAssertEqual(try run(path, ["--wait", "0", "download", "https://example.com"], environment: environment).status, 2)
        XCTAssertEqual(try run(path, ["--wait", "0", "open"], environment: environment).status, 2)
        XCTAssertEqual(try run(path, ["frobnicate", "x"], environment: environment).status, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("spool/requests").path))
    }

    // MARK: What this Mac accepts

    private func request(_ items: String, action: String = "open", version: Int = 1, id: String = "20261214T100000-ab12cd34") -> ShowRequest? {
        ShowRequest.decode(Data(#"{"version": \#(version), "id": "\#(id)", "createdAt": 1000, "session": "portly-pane_1", "action": "\#(action)", "items": [\#(items)]}"#.utf8))
    }

    func testARequestIsCheckedBeforeItIsActedOn() throws {
        let file = #"{"kind": "file", "path": "/srv/a.png", "name": "a.png", "size": 3}"#
        XCTAssertNil(try XCTUnwrap(request(file)).problem(hostNow: 1010))
        XCTAssertNotNil(try XCTUnwrap(request(file)).problem(hostNow: 1000 + ShowRequest.freshness + 1), "stale")
        XCTAssertNotNil(try XCTUnwrap(request(file, version: 2)).problem(hostNow: 1010), "a version this app does not read")
        XCTAssertNotNil(try XCTUnwrap(request(file, action: "run")).problem(hostNow: 1010))
        XCTAssertNotNil(try XCTUnwrap(request(file, id: "x; rm -rf ~")).problem(hostNow: 1010))
        XCTAssertNotNil(try XCTUnwrap(request("")).problem(hostNow: 1010), "nothing to show")
        for bad in [
            #"{"kind": "file", "path": "relative/a.png", "name": "a.png"}"#,
            #"{"kind": "file", "path": "/srv/a.png", "name": "../a.png"}"#,
            #"{"kind": "file", "path": "/srv/a.png", "name": ".."}"#,
            #"{"kind": "folder", "path": "/srv/x"}"#,
            #"{"kind": "url", "url": "file:///etc/passwd"}"#,
            #"{"kind": "url", "url": "ssh://host"}"#,
            #"{"kind": "url", "url": "shortcuts://run-shortcut?name=x"}"#,
            #"{"kind": "program", "path": "/bin/sh", "name": "sh"}"#,
        ] {
            XCTAssertNotNil(try XCTUnwrap(request(bad)).problem(hostNow: 1010), bad)
        }
        XCTAssertNil(ShowRequest.decode(Data("not json".utf8)))
    }

    func testOnlyHttpPagesAreOpenedAndTheHostsOwnAreKnown() {
        XCTAssertNotNil(ShowPolicy.webURL("http://localhost:3020/tarifs"))
        XCTAssertNotNil(ShowPolicy.webURL("HTTPS://example.com"))
        XCTAssertNil(ShowPolicy.webURL("file:///Users/me/.ssh/id_ed25519"))
        XCTAssertNil(ShowPolicy.webURL("javascript:alert(1)"))
        XCTAssertNil(ShowPolicy.webURL("http://"))
        XCTAssertEqual(ShowPolicy.hostLocalPort(of: URL(string: "http://localhost:3020/x")!), 3020)
        XCTAssertEqual(ShowPolicy.hostLocalPort(of: URL(string: "http://127.0.0.1/")!), 80)
        XCTAssertNil(ShowPolicy.hostLocalPort(of: URL(string: "https://example.com:3020")!))
    }

    func testDocumentsOpenAndWhatCouldRunIsOnlyDelivered() {
        for name in ["shot.png", "photo.HEIC", "report.pdf", "clip.mp4", "song.m4a", "notes.txt", "README.md", "data.json", "table.csv"] {
            XCTAssertTrue(ShowPolicy.opensDirectly(URL(fileURLWithPath: "/tmp/\(name)")), name)
        }
        for name in ["run.command", "setup.sh", "tool.py", "Thing.app", "installer.pkg", "image.dmg", "page.html", "site.webloc",
                     "macro.scpt", "bundle.zip", "window.terminal", "unknown.zzz", "noextension"] {
            XCTAssertFalse(ShowPolicy.opensDirectly(URL(fileURLWithPath: "/tmp/\(name)")), name)
        }
    }

    func testWhatArrivesGetsAFreeNameAndOldCopiesAreCleared() throws {
        let downloads = folder.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        XCTAssertEqual(RemoteShowCenter.freeURL(named: "shot.png", in: downloads).lastPathComponent, "shot.png")
        _ = try write("x", to: "Downloads/shot.png")
        _ = try write("x", to: "Downloads/shot-2.png")
        _ = try write("x", to: "Downloads/exports")
        XCTAssertEqual(RemoteShowCenter.freeURL(named: "shot.png", in: downloads).lastPathComponent, "shot-3.png")
        XCTAssertEqual(RemoteShowCenter.freeURL(named: "exports", in: downloads).lastPathComponent, "exports-2")

        let shown = folder.appendingPathComponent("shown", isDirectory: true)
        let old = try write("x", to: "shown/old/a.png").deletingLastPathComponent()
        let recent = try write("x", to: "shown/recent/b.png").deletingLastPathComponent()
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-RemoteShowCenter.shownLifetime - 60)], ofItemAtPath: old.path)
        RemoteShowCenter.clearOldShownFiles(in: shown, now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
    }

    // MARK: Files dropped on a project

    func testDroppedItemsLandWholeUnderAFreeName() throws {
        let root = folder.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try write("already here", to: "root/shot.png")
        _ = try write("already here", to: "root/photos/old.jpg")
        _ = try write("new", to: "source/shot.png")
        _ = try write("one", to: "source/photos/1.jpg")
        _ = try write("two", to: "source/photos/sub/2.jpg")
        _ = try write("KEY=1", to: "source/.env")

        func archive(_ name: String) throws -> Data {
            let out = folder.appendingPathComponent("\(UUID().uuidString).tar")
            let packed = try run("/usr/bin/tar", ["-cf", out.path, "-C", folder.appendingPathComponent("source").path, "--", name], environment: ["COPYFILE_DISABLE": "1"])
            XCTAssertEqual(packed.status, 0, packed.errors)
            return try Data(contentsOf: out)
        }

        let file = try shell(HostCopy.receiveScript, [root.path], input: try archive("shot.png"))
        XCTAssertEqual(file.status, 0, file.errors)
        XCTAssertEqual(file.output, "shot-2.png\n")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("shot.png"), encoding: .utf8), "already here")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("shot-2.png"), encoding: .utf8), "new")

        let directory = try shell(HostCopy.receiveScript, [root.path], input: try archive("photos"))
        XCTAssertEqual(directory.output, "photos-2\n")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("photos-2/sub/2.jpg"), encoding: .utf8), "two")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("photos/old.jpg").path))

        // A name that is all extension keeps it whole.
        XCTAssertEqual(try shell(HostCopy.receiveScript, [root.path], input: try archive(".env")).output, ".env\n")
        XCTAssertEqual(try shell(HostCopy.receiveScript, [root.path], input: try archive(".env")).output, ".env-2\n")

        // A root that is not there takes nothing.
        let nowhere = try shell(HostCopy.receiveScript, [folder.appendingPathComponent("nope").path], input: try archive("shot.png"))
        XCTAssertEqual(nowhere.status, 2)
        XCTAssertTrue(nowhere.errors.contains("Not a folder on the host"))
    }

    func testAnItemWeighsItsFiles() throws {
        let file = try write("12345", to: "weigh/a.bin")
        _ = try write("123", to: "weigh/deep/b.bin")
        XCTAssertEqual(HostCopy.size(of: file), 5)
        XCTAssertEqual(HostCopy.size(of: file.deletingLastPathComponent()), 8)
        XCTAssertEqual(HostCopy.size(of: folder.appendingPathComponent("missing")), 0)
    }

    func testAProcessStartedOnOneThreadCanBeWaitedForOnAnother() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 0.4; echo 'no such file' >&2; exit 3"]
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        let exit = ProcessExit(process)
        try process.run()

        // `waitUntilExit()` would never come back from here.
        let waited = expectation(description: "the wait returned")
        var complaints = Data()
        var glances = 0
        DispatchQueue.global().async {
            complaints = exit.wait(readingErrorsFrom: errors) { glances += 1 }
            waited.fulfill()
        }
        wait(for: [waited], timeout: 5)
        XCTAssertEqual(String(decoding: complaints, as: UTF8.self), "no such file\n")
        XCTAssertEqual(process.terminationStatus, 3)
        XCTAssertGreaterThanOrEqual(glances, 2)
    }

    // MARK: Transfers, as the toolbar sees them

    func testProgressAddsUpAcrossTransfersAndEndsStayListed() {
        let transfers = HostTransfers()
        XCTAssertNil(transfers.overallFraction)
        var stopped = false
        let first = transfers.begin(direction: .toHost, title: "photos", destination: "Shop") { stopped = true }
        let second = transfers.begin(direction: .fromHost, title: "shot.png", destination: "This Mac")
        XCTAssertEqual(transfers.active.count, 2)
        XCTAssertNil(transfers.overallFraction, "nothing measured yet")

        transfers.setTotal(first, 300)
        transfers.setTotal(second, 100)
        transfers.setMoved(first, 100)
        transfers.setMoved(second, 100)
        XCTAssertEqual(try XCTUnwrap(transfers.overallFraction), 0.5, accuracy: 0.001)

        transfers.finish(second, .done)
        XCTAssertEqual(transfers.active.map(\.id), [first])
        XCTAssertEqual(try XCTUnwrap(transfers.overallFraction), 1.0 / 3, accuracy: 0.001)

        transfers.cancel(first)
        XCTAssertTrue(stopped)
        XCTAssertTrue(transfers.active.isEmpty)
        XCTAssertEqual(transfers.items.map(\.state), [.done, .cancelled])
        // An end is final: a late report changes nothing.
        transfers.finish(first, .done)
        transfers.setMoved(first, 300)
        XCTAssertEqual(transfers.items.first { $0.id == first }?.state, .cancelled)

        transfers.clearFinished()
        XCTAssertTrue(transfers.items.isEmpty)
    }

    func testStoppingATransferStopsItsWorkEvenIfAskedFirst() {
        let flag = CancelFlag()
        var ended = 0
        flag.whenCancelled { ended += 1 }
        XCTAssertFalse(flag.isCancelled)
        flag.cancel()
        XCTAssertTrue(flag.isCancelled)
        XCTAssertEqual(ended, 1)
        // Work that starts after the stop is stopped at once.
        flag.whenCancelled { ended += 10 }
        XCTAssertEqual(ended, 11)
    }

    // MARK: The host's poll

    func testThePollIsMoreAttentiveWhileAnAgentWorks() {
        XCTAssertTrue(RemoteHost.isPollDue(sinceLast: nil, attentive: false))
        XCTAssertFalse(RemoteHost.isPollDue(sinceLast: 2.1, attentive: false))
        XCTAssertTrue(RemoteHost.isPollDue(sinceLast: 2.1, attentive: true))
        XCTAssertTrue(RemoteHost.isPollDue(sinceLast: 6.1, attentive: false))
        XCTAssertFalse(RemoteHost.isPollDue(sinceLast: 0.5, attentive: true))
    }

    func testAnAgentsHintIsHeardInTheTerminalsOutput() {
        var scanner = TerminalMarkScanner(mark: RemoteShowScripts.nudge)
        XCTAssertFalse(scanner.sees(ArraySlice(Array("some output\r\n".utf8))))
        XCTAssertTrue(scanner.sees(ArraySlice(Array("\u{1B}[0m\u{1B}]7738;show\u{07}more".utf8))))
        // The command wraps it for tmux, which hands on what is inside.
        XCTAssertTrue(RemoteShowScripts.command.contains(#"\033Ptmux;\033\033]7738;show\007\033\\"#))
        XCTAssertTrue(RemotePane.attachScript.contains("set -gq allow-passthrough on"))
    }

    func testTheSwitchIsOffUntilSetAndSurvivesOldSettingsFiles() throws {
        XCTAssertFalse(RemoteHostSettings().showsFromHost)
        let old = try JSONDecoder().decode(RemoteHostSettings.self, from: Data(#"{"sshAlias": "box", "projectsRoot": "/srv"}"#.utf8))
        XCTAssertFalse(old.showsFromHost)
        let url = folder.appendingPathComponent("host.json")
        try RemoteHostSettings(sshAlias: "box", showsFromHost: true).write(to: url)
        XCTAssertEqual(RemoteHostSettings.read(from: url)?.showsFromHost, true)
    }
}
