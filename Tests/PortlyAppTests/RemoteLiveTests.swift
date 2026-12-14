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
