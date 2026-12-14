import AppKit
import XCTest
@testable import PortlyApp
@testable import PortlyCore

/// What a remote terminal does with a link that is slow, away, or just made.
final class RemoteLinkTests: XCTestCase {
    private func bytes(_ text: String) -> ArraySlice<UInt8> {
        ArraySlice(Array(text.utf8))
    }

    // MARK: What the emulator sends on its own

    func testMouseFocusAndAnswersAreReports() {
        let reports = [
            "\u{1B}[<35;40;12M", "\u{1B}[<0;7;3m",      // mouse, SGR
            "\u{1B}[M !!",                               // mouse, original encoding
            "\u{1B}[32;40;12M",                          // mouse, urxvt
            "\u{1B}[I", "\u{1B}[O",                      // focus
            "\u{1B}[?62;22c", "\u{1B}[>0;276;0c",        // device attributes
            "\u{1B}[24;80R", "\u{1B}[0n", "\u{1B}[8;30;100t",
            "\u{1B}[?2026;2$y", "\u{1B}[12;2$y",         // mode reports
            "\u{1B}]11;rgb:0b0b/0d0d/1212\u{1B}\\",      // colour answer
            "\u{1B}P>|SwiftTerm\u{1B}\\",                // version answer
        ]
        for report in reports {
            XCTAssertTrue(TerminalReports.isReport(bytes(report)), report.debugDescription)
        }
    }

    func testKeysAndPastesAreNotReports() {
        let typed = [
            "a", "é", "hello", "\r", "\u{7F}", "\u{1B}",
            "\u{1B}[A", "\u{1B}OA", "\u{1B}[1;5C",       // arrows, with and without modifiers
            "\u{1B}[3~", "\u{1B}[15~", "\u{1B}OP",       // delete, F5, F1
            "\u{1B}b", "\u{1B}\u{7F}",                   // ⌥← and ⌥⌫ as Meta
            "\u{1B}[200~pasted text\u{1B}[201~",
            "\\\r",
        ]
        for keys in typed {
            XCTAssertFalse(TerminalReports.isReport(bytes(keys)), keys.debugDescription)
        }
    }

    func testSilencingTurnsOffEveryReportingModeAndNothingElse() {
        for mode in [1000, 1002, 1003, 1006, 1004] {
            XCTAssertTrue(TerminalReports.silence.contains("\u{1B}[?\(mode)l"), "\(mode)")
        }
        // A paste held back must still arrive as one paste.
        XCTAssertFalse(TerminalReports.silence.contains("2004"))
        // Nothing that would clear or move what is on screen.
        XCTAssertFalse(TerminalReports.silence.contains("1049"))
        XCTAssertFalse(TerminalReports.silence.contains("J"))
    }

    // MARK: The gate

    func testAnOpenGateLetsEverythingThrough() {
        var gate = RemoteInputGate()
        XCTAssertEqual(gate.take(bytes("a")), .pass)
        XCTAssertEqual(gate.take(bytes("\u{1B}[<35;40;12M")), .pass)
        XCTAssertTrue(gate.isEmpty)
    }

    func testAHeldGateKeepsKeysInOrderAndDropsReports() {
        var gate = RemoteInputGate()
        gate.hold()
        XCTAssertEqual(gate.take(bytes("he")), .held)
        XCTAssertEqual(gate.take(bytes("\u{1B}[<35;40;12M")), .dropped)
        XCTAssertEqual(gate.take(bytes("\u{1B}[I")), .dropped)
        XCTAssertEqual(gate.take(bytes("llo\r")), .held)
        XCTAssertEqual(gate.open(), Array("hello\r".utf8))
        XCTAssertFalse(gate.isHolding)
        XCTAssertTrue(gate.isEmpty)
        XCTAssertEqual(gate.take(bytes("x")), .pass)
    }

    func testKeysThatWaitedTooLongAreNotTyped() {
        var gate = RemoteInputGate()
        let start = Date(timeIntervalSince1970: 1_000)
        gate.hold()
        XCTAssertEqual(gate.take(bytes("rm -rf build\r"), now: start), .held)
        XCTAssertEqual(gate.open(now: start.addingTimeInterval(RemoteInputGate.patience + 1)), [])
        // The next ones start a new wait.
        gate.hold()
        XCTAssertEqual(gate.take(bytes("ok"), now: start.addingTimeInterval(100)), .held)
        XCTAssertEqual(gate.open(now: start.addingTimeInterval(101)), Array("ok".utf8))
    }

