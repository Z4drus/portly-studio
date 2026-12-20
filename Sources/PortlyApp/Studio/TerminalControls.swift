import AppKit
import SwiftUI

// MARK: - The floating buttons

/// The only chrome a terminal has: three small round buttons floating over
/// its top-right corner. Close, start over, and a menu that holds everything
/// else. No header, no toolbar: the terminal is what the window is for.
struct TerminalControls: View {
    var closeHelp = "Close this terminal (⌘W)"
    var restartHelp = "Start a new chat in this terminal"
    let onClose: () -> Void
    let onRestart: () -> Void
    /// Built when the menu is opened, so it always says how things are now.
    let menu: () -> [ControlsMenuItem]
    /// Called when the pointer reaches the menu button: the moment to get
    /// ready what the menu will list.
    var onMenuHover: () -> Void = {}

    var body: some View {
        HStack(spacing: 5) {
            ControlButton(help: closeHelp, action: onClose) {
                NucleoIconView(.xmark, size: 8)
            }
            ControlButton(help: restartHelp, action: onRestart) {
                NucleoIconView(.restart, size: 9.5)
            }
            ControlMenuButton(menu: menu, onHover: onMenuHover)
        }
    }
}

/// One round button: a faint disc of the terminal's own black, so it reads
/// over text without boxing it in, brighter under the pointer.
struct ControlButton<Glyph: View>: View {
    static var diameter: CGFloat { 20 }

    let help: String
    let action: () -> Void
    @ViewBuilder let glyph: Glyph

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ControlDisc(hovering: hovering) { glyph }
        }
        .buttonStyle(ControlPressStyle())
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The disc itself, shared by the buttons and the menu.
struct ControlDisc<Glyph: View>: View {
    let hovering: Bool
    @ViewBuilder let glyph: Glyph

    var body: some View {
        glyph
            .foregroundStyle(Color(nsColor: TerminalTheme.foreground).opacity(hovering ? 1 : 0.62))
            .frame(width: ControlButton<EmptyView>.diameter, height: ControlButton<EmptyView>.diameter)
            .background {
                Circle()
                    .fill(Color(nsColor: TerminalTheme.background).opacity(0.72))
                    .overlay(Circle().fill(Color.white.opacity(hovering ? 0.2 : 0.09)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5))
            }
            // Larger than the disc: a small target is a missed click.
            .contentShape(Circle().inset(by: -2.5))
    }
}

/// A press reads as a press: 96 %, never smaller.
private struct ControlPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(Motion.hover, value: configuration.isPressed)
    }
}

/// The menu button: two small arrows, and a native menu under it. The view
/// behind it is also where this window's popovers hang from.
private struct ControlMenuButton: View {
    let menu: () -> [ControlsMenuItem]
    let onHover: () -> Void

    @State private var hovering = false
    @State private var anchor = PopoverAnchor.Box()

    var body: some View {
        Button {
            ControlsMenu.present(menu(), under: anchor.view)
        } label: {
            ControlDisc(hovering: hovering) {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
        }
        .buttonStyle(ControlPressStyle())
        .background(PopoverAnchor(box: anchor))
        .onHover { inside in
            hovering = inside
            if inside { onHover() }
        }
        .animation(Motion.hover, value: hovering)
        .help("Everything else: chats, panels, shortcuts")
        .accessibilityLabel("More")
    }
}

// MARK: - The menu

/// One line of the controls' menu.
enum ControlsMenuItem {
    case action(
        _ title: String,
        subtitle: String? = nil,
        shortcut: ControlsMenuShortcut? = nil,
        isOn: Bool = false,
        isEnabled: Bool = true,
        action: () -> Void
    )
    /// A menu that opens beside the line when the pointer rests on it. Its
    /// lines are asked for when it opens; `refresh` may hand over a newer
    /// list a moment later, which replaces them while it is still open.
    case submenu(
        _ title: String,
        items: () -> [ControlsMenuItem],
        refresh: ((@escaping ([ControlsMenuItem]) -> Void) -> Void)? = nil
    )
    /// A line that only says something.
    case note(String)
    case heading(String)
    case separator
}

/// A shortcut shown beside a line. Shown only: the keys themselves belong to
/// the menu bar, which has the same commands.
struct ControlsMenuShortcut {
    var key: String
    var modifiers: NSEvent.ModifierFlags = .command

