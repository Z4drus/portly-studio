import SwiftUI

/// The shortcut cheat sheet, from the menu of the round buttons: a few short
/// groups, keycaps drawn like the keyboard, nothing else. Splitting, zooming
/// and walking the sessions have no button anywhere: this is where they are
/// learnt.
struct ShortcutsHelpPopover: View {
    private struct Row {
        let title: String
        let keys: [String]
    }

    private struct Group {
        let title: String
        let rows: [Row]
    }

    private let groups: [Group] = [
        Group(title: "Sessions", rows: [
            Row(title: "New session", keys: ["⌘", "N"]),
            Row(title: "Jump to a session", keys: ["⌘", "1", "…", "⌘", "9"]),
            Row(title: "Next / previous", keys: ["⇧", "⌘", "]", "·", "⇧", "⌘", "["]),
            Row(title: "Find a project", keys: ["⌘", "F"]),
            Row(title: "Show or hide the sidebar", keys: ["⌃", "⌘", "S"]),
        ]),
        Group(title: "Terminals", rows: [
            Row(title: "Split right", keys: ["⌘", "D"]),
            Row(title: "Split left", keys: ["⌥", "⌘", "D"]),
            Row(title: "Split down", keys: ["⇧", "⌘", "D"]),
            Row(title: "New shell terminal", keys: ["⌘", "T"]),
            Row(title: "New agent terminal", keys: ["⇧", "⌘", "T"]),
            Row(title: "Next / previous", keys: ["⌘", "]", "·", "⌘", "["]),
            Row(title: "Zoom the terminal", keys: ["⇧", "⌘", "↩"]),
            Row(title: "Start over (new chat)", keys: ["⇧", "⌘", "R"]),
            Row(title: "Clear terminal", keys: ["⌘", "K"]),
            Row(title: "Close terminal", keys: ["⌘", "W"]),
        ]),
        Group(title: "Panels", rows: [
            Row(title: "Quick terminal", keys: ["⌘", "J"]),
            Row(title: "Environment files", keys: ["⇧", "⌘", "E"]),
            Row(title: "Things to-dos", keys: ["⌥", "⌘", "T"]),
        ] + (Workplace.isRemote
            ? [
                Row(title: "Write a prompt on this Mac", keys: ["⌘", "I"]),
                Row(title: "Paste a picture", keys: ["⌃", "V"]),
            ]
            : [])),
        Group(title: "Free terminal", rows: [
            Row(title: "New tab", keys: ["⌘", "T"]),
            Row(title: "Close tab", keys: ["⌘", "W"]),
            Row(title: "Next / previous", keys: ["⌘", "]", "·", "⌘", "["]),
        ]),
    ]

    /// Two columns of two groups, so the sheet stays wider than tall and
    /// fits under the controls on a small screen.
    private var columns: [[Group]] {
        [[groups[0], groups[2]], [groups[1], groups[3]]]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                NucleoIconView(.keyboard, size: 14)
                    .foregroundStyle(Color.accentColor)
                Text("Keyboard shortcuts")
                    .font(PortlyTypography.bodyMedium)
            }

            HStack(alignment: .top, spacing: 28) {
                ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(column, id: \.title) { group in
                            groupView(group)
                        }
                    }
                    .frame(width: 290, alignment: .leading)
                }
            }

            Text("Drop files anywhere on a project to copy them to its root. Splitting, zooming and jumping between sessions have no button: they live here.")
                .font(PortlyTypography.metadata)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 640)
    }

    private func groupView(_ group: Group) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(group.title.uppercased())
                .font(PortlyTypography.label)
                .foregroundStyle(.tertiary)
                .kerning(0.6)
            ForEach(group.rows, id: \.title) { row in
                HStack(spacing: 10) {
                    Text(row.title)
                        .font(PortlyTypography.body)
                        .lineLimit(1)
                    Spacer(minLength: 12)
                    HStack(spacing: 3) {
                        ForEach(Array(row.keys.enumerated()), id: \.offset) { _, key in
                            if key == "·" || key == "…" {
                                Text(key == "·" ? "or" : "to")
                                    .font(PortlyTypography.metadata)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 2)
                                    .fixedSize()
                            } else {
                                KeyCap(key)
                            }
                        }
                    }
                    .fixedSize()
                }
            }
        }
    }
}

/// A key drawn as a keycap: light face, hairline edge, a shadow that reads as
/// the key's thickness.
struct KeyCap: View {
    let label: String

    init(_ label: String) { self.label = label }

    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .monospacedDigit()
            .frame(minWidth: 12)
            .padding(.horizontal, 5)
            .frame(height: 21)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                    .shadow(color: .black.opacity(0.18), radius: 0, y: 1)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1))
            }
            .accessibilityLabel(label)
    }
}
