import Foundation
@testable import PortlyApp
import XCTest

/// The scripts Portly Remote runs on the host to list, read and write a
/// project's `.env` files, run here by the same `/bin/sh` a host has.
final class EnvFileAccessTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("portly-envhost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private struct Ran {
        var status: Int32
        var output: String
        var errors: String
    }

    /// As `RemoteSSH` hands a script to the host: `sh -c <script> portly <arguments>`.
    private func shell(_ script: String, _ arguments: [String], input: String = "") throws -> Ran {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "portly"] + arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errors = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Ran(
            status: process.terminationStatus,
            output: String(decoding: output, as: UTF8.self),
            errors: String(decoding: errors, as: UTF8.self)
        )
    }

    private func mode(of name: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testOnlyEnvNamesAreEverTouched() {
        for name in [".env", ".env.local", ".env.production.local", ".env.example"] {
            XCTAssertTrue(EnvFile.isEnvName(name), name)
        }
        for name in ["", "env", ".environment", ".env.", ".envrc", "../.env", ".env/../secrets", ".env.\0x", "notes.env"] {
            XCTAssertFalse(EnvFile.isEnvName(name), name)
        }
        // Whatever a host answers, only these make it into the editor's tabs.
        let listed = EnvFile.ordered([".env.example", "id_rsa", ".env.local", "../.env", ".env"], root: "/srv/shop")
        XCTAssertEqual(listed.map(\.name), [".env", ".env.local", ".env.example"])
        XCTAssertEqual(listed.first?.path, "/srv/shop/.env")
        XCTAssertEqual(EnvFile(root: "/", name: ".env").path, "/.env")
    }

    func testTheHostListsTheEnvFilesAtTheRoot() throws {
        for name in [".env.example", ".env.local", ".env", ".environment", "env", "README.md"] {
            try "".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".env.d"), withIntermediateDirectories: true)

        let listed = try shell(EnvFileAccess.listScript, [root.path])
        XCTAssertEqual(listed.status, 0, listed.errors)
        let names = listed.output.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(EnvFile.ordered(names, root: root.path).map(\.name), [".env", ".env.local", ".env.example"])

        // A root with none, and one that is not there.
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let none = try shell(EnvFileAccess.listScript, [empty.path])
        XCTAssertEqual(none.status, 0)
        XCTAssertEqual(none.output, "")
        let missing = try shell(EnvFileAccess.listScript, [root.appendingPathComponent("gone").path])
        XCTAssertEqual(missing.status, 2)
        XCTAssertTrue(missing.errors.contains("Not a folder on the host"))
    }

    func testAFileComesBackExactlyAsItWasWritten() throws {
        // What a `.env` really holds: quotes, a `$`, a backtick, accents,
        // a line with no newline at its end. None of it may meet a shell.
        let content = "API_KEY=\"s3cr3t$HOME `whoami`\"\nNAME='Café & Cie'\n# trailing comment\nLAST=1"
        let written = try shell(EnvFileAccess.writeScript, [root.path, ".env", "keep"], input: content)
        XCTAssertEqual(written.status, 0, written.errors)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".env"), encoding: .utf8), content)
        XCTAssertEqual(try mode(of: ".env"), 0o600, "a new file of secrets is the user's alone")

        let read = try shell(EnvFileAccess.readScript, [root.path, ".env"])
        XCTAssertEqual(read.status, 0, read.errors)
        XCTAssertEqual(read.output, content)

        // Nothing is left beside it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [".env"])
    }

    func testSavingKeepsTheFilesOwnPermissions() throws {
        let file = root.appendingPathComponent(".env.example")
        try "A=1\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        let written = try shell(EnvFileAccess.writeScript, [root.path, ".env.example", "keep"], input: "A=2\n")
        XCTAssertEqual(written.status, 0, written.errors)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "A=2\n")
        XCTAssertEqual(try mode(of: ".env.example"), 0o644)
    }

    func testCreatingNeverOverwritesAndFailuresSaySo() throws {
        let file = root.appendingPathComponent(".env")
        try "KEEP=me\n".write(to: file, atomically: true, encoding: .utf8)

        let refused = try shell(EnvFileAccess.writeScript, [root.path, ".env", "new"], input: "")
        XCTAssertEqual(refused.status, 3)
        XCTAssertTrue(refused.errors.contains(".env already exists"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "KEEP=me\n")

        let created = try shell(EnvFileAccess.writeScript, [root.path, ".env.local", "new"], input: "B=2\n")
        XCTAssertEqual(created.status, 0, created.errors)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".env.local"), encoding: .utf8), "B=2\n")

        let gone = try shell(EnvFileAccess.readScript, [root.path, ".env.production"])
        XCTAssertEqual(gone.status, 2)
        XCTAssertTrue(gone.errors.contains("no longer there"))

        let nowhere = try shell(EnvFileAccess.writeScript, [root.appendingPathComponent("gone").path, ".env", "keep"], input: "A=1")
        XCTAssertEqual(nowhere.status, 2)
        XCTAssertTrue(nowhere.errors.contains("Not a folder on the host"))
    }
}
