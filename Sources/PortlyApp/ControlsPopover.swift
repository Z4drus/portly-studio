import AppKit
import SwiftUI

/// Shows a popover hung from the small controls that float over a terminal:
/// the shortcut sheet, the full list of chats, the Git readout, transfers.
///
/// No window of Portly has a toolbar any more, so there is no toolbar item to
/// anchor to. Each window's controls register one small view instead (see
/// `PopoverAnchor`), and whatever asks for a popover, a menu item or a key,
/// gets it under that view in the window that has the keyboard. An AppKit
/// popover, presented from the action itself: a SwiftUI `.popover` would need
/// its state held by the menu that has just closed.
@MainActor
enum ControlsPopover {
    private final class Presenter: NSObject, NSPopoverDelegate {
        var popover: NSPopover?
        var id: String?
        var closedAt: (id: String, date: Date)?

        func popoverDidClose(_ notification: Notification) {
            // The old popover's close animation ends after the new one
            // opened: only the current one may clear the record.
            guard let closing = notification.object as? NSPopover, closing === popover else { return }
            if let id { closedAt = (id, Date()) }
            popover = nil
            id = nil
        }
    }

    private static let presenter = Presenter()
    /// The anchor of each window that has one. Weak: a closed window's view
    /// simply drops out.
    private static let anchors = NSHashTable<NSView>.weakObjects()

    static func register(anchor: NSView) {
        anchors.add(anchor)
    }

    /// Opens `content` under the controls of the window that has the
    /// keyboard, or closes it when it is already open for the same `id`.
    static func toggle<Content: View>(id: String, @ViewBuilder content: () -> Content) {
        if let open = presenter.popover, open.isShown {
            open.performClose(nil)
            if presenter.id == id { return }
        }
        // A transient popover already closed on the mouse-down of this very
        // click; reopening it would turn a toggle into a flicker.
        if let closed = presenter.closedAt, closed.id == id, Date().timeIntervalSince(closed.date) < 0.4 {
            presenter.closedAt = nil
            return
        }
        guard let anchor = anchor() else { return }
        let controller = NSHostingController(rootView: content())
        controller.sizingOptions = [.preferredContentSize]
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = presenter
        presenter.popover = popover
        presenter.id = id
        popover.show(relativeTo: anchor.rect, of: anchor.view, preferredEdge: .minY)
    }

    static func dismiss() {
        presenter.popover?.performClose(nil)
    }

    /// The view this window's controls registered, if it has any on screen.
    static func anchorView(in window: NSWindow) -> NSView? {
        anchors.allObjects.first { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
    }

    /// The controls whose menu was last opened: what that menu's lines open
    /// hangs from the same button, whichever window has the keyboard by then.
    private static weak var lastUsed: NSView?

    static func noteMenuOpened(under anchor: NSView) {
        lastUsed = anchor
    }

    /// Where a popover goes: the controls just used, else those of the
    /// window with the keyboard, else any on screen; failing all that, the
    /// top-right corner of a window, where the controls would be.
    private static func anchor() -> (view: NSView, rect: NSRect)? {
        if let view = lastUsed, view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor {
            lastUsed = nil
            return (view, view.bounds)
        }
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let window, let view = anchorView(in: window) {
            return (view, view.bounds)
        }
        if let view = anchors.allObjects.first(where: { $0.window?.isVisible == true && !$0.isHiddenOrHasHiddenAncestor }) {
            return (view, view.bounds)
        }
        guard let content = window?.contentView else { return nil }
        let top = content.isFlipped ? content.bounds.minY + 30 : content.bounds.maxY - 30
        return (content, NSRect(x: content.bounds.maxX - 48, y: top, width: 40, height: 1))
    }
}

/// Marks where a window's popovers hang from. Laid behind the menu button of
/// the floating controls; it draws nothing and takes no click. The button
/// keeps hold of it through `box`, to hang its own menu from it.
struct PopoverAnchor: NSViewRepresentable {
    /// Hands the view back to whoever placed it.
    final class Box {
        fileprivate(set) weak var view: NSView?
    }

    var box: Box?

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughView()
        box?.view = view
        DispatchQueue.main.async { ControlsPopover.register(anchor: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box?.view = nsView
    }

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