    func testAHeldGateStopsTakingPastItsCapacity() {
        var gate = RemoteInputGate()
        gate.hold()
        let chunk = ArraySlice([UInt8](repeating: 0x61, count: RemoteInputGate.capacity))
        XCTAssertEqual(gate.take(chunk), .held)
        XCTAssertEqual(gate.take(bytes("b")), .dropped)
        XCTAssertEqual(gate.open().count, RemoteInputGate.capacity)
    }

    func testDiscardingForgetsWhatWaitsButKeepsHolding() {
        var gate = RemoteInputGate()
        gate.hold()
        _ = gate.take(bytes("typed before a password prompt"))
        gate.discard()
        XCTAssertTrue(gate.isHolding)
        XCTAssertEqual(gate.open(), [])
    }

    // MARK: The host's mark

    func testTheMarkIsFoundWholeSplitOrAfterNoise() {
        let mark = RemotePane.readyMarker
        var scanner = TerminalMarkScanner(mark: RemotePane.readyMarker)
        XCTAssertTrue(scanner.sees(bytes(mark)))

        scanner.reset()
        XCTAssertFalse(scanner.sees(bytes("Last login: yesterday\r\n")))
        XCTAssertTrue(scanner.sees(bytes("noise \u{1B}[0m" + mark + "\u{1B}[?1049h")))

        scanner.reset()
        let middle = mark.index(mark.startIndex, offsetBy: 7)
        XCTAssertFalse(scanner.sees(bytes(String(mark[..<middle]))))
        XCTAssertTrue(scanner.sees(bytes(String(mark[middle...]))))

        // An escape in the middle of a false start begins a new try.
        scanner.reset()
        XCTAssertTrue(scanner.sees(bytes("\u{1B}]77" + mark)))
    }

    func testAPasswordPromptIsNotTheMark() {
        var scanner = TerminalMarkScanner(mark: RemotePane.readyMarker)
        XCTAssertFalse(scanner.sees(bytes("me@host's password: ")))
        XCTAssertFalse(scanner.sees(bytes("\u{1B}]0;title\u{07}")))
    }

