import SwiftUI

/// Renders a `PaneLayout` tree with draggable dividers. Leaves are supplied
/// by the caller so the layout knows nothing about terminals.
struct SplitLayoutView: View {
    let layout: PaneLayout
    let zoomedPaneID: String?
    let onRatioChange: (String, Double) -> Void
    let leaf: (TerminalPaneConfig) -> AnyView

    var body: some View {
        if let zoomedPaneID, let pane = layout.pane(zoomedPaneID) {
            leaf(pane)
        } else {
            node(layout)
        }
    }

    private func node(_ layout: PaneLayout) -> AnyView {
        switch layout {
        case .leaf(let pane):
            return leaf(pane)
        case .split(let id, let axis, let ratio, let first, let second):
            return AnyView(
                SplitNode(
                    id: id,
                    axis: axis,
                    ratio: ratio,
                    onRatioChange: onRatioChange,
                    first: node(first),
                    second: node(second)
                )
            )
        }
    }
}

/// Two children, edge to edge, and the hairline that parts them. The line
/// lights up on hover or drag; its grip reaches a little over both panes.
private struct SplitNode: View {
    let id: String
    let axis: SplitAxis
    let ratio: Double
    let onRatioChange: (String, Double) -> Void
    let first: AnyView
    let second: AnyView

    @State private var dragging = false
    @State private var hovering = false

    /// What the panes give up for the divider: a single point. The grip is
    /// wider and overlaps them.
    private static let gap: CGFloat = 1
    private static let grip: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            let total = axis == .horizontal ? proxy.size.width : proxy.size.height
            let usable = max(0, total - Self.gap)
            let firstLength = (usable * ratio).rounded()
            let secondLength = max(0, usable - firstLength)

            if axis == .horizontal {
                HStack(spacing: 0) {
                    first.frame(width: firstLength)
                    divider(total: total).frame(width: Self.gap).zIndex(1)
                    second.frame(width: secondLength)
                }
            } else {
                VStack(spacing: 0) {
                    first.frame(height: firstLength)
                    divider(total: total).frame(height: Self.gap).zIndex(1)
                    second.frame(height: secondLength)
                }
            }
        }
        .coordinateSpace(name: id)
    }

    /// A hairline in the terminals' own border colour, lit while hovered or
    /// dragged.
    private func divider(total: CGFloat) -> some View {
        let active = dragging || hovering
        return Rectangle()
            .fill(active ? Color.accentColor.opacity(dragging ? 0.8 : 0.5) : Color(nsColor: TerminalTheme.border))
            .overlay {
                resizeGrip(total: total)
                    .frame(
                        width: axis == .horizontal ? Self.grip : nil,
                        height: axis == .vertical ? Self.grip : nil
                    )
            }
            .animation(Motion.hover, value: active)
    }

    /// The invisible area that takes the hover and the drag.
    private func resizeGrip(total: CGFloat) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if inside {
                    (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(id))
                    .onChanged { value in
                        dragging = true
                        let position = axis == .horizontal ? value.location.x : value.location.y
                        guard total > 0 else { return }
                        onRatioChange(id, Double(position / total))
                    }
                    .onEnded { _ in dragging = false }
            )
            .accessibilityLabel(axis == .horizontal ? "Resize panes horizontally" : "Resize panes vertically")
    }
}
