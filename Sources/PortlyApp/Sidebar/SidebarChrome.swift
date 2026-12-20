import AppKit
import SwiftUI

/// Whether the sidebar shows and how wide it is. Kept in the user defaults,
/// so the menu, a shortcut and the window all read and write the same thing.
enum SidebarLayout {
    static let hiddenKey = "sidebar.hidden"
    static let widthKey = "sidebar.width"
    static let defaultWidth: Double = 224
    static let widthRange: ClosedRange<Double> = 176...360

    static var isHidden: Bool { UserDefaults.standard.bool(forKey: hiddenKey) }

    static func toggle() {
        UserDefaults.standard.set(!isHidden, forKey: hiddenKey)
    }

    /// ⌘F: the sidebar comes back if it was hidden, and its search field
    /// takes the keyboard.
    static func findProject() {
        if isHidden { UserDefaults.standard.set(false, forKey: hiddenKey) }
        SidebarSearchRequest.shared.isPending = true
    }

    /// How the sidebar slides in and out: fast out of the gate, a soft
    /// landing, the cadence of the rest of the app's motion.
    static let motion = Animation.timingCurve(0.42, 0, 0.12, 1, duration: 0.24)
}

/// Somebody asked for the sidebar's search field. Held until the sidebar is
/// there to answer: it may have to slide back in first.
final class SidebarSearchRequest: ObservableObject {
    static let shared = SidebarSearchRequest()
    @Published var isPending = false
}

/// The sidebar's colours. It is drawn in the terminal's own palette, whatever
/// the system appearance: the session on screen is cut from the terminal's
/// black and runs straight into it, which only reads when the two agree.
enum SidebarTheme {
    static let terminal = Color(nsColor: TerminalTheme.background)
    static let ink = Color(nsColor: TerminalTheme.foreground)
    /// The sidebar's ground: a step above the terminal's black, so the
    /// active session stands out as the darker, deeper one.
    static let ground = Color(.sRGB, red: 0.082, green: 0.094, blue: 0.122, opacity: 1)
    /// The hairlines: between projects, around the active session, and down
    /// the edge the sidebar shares with the terminal.
    static let line = Color(nsColor: TerminalTheme.border).opacity(0.7)

    /// A project's colour as the faint wash behind its name and sessions.
    static func wash(_ hex: String) -> Color {
        Color(hex: hex).opacity(0.085)
    }

    /// A project's colour as ink for its name: lifted towards the text
    /// colour so a dark blue or a deep red still reads on a dark ground.
    static func name(_ hex: String) -> Color {
        let base = NSColor(Color(hex: hex)).usingColorSpace(.sRGB) ?? TerminalTheme.foreground
        return Color(nsColor: base.blended(withFraction: 0.5, of: TerminalTheme.foreground) ?? base)
    }
}

/// What is behind the sidebar: the desktop, blurred and darkened, under a
/// veil of the sidebar's ground. A hint of depth, never a distraction.
struct SidebarGround: View {
    var body: some View {
        BehindWindowBlur()
            .overlay(SidebarTheme.ground.opacity(0.86))
    }
}

private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// One of the small buttons along the foot of the sidebar: a low rounded
/// rectangle, side by side with the others, that opens what it stands for.
struct SidebarFootButton<Label: View>: View {
    static var height: CGFloat { 24 }

    var isOn = false
    let help: String
    let action: () -> Void
    @ViewBuilder let label: Label

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label
                .font(PortlyTypography.sidebarLabel)
                .foregroundStyle(SidebarTheme.ink.opacity(isOn || hovering ? 0.95 : 0.7))
                .padding(.horizontal, 7)
                .frame(minWidth: Self.height, minHeight: Self.height, maxHeight: Self.height)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(isOn ? 0.15 : hovering ? 0.11 : 0.06))
                }
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(SidebarPressStyle())
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .animation(Motion.state, value: isOn)
        .help(help)
    }
}

/// A press reads as a press: 96 %, never smaller.
struct SidebarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(Motion.hover, value: configuration.isPressed)
    }
}