    func testTheHostScriptSilencesItsLineThenSaysSo() throws {
        let script = RemotePane.attachScript
        let lines = script.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "stty raw -echo 2>/dev/null")
        // The mark the script prints is the one this Mac waits for.
        XCTAssertEqual(lines.dropFirst().first, "printf '\\033]7737;portly-ready\\007'")
        XCTAssertEqual(RemotePane.readyMarker, "\u{1B}]7737;portly-ready\u{07}")
        // A host without tmux gets an ordinary line back before its shell.
        let sane = try XCTUnwrap(script.range(of: "stty sane"))
        let shell = try XCTUnwrap(script.range(of: #"exec "${SHELL:-/bin/sh}" -l"#))
        XCTAssertLessThan(sane.lowerBound, shell.lowerBound)
    }

    // MARK: A slow link

    func testALinkIsSlowAfterTwoSlowAnswersAndQuickAgainAfterTwoQuickOnes() {
        var link = SlowLinkDetector()
        for answer in [0.19, 0.18, 0.6, 0.22] { link.record(answer: answer) }
        XCTAssertFalse(link.isSlow)

        // One slow answer is the host being busy, not the link.
        link.record(answer: 1.6)
        XCTAssertFalse(link.isSlow)
        link.record(answer: 0.2)
        link.record(answer: 1.4)
        XCTAssertFalse(link.isSlow)
        link.record(answer: 1.9)
        XCTAssertTrue(link.isSlow)

        // And one quick answer on a train is still a train.
        link.record(answer: 0.2)
        XCTAssertTrue(link.isSlow)
        link.record(answer: 1.2)
        link.record(answer: 0.21)
        XCTAssertTrue(link.isSlow)
        link.record(answer: 0.2)
        XCTAssertFalse(link.isSlow)
    }

    func testAHostThatStoppedAnsweringIsAwayNotSlow() {
        var link = SlowLinkDetector()
        for answer in [0.2, 2.0, 2.0] { link.record(answer: answer) }
        XCTAssertTrue(link.isSlow)
        link.recordSilence()
        XCTAssertFalse(link.isSlow)
    }

    // MARK: Prompts written on this Mac

    func testDeliveryReadsTheHostsAnswer() {
        func outcome(_ status: Int32, _ stderr: String = "") -> RemotePromptDelivery.Outcome {
            RemotePromptDelivery.outcome(of: RemoteResult(status: status, stdout: "", stderr: stderr))
        }
        XCTAssertEqual(outcome(0), .delivered)
        XCTAssertEqual(outcome(3), .sessionMissing)
        XCTAssertEqual(outcome(255, "ssh: connect to host box port 22: Operation timed out"),
                       .unreachable("ssh: connect to host box port 22: Operation timed out"))
        XCTAssertEqual(outcome(4, "no server running"), .failed("no server running"))
    }

    func testTheDeliveryScriptTakesTheIdBeforeItTypesAnything() throws {
        let script = RemotePromptDelivery.script
        let taken = try XCTUnwrap(script.range(of: #"mkdir "$TAKEN/$ID" 2>/dev/null || exit 0"#))
        let paste = try XCTUnwrap(script.range(of: "paste-buffer"))
        let enter = try XCTUnwrap(script.range(of: "send-keys"))
        XCTAssertLessThan(taken.lowerBound, paste.lowerBound)
        XCTAssertLessThan(paste.lowerBound, enter.lowerBound)
        // A session that is not there is said before the id is taken, so the
        // prompt can still be delivered once it is.
        let missing = try XCTUnwrap(script.range(of: "exit 3"))
        XCTAssertLessThan(missing.lowerBound, taken.lowerBound)
        // Pastes are bracketed when the program asked for it, never typed.
        XCTAssertTrue(script.contains("paste-buffer -p"))
    }

    func testTextAfterPicturesKeepsOffTheLastTag() {
        XCTAssertEqual(RemotePromptDelivery.body(of: PendingPrompt(text: "  fix the header \n")), "fix the header")
        XCTAssertEqual(RemotePromptDelivery.body(of: PendingPrompt(text: "what is this?", pictures: ["/tmp/a.png"])), " what is this?")
        XCTAssertEqual(RemotePromptDelivery.body(of: PendingPrompt(text: "  ", pictures: ["/tmp/a.png"])), "")
    }

    func testAWaitingPromptShowsItsFirstLine() {
        XCTAssertEqual(PendingPrompt(text: "first\nsecond").preview, "first")
        XCTAssertEqual(PendingPrompt(text: "", pictures: ["/a.png", "/b.png"]).preview, "2 pictures")
        let long = PendingPrompt(text: String(repeating: "a", count: 200)).preview
        XCTAssertEqual(long.count, 72)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    func testDraftsAndWaitingPromptsSurviveARelaunch() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-drafts-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("drafts.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let prompt = PendingPrompt(id: "p1", text: "ship it", pictures: ["/host/a.png"], createdAt: Date(timeIntervalSince1970: 10))

        let store = RemoteDraftStore(url: url)
        store.set(RemoteDraftStore.Entry(draft: "half a thought", outbox: [prompt]), for: "pane_a")
        store.set(RemoteDraftStore.Entry(draft: "", outbox: []), for: "pane_b")
        store.flush()

        let reopened = RemoteDraftStore(url: url)
        XCTAssertEqual(reopened.entry(for: "pane_a"), RemoteDraftStore.Entry(draft: "half a thought", outbox: [prompt]))
        // An empty entry is not kept.
        XCTAssertNil(reopened.entry(for: "pane_b"))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.int16Value, 0o600)

        // The last entry gone, the file goes too.
        reopened.set(nil, for: "pane_a")
        reopened.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testOnlyKeysThatTypeOpenADraft() throws {
        func key(_ characters: String, _ flags: NSEvent.ModifierFlags = [], ignoring: String? = nil, code: UInt16 = 0) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: ignoring ?? characters, isARepeat: false, keyCode: code
            ))
        }
        XCTAssertTrue(RemoteComposer.typesText(try key("a")))
        XCTAssertTrue(RemoteComposer.typesText(try key("É", [.shift])))
        XCTAssertTrue(RemoteComposer.typesText(try key("{", [.option], ignoring: "8")))
        // A dead key: nothing yet, the accent to come.
        XCTAssertTrue(RemoteComposer.typesText(try key("", ignoring: "^")))
        XCTAssertFalse(RemoteComposer.typesText(try key("\r", code: 36)))
        XCTAssertFalse(RemoteComposer.typesText(try key("\u{1B}", code: 53)))
        XCTAssertFalse(RemoteComposer.typesText(try key("\u{7F}", code: 51)))
        XCTAssertFalse(RemoteComposer.typesText(try key("\u{F700}", code: 126)))
        XCTAssertFalse(RemoteComposer.typesText(try key("v", [.command])))
        XCTAssertFalse(RemoteComposer.typesText(try key("\u{16}", [.control], ignoring: "v")))
    }

    // MARK: Pictures

    func testPastedPicturesGetASortableNameOfTheirOwn() {
        let date = Date(timeIntervalSince1970: 0)
        let name = RemotePaste.fileName(fileExtension: "png", now: date, salt: "AB12CDEF")
        XCTAssertTrue(name.hasPrefix("paste-"))
        XCTAssertTrue(name.hasSuffix("-ab12.png"))
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(" "))
        XCTAssertNotEqual(RemotePaste.fileName(fileExtension: "png", now: date), RemotePaste.fileName(fileExtension: "png", now: date))
    }