    static func command(_ key: String) -> ControlsMenuShortcut { ControlsMenuShortcut(key: key) }
    static func shiftCommand(_ key: String) -> ControlsMenuShortcut {
        ControlsMenuShortcut(key: key, modifiers: [.command, .shift])
    }
    static func optionCommand(_ key: String) -> ControlsMenuShortcut {
        ControlsMenuShortcut(key: key, modifiers: [.command, .option])
    }
    static func controlCommand(_ key: String) -> ControlsMenuShortcut {
        ControlsMenuShortcut(key: key, modifiers: [.command, .control])
    }
}

/// Builds an `NSMenu` out of `ControlsMenuItem`s and shows it under the
/// controls of the window that has the keyboard.
///
/// A menu of AppKit's own rather than a drawn one: it opens at once, its
/// submenus follow the pointer the way every other menu on the Mac does, and
/// it never has to be styled to keep up with the system.
@MainActor
enum ControlsMenu {
    /// `anchor` is the view behind the button that was pressed.
    static func present(_ items: [ControlsMenuItem], under anchor: NSView?) {
        guard let anchor, anchor.window != nil else { return }
        ControlsPopover.noteMenuOpened(under: anchor)
        let menu = build(items)
        // Right edges aligned: the button sits at the window's edge, and a
        // menu that started at its left would hang out over the next app.
        let origin = NSPoint(x: anchor.bounds.maxX - menu.size.width, y: anchor.isFlipped ? anchor.bounds.maxY + 5 : -5)
        menu.popUp(positioning: nil, at: origin, in: anchor)
    }

    static func build(_ items: [ControlsMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        fill(menu, with: items)
        return menu
    }

    fileprivate static func fill(_ menu: NSMenu, with items: [ControlsMenuItem]) {
        menu.removeAllItems()
        for item in items {
            switch item {
            case .action(let title, let subtitle, let shortcut, let isOn, let isEnabled, let action):
                let entry = ClosureMenuItem(title: title, handler: action)
                if let subtitle, #available(macOS 14.4, *) { entry.subtitle = subtitle }
                if let shortcut {
                    entry.keyEquivalent = shortcut.key
                    entry.keyEquivalentModifierMask = shortcut.modifiers
                }
                entry.state = isOn ? .on : .off
                entry.isEnabled = isEnabled
                menu.addItem(entry)
            case .submenu(let title, let items, let refresh):
                let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                let filler = SubmenuFiller(items: items, refresh: refresh)
                submenu.delegate = filler
                // The menu does not keep its delegate alive; the item does.
                entry.representedObject = filler
                entry.submenu = submenu
                menu.addItem(entry)
            case .note(let text):
                let entry = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                entry.isEnabled = false
                menu.addItem(entry)
            case .heading(let text):
                if #available(macOS 14.0, *) {
                    menu.addItem(NSMenuItem.sectionHeader(title: text))
                } else {
                    let entry = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                    entry.isEnabled = false
                    menu.addItem(entry)
                }
            case .separator:
                menu.addItem(.separator())
            }
        }
    }
}

/// A menu line that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    @objc private func run() {
        handler()
    }
}

/// Fills a submenu when it is about to open, and again if newer lines come
/// while it is.
private final class SubmenuFiller: NSObject, NSMenuDelegate {
    private let items: () -> [ControlsMenuItem]
    private let refresh: ((@escaping ([ControlsMenuItem]) -> Void) -> Void)?
    private weak var openMenu: NSMenu?

    init(items: @escaping () -> [ControlsMenuItem], refresh: ((@escaping ([ControlsMenuItem]) -> Void) -> Void)?) {
        self.items = items
        self.refresh = refresh
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated { ControlsMenu.fill(menu, with: items()) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        refresh? { [weak self] fresh in
            MainActor.assumeIsolated {
                guard let menu = self?.openMenu else { return }
                ControlsMenu.fill(menu, with: fresh)
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        openMenu = nil
    }
}

// MARK: - Past chats, kept at hand

/// The past conversations of each project, as last read, so the menu can list
/// them the moment it opens. Read again when a session comes on screen and
/// when the pointer reaches the menu button.
@MainActor
final class ChatHistoryStore {
    static let shared = ChatHistoryStore()

    struct Listing {
        var chats: [ClaudeChat]
        /// Conversations some Claude Code process runs right now.
        var running: Set<String>
        /// Conversations in the middle of a turn on a phone.
        var onPhone: Set<String>
        var failure: RemoteFailure?
    }

    private var listings: [String: Listing] = [:]
    private var loading: [String: Task<Listing, Never>] = [:]

    func listing(forRoot root: String) -> Listing? {
        listings[root]
    }

    /// Reads the project's conversations again. Several askers at once share
    /// one reading.
    @discardableResult
    func refresh(root: String) async -> Listing {
        if let running = loading[root] { return await running.value }
        let task = Task { await Self.read(root: root) }
        loading[root] = task
        let listing = await task.value
        loading[root] = nil
        // A failed reading does not wipe a list that was good.
        if listing.failure == nil || listings[root] == nil { listings[root] = listing }
        return listing
    }

    private static func read(root: String) async -> Listing {
        if Workplace.isRemote {
            switch await RemoteChats.list(projectRoot: root) {
            case .success(let found):
                return Listing(chats: found.chats, running: found.running, onPhone: found.onPhone, failure: nil)
            case .failure(let problem):
                return Listing(chats: [], running: [], onPhone: [], failure: problem)
            }
        }
        let found = await Task.detached(priority: .userInitiated) {
            (chats: ClaudeChats.list(projectRoot: root), running: ClaudeChats.runningConversationIDs())
        }.value
        return Listing(chats: found.chats, running: found.running, onPhone: [], failure: nil)
    }
}
