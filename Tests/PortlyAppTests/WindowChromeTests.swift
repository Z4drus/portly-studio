import AppKit
@testable import PortlyApp
import XCTest

/// The main window's three buttons: out of sight until the pointer goes to
/// their corner.
@MainActor
final class WindowChromeTests: XCTestCase {
    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func buttons(of window: NSWindow) -> [NSButton] {
        [.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
    }

    func testTheButtonsShowOnlyWhileThePointerIsInTheirCorner() async throws {
        let window = window()
        let chrome = WindowChrome()
        XCTAssertEqual(buttons(of: window).count, 3)
        XCTAssertTrue(buttons(of: window).allSatisfy { !$0.isHidden })

        chrome.adopt(window)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView), "the content runs to the top edge")
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertFalse(chrome.showsWindowButtons)
        // Hidden outright, not merely see-through: a click in the corner
        // must reach the search field drawn there.
        XCTAssertTrue(buttons(of: window).allSatisfy(\.isHidden))

        chrome.pointerIsInCorner(true)
        XCTAssertTrue(chrome.showsWindowButtons, "the sidebar makes room for them")
        XCTAssertTrue(buttons(of: window).allSatisfy { !$0.isHidden })

        chrome.pointerIsInCorner(false)
        XCTAssertFalse(chrome.showsWindowButtons)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(buttons(of: window).allSatisfy(\.isHidden))

        // Coming back before they have faded keeps them.
        chrome.pointerIsInCorner(true)
        chrome.pointerIsInCorner(false)
        chrome.pointerIsInCorner(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(buttons(of: window).allSatisfy { !$0.isHidden })
        XCTAssertTrue(chrome.showsWindowButtons)
    }

    func testTheCornerCoversTheButtonsAndTheSidebarMakesEnoughRoom() throws {
        let window = window()
        WindowChrome().adopt(window)
        let height = window.frame.height
        for button in buttons(of: window) {
            let frame = button.convert(button.bounds, to: nil)
            XCTAssertLessThanOrEqual(frame.maxX, WindowChrome.buttonsWidth, "the search field steps aside far enough")
            XCTAssertLessThanOrEqual(frame.maxX, WindowChrome.corner.width)
            XCTAssertLessThanOrEqual(height - frame.minY, WindowChrome.corner.height, "the corner reaches below the buttons")
            XCTAssertEqual(height - frame.midY, WindowChrome.buttonsCentre, accuracy: 2, "what shares their strip lines up with them")
        }
    }
}