    func testTheUploadLandsOutsideAnyProjectAndClearsOldPastes() {
        let script = RemotePaste.uploadScript
        XCTAssertTrue(script.contains(#"DIR="${XDG_CACHE_HOME:-$HOME/.cache}/portly/pastes""#))
        XCTAssertTrue(script.contains("-mtime +7"))
        XCTAssertTrue(script.contains("umask 077"))
    }

    func testOnlyPictureFilesCountAsPictures() {
        XCTAssertTrue(RemotePasteboard.isPicture(URL(fileURLWithPath: "/tmp/Capture.PNG")))
        XCTAssertTrue(RemotePasteboard.isPicture(URL(fileURLWithPath: "/tmp/photo.heic")))
        XCTAssertFalse(RemotePasteboard.isPicture(URL(fileURLWithPath: "/tmp/notes.txt")))
        XCTAssertFalse(RemotePasteboard.isPicture(URL(fileURLWithPath: "/tmp/archive.zip")))
        XCTAssertFalse(RemotePasteboard.isPicture(URL(fileURLWithPath: "/tmp/folder")))
    }

    func testASmallPictureTravelsAsItIsAndALargeOneLighter() throws {
        func png(side: Int, noisy: Bool) throws -> Data {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32
            ))
            let pixels = try XCTUnwrap(bitmap.bitmapData)
            var seed: UInt32 = 12345
            for index in 0..<(side * side * 4) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                pixels[index] = index % 4 == 3 ? 255 : (noisy ? UInt8(truncatingIfNeeded: seed >> 16) : 40)
            }
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let small = try png(side: 32, noisy: false)
        XCTAssertEqual(RemotePasteboard.slimmed(png: small), RemotePasteboard.Item(data: small, fileExtension: "png"))

        // Noise is what a PNG packs worst: far past the threshold.
        let large = try png(side: 900, noisy: true)
        XCTAssertGreaterThan(large.count, RemotePasteboard.largePicture)
        let slimmed = RemotePasteboard.slimmed(png: large)
        XCTAssertEqual(slimmed.fileExtension, "jpg")
        XCTAssertLessThan(slimmed.data.count, large.count)
    }

    func testCopiedPictureFilesWinOverTheirNamesOnTheClipboard() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("portly-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let picture = folder.appendingPathComponent("shot.gif")
        try Data("GIF89a-not-really".utf8).write(to: picture)
        let note = folder.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: note)

