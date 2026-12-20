import AppKit
import PortlyCore
import SwiftUI

/// The Talvo projects the token can see, to pick the one this Portly project
/// mirrors. Searchable, live ones first.
struct TalvoLinkPicker: View {
    let project: Project

    @ObservedObject private var center = TalvoCenter.shared
    @ObservedObject private var workspace = StudioWorkspace.shared
    @State private var query = ""

    private var matches: [TalvoProject] {
        let needle = TalvoSearch.fold(query)
        let all = center.data.orderedProjects
        guard !needle.isEmpty else { return all }
        return all.filter { TalvoSearch.fold($0.name).contains(needle) || TalvoSearch.fold($0.slug).contains(needle) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                NucleoIconView(.talvo, size: 14)
                    .foregroundStyle(Color.accentColor)
                Text("Link \(project.name) to a Talvo project")
                    .font(PortlyTypography.bodyMedium)
            }
            TextField("Search projects", text: $query)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            if center.data.projects.isEmpty {
                Text(center.connection == .connecting ? "Loading your Talvo projects…" : "No Talvo project is visible to this token.")
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.secondary)
                    .frame(height: 60)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(matches) { talvoProject in
                            Button {
                                workspace.linkTalvoProject(talvoProject.id, to: project.id)
                                ControlsPopover.dismiss()
                                workspace.toggleTalvoPanel(projectID: project.id)
                            } label: {
                                HStack(spacing: 9) {
                                    NucleoIconView(TalvoIcons.glyph(for: talvoProject.icon, fallback: .talvo), size: 13)
                                        .foregroundStyle(Color(hex: talvoProject.color))
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(talvoProject.name)
                                            .font(PortlyTypography.body)
                                            .lineLimit(1)
                                        if let summary = talvoProject.summary, !summary.isEmpty {
                                            Text(summary)
                                                .font(PortlyTypography.metadata)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    TalvoChip(text: talvoProject.status.label, color: talvoProject.status.color)
                                    let open = center.data.openIssueCount(inProject: talvoProject.id)
                                    Text("\(open)")
                                        .font(PortlyTypography.metadata)
                                        .foregroundStyle(.tertiary)
                                        .monospacedDigit()
                                        .frame(minWidth: 20, alignment: .trailing)
                                }
                                .padding(.horizontal, 8)
                                .frame(height: 34)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: min(CGFloat(max(matches.count, 1)) * 36, 300))
            }
            Text("The link is kept in Portly's own files; nothing is written to Talvo.")
                .font(PortlyTypography.metadata)
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(width: 380)
    }
}
