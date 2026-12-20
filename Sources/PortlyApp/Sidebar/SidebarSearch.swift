import Foundation
import PortlyCore
import SwiftUI

/// Substring filter for the main-window sidebar. Matching is case-insensitive
/// and ignores surrounding whitespace, same as the Ports screen.
enum SidebarSearch {
    static func isActive(_ query: String) -> Bool {
        !normalized(query).isEmpty
    }

    static func filterProjects(_ projects: [Project], query: String) -> [Project] {
        let needle = normalized(query)
        guard !needle.isEmpty else { return projects }

        return projects.compactMap { project in
            if projectMatches(project, needle: needle) {
                return project
            }

            let servers = project.servers.filter { serverMatches($0, needle: needle) }
            guard !servers.isEmpty else { return nil }

            // Display copy only. Never write this value back to the store.
            var filtered = project
            filtered.servers = servers
            return filtered
        }
    }

    static func firstMatch(projects: [Project], query: String) -> SidebarSearchMatch? {
        guard isActive(query) else { return nil }
        let filtered = filterProjects(projects, query: query)
        guard let project = filtered.first else { return nil }
        if let server = project.servers.first {
            return .server(server.id)
        }
        return .project(project.id)
    }

    /// What the sidebar shows for a query: the listed projects that match,
    /// then the archived ones that match (a search is the only way to a
    /// project that was put away), then the ones open in a window of their
    /// own, to say where they went. With no query the archive and the
    /// windowed projects stay out of the list, as they should.
    static func results(
        listed: [Project],
        archived: [Project],
        detached: [Project] = [],
        query: String
    ) -> SidebarSearchResults {
        guard isActive(query) else { return SidebarSearchResults(listed: listed, archived: []) }
        return SidebarSearchResults(
            listed: filterProjects(listed, query: query),
            archived: filterProjects(archived, query: query),
            detached: filterProjects(detached, query: query)
        )
    }
}

struct SidebarSearchResults: Equatable {
    var listed: [Project]
    var archived: [Project]
    /// Matches open in their own window: shown, never picked by Return.
    var detached: [Project] = []

    var isEmpty: Bool { listed.isEmpty && archived.isEmpty && detached.isEmpty }

    /// Return picks the first listed match, and only then an archived one.
    var first: SidebarSearchMatch? {
        guard let project = listed.first ?? archived.first else { return nil }
        if let server = project.servers.first { return .server(server.id) }
        return .project(project.id)
    }
}

extension SidebarSearch {
    private static func projectMatches(_ project: Project, needle: String) -> Bool {
        contains(project.name, needle)
            || contains((project.root as NSString).lastPathComponent, needle)
    }

    private static func serverMatches(_ server: ServerConfig, needle: String) -> Bool {
        if contains(server.name, needle) || contains(server.command, needle) {
            return true
        }
        guard let port = server.port else { return false }
        return String(port).contains(needle) || contains("localhost:\(port)", needle)
    }

    private static func contains(_ value: String, _ needle: String) -> Bool {
        value.lowercased().contains(needle)
    }

    private static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

enum SidebarSearchMatch: Equatable {
    case project(String)
    case server(String)
}

/// The sidebar's search: a small pill at its very top. Typing narrows the
/// list to the projects that match, the archived ones included, which is the
/// only way to them; picking anything empties the field again.
struct SidebarSearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    var onSubmit: () -> Void

    static let height: CGFloat = 24

    var body: some View {
        HStack(spacing: 5) {
            NucleoIconView(.search, size: 10.5)
                .foregroundStyle(SidebarTheme.ink.opacity(0.45))
                .accessibilityHidden(true)

            TextField("Search", text: $text)
                .textFieldStyle(.plain)
                .font(PortlyTypography.sidebarRow)
                .foregroundStyle(SidebarTheme.ink)
                .focused(focused)
                .onSubmit(onSubmit)
                .accessibilityLabel("Search projects and servers")
                .accessibilityHint(
                    "Filters the sidebar by project, server, command, or port, archived projects included. Press Return to open the first match."
                )

            if SidebarSearch.isActive(text) {
                Button {
                    text = ""
                    focused.wrappedValue = true
                } label: {
                    NucleoIconView(.xmarkCircle, size: 11)
                        .foregroundStyle(SidebarTheme.ink.opacity(0.4))
                        .frame(width: 18, height: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, SidebarSearch.isActive(text) ? 3 : 9)
        .frame(height: Self.height)
        .background(Color.white.opacity(focused.wrappedValue ? 0.1 : 0.065), in: Capsule(style: .continuous))
        .animation(Motion.hover, value: focused.wrappedValue)
        .help("Find a project by name, archived ones included (⌘F)")
    }
}
