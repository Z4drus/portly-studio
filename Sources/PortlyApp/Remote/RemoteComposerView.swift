import AppKit
import SwiftUI

// MARK: - Under a remote terminal

/// What lies along the bottom of a remote terminal: one quiet line when its
/// link has something to say, and the draft written on this Mac. Nothing at
/// all for a local terminal or a link that simply works.
///
/// Laid over the terminal's last rows rather than under it: making room
/// would resize the terminal, and every resize has the host redraw the whole
/// screen, at the very moment the link is slow. Those rows are where an
/// agent keeps its own prompt, which the draft stands in for. The rest of
/// the screen is never veiled: it stays readable while the host is away.
struct RemotePaneFooter: View {
    @ObservedObject var runtime: TerminalPaneRuntime

    var body: some View {
        if let composer = runtime.composer {
            RemotePaneFooterContent(runtime: runtime, composer: composer)
        }
    }
}

private struct RemotePaneFooterContent: View {
    @ObservedObject var runtime: TerminalPaneRuntime
    @ObservedObject var composer: RemoteComposer
    @ObservedObject private var host = RemoteHost.shared
    /// The slow-link hint shows when the link turns slow, then steps aside:
    /// the header's word and the sidebar go on saying it.
    @State private var hintsSlowLink = false

    private enum Line: Equatable {
        case lost(unreachable: Bool, trying: Bool)
        case sendingPictures(Int)
        case pictureFailed(String)
        case waiting(Int)
        case slow
    }

    /// The one thing worth saying, most pressing first.
    private var line: Line? {
        if case .lost = runtime.remoteLink {
            var unreachable = false
            if case .offline = host.reachability { unreachable = true }
            return .lost(unreachable: unreachable, trying: runtime.isRunning)
        }
        switch runtime.transfer {
        case .sending(let count): return .sendingPictures(count)
        case .failed(let reason): return .pictureFailed(reason)
        case nil: break
        }
        if composer.isOpen { return nil }
        if !composer.outbox.isEmpty { return .waiting(composer.outbox.count) }
        if hintsSlowLink { return .slow }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if let line {
                lineView(line)
                    .transition(.opacity)
            }
            if composer.isOpen {
                RemoteComposerView(composer: composer, runtime: runtime)
                    .transition(.opacity)
            }
        }
        .animation(Motion.state, value: line)
        .animation(Motion.state, value: composer.isOpen)
        .task(id: host.linkIsSlow) {
            guard host.linkIsSlow else {
                hintsSlowLink = false
                return
            }
            hintsSlowLink = true
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { hintsSlowLink = false }
        }
    }

    @ViewBuilder
    private func lineView(_ line: Line) -> some View {
        switch line {
        case .lost(let unreachable, let trying):
            RemoteStatusLine(
                tone: .warning,
                isBusy: trying,
                text: unreachable ? "The host is unreachable" : "Connection lost",
                detail: composer.isOpen
                    ? "This terminal keeps running on the host. What you send goes as soon as it answers."
                    : "This terminal keeps running on the host. Type to write your prompt here meanwhile.",
                help: lostReason
            ) {
                Button("Reconnect") {
                    host.refresh()
                    runtime.reconnect()
                }
                .disabled(trying)
            }
        case .sendingPictures(let count):
            RemoteStatusLine(
                tone: .quiet,
                isBusy: true,
                text: count == 1 ? "Sending the picture to the host…" : "Sending \(count) pictures to the host…",
                detail: "It is pasted here once it is there."
            ) { EmptyView() }
        case .pictureFailed(let reason):
            RemoteStatusLine(
                tone: .warning,
                isBusy: false,
                text: "The picture did not reach the host",
                detail: reason
            ) {
                Button("Dismiss") { runtime.dismissTransfer() }
            }
        case .waiting(let count):
            RemoteStatusLine(
                tone: .quiet,
                isBusy: true,
                text: count == 1 ? "1 prompt waiting for the host" : "\(count) prompts waiting for the host",
                detail: "Sent the moment it answers."
            ) {
                Button("Show") { composer.open() }
            }
        case .slow:
            RemoteStatusLine(
                tone: .quiet,
                isBusy: runtime.isSyncing,
                text: "Slow link",
                detail: "Keys take a moment to come back. ⌘I writes your prompt on this Mac and sends it whole."
            ) {
                Button("Write Here") { composer.open() }
            }
        }
    }

    private var lostReason: String? {
        if case .offline(let reason) = host.reachability { return reason }
        return nil
    }
}