        let board = NSPasteboard(name: NSPasteboard.Name("portly-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        // The Finder puts a copied file's name on the clipboard as text too.
        board.clearContents()
        board.writeObjects([picture as NSURL])
        board.addTypes([.string], owner: nil)
        board.setString("shot.gif", forType: .string)
        let copied = try XCTUnwrap(RemotePasteboard.clip(preferringPictures: false, on: board))
        XCTAssertEqual(RemotePasteboard.items(from: copied).map(\.fileExtension), ["gif"])
        XCTAssertEqual(RemotePasteboard.clip(preferringPictures: true, on: board), copied)

        // One file that is no picture: an ordinary paste.
        board.clearContents()
        board.writeObjects([picture as NSURL, note as NSURL])
        XCTAssertNil(RemotePasteboard.clip(preferringPictures: false, on: board))

        // Text alone: nothing to send, whichever key.
        board.clearContents()
        board.setString("just words", forType: .string)
        XCTAssertNil(RemotePasteboard.clip(preferringPictures: false, on: board))
        XCTAssertNil(RemotePasteboard.clip(preferringPictures: true, on: board))
    }

    func testACopiedPictureIsSentUnlessTextCameWithIt() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 16, bitsPerPixel: 32
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let tiff = try XCTUnwrap(bitmap.tiffRepresentation)
        let board = NSPasteboard(name: NSPasteboard.Name("portly-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        board.clearContents()
        board.setData(png, forType: .png)
        XCTAssertEqual(RemotePasteboard.clip(preferringPictures: false, on: board), .png(png))
        XCTAssertEqual(RemotePasteboard.items(from: .png(png)), [RemotePasteboard.Item(data: png, fileExtension: "png")])

        // A capture some apps only offer as a TIFF travels as a PNG.
        board.clearContents()
        board.setData(tiff, forType: .tiff)
        let clip = try XCTUnwrap(RemotePasteboard.clip(preferringPictures: false, on: board))
        XCTAssertEqual(clip, .tiff(tiff))
        let sent = try XCTUnwrap(RemotePasteboard.items(from: clip).first)
        XCTAssertEqual(sent.fileExtension, "png")
        XCTAssertEqual(Array(sent.data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        // A picture copied from a browser comes with its address: ⌘V pastes
        // the text as any terminal would, ⌃V asks for the picture.
        board.clearContents()
        board.setData(png, forType: .png)
        board.setString("https://example.com/a.png", forType: .string)
        XCTAssertNil(RemotePasteboard.clip(preferringPictures: false, on: board))
        XCTAssertEqual(RemotePasteboard.clip(preferringPictures: true, on: board), .png(png))

        // What is not a picture at all gives nothing to send.
        XCTAssertTrue(RemotePasteboard.items(from: .tiff(Data("nope".utf8))).isEmpty)
    }

    // MARK: The other Portly's Talvo links

    func testLinksOfTheOtherPortlyAreMatchedByName() throws {
        let config = Data(#"""
        {"apiPort": 7737, "projects": [
          {"id": "a", "name": "Shop", "root": "/x", "servers": []},
          {"id": "b", "name": " Blog ", "root": "/y", "servers": []},
          {"id": "c", "name": "Unlinked", "root": "/z", "servers": []}
        ]}
        """#.utf8)
        let studio = Data(#"{"version": 3, "talvoLinks": {"a": "prj_shop", "b": "prj_blog", "gone": "prj_old"}}"#.utf8)
        let links = SiblingTalvoLinks.parse(config: config, studio: studio)
        XCTAssertEqual(links.byName, ["shop": "prj_shop", "blog": "prj_blog"])

        let here = [
            Project(id: "1", name: "shop", root: "/srv/shop"),
            Project(id: "2", name: "Blog", root: "/srv/blog"),
            Project(id: "3", name: "Unlinked", root: "/srv/u"),
            Project(id: "4", name: "Elsewhere", root: "/srv/e"),
        ]
        XCTAssertEqual(links.matching(here, alreadyLinked: []), ["1": "prj_shop", "2": "prj_blog"])
        // A link made by hand here is left alone.
        XCTAssertEqual(links.matching(here, alreadyLinked: ["1"]), ["2": "prj_blog"])
    }

    func testTwoNamesakesLinkedDifferentlyAreNotGuessed() {
        let config = Data(#"{"projects": [{"id": "a", "name": "Site"}, {"id": "b", "name": "site"}, {"id": "c", "name": "Site"}]}"#.utf8)
        let studio = Data(#"{"talvoLinks": {"a": "prj_one", "b": "prj_two", "c": "prj_one"}}"#.utf8)
        XCTAssertTrue(SiblingTalvoLinks.parse(config: config, studio: studio).byName.isEmpty)
    }

    func testFilesThatAreMissingOrUnreadableMeanNoLinks() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/portly-\(UUID().uuidString)")
        XCTAssertEqual(SiblingTalvoLinks.read(configFile: nowhere, studioFile: nowhere), SiblingTalvoLinks())
        XCTAssertEqual(SiblingTalvoLinks.parse(config: Data("not json".utf8), studio: Data("{}".utf8)), SiblingTalvoLinks())
        XCTAssertEqual(SiblingTalvoLinks.parse(config: Data(#"{"projects": []}"#.utf8), studio: Data("{}".utf8)), SiblingTalvoLinks())
    }

    func testTheSiblingOfTheLocalAppIsTheRemoteOne() {
        // The test process is the local variant.
        XCTAssertEqual(TalvoCredentials.sibling, .remote)
    }

    func testTheRemoteApiCanTakeTheTalvoLink() {
        XCTAssertTrue(ControlServer.remoteRoutes.contains("/talvo/adopt"))
        XCTAssertTrue(ControlServer.remoteRoutes.contains("/reconnect"))
        XCTAssertFalse(ControlServer.remoteRoutes.contains("/servers/start"))
    }
}
