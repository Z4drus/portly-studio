import SwiftUI
import XCTest
@testable import PortlyApp

final class AgentSignalsTests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 1_000 + seconds) }

    // MARK: - Output

    func testARepaintHoweverLargeIsNotStreaming() {
        var pulse = OutputPulse()
        // A whole screen drawn again: dozens of chunks within two seconds.
        for step in 0..<60 { pulse.record(at: date(Double(step) / 40)) }
        XCTAssertFalse(pulse.isStreaming(within: 8, now: date(2)))
        XCTAssertFalse(pulse.isStreaming(within: 8, now: date(9)))
    }

    func testOutputSecondAfterSecondIsStreamingAndStopsBeingSo() {
        var pulse = OutputPulse()
        for second in 0..<3 { pulse.record(at: date(Double(second))) }
        XCTAssertFalse(pulse.isStreaming(within: 8, now: date(2.5)))
        pulse.record(at: date(3))
        XCTAssertTrue(pulse.isStreaming(within: 8, now: date(3.2)))
        for second in 4..<20 { pulse.record(at: date(Double(second))) }
        XCTAssertTrue(pulse.isStreaming(within: 8, now: date(19.5)))
        XCTAssertLessThanOrEqual(pulse.seconds.count, OutputPulse.capacity)
        // Silence: a few seconds later it no longer counts.
        XCTAssertTrue(pulse.isStreaming(within: 8, now: date(23)))
        XCTAssertFalse(pulse.isStreaming(within: 8, now: date(25)))
    }

    // MARK: - The mark

    func testAMarkOnlyTurnsBlueAfterRealWorkNobodySaw() {
        XCTAssertEqual(PaneActivity.idle.following(working: false, onScreen: false), .idle)
        XCTAssertEqual(PaneActivity.idle.following(working: true, onScreen: false), .working)
        XCTAssertEqual(PaneActivity.working.following(working: true, onScreen: true), .working)
        XCTAssertEqual(PaneActivity.working.following(working: false, onScreen: false), .finished)
        XCTAssertEqual(PaneActivity.working.following(working: false, onScreen: true), .idle)
        XCTAssertEqual(PaneActivity.finished.following(working: false, onScreen: false), .finished)
        XCTAssertEqual(PaneActivity.finished.following(working: false, onScreen: true), .idle)
        XCTAssertEqual(PaneActivity.finished.following(working: true, onScreen: false), .working)
    }

    func testAnAgentThatWaitsForAnAnswerSaysSoUntilItIsAnswered() {
        // Whether or not it was seen to work, and for as long as it waits.
        XCTAssertEqual(PaneActivity.idle.following(working: false, waiting: true, onScreen: false), .waiting)
        XCTAssertEqual(PaneActivity.working.following(working: false, waiting: true, onScreen: false), .waiting)
        XCTAssertEqual(PaneActivity.waiting.following(working: false, waiting: true, onScreen: false), .waiting)
        XCTAssertEqual(PaneActivity.finished.following(working: false, waiting: true, onScreen: false), .waiting)
        // Under your eyes the question itself is the mark.
        XCTAssertEqual(PaneActivity.waiting.following(working: false, waiting: true, onScreen: true), .idle)
        // You look away without answering: it still waits.
        XCTAssertEqual(PaneActivity.idle.following(working: false, waiting: true, onScreen: false), .waiting)
        // Answered: it works again, or it is over, and leaves no mark of its own.
        XCTAssertEqual(PaneActivity.waiting.following(working: true, waiting: false, onScreen: false), .working)
        XCTAssertEqual(PaneActivity.waiting.following(working: false, waiting: false, onScreen: false), .idle)
        XCTAssertEqual(PaneActivity.waiting.spokenValue, "Waiting for your answer")
    }

    // MARK: - What Claude Code says

    func testTheBusyOneSpeaksForATerminalThatHoldsTwo() {
        XCTAssertEqual(AgentSignals.strongest(nil, .idle), .idle)
        XCTAssertEqual(AgentSignals.strongest(.idle, .busy), .busy)
        XCTAssertEqual(AgentSignals.strongest(.busy, .idle), .busy)
        XCTAssertEqual(AgentSignals.strongest(.waiting, .idle), .waiting)
        XCTAssertEqual(AgentSignals.strongest(.waiting, .busy), .busy)
    }

    func testThePollAnswerCarriesWhatClaudeCodeSays() {
        let answer = RemoteHost.parsePoll("""
        home\t/Users/me
        now\t100
        tmux\t1
        session\tportly-pane_a\t99\t1
        session\tportly-pane_b\t10\t0
        claude\tportly-pane_a\tbusy
        claude\tportly-pane_b\tidle
        claude\tportly-pane_b\twaiting
        claude\t\tbusy
        claude\tportly-tab_c\tsomething-new
        """)
        XCTAssertEqual(answer.agentStatuses, ["portly-pane_a": .busy, "portly-pane_b": .waiting, "portly-tab_c": .idle])
        XCTAssertEqual(answer.sessions.count, 2)
    }

    /// The script the host runs, on files written the way Claude Code writes
    /// them: one line, or indented.
    func testTheHostScriptReadsTheSessionFiles() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("portly-signals-\(UUID().uuidString)")
        let sessions = home.appendingPathComponent(".claude/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let alive = ProcessInfo.processInfo.processIdentifier
        let parent = getppid()
        func write(_ name: String, _ text: String) throws {
            try text.write(to: sessions.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try write("\(alive).json", #"{"pid":\#(alive),"sessionId":"a","cwd":"/x","tmux":"portly-pane_068e52f5:@30.%30","name":"a \"status\" word","status":"busy","statusUpdatedAt":12}"#)
        try write("\(parent).json", "{\n  \"pid\": \(parent),\n  \"tmux\": \"portly-tab_1-b:@1.%1\",\n  \"statusUpdatedAt\": 3,\n  \"status\": \"waiting\",\n  \"waitingFor\": \"dialog open\"\n}\n")
        // No process: left out. Not one of Portly's terminals: left out.
        try write("999999.json", #"{"pid":999999,"tmux":"portly-pane_dead:@1.%1","status":"busy"}"#)
        try write("1.json", #"{"pid":1,"tmux":"work:@1.%1","status":"busy"}"#)
        try write("notes.txt", "status busy")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", AgentSignals.hostScript]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let answer = RemoteHost.parsePoll(String(decoding: data, as: UTF8.self))
        XCTAssertEqual(answer.agentStatuses, ["portly-pane_068e52f5": .busy, "portly-tab_1-b": .waiting])
    }

    func testTheHostScriptSaysNothingWithoutClaudeCode() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("portly-signals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", AgentSignals.hostScript + "\nexit 0\n"]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(data.isEmpty)
    }

    // MARK: - The glyph

    func testTheGlyphGoesThroughItsSilhouettesAndComesBack() {
        let cycle = WorkGlyphFrame.stepDuration * 12
        XCTAssertEqual(WorkGlyphFrame.at(0).silhouette, WorkGlyphSilhouette.all[0])
        XCTAssertEqual(WorkGlyphFrame.at(WorkGlyphFrame.stepDuration * 5).silhouette, WorkGlyphSilhouette.all[5])
        XCTAssertEqual(WorkGlyphFrame.at(cycle).silhouette, WorkGlyphFrame.at(0).silhouette)
        // Every moment draws something that fits its square.
        for step in 0..<96 {
            let frame = WorkGlyphFrame.at(Double(step) * cycle / 96)
            let shapes = frame.shapes(side: 36)
            XCTAssertFalse(shapes.isEmpty)
            for shape in shapes {
                XCTAssertTrue(CGRect(x: -0.5, y: -0.5, width: 37, height: 37).contains(shape.boundingBoxOfPath))
            }
        }
    }

    /// The glyph as the sidebar draws it, at every moment of one cycle. Run
    /// with `PORTLY_SNAPSHOTS=<folder>` to have it written there as a PNG.
    @MainActor
    func testTheGlyphDrawsInClaudesOrange() throws {
        let cycle = WorkGlyphFrame.stepDuration * 12
        let sheet = VStack(alignment: .leading, spacing: 6) {
            ForEach(0..<6, id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(0..<8, id: \.self) { column in
                        WorkGlyph(still: .at(Double(row * 8 + column) * cycle / 48))
                    }
                }
            }
        }
        .padding(10)
        .background(SidebarTheme.ground)
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 4
        let image = try XCTUnwrap(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        var orange = 0
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if colour.redComponent > 0.6, colour.blueComponent < 0.5 { orange += 1 }
            }
        }
        XCTAssertGreaterThan(orange, 500, "the glyphs are drawn")
        if let path = ProcessInfo.processInfo.environment["PORTLY_SNAPSHOTS"], !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("work-glyph.png")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bitmap.representation(using: .png, properties: [:])?.write(to: url)
        }
    }
}
