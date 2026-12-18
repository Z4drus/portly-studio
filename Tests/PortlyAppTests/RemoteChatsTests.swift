import Foundation
import XCTest
@testable import PortlyApp

/// The host's account of a project's conversations: the script that reads
/// them is run here, with `python3` as a host has it, in a home of the test's
/// own.
final class RemoteChatsTests: XCTestCase {
    private var home: URL!
    private let root = "/srv/shop"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("portly-chats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
    }

    private func write(_ text: String, to path: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A conversation somebody spoke in, and a Claude Code process that
    /// holds it: this test's own, which is sure to be alive.
    private func conversation(_ id: String, title: String, prompt: String) throws {
        try write("""
        {"type":"user","message":{"role":"user","content":"\(prompt)"},"timestamp":"2026-11-18T10:00:00.000Z"}
        {"type":"ai-title","aiTitle":"\(title)","sessionId":"\(id)"}
        {"type":"last-prompt","lastPrompt":"\(prompt)","sessionId":"\(id)"}

        """, to: ".claude/projects/-srv-shop/\(id).jsonl")
        try write(
            #"{"pid": \#(ProcessInfo.processInfo.processIdentifier), "sessionId": "\#(id)"}"#,
            to: ".claude/sessions/\(id).json"
        )
    }

    private func phoneState(updatedAgo seconds: TimeInterval, _ sessions: [(id: String, status: String)]) throws {
        let listed = sessions.map { #"{"id": "\#($0.id)", "status": "\#($0.status)"}"# }.joined(separator: ", ")
        try write(
            #"{"updatedAt": \#(Date().timeIntervalSince1970 - seconds), "sessions": [\#(listed)]}"#,
            to: ".cache/portly/phone/state.json"
        )
    }

    private func listing(only ids: [String] = []) throws -> RemoteChats.Listing {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-", root] + ids
        process.environment = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "HOME": home.path]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(Data(RemoteChats.listScript.utf8))
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return try XCTUnwrap(RemoteChats.parse(String(decoding: output, as: UTF8.self)))
    }

    func testAHostWithoutAPhoneBridgeListsWhatClaudeCodeRuns() throws {
        try conversation("a", title: "Checkout total", prompt: "fix the total")
        let listed = try listing()
        XCTAssertEqual(listed.chats.map(\.id), ["a"])
        XCTAssertEqual(listed.chats.first?.title, "Checkout total")
        XCTAssertEqual(listed.chats.first?.lastPrompt, "fix the total")
        XCTAssertEqual(listed.running, ["a"])
        XCTAssertEqual(listed.onPhone, [])
    }

    func testATurnOnThePhoneIsToldApartAndAConversationWaitingThereIsFree() throws {
        for id in ["a", "b", "c", "d"] { try conversation(id, title: "Chat \(id)", prompt: "go") }
        try phoneState(updatedAgo: 5, [("a", "running"), ("b", "waiting"), ("c", "idle")])
        let listed = try listing()
        XCTAssertEqual(listed.onPhone, ["a", "b"])
        // The bridge's own processes are not "another terminal": the idle
        // one is let go of when a terminal resumes it. `d` is somebody else's.
        XCTAssertEqual(listed.running, ["d"])
    }

    func testAStateTheBridgeStoppedWritingSaysNothing() throws {
        for id in ["a", "c"] { try conversation(id, title: "Chat \(id)", prompt: "go") }
        try phoneState(updatedAgo: 61, [("a", "running"), ("c", "idle")])
        var listed = try listing()
        XCTAssertEqual(listed.onPhone, [])
        XCTAssertEqual(listed.running, ["a", "c"], "whatever still runs is a process like any other")

        try write("not json", to: ".cache/portly/phone/state.json")
        listed = try listing()
        XCTAssertEqual(listed.onPhone, [])
        XCTAssertEqual(listed.chats.count, 2)
    }

    func testOnlyTheConversationsAskedForAreRead() throws {
        for id in ["a", "b", "c"] { try conversation(id, title: "Chat \(id)", prompt: "prompt of \(id)") }
        let listed = try listing(only: ["b", "c", "missing"])
        XCTAssertEqual(Set(listed.chats.map(\.id)), ["b", "c"])
        XCTAssertEqual(listed.chats.first { $0.id == "b" }?.lastPrompt, "prompt of b")
    }

    func testAnOlderAnswerWithoutAPhoneStillReads() throws {
        let parsed = try XCTUnwrap(RemoteChats.parse(#"{"chats":[],"running":["b"]}"#))
        XCTAssertEqual(parsed.onPhone, [])
        XCTAssertEqual(try XCTUnwrap(RemoteChats.parse(#"{"chats":[],"running":[],"phone":["a"]}"#)).onPhone, ["a"])
    }
}

final class ChatPlaceTests: XCTestCase {
    private func place(
        openIn terminal: (sessionID: String, paneID: String)? = nil,
        isOnPhone: Bool = false,
        isRunning: Bool = false
    ) -> ChatHistory.Place {
        ChatHistory.place(openIn: terminal, listedFrom: "ses_1", focusedPaneID: "pane_1", isOnPhone: isOnPhone, isRunning: isRunning)
    }

    func testAConversationAtWorkElsewhereCannotBePicked() {
        XCTAssertEqual(place(), .closed)
        XCTAssertEqual(place(isRunning: true), .elsewhere)
        XCTAssertEqual(place(isOnPhone: true), .onPhone)
        XCTAssertEqual(place(isOnPhone: true, isRunning: true), .onPhone)
        XCTAssertTrue(ChatHistory.Place.closed.canBePicked)
        XCTAssertFalse(ChatHistory.Place.onPhone.canBePicked, "two processes on one conversation")
        XCTAssertFalse(ChatHistory.Place.elsewhere.canBePicked)
    }

    func testATerminalOfPortlysOwnIsShownWhateverElseHoldsTheConversation() {
        XCTAssertEqual(place(openIn: ("ses_1", "pane_1"), isRunning: true), .here)
        XCTAssertEqual(place(openIn: ("ses_1", "pane_2"), isOnPhone: true), .open)
        XCTAssertEqual(place(openIn: ("ses_2", "pane_1")), .open)
        XCTAssertTrue(ChatHistory.Place.here.canBePicked)
        XCTAssertTrue(ChatHistory.Place.open.canBePicked)
    }
}
