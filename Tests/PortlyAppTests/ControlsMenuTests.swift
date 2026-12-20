import AppKit
@testable import PortlyApp
import SwiftUI
import XCTest

/// The menu under a terminal's third round button, built as AppKit will show it.
@MainActor
final class ControlsMenuTests: XCTestCase {
    func testLinesBecomeMenuItemsThatRunTheirClosures() throws {
        var ran: [String] = []
        let menu = ControlsMenu.build([
            .action("New Session", shortcut: .command("n")) { ran.append("new") },
            .action("Talvo · Shop", subtitle: "3 open issues", isOn: true) { ran.append("talvo") },
            .separator,
            .heading("Today"),
            .note("Asking the host…"),
            .action("Running elsewhere", isEnabled: false) { ran.append("never") },
        ])
        XCTAssertEqual(menu.items.map(\.title), ["New Session", "Talvo · Shop", "", "Today", "Asking the host…", "Running elsewhere"])
        XCTAssertTrue(menu.items[2].isSeparatorItem)

        // The shortcut is shown; the keys themselves belong to the menu bar.
        XCTAssertEqual(menu.items[0].keyEquivalent, "n")
        XCTAssertEqual(menu.items[0].keyEquivalentModifierMask, .command)
        XCTAssertEqual(menu.items[1].state, .on)
        XCTAssertEqual(menu.items[0].state, .off)
        XCTAssertFalse(menu.items[4].isEnabled, "a note is only read")
        XCTAssertFalse(menu.items[5].isEnabled)

        for index in [0, 1] {
            let item = menu.items[index]
            XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        XCTAssertEqual(ran, ["new", "talvo"])
    }

    func testASubmenuIsFilledWhenItOpensAndAgainWhenNewerLinesCome() throws {
        var asked = 0
        var deliver: (([ControlsMenuItem]) -> Void)?
        let menu = ControlsMenu.build([
            .submenu(
                "Chat History",
                items: {
                    asked += 1
                    return [.note("Reading the conversations…")]
                },
                refresh: { deliver = $0 }
            ),
        ])
        let submenu = try XCTUnwrap(menu.items.first?.submenu)
        XCTAssertTrue(submenu.items.isEmpty, "nothing is read before the pointer rests on the line")

        // What AppKit does as the submenu opens.
        submenu.delegate?.menuNeedsUpdate?(submenu)
        submenu.delegate?.menuWillOpen?(submenu)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(submenu.items.map(\.title), ["Reading the conversations…"])

        // The host answers while it is still open: the lines are replaced.
        var resumed: [String] = []
        try XCTUnwrap(deliver)([
            .heading("Today"),
            .action("Refonte de la sidebar", subtitle: "11:42") { resumed.append("sidebar") },
        ])
        XCTAssertEqual(submenu.items.map(\.title), ["Today", "Refonte de la sidebar"])
        let chat = submenu.items[1]
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(chat.action), to: chat.target, from: chat))
        XCTAssertEqual(resumed, ["sidebar"])

        // Closed, a late answer changes nothing.
        submenu.delegate?.menuDidClose?(submenu)
        try XCTUnwrap(deliver)([.note("late")])
        XCTAssertEqual(submenu.items.map(\.title), ["Today", "Refonte de la sidebar"])
    }

    /// Run with `PORTLY_SNAPSHOTS=<folder>` to have the sheet written there
    /// as a PNG and look at it.
    func testTheShortcutSheetFitsUnderTheControlsOfASmallWindow() {
        let host = NSHostingView(rootView: ShortcutsHelpPopover().background(Color(white: 0.13)).environment(\.colorScheme, .dark))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 640, accuracy: 1)
        // A 13-inch screen leaves about 850 points under the menu bar.
        XCTAssertLessThan(host.fittingSize.height, 520)

        guard let path = ProcessInfo.processInfo.environment["PORTLY_SNAPSHOTS"], !path.isEmpty,
              let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("shortcuts.png")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    func testTheSidebarSwitchIsOneSettingEveryoneReads() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: SidebarLayout.hiddenKey)
        defer { defaults.set(previous, forKey: SidebarLayout.hiddenKey) }

        defaults.set(false, forKey: SidebarLayout.hiddenKey)
        XCTAssertFalse(SidebarLayout.isHidden)
        SidebarLayout.toggle()
        XCTAssertTrue(SidebarLayout.isHidden)
        SidebarLayout.toggle()
        XCTAssertFalse(SidebarLayout.isHidden)
        XCTAssertTrue(SidebarLayout.widthRange.contains(SidebarLayout.defaultWidth))
    }
}
