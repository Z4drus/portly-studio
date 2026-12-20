import XCTest
@testable import PortlyApp
@testable import PortlyCore

/// Files really sent to a host and brought back, over `ssh`. Skipped unless
/// `PORTLY_LIVE_HOST` names a host this Mac signs in to without a prompt:
///
///     PORTLY_LIVE_HOST=build-box swift test --filter RemoteLiveTests
///
/// Everything happens in a temporary folder of the host, removed at the end.
final class RemoteLiveTests: XCTestCase {
    private var alias = ""
    private var local: URL!
    private var remoteRoot = ""

    override func setUpWithError() throws {
        alias = ProcessInfo.processInfo.environment["PORTLY_LIVE_HOST"] ?? ""
        try XCTSkipIf(alias.isEmpty, "PORTLY_LIVE_HOST is not set")
        local = FileManager.default.temporaryDirectory.appendingPathComponent("portly-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let made = RemoteSSH.run(alias: alias, script: #"mktemp -d "${TMPDIR:-/tmp}/portly-live.XXXXXX""#)
        XCTAssertTrue(made.succeeded, made.failureSummary)
        remoteRoot = made.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(remoteRoot.hasPrefix("/"))
    }

    override func tearDown() {
        if let local { try? FileManager.default.removeItem(at: local) }
        if remoteRoot.contains("portly-live.") {
            _ = RemoteSSH.run(alias: alias, script: #"rm -rf -- "$1""#, arguments: [remoteRoot])
        }
    }

    private func write(_ data: Data, to name: String) throws -> URL {
        let url = local.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    func testAFolderGoesToTheHostAndComesBackWhole() throws {
        // Not text: every byte value, so nothing on the way may read it as such.
        let bytes = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        _ = try write(bytes, to: "photos été/one.bin")
        _ = try write(Data("deux".utf8), to: "photos été/sous dossier/two.txt")
        let folder = local.appendingPathComponent("photos été", isDirectory: true)
        let single = try write(Data("seul".utf8), to: "note.txt")

        var reported: [Int64] = []
        let sent = HostCopy.send(folder, toRoot: remoteRoot, alias: alias, flag: CancelFlag()) { reported.append($0) }
        XCTAssertEqual(try sent.get(), ["photos été"])
        XCTAssertGreaterThanOrEqual(reported.last ?? 0, Int64(bytes.count))
        XCTAssertEqual(reported, reported.sorted(), "progress only grows")

        // The same name again gets a number, there as here.
        XCTAssertEqual(try HostCopy.send(folder, toRoot: remoteRoot, alias: alias, flag: CancelFlag()) { _ in }.get(), ["photos été-2"])
        XCTAssertEqual(try HostCopy.send(single, toRoot: remoteRoot, alias: alias, flag: CancelFlag()) { _ in }.get(), ["note.txt"])

        // Nothing is left aside on the host once it is in place.
        let listed = RemoteSSH.run(alias: alias, script: #"cd -- "$1" && ls -1A"#, arguments: [remoteRoot])
        XCTAssertEqual(Set(listed.stdout.split(whereSeparator: \.isNewline).map(String.init)), ["photos été", "photos été-2", "note.txt"])

        // And back: a file, then the folder.
        let file = local.appendingPathComponent("back.bin")
        var fetched: [Int64] = []
        let got = HostCopy.fetchFile(path: remoteRoot + "/photos été/one.bin", to: file, alias: alias, flag: CancelFlag()) { fetched.append($0) }
        XCTAssertNoThrow(try got.get())
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(fetched.last, Int64(bytes.count))

        let back = local.appendingPathComponent("revenu", isDirectory: true)
        XCTAssertNoThrow(try HostCopy.fetchFolder(path: remoteRoot + "/photos été", to: back, alias: alias, flag: CancelFlag()) { _ in }.get())
        XCTAssertEqual(try Data(contentsOf: back.appendingPathComponent("one.bin")), bytes)
        XCTAssertEqual(try String(contentsOf: back.appendingPathComponent("sous dossier/two.txt"), encoding: .utf8), "deux")
    }

    func testWhatIsNotThereSaysSoAndLeavesNothingBehind() throws {
        let file = local.appendingPathComponent("missing.bin")
        let got = HostCopy.fetchFile(path: remoteRoot + "/nope.bin", to: file, alias: alias, flag: CancelFlag()) { _ in }
        guard case .failure(let failure) = got else { return XCTFail("a missing file was fetched") }
        XCTAssertFalse(failure.hostUnreachable)
        XCTAssertTrue(failure.message.contains("No such file"), failure.message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        let sent = HostCopy.send(try write(Data("x".utf8), to: "x.txt"), toRoot: remoteRoot + "/nope", alias: alias, flag: CancelFlag()) { _ in }
        guard case .failure(let refused) = sent else { return XCTFail("sent into a folder that is not there") }
        XCTAssertTrue(refused.message.contains("Not a folder on the host"), refused.message)
    }

    func testEnvFilesAreListedReadAndWrittenOnTheHost() throws {
        // What the editor does for a project of the host, over the real link.
        let content = "API_KEY=\"s3cr3t$HOME `whoami`\"\nNAME='Café & Cie'\nLAST=1"
        let created = RemoteSSH.run(
            alias: alias, script: EnvFileAccess.writeScript,
            arguments: [remoteRoot, ".env", "new"], input: Data(content.utf8)
        )
        XCTAssertTrue(created.succeeded, created.failureSummary)
        let example = RemoteSSH.run(
            alias: alias, script: EnvFileAccess.writeScript,
            arguments: [remoteRoot, ".env.example", "new"], input: Data("API_KEY=\n".utf8)
        )
        XCTAssertTrue(example.succeeded, example.failureSummary)

        let listed = RemoteSSH.run(alias: alias, script: EnvFileAccess.listScript, arguments: [remoteRoot])
        XCTAssertTrue(listed.succeeded, listed.failureSummary)
        let names = listed.stdout.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(EnvFile.ordered(names, root: remoteRoot).map(\.name), [".env", ".env.example"])

        let read = RemoteSSH.run(alias: alias, script: EnvFileAccess.readScript, arguments: [remoteRoot, ".env"])
        XCTAssertTrue(read.succeeded, read.failureSummary)
        XCTAssertEqual(read.stdout, content, "byte for byte, quotes, dollars and accents included")

        // Saved again, it keeps the permissions it was given; created again, it is refused.
        let mode = RemoteSSH.run(alias: alias, script: #"chmod 640 "$1/.env" && echo ok"#, arguments: [remoteRoot])
        XCTAssertTrue(mode.succeeded, mode.failureSummary)
        let saved = RemoteSSH.run(
            alias: alias, script: EnvFileAccess.writeScript,
            arguments: [remoteRoot, ".env", "keep"], input: Data((content + "\nMORE=2\n").utf8)
        )
        XCTAssertTrue(saved.succeeded, saved.failureSummary)
        let after = RemoteSSH.run(
            alias: alias,
            script: #"cat "$1/.env"; printf '\n--\n'; stat -f %Lp "$1/.env" 2>/dev/null || stat -c %a "$1/.env"; ls -1A "$1""#,
            arguments: [remoteRoot]
        )
        XCTAssertEqual(after.stdout, content + "\nMORE=2\n\n--\n640\n.env\n.env.example\n")

        let refused = RemoteSSH.run(
            alias: alias, script: EnvFileAccess.writeScript,
            arguments: [remoteRoot, ".env", "new"], input: Data()
        )
        XCTAssertEqual(refused.status, 3)
        XCTAssertTrue(refused.failureSummary.contains(".env already exists"), refused.failureSummary)
    }

    func testTheHostListsWhatWasShownForAFolderOrOutsideEvery() throws {
        // Read only: whatever the host's journal holds, each scope is
        // answered, and a folder nothing was ever shown from has nothing.
        func listed(_ filter: [String]) throws -> ShowHistory.Listing {
            let ran = RemoteSSH.run(
                alias: alias, interpreter: "python3 -", script: ShowHistory.listScript,
                arguments: ["20", String(ShowRequest.supportedVersion)] + filter
            )
            XCTAssertTrue(ran.succeeded, ran.failureSummary)
            return try XCTUnwrap(ShowHistory.parse(ran.stdout))
        }
        XCTAssertEqual(try listed(["in", remoteRoot]).entries, [])
        let outside = try listed(["out", remoteRoot])
        let everything = try listed(["out"])
        XCTAssertEqual(outside.entries.map(\.id), everything.entries.map(\.id))
        XCTAssertGreaterThan(everything.now, 0)
    }

    func testAStoppedTransferEndsAtOnce() throws {
        let large = try write(Data(count: 40_000_000), to: "large.bin")
        let flag = CancelFlag()
        let started = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { flag.cancel() }
        let sent = HostCopy.send(large, toRoot: remoteRoot, alias: alias, flag: flag) { _ in }
        guard case .failure(let failure) = sent else {
            // A quick link may finish 40 MB before the stop: that is no failure.
            return
        }
        XCTAssertEqual(failure.message, "Cancelled.")
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        let listed = RemoteSSH.run(alias: alias, script: #"cd -- "$1" && ls -1A"#, arguments: [remoteRoot])
        XCTAssertEqual(listed.stdout, "", "a stopped item never appears in the project")
    }
}
