import AppKit
import SwiftUI
@testable import PortlyApp
import XCTest

/// Hosts what sits under a remote terminal in AppKit, so a layout that throws
/// or collapses is caught here. Run with `PORTLY_SNAPSHOTS=<folder>` to have
/// each state written there as a PNG and look at it.
@MainActor
final class RemoteLinkViewTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("portly-views-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func runtime(_ id: String) -> TerminalPaneRuntime {
        TerminalPaneRuntime(
            id: id, projectID: "p", projectRoot: "/srv/project", kind: .agent, launchCommand: "claude",
            initialTitle: "Claude", fontSize: 13,
            remote: RemoteTerminalTarget(alias: "build-box", sessionName: RemotePane.sessionName(for: id), launch: nil)
        )
    }

    /// A composer that keeps its drafts in a folder of this test's own.
    private func composer(_ id: String) -> RemoteComposer {
        RemoteComposer(
            paneID: id, sessionName: RemotePane.sessionName(for: id),
            store: RemoteDraftStore(url: folder.appendingPathComponent("\(id).json"))
        )
    }

    private func host<V: View>(_ view: V, width: CGFloat, name: String) -> NSHostingView<some View> {
        let host = NSHostingView(rootView: view.frame(width: width).background(Color(nsColor: TerminalTheme.background)))
        host.frame = NSRect(origin: .zero, size: NSSize(width: width, height: host.fittingSize.height))
        host.layoutSubtreeIfNeeded()
        snapshot(host, name: name)
        return host
    }

    private func snapshot(_ view: NSView, name: String) {
        guard let path = ProcessInfo.processInfo.environment["PORTLY_SNAPSHOTS"], !path.isEmpty,
              view.bounds.width > 0, view.bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("\(name).png")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    func testALocalTerminalHasNothingUnderIt() {
        let local = TerminalPaneRuntime(
            id: "local", projectID: "p", projectRoot: "/tmp", kind: .shell, launchCommand: nil,
            initialTitle: "Shell", fontSize: 13
        )
        XCTAssertNil(local.composer)
        let view = host(RemotePaneFooter(runtime: local), width: 700, name: "footer-local")
        XCTAssertEqual(view.fittingSize.height, 0, accuracy: 0.5)
    }

    func testAHealthyRemoteTerminalHasNothingUnderItEither() {
        let pane = runtime("healthy")
        XCTAssertNotNil(pane.composer)
        XCTAssertFalse(pane.isSyncing)
        XCTAssertNil(pane.transfer)
        let view = host(RemotePaneFooter(runtime: pane), width: 700, name: "footer-quiet")
        XCTAssertEqual(view.fittingSize.height, 0, accuracy: 0.5)
    }

    func testTheDraftLaysOutEmptyAndWithText() {
        let pane = runtime("draft")
        let draft = composer("draft")
        draft.open()
        let empty = host(RemoteComposerView(composer: draft, runtime: pane), width: 720, name: "draft-empty")
        XCTAssertGreaterThan(empty.fittingSize.height, 40)

        draft.draft = "Reprends la page d'accueil : le titre passe sur deux lignes en mobile,\net le bouton principal doit rester visible sans défiler."
        let written = host(RemoteComposerView(composer: draft, runtime: pane), width: 720, name: "draft-text")
        XCTAssertGreaterThanOrEqual(written.fittingSize.height, empty.fittingSize.height)
        XCTAssertTrue(draft.canSubmit)
    }

    func testTheStatusLineKeepsOneHeightWhateverItSays() {
        let lost = host(
            RemoteStatusLine(
                tone: .warning, isBusy: true, text: "Connection lost",
                detail: "This terminal keeps running on the host. Type to write your prompt here meanwhile."
            ) { Button("Reconnect") {} },
            width: 720, name: "line-lost"
        )
        let slow = host(
            RemoteStatusLine(
                tone: .quiet, isBusy: false, text: "Slow link",
                detail: "Keys take a moment to come back. ⌘I writes your prompt on this Mac and sends it whole."
            ) { Button("Write Here") {} },
            width: 720, name: "line-slow"
        )
        // Narrow enough that the detail has to give way, not the line.
        let narrow = host(
            RemoteStatusLine(tone: .quiet, isBusy: true, text: "2 prompts waiting for the host", detail: "Sent the moment it answers.") {
                Button("Show") {}
            },
            width: 300, name: "line-narrow"
        )
        XCTAssertEqual(lost.fittingSize.height, 30, accuracy: 0.5)
        XCTAssertEqual(slow.fittingSize.height, 30, accuracy: 0.5)
        XCTAssertEqual(narrow.fittingSize.height, 30, accuracy: 0.5)
    }

    func testAnEmptyDraftCannotBeSent() {
        let draft = composer("empty")
        XCTAssertFalse(draft.canSubmit)
        draft.draft = "  \n "
        XCTAssertFalse(draft.canSubmit)
        draft.submit()
        XCTAssertTrue(draft.outbox.isEmpty)
    }

    func testOpeningAsksForTheKeyboardAndClosingDropsPendingKeys() throws {
        let draft = composer("keys")
        let before = draft.focusRequest
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4
        ))
        draft.open(replaying: event)
        XCTAssertTrue(draft.isOpen)
        XCTAssertGreaterThan(draft.focusRequest, before)
        XCTAssertEqual(draft.takePendingKeys().count, 1)
        XCTAssertTrue(draft.takePendingKeys().isEmpty)

        draft.open(replaying: event)
        draft.close()
        XCTAssertFalse(draft.isOpen)
        XCTAssertTrue(draft.takePendingKeys().isEmpty)
    }

    // MARK: The field, with a keyboard

    private func key(_ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    private func textView(in view: NSView) -> ComposerTextView? {
        if let found = view as? ComposerTextView { return found }
        for child in view.subviews {
            if let found = textView(in: child) { return found }
        }
        return nil
    }

    /// The draft in a window of its own, never shown, with its field found.
    private func window(for draft: RemoteComposer, pane: TerminalPaneRuntime) throws -> (NSWindow, ComposerTextView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: RemoteComposerView(composer: draft, runtime: pane))
        host.frame = window.contentLayoutRect
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, try XCTUnwrap(textView(in: host)))
    }

    func testTypingStaysHereAndShiftReturnBreaksTheLine() throws {
        let pane = runtime("typing")
        let draft = composer("typing")
        draft.open()
        let (window, field) = try window(for: draft, pane: pane)
        defer { window.close() }
        window.makeFirstResponder(field)

        for letter in ["o", "u", "i"] { field.keyDown(with: try key(letter, code: 0)) }
        XCTAssertEqual(draft.draft, "oui")
        field.keyDown(with: try key("\r", code: 36, [.shift]))
        field.keyDown(with: try key("!", code: 0))
        XCTAssertEqual(draft.draft, "oui\n!")
        // Nothing left this Mac: no prompt is on its way.
        XCTAssertTrue(draft.outbox.isEmpty)
        XCTAssertTrue(draft.isOpen)
    }

    func testReturnSendsTheWholeDraftAndEmptiesTheField() throws {
        let pane = runtime("sending")
        let draft = composer("sending")
        draft.open()
        let (window, field) = try window(for: draft, pane: pane)
        defer { window.close() }
        window.makeFirstResponder(field)

        for letter in ["g", "o"] { field.keyDown(with: try key(letter, code: 0)) }
        field.keyDown(with: try key("\r", code: 36))
        XCTAssertEqual(draft.draft, "")
        XCTAssertEqual(draft.outbox.map(\.text), ["go"])
        // The field stays for the next prompt.
        XCTAssertTrue(draft.isOpen)

        // No host is named in the tests: the prompt waits, and can be taken back.
        let waiting = try XCTUnwrap(draft.outbox.first)
        let delivered = expectation(description: "the host was tried")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { delivered.fulfill() }
        wait(for: [delivered], timeout: 3)
        XCTAssertEqual(draft.outbox.map(\.id), [waiting.id])
        XCTAssertFalse(draft.isBeingDelivered(waiting.id))
        draft.recall(waiting.id)
        XCTAssertTrue(draft.outbox.isEmpty)
        XCTAssertEqual(draft.draft, "go")
        draft.forget()
    }

    func testEscapeHandsTheKeyboardBack() throws {
        let pane = runtime("escape")
        let draft = composer("escape")
        draft.open()
        let (window, field) = try window(for: draft, pane: pane)
        defer { window.close() }
        window.makeFirstResponder(field)

        field.keyDown(with: try key("x", code: 7))
        field.keyDown(with: try key("\u{1B}", code: 53))
        XCTAssertFalse(draft.isOpen)
        // What was written is still there when the draft is opened again.
        XCTAssertEqual(draft.draft, "x")
    }

    func testTheShortcutOpensThenFocusesThenCloses() throws {
        let pane = runtime("toggle")
        let draft = composer("toggle")
        // Closed: it opens, and the terminal keeps nothing to do.
        XCTAssertFalse(draft.toggle())
        XCTAssertTrue(draft.isOpen)
        let (window, field) = try window(for: draft, pane: pane)
        defer { window.close() }

        // Open, but the terminal was clicked since: the keyboard comes back.
        window.makeFirstResponder(nil)
        let before = draft.focusRequest
        XCTAssertFalse(draft.toggle())
        XCTAssertTrue(draft.isOpen)
        XCTAssertGreaterThan(draft.focusRequest, before)

        // Open with the keyboard: it closes, and the terminal takes over.
        window.makeFirstResponder(field)
        XCTAssertTrue(draft.toggle())
        XCTAssertFalse(draft.isOpen)
    }

    func testKeysPressedInTheTerminalAreTypedWhenTheFieldAppears() throws {
        let pane = runtime("replay")
        let draft = composer("replay")
        // Typed into a terminal that had lost its link.
        draft.open(replaying: try key("h", code: 4))
        draft.open(replaying: try key("i", code: 34))
        let (window, field) = try window(for: draft, pane: pane)
        defer { window.close() }

        let appeared = expectation(description: "the field took the keyboard")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { appeared.fulfill() }
        wait(for: [appeared], timeout: 3)
        XCTAssertTrue(window.firstResponder === field)
        XCTAssertEqual(draft.draft, "hi")
        XCTAssertTrue(draft.takePendingKeys().isEmpty)
    }

    func testADraftIsKeptWhileItIsWritten() {
        let url = folder.appendingPathComponent("kept.json")
        let store = RemoteDraftStore(url: url)
        let draft = RemoteComposer(paneID: "kept", sessionName: "portly-kept", store: store)
        draft.draft = "à moitié écrit"
        store.flush()
        let again = RemoteComposer(paneID: "kept", sessionName: "portly-kept", store: RemoteDraftStore(url: url))
        XCTAssertEqual(again.draft, "à moitié écrit")

        // A closed pane leaves nothing behind.
        draft.forget()
        store.flush()
        XCTAssertNil(RemoteDraftStore(url: url).entry(for: "kept"))
    }

    // MARK: Lists

    func testWhatAgentsShowedIsListedWithWhatIsGoneGreyedOut() throws {
        let listing = try XCTUnwrap(ShowHistory.parse(#"""
        {"now": 100000, "entries": [
          {"version":1,"id":"a","createdAt":99880,"session":"s","cwd":"/srv/shop","action":"open","audience":"phone",
           "items":[{"kind":"file","path":"/srv/shop/shot final.png","name":"shot final.png","size":3,"available":true}]},
          {"version":1,"id":"b","createdAt":96400,"session":"s","cwd":"/srv/shop","action":"open","audience":"remote",
           "items":[{"kind":"url","url":"http://localhost:3020/tarifs","available":false}]},
          {"version":1,"id":"c","createdAt":10000,"session":"s","cwd":"/srv/a-project-with-quite-a-long-folder-name","action":"download","audience":"phone",
           "items":[{"kind":"folder","path":"/srv/x/exports","name":"exports","available":true},
                    {"kind":"file","path":"/srv/x/invoice.pdf","name":"invoice.pdf","available":false}]}
        ]}
        """#))
        var shown: [String] = []
        let list = host(
            ShownByAgentsList(history: listing, failure: nil, isLoading: false, onRefresh: {}, onShow: { shown.append($0.id) }),
            width: 340, name: "shown-by-agents"
        )
        XCTAssertGreaterThan(list.fittingSize.height, 120)

        let empty = host(
            ShownByAgentsList(history: ShowHistory.Listing(now: 0, entries: []), failure: nil, isLoading: false, onRefresh: {}, onShow: { _ in }),
            width: 340, name: "shown-by-agents-empty"
        )
        XCTAssertLessThan(empty.fittingSize.height, list.fittingSize.height)
        let unreachable = host(
            ShownByAgentsList(
                history: nil, failure: RemoteFailure(message: "The host did not answer in time.", hostUnreachable: true),
                isLoading: true, onRefresh: {}, onShow: { _ in }
            ),
            width: 340, name: "shown-by-agents-unreachable"
        )
        XCTAssertGreaterThan(unreachable.fittingSize.height, 40)
    }

    func testAChatRunningOnThePhoneSaysSoWithoutSqueezingItsTitleOut() {
        let chat = ClaudeChat(
            id: "a", title: "Checkout total and the rounding of the VAT line", lastPrompt: "now fix the rounding",
            lastExchange: Date(timeIntervalSinceNow: -600)
        )
        for place in [ChatHistory.Place.onPhone, .elsewhere, .here, .closed] {
            let row = host(
                ChatHistoryRow(chat: chat, place: place, isHighlighted: false, action: {}),
                width: 388, name: "chat-row-\(place)"
            )
            XCTAssertGreaterThan(row.fittingSize.height, 30)
        }
    }
}