/// One line of chrome under a terminal: a state, a few words, an action.
struct RemoteStatusLine<Actions: View>: View {
    enum Tone {
        case quiet
        case warning
    }

    let tone: Tone
    let isBusy: Bool
    let text: String
    let detail: String
    var help: String?
    @ViewBuilder let actions: Actions

    private var ink: Color { Color(nsColor: TerminalTheme.foreground) }

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .colorScheme(.dark)
                } else {
                    Circle()
                        .fill(tone == .warning ? Color.orange : RemoteTint.color)
                        .frame(width: 6, height: 6)
                }
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)

            Text(text)
                .font(PortlyTypography.bodyMedium)
                .foregroundStyle(tone == .warning ? Color.orange : ink.opacity(0.9))
                .lineLimit(1)
                .layoutPriority(1)
            Text(detail)
                .font(PortlyTypography.caption)
                .foregroundStyle(ink.opacity(0.55))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            // The words give way when the pane is narrow, never the button.
            actions
                .buttonStyle(.bordered)
                .controlSize(.small)
                .colorScheme(.dark)
                .fixedSize()
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: 30)
        // Opaque: it lies over the terminal's last rows.
        .background(Color(nsColor: TerminalTheme.background).overlay(Color.white.opacity(0.035)))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: TerminalTheme.border))
                .frame(height: 1)
        }
        .help(help ?? detail)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - The draft

/// The prompt being written on this Mac, in the terminal's own type, under
/// the terminal it is bound for.
struct RemoteComposerView: View {
    @ObservedObject var composer: RemoteComposer
    @ObservedObject var runtime: TerminalPaneRuntime
    @State private var height: CGFloat = 18

