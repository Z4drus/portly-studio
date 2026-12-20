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

    // MARK: The journal of what was shown

    private func journalLines(in cache: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: cache.appendingPathComponent("portly/show/history.jsonl"), encoding: .utf8)
        return try text.split(separator: "\n").map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private func permissions(of url: URL) throws -> Int16? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.int16Value
    }

    func testEveryRequestIsNotedInOneJournalWhicheverAppItWasFor() throws {
        let path = try installedCommand()
        let picture = try write("png", to: "project/shot.png")
        let project = picture.deletingLastPathComponent()
        let cache = folder.appendingPathComponent("cache")
        let phoneSpool = folder.appendingPathComponent("phone-spool")

        let onMac = try run(
            path, ["--wait", "0", "open", "shot.png", "3020"],
            environment: ["PORTLY_REMOTE": "1", "XDG_CACHE_HOME": cache.path], directory: project
        )
        XCTAssertEqual(onMac.status, 0, onMac.errors)
        let onPhone = try run(
            path, ["--wait", "0", "download", "shot.png"],
            environment: ["PORTLY_SHOW_SPOOL": phoneSpool.path, "PORTLY_SHOW_SESSION": "chat-42", "XDG_CACHE_HOME": cache.path],
            directory: project
        )
        XCTAssertEqual(onPhone.status, 0, onPhone.errors)

        // One line each, in the journal's own place, not in the phone's folder.
        let lines = try journalLines(in: cache)
        XCTAssertEqual(lines.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: phoneSpool.appendingPathComponent("history.jsonl").path))
        XCTAssertEqual(lines.map { $0["audience"] as? String }, ["remote", "phone"])
        XCTAssertEqual(lines.map { $0["action"] as? String }, ["open", "download"])
        XCTAssertEqual(lines[1]["session"] as? String, "chat-42")
        XCTAssertEqual(lines[1]["version"] as? Int, 1)
        XCTAssertEqual((lines[1]["cwd"] as? String)?.hasSuffix("/project"), true)
        XCTAssertEqual(Set(lines[0].keys), ["version", "id", "createdAt", "session", "cwd", "action", "audience", "items"])

        // The same request, item for item, as the one the app was handed.
        let requests = phoneSpool.appendingPathComponent("requests")
        let name = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: requests.path).first { $0.hasSuffix(".json") })
        let request = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: requests.appendingPathComponent(name))) as? [String: Any]
        )
        XCTAssertEqual(lines[1]["id"] as? String, request["id"] as? String)
        XCTAssertEqual(lines[1]["createdAt"] as? Double, request["createdAt"] as? Double)
        XCTAssertEqual(lines[1]["items"] as? NSArray, request["items"] as? NSArray)

        // What the user was shown is theirs alone to read.
        let show = cache.appendingPathComponent("portly/show")
        XCTAssertEqual(try permissions(of: show), 0o700)
        XCTAssertEqual(try permissions(of: show.appendingPathComponent("history.jsonl")), 0o600)
    }

    func testAJournalThatGrewIsCutBackToItsLastLines() throws {
        let path = try installedCommand()
        let cache = folder.appendingPathComponent("cache")
        let filler = String(repeating: "x", count: 180)
        let old = (1...6000).map { #"{"version":1,"id":"old-\#($0)","filler":"\#(filler)"}"# }.joined(separator: "\n") + "\n"
        XCTAssertGreaterThan(old.utf8.count, 1024 * 1024)
        _ = try write(old, to: "cache/portly/show/history.jsonl")

        let asked = try run(path, ["--wait", "0", "open", "3020"], environment: ["PORTLY_REMOTE": "1", "XDG_CACHE_HOME": cache.path])
        XCTAssertEqual(asked.status, 0, asked.errors)
        let lines = try journalLines(in: cache)
        XCTAssertEqual(lines.count, 400)
        XCTAssertEqual(lines.first?["id"] as? String, "old-5602")
        XCTAssertEqual(lines.last?["audience"] as? String, "remote")
        // Rewritten whole, under its own name: nothing else is left behind.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.appendingPathComponent("portly/show").path).sorted(),
                       ["history.jsonl", "requests", "results"])
    }

    func testAJournalThatCannotBeKeptStopsNothing() throws {
        let path = try installedCommand()
        // Where the journal's folder should be, there is a file.
        let cache = try write("in the way", to: "cache/portly").deletingLastPathComponent()
        let spool = folder.appendingPathComponent("spool")
        let asked = try run(
            path, ["--wait", "0", "open", "3020"],
            environment: ["PORTLY_SHOW_SPOOL": spool.path, "XDG_CACHE_HOME": cache.path]
        )
        XCTAssertEqual(asked.status, 0, asked.errors)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: spool.appendingPathComponent("requests").path).count, 1)
    }

    /// A port of this machine with something listening on it, until closed.
    private func listeningPort() throws -> (port: Int, descriptor: Int32) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(descriptor, 4), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return (Int(UInt16(bigEndian: address.sin_port)), descriptor)
    }

    func testWhatWasShownIsListedNewestFirstWithWhatIsStillThere() throws {
        let path = try installedCommand()
        let picture = try write("png", to: "site/shot.png")
        _ = try write("a", to: "site/exports/a.txt")
        let project = picture.deletingLastPathComponent()
        let cache = folder.appendingPathComponent("cache")
        let remote = ["PORTLY_REMOTE": "1", "XDG_CACHE_HOME": cache.path]
        let phone = ["PORTLY_SHOW_SPOOL": folder.appendingPathComponent("phone-spool").path, "XDG_CACHE_HOME": cache.path]
        let up = try listeningPort()
        let down = try listeningPort()
        close(down.descriptor)
        defer { close(up.descriptor) }

        for (arguments, environment) in [
            (["open", "shot.png"], phone),
            (["open", "exports", "shot.png"], remote),
            (["open", "\(up.port)"], phone),
            (["open", "localhost:\(down.port)/tarifs"], remote),
            (["open", "https://example.com/a?b=1"], remote),
        ] {
            let asked = try run(path, ["--wait", "0"] + arguments, environment: environment, directory: project)
            XCTAssertEqual(asked.status, 0, asked.errors)
        }
        try FileManager.default.removeItem(at: picture)
        // A line that is not a request, and one of a later format, change nothing.
        let journal = try FileHandle(forWritingTo: cache.appendingPathComponent("portly/show/history.jsonl"))
        try journal.seekToEnd()
        try journal.write(contentsOf: Data("not json\n{\"version\":2,\"id\":\"x\",\"items\":[{\"kind\":\"url\"}]}\n".utf8))
        try journal.close()

        // The command wrote down the folder it ran in with every link
        // resolved, which is also how a project's root is kept.
        let root = try XCTUnwrap(try project.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        let listed = try run(
            "/usr/bin/env", ["python3", "-", "4", "1", "in", root],
            input: Data(ShowHistory.listScript.utf8), environment: remote
        )
        XCTAssertEqual(listed.status, 0, listed.errors)
        let listing = try XCTUnwrap(ShowHistory.parse(listed.output))
        // The four newest requests, the newest first.
        XCTAssertEqual(listing.entries.map(\.title), [
            "example.com/a", "localhost:\(down.port)/tarifs", "localhost:\(up.port)", "exports and 1 more",
        ])
        XCTAssertEqual(listing.entries.map(\.wasShownOnPhone), [false, false, true, false])
        XCTAssertEqual(listing.entries.map(\.origin), ["site", "site", "site", "site"])
        XCTAssertGreaterThanOrEqual(listing.now, try XCTUnwrap(listing.entries.first).createdAt)

        // A page elsewhere is not checked; the host's own are, and so are files.
        XCTAssertNil(listing.entries[0].items[0].available)
        XCTAssertNil(listing.entries[0].missing)
        XCTAssertEqual(listing.entries[1].items[0].available, false)
        XCTAssertEqual(listing.entries[1].missing, "No server listens on port \(down.port) any more")
        XCTAssertTrue(listing.entries[1].availableItems.isEmpty)
        XCTAssertEqual(listing.entries[2].items[0].available, true)
        XCTAssertEqual(listing.entries[3].items.map(\.available), [true, false])
        XCTAssertEqual(listing.entries[3].missing, "1 of 2 no longer there")

        // Shown again, an entry is a request like any other: what is left
        // of it, to open, checked as the host's word.
        let again = listing.entries[3].request(id: "again-ab12cd34", hostNow: listing.now)
        XCTAssertEqual(again.action, "open")
        XCTAssertEqual(again.items.map(\.name), ["exports"])
        XCTAssertNil(again.problem(hostNow: listing.now))
        XCTAssertNotNil(listing.entries[1].request(id: "again-ab12cd34", hostNow: listing.now).problem(hostNow: listing.now))
        // It still says which folder it speaks for, so it is filed again
        // under the same project.
        XCTAssertEqual(again.cwd, root)

        // Each project lists its own: a folder inside the project counts,
        // another project's does not, and what was shown from a project is
        // not among what was shown from outside every project.
        func entries(_ filter: [String]) throws -> [ShownEntry] {
            let ran = try run(
                "/usr/bin/env", ["python3", "-", "20", "1"] + filter,
                input: Data(ShowHistory.listScript.utf8), environment: remote
            )
            XCTAssertEqual(ran.status, 0, ran.errors)
            return try XCTUnwrap(ShowHistory.parse(ran.output)).entries
        }
        let parent = (root as NSString).deletingLastPathComponent
        XCTAssertEqual(try entries(["in", root]).count, 5)
        XCTAssertEqual(try entries(["in", root + "/"]).count, 5, "a trailing slash on the root changes nothing")
        XCTAssertEqual(try entries(["in", parent]).count, 5)
        XCTAssertEqual(try entries(["in", root + "/exports"]).count, 0)
        XCTAssertEqual(try entries(["in", root + "-other"]).count, 0, "a folder whose name merely starts the same is another project")
        XCTAssertEqual(try entries(["out", root]).count, 0)
        XCTAssertEqual(try entries(["out", root + "-other", "/somewhere/else"]).count, 5)
        XCTAssertEqual(try entries(["out"]).count, 5, "with no project at all, everything is outside")
    }

    func testAScopeAsksTheHostForItsOwnEntries() {
        let shop = Project(id: "prj_shop", name: "Shop", root: "/srv/shop")
        let blog = Project(id: "prj_blog", name: "Blog", root: "/srv/blog")
        XCTAssertEqual(ShowHistory.filterArguments(scope: .project("prj_shop"), projects: [shop, blog]), ["in", "/srv/shop"])
        XCTAssertEqual(ShowHistory.filterArguments(scope: .unfiled, projects: [shop, blog]), ["out", "/srv/shop", "/srv/blog"])
        // A project that is gone lists nothing rather than everything.
        let gone = ShowHistory.filterArguments(scope: .project("prj_gone"), projects: [shop])
        XCTAssertEqual(gone.first, "in")
        XCTAssertFalse(gone.contains("/srv/shop"))
    }

    func testARequestIsFiledUnderTheProjectItsFolderIsIn() {
        let shop = Project(id: "prj_shop", name: "Shop", root: "/srv/shop")
        let admin = Project(id: "prj_admin", name: "Shop admin", root: "/srv/shop/admin")
        let projects = [shop, admin]
        XCTAssertEqual(TransferScope.projectID(forPath: "/srv/shop", projects: projects), "prj_shop")
        XCTAssertEqual(TransferScope.projectID(forPath: "/srv/shop/src/app", projects: projects), "prj_shop")
        XCTAssertEqual(TransferScope.projectID(forPath: "/srv/shop/admin/src", projects: projects), "prj_admin", "the deepest project wins")
        XCTAssertNil(TransferScope.projectID(forPath: "/srv/shop-old", projects: projects))
        XCTAssertNil(TransferScope.projectID(forPath: "/home/me", projects: projects))
        XCTAssertNil(TransferScope.projectID(forPath: "/srv/shop", projects: [Project(id: "prj_x", name: "Empty", root: "")]))

        XCTAssertTrue(TransferScope.project("prj_shop").contains(projectID: "prj_shop"))
        XCTAssertFalse(TransferScope.project("prj_shop").contains(projectID: "prj_admin"))
        XCTAssertFalse(TransferScope.project("prj_shop").contains(projectID: nil))
        XCTAssertTrue(TransferScope.unfiled.contains(projectID: nil))
        XCTAssertFalse(TransferScope.unfiled.contains(projectID: "prj_shop"))
    }

    func testAHostWithNoJournalHasShownNothing() throws {
        let listed = try run(
            "/usr/bin/env", ["python3", "-", "20", "1", "out"],
            input: Data(ShowHistory.listScript.utf8), environment: ["XDG_CACHE_HOME": folder.appendingPathComponent("empty").path]
        )
        XCTAssertEqual(listed.status, 0, listed.errors)
        XCTAssertEqual(try XCTUnwrap(ShowHistory.parse(listed.output)).entries, [])
        XCTAssertNil(ShowHistory.parse("not json"))
    }

    func testAnEntryThatDoesNotReadAsOneIsLeftOut() throws {
        let text = #"""
        {"now": 2000, "entries": [
          {"version":1,"id":"a","createdAt":1990,"session":"s","cwd":"/srv/shop","action":"download","audience":"phone",
           "items":[{"kind":"file","path":"/srv/shop/a.pdf","name":"a.pdf","size":3,"available":false}]},
          {"version":1,"id":"b","createdAt":"yesterday","items":[]},
          {"version":3,"id":"c","createdAt":1990,"session":"s","cwd":"/","action":"open","audience":"remote",
           "items":[{"kind":"url","url":"http://localhost:3000"}]}
        ]}
        """#
        let listing = try XCTUnwrap(ShowHistory.parse(text))
        XCTAssertEqual(listing.entries.map(\.id), ["a"])
        let entry = try XCTUnwrap(listing.entries.first)
        XCTAssertEqual(entry.origin, "shop")
        XCTAssertEqual(entry.missing, "No longer on the host")
        XCTAssertTrue(entry.wasShownOnPhone)
        // Ages are counted on the host's clock, the one that dated the entry.
        XCTAssertEqual(entry.age(hostNow: listing.now), "just now")
        XCTAssertEqual(entry.age(hostNow: 1990 + 150), "2 min ago")
        XCTAssertEqual(entry.age(hostNow: 1990 + 2 * 3600 + 5), "2 h ago")
        XCTAssertEqual(entry.age(hostNow: 1990 + 3 * 86400), "3 d ago")
        XCTAssertEqual(entry.age(hostNow: 1000), "just now", "a clock that went back")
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

    // MARK: Transfers, as a project's list sees them

    func testProgressAddsUpAcrossAProjectsTransfersAndEndsStayListed() {
        let transfers = HostTransfers()
        let shop = TransferScope.project("prj_shop")
        XCTAssertNil(transfers.overallFraction(in: shop))
        var stopped = false
        let first = transfers.begin(direction: .toHost, projectID: "prj_shop", title: "photos", destination: "Shop") { stopped = true }
        let second = transfers.begin(direction: .fromHost, projectID: "prj_shop", title: "shot.png", destination: "This Mac")
        XCTAssertEqual(transfers.active(in: shop).count, 2)
        XCTAssertNil(transfers.overallFraction(in: shop), "nothing measured yet")

        transfers.setTotal(first, 300)
        transfers.setTotal(second, 100)
        transfers.setMoved(first, 100)
        transfers.setMoved(second, 100)
        XCTAssertEqual(try XCTUnwrap(transfers.overallFraction(in: shop)), 0.5, accuracy: 0.001)

        transfers.finish(second, .done)
        XCTAssertEqual(transfers.active(in: shop).map(\.id), [first])
        XCTAssertEqual(try XCTUnwrap(transfers.overallFraction(in: shop)), 1.0 / 3, accuracy: 0.001)

        transfers.cancel(first)
        XCTAssertTrue(stopped)
        XCTAssertTrue(transfers.active(in: shop).isEmpty)
        XCTAssertEqual(transfers.items.map(\.state), [.done, .cancelled])
        // An end is final: a late report changes nothing.
        transfers.finish(first, .done)
        transfers.setMoved(first, 300)
        XCTAssertEqual(transfers.items.first { $0.id == first }?.state, .cancelled)

        transfers.clearFinished(in: shop)
        XCTAssertTrue(transfers.items.isEmpty)
    }

    func testAProjectOnlySeesItsOwnTransfers() {
        let transfers = HostTransfers()
        let shop = TransferScope.project("prj_shop")
        let blog = TransferScope.project("prj_blog")
        let sent = transfers.begin(direction: .toHost, projectID: "prj_shop", title: "photos", destination: "Shop")
        let shown = transfers.begin(direction: .fromHost, projectID: "prj_blog", title: "draft.pdf", destination: "This Mac")
        let loose = transfers.begin(direction: .fromHost, projectID: nil, title: "notes.txt", destination: "Downloads")

        XCTAssertEqual(transfers.items(in: shop).map(\.id), [sent])
        XCTAssertEqual(transfers.items(in: blog).map(\.id), [shown])
        XCTAssertEqual(transfers.items(in: .unfiled).map(\.id), [loose], "what no project asked for is the free terminal's")
        XCTAssertEqual(transfers.active(in: shop).count, 1)

        // Another project's download neither fills this one's ring nor is
        // swept away with this one's finished transfers.
        transfers.setTotal(sent, 100)
        transfers.setTotal(shown, 100)
        transfers.setMoved(shown, 100)
        XCTAssertEqual(try XCTUnwrap(transfers.overallFraction(in: shop)), 0, accuracy: 0.001)
        transfers.finish(shown, .done)
        transfers.finish(sent, .done)
        transfers.clearFinished(in: shop)
        XCTAssertEqual(transfers.items.map(\.id), [loose, shown])
        XCTAssertTrue(transfers.items(in: shop).isEmpty)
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
