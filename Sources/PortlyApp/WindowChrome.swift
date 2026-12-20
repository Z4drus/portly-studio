import AppKit
import SwiftUI

/// The main window has no title bar and no toolbar: the sidebar and the
/// terminal run to its very top. The three window buttons stay out of sight
/// until the pointer goes to the corner they live in, the way iTerm keeps a
/// minimal window's chrome away until it is asked for.
///
/// What is on show is held here so the sidebar can make room for the buttons
/// when they come, instead of having them land on its search field.
final class WindowChrome: ObservableObject {
    static let shared = WindowChrome()

    /// True while the close, minimise and zoom buttons are on screen.
    @Published private(set) var showsWindowButtons = false

    /// The corner that brings the buttons back, in points from the window's
    /// top-left.
    static let corner = CGSize(width: 84, height: 34)
    /// The room the three buttons take from the left edge: the zoom button
    /// ends 69 points in.
    static let buttonsWidth: CGFloat = 70
    /// How far below the top edge the buttons' centres sit, for whatever is
    /// drawn in the same strip to line up with them.
    static let buttonsCentre: CGFloat = 16

    private weak var window: NSWindow?
    private var pointerInCorner = false
    private var observers: [NSObjectProtocol] = []

    private static let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    /// Called once the main window exists. Safe to repeat.
    func adopt(_ window: NSWindow) {
        guard self.window !== window else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        self.window = window
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        // The hidden title bar still counts as a safe area, and SwiftUI lets
        // a background reach into it from several views down: a terminal's
        // black painted over the tab strip above it. The window has nothing
        // up there to keep clear of, so its content is told there is none.
        (window.contentView as? SafeAreaFree)?.safeAreaRegions = []
        let center = NotificationCenter.default
        // Full screen has its own bar, which slides in from the top with the
        // buttons on it: they are left alone there.
        observers = [
            center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                self?.apply(animated: false)
            },
            center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                self?.apply(animated: false)
            },
            // AppKit lays the title bar out again when the window changes
            // hands, and puts the buttons back as it does.
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                self?.apply(animated: false)
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                self?.apply(animated: false)
            },
        ]
        apply(animated: false)
    }

    /// The pointer entered or left the corner.
    func pointerIsInCorner(_ inside: Bool) {
        guard pointerInCorner != inside else { return }
        pointerInCorner = inside
        apply(animated: true)
    }

    private var isFullScreen: Bool {
        window?.styleMask.contains(.fullScreen) == true
    }

    private func apply(animated: Bool) {
        guard let window else { return }
        let visible = pointerInCorner || isFullScreen
        if showsWindowButtons != (pointerInCorner && !isFullScreen) {
            showsWindowButtons = pointerInCorner && !isFullScreen
        }
        for kind in Self.buttons {
            guard let button = window.standardWindowButton(kind) else { continue }
            // Hidden outright when out of sight, so a click in the corner
            // goes to what is drawn there and not to an invisible button.
            guard animated else {
                button.alphaValue = visible ? 1 : 0
                button.isHidden = !visible
                continue
            }
            if visible { button.isHidden = false }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                button.animator().alphaValue = visible ? 1 : 0
            } completionHandler: { [weak self, weak button] in
                // The pointer may have come back while they faded.
                guard let self, let button, !(self.pointerInCorner || self.isFullScreen) else { return }
                button.isHidden = true
            }
        }
    }
}

/// A hosting view whose safe area can be turned off: every `NSHostingView`,
/// whatever it hosts.
private protocol SafeAreaFree: AnyObject {
    var safeAreaRegions: SafeAreaRegions { get set }
}

extension NSHostingView: SafeAreaFree {}

/// Finds the window a view ended up in and hands it over, once.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = Reader()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Reader: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// The top-left corner of the main window: tells `WindowChrome` when the
/// pointer is in it. It takes no click; whatever is drawn under it keeps them.
struct WindowButtonsCorner: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Tracker() }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Tracker: NSView {
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            // A rectangle, not a hit test: the pointer is still "in" once it
            // is over the buttons themselves, which sit above this view.
            let next = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            )
            addTrackingArea(next)
            area = next
        }

        override func mouseEntered(with event: NSEvent) {
            WindowChrome.shared.pointerIsInCorner(true)
        }

        override func mouseExited(with event: NSEvent) {
            WindowChrome.shared.pointerIsInCorner(false)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// A stretch of background that moves the window when dragged, and zooms it
/// on a double-click, as a title bar does. With no title bar, the empty parts
/// of the sidebar are what the window is held by.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Handle() }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Handle: NSView {
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                // What a double-click on a title bar does is a system
                // setting: zoom, minimise, or nothing.
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window.performMiniaturize(nil)
                case "None": break
                default: window.performZoom(nil)
                }
                return
            }
            window.performDrag(with: event)
        }
    }
}