    private var ink: Color { Color(nsColor: TerminalTheme.foreground) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(composer.outbox) { prompt in
                waitingRow(prompt)
            }
            if !composer.pictures.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(composer.pictures.enumerated()), id: \.element.id) { index, picture in
                        pictureChip(picture, number: index + 1)
                    }
                    Spacer(minLength: 0)
                }
            }
            field
            footnote
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(Color(nsColor: TerminalTheme.background))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: TerminalTheme.border))
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Prompt written on this Mac")
    }

    private var field: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("❯")
                .font(Font(runtime.font))
                .foregroundStyle(RemoteTint.color)
                .accessibilityHidden(true)
            ComposerTextEditor(composer: composer, font: runtime.font, height: $height) {
                close()
            }
            .frame(height: height)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.03))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(RemoteTint.color.opacity(0.55), lineWidth: 1)
        }
    }

    private var footnote: some View {
        HStack(spacing: 6) {
            if let notice = composer.notice {
                Text(notice)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else {
                Text("Written on this Mac, sent whole")
                Text("·")
                Text("↩ send")
                Text("·")
                Text("⇧↩ new line")
                Text("·")
                Text("esc back to the terminal")
            }
            Spacer(minLength: 0)
        }
        .font(PortlyTypography.caption)
        .foregroundStyle(ink.opacity(0.42))
        .padding(.horizontal, 2)
    }

    private func waitingRow(_ prompt: PendingPrompt) -> some View {
        let leaving = composer.isBeingDelivered(prompt.id)
        return HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
                .colorScheme(.dark)
                .frame(width: 14, height: 14)
            Text(leaving ? "Sending" : "Waiting for the host")
                .font(PortlyTypography.label)
                .foregroundStyle(ink.opacity(0.6))
                .textCase(.uppercase)
                .kerning(0.4)
            Text(prompt.preview)
                .font(Font(runtime.font))
                .foregroundStyle(ink.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if !leaving {
                Button("Take Back") { composer.recall(prompt.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .colorScheme(.dark)
                    .help("Bring this prompt back into the field, to change it or drop it")
            }
        }
        .padding(.horizontal, 2)
        .frame(height: 22)
    }

    private func pictureChip(_ picture: RemotePicture, number: Int) -> some View {
        HStack(spacing: 5) {
            switch picture.state {
            case .sending:
                ProgressView()
                    .controlSize(.mini)
                    .colorScheme(.dark)
                    .frame(width: 12, height: 12)
            case .ready:
                NucleoIconView(.check, size: 9)
                    .foregroundStyle(RemoteTint.color)
            case .failed:
                NucleoIconView(.warning, size: 10)
                    .foregroundStyle(.orange)
            }
            Text(chipTitle(picture, number: number))
                .font(PortlyTypography.metadata)
                .foregroundStyle(ink.opacity(0.8))
                .lineLimit(1)
            Button {
                composer.removePicture(picture.id)
            } label: {
                NucleoIconView(.xmark, size: 8)
                    .foregroundStyle(ink.opacity(0.6))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Leave this picture out")
            .accessibilityLabel("Remove picture \(number)")
        }
        .padding(.leading, 7)
        .padding(.trailing, 3)
        .frame(height: 22)
        .background(Color.white.opacity(0.06), in: Capsule())
        .help(chipHelp(picture))
    }

    private func chipTitle(_ picture: RemotePicture, number: Int) -> String {
        switch picture.state {
        case .sending: return "Picture \(number), sending…"
        case .ready: return "Picture \(number)"
        case .failed: return "Picture \(number) not sent"
        }
    }

    private func chipHelp(_ picture: RemotePicture) -> String {
        switch picture.state {
        case .sending: return "On its way to the host"
        case .ready(let path): return "On the host at \(path); attached when the prompt is sent"
        case .failed(let reason): return reason
        }
    }

    private func close() {
        composer.close()
        runtime.focus()
    }
}

// MARK: - The field

/// A plain text view with a terminal's manners: Return sends, ⇧Return breaks
/// the line, Escape hands the keyboard back, and a pasted picture is sent to
/// the host instead of being refused.
private struct ComposerTextEditor: NSViewRepresentable {
    @ObservedObject var composer: RemoteComposer
    let font: NSFont
    @Binding var height: CGFloat
    let onClose: () -> Void

    static let maximumLines: CGFloat = 8

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let text = ComposerTextView()
        text.delegate = context.coordinator
        text.isRichText = false
        text.allowsUndo = true
        text.drawsBackground = false
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.font = font
        text.textColor = TerminalTheme.foreground
        text.insertionPointColor = NSColor(srgbRed: 0.49, green: 0.78, blue: 1, alpha: 1)
        text.selectedTextAttributes = [
            .backgroundColor: NSColor(srgbRed: 0.16, green: 0.22, blue: 0.32, alpha: 1),
            .foregroundColor: NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1),
        ]
        text.string = composer.draft
        text.setAccessibilityLabel("Prompt")
        let coordinator = context.coordinator
        text.onPastePictures = { [weak coordinator] preferringPictures in
            coordinator?.pastePictures(preferringPictures: preferringPictures) ?? false
        }
        text.onClose = { [weak coordinator] in coordinator?.parent.onClose() }
        text.onEnterWindow = { [weak coordinator, weak text] in
            guard let text else { return }
            coordinator?.takeKeyboard(text)
        }
        composer.fieldHasKeyboard = { [weak text] in
            guard let text else { return false }
            return text.window?.firstResponder === text
        }
        // The lines wrap to the field's width, which the pane decides: a
        // resized pane means a different height.
        text.postsFrameChangedNotifications = true
        coordinator.frameObservation = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: text, queue: .main
        ) { [weak coordinator, weak text] _ in
            guard let text else { return }
            coordinator?.measure(text)
        }
        scroll.documentView = text
        return scroll
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let observation = coordinator.frameObservation {
            NotificationCenter.default.removeObserver(observation)
        }
        coordinator.frameObservation = nil
        coordinator.parent.composer.fieldHasKeyboard = nil
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? ComposerTextView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self
        if text.font != font { text.font = font }
        if text.string != composer.draft {
            text.string = composer.draft
            text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
        }
        if coordinator.focusSeen != composer.focusRequest {
            coordinator.takeKeyboard(text)
        }
        coordinator.measure(text)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextEditor
        var focusSeen = -1
        var frameObservation: NSObjectProtocol?

        init(_ parent: ComposerTextEditor) {
            self.parent = parent
        }

        /// Become the first responder, then type the keys that were pressed
        /// in the terminal while it could not take them: through the text
        /// view itself, so a dead key and its letter still make an accent.
        func takeKeyboard(_ text: ComposerTextView) {
            guard let window = text.window else { return }
            focusSeen = parent.composer.focusRequest
            if window.firstResponder !== text { window.makeFirstResponder(text) }
            for event in parent.composer.takePendingKeys() {
                text.keyDown(with: event)
            }
        }

        func pastePictures(preferringPictures: Bool) -> Bool {
            guard let clip = RemotePasteboard.clip(preferringPictures: preferringPictures) else { return false }
            parent.composer.attach(clip)
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            if parent.composer.draft != text.string { parent.composer.draft = text.string }
            measure(text)
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if (textView as? ComposerTextView)?.keyFlags.contains(.shift) == true {
                    textView.insertText("\n", replacementRange: textView.selectedRange())
                } else {
                    parent.composer.submit()
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onClose()
                return true
            default:
                return false
            }
        }

        /// As tall as its text, from one line to a few; past that it scrolls.
        func measure(_ text: NSTextView) {
            // Before it has a width, every character would wrap.
            guard let manager = text.layoutManager, let container = text.textContainer,
                  container.size.width > 1 else { return }
            manager.ensureLayout(for: container)
            let line = manager.defaultLineHeight(for: text.font ?? parent.font)
            let wanted = min(max(manager.usedRect(for: container).height, line), line * ComposerTextEditor.maximumLines)
            let next = ceil(wanted)
            guard abs(parent.height - next) > 0.5 else { return }
            let height = parent.$height
            DispatchQueue.main.async { height.wrappedValue = next }
        }
    }
}

final class ComposerTextView: NSTextView {
    /// The clipboard is being pasted: true when it held pictures that were
    /// taken instead. The argument says whether pictures win over text.
    var onPastePictures: ((Bool) -> Bool)?
    var onClose: (() -> Void)?
    var onEnterWindow: (() -> Void)?
    /// The modifiers of the key being handled, for the commands it turns
    /// into: Return sends, ⇧Return does not.
    private(set) var keyFlags: NSEvent.ModifierFlags = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.onEnterWindow?() }
    }

    override func paste(_ sender: Any?) {
        if onPastePictures?(false) == true { return }
        pasteAsPlainText(sender)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // ⌃V is how an agent's own prompt takes a picture.
        if flags == [.control], event.charactersIgnoringModifiers == "v", onPastePictures?(true) == true { return }
        keyFlags = flags
        defer { keyFlags = [] }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // ⌘W would close the window from here: it closes the draft, as it
        // closes the terminal when the terminal has the keyboard.
        if flags == [.command], event.charactersIgnoringModifiers == "w" {
            onClose?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
