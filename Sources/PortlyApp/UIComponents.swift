import PortlyCore
import SwiftUI

/// A compact type system for Portly's dense, utility-first interface.
/// Rounded system faces keep the chrome friendly while technical values stay
/// monospaced and easy to scan.
enum PortlyTypography {
    static let body = Font.system(size: 13, weight: .regular, design: .rounded)
    static let bodyMedium = Font.system(size: 13, weight: .medium, design: .rounded)
    static let project = Font.system(size: 13, weight: .semibold, design: .rounded)
    static let title = Font.system(size: 17, weight: .semibold, design: .rounded)
    static let label = Font.system(size: 10, weight: .semibold, design: .rounded)
    /// A second line of prose under a title, smaller than the body.
    static let caption = Font.system(size: 11.5, weight: .regular, design: .rounded)
    static let metadata = Font.system(size: 10.5, weight: .regular, design: .monospaced)
    static let metric = Font.system(size: 12, weight: .medium, design: .monospaced)

    // The sidebar is a list to glance down, not to read: a size below the
    // rest of the app, so more sessions fit and the terminal keeps the eye.
    /// A session's or a server's name.
    static let sidebarRow = Font.system(size: 12, weight: .regular, design: .rounded)
    static let sidebarRowActive = Font.system(size: 12, weight: .medium, design: .rounded)
    /// A project's name, over its sessions.
    static let sidebarProject = Font.system(size: 11, weight: .semibold, design: .rounded)
    /// The small words of the sidebar: its foot buttons, its hints.
    static let sidebarLabel = Font.system(size: 11, weight: .medium, design: .rounded)
    /// ⌘1…⌘9 beside a session, and counts.
    static let sidebarKey = Font.system(size: 9.5, weight: .medium, design: .rounded)
}

extension ServerState {
    var label: String {
        switch self {
        case .stopped: return "Stopped"
        case .starting: return "Starting"
        case .running: return "Running"
        case .unhealthy: return "Unhealthy"
        case .restarting: return "Restarting"
        case .failed: return "Failed"
        }
    }

    var color: Color {
        switch self {
        case .stopped: return .secondary
        case .starting, .restarting: return .orange
        case .running: return .green
        case .unhealthy: return .yellow
        case .failed: return .red
        }
    }

    /// States that are on their way somewhere else, rather than settled.
    var isSettling: Bool {
        self == .starting || self == .restarting
    }
}

extension ResourcePressure {
    var color: Color {
        switch self {
        case .light: return .green
        case .moderate: return .orange
        case .high: return .red
        }
    }
}

extension MemoryDiagnosticSeverity {
    var color: Color {
        switch self {
        case .healthy: return .green
        case .notice: return .blue
        case .warning: return .orange
        case .critical: return .red
        }
    }

    var icon: AppIcon {
        switch self {
        case .healthy: return .checkCircle
        case .notice: return .info
        case .warning: return .warning
        case .critical: return .warningOctagon
        }
    }
}

/// The standard macOS status dot: a filled circle, nothing more — except while a
/// server is coming up, when it breathes. A settling server is the one thing you
/// most want to read from across the room without parsing text.
struct StatusDot: View {
    let state: ServerState
    var size: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false

    var body: some View {
        Circle()
            .fill(state.color)
            .frame(width: size, height: size)
            .overlay(
                Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5)
            )
            .shadow(color: state.color.opacity(state == .stopped ? 0 : 0.34), radius: 3)
            .opacity(breathing ? 0.4 : 1)
            // Reduced motion keeps the fade, which aids comprehension, and drops
            // the size change, which is movement.
            .scaleEffect(breathing && !reduceMotion ? 0.86 : 1)
            .animation(Motion.state, value: state)
            .animation(breathing ? Motion.pulse : Motion.state, value: breathing)
            .onAppear { syncBreathing() }
            .onChange(of: state) { syncBreathing() }
            .help(state.label)
    }

    private func syncBreathing() {
        guard breathing != state.isSettling else { return }
        breathing = state.isSettling
    }
}

/// Consistent compact status treatment used in server chrome.
struct StatusBadge: View {
    let state: ServerState

    var body: some View {
        HStack(spacing: 7) {
            StatusDot(state: state, size: 8)
            Text(state.label)
                .font(PortlyTypography.bodyMedium)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background {
            Capsule(style: .continuous)
                .fill(state.color.opacity(0.1))
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(state.color.opacity(0.2), lineWidth: 0.75)
        }
        .animation(Motion.state, value: state)
    }
}

/// One button that becomes the other, instead of two buttons that swap places.
/// Keeping a single control means the click target never moves under the cursor
/// and the symbol can cross-dissolve the way every other macOS transport does.
struct StartStopButton: View {
    @ObservedObject var runtime: ServerRuntime
    var symbolSize: CGFloat?

    var body: some View {
        Button {
            if runtime.isRunning {
                runtime.stop()
            } else {
                runtime.start()
            }
        } label: {
            NucleoIconView(runtime.isRunning ? .stop : .play, size: (symbolSize ?? 12) + 1)
                .contentTransition(.opacity)
        }
        .animation(Motion.state, value: runtime.isRunning)
        .disabled(!runtime.isRunning && !runtime.canStart)
        .help(runtime.isRunning ? "Stop" : runtime.canStart ? "Start" : "Install the dependencies first")
    }
}

/// Lets a button switch between two primitive styles without two buttons.
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView

    init<S: PrimitiveButtonStyle>(_ style: S) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View {
        make(configuration)
    }
}

extension Color {
    init(hex: String) {
        var value = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        if value.count == 3 {
            value = value.map { "\($0)\($0)" }.joined()
        }
        var int: UInt64 = 0
        Scanner(string: value).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255
        let g = Double((int >> 8) & 0xFF) / 255
        let b = Double(int & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

extension Date {
    /// "3m", "2h 14m": compact enough for a sidebar row.
    var compactUptime: String {
        let seconds = Int(Date().timeIntervalSince(self))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours < 24 { return remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m" }
        return "\(hours / 24)d \(hours % 24)h"
    }

    /// "now", "3m", "2h", "5d", "3w", "4mo", "2y": how long ago, in one
    /// unit, for a list of commits or events.
    var compactAge: String {
        let seconds = Int(Date().timeIntervalSince(self))
        if seconds < 45 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(max(minutes, 1))m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 7 { return "\(days)d" }
        if days < 30 { return "\(days / 7)w" }
        if days < 365 { return "\(days / 30)mo" }
        return "\(days / 365)y"
    }
}

/// Wraps chips onto as many lines as needed.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
