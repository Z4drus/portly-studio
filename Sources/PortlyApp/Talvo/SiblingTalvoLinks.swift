import Foundation
import PortlyCore

/// The Talvo links of the other Portly on this Mac, by project name.
///
/// Read straight from its two settings files, which are plain JSON and may
/// be missing, older or newer than this build: only the three fields needed
/// are looked at, and anything unexpected reads as "no links".
struct SiblingTalvoLinks: Equatable {
    /// Talvo project id by project name, lowercased and trimmed.
    var byName: [String: String] = [:]

    private struct ConfigFile: Decodable {
        struct Entry: Decodable {
            var id: String
            var name: String
        }
        var projects: [Entry]
    }

    private struct StudioFile: Decodable {
        var talvoLinks: [String: String]?
    }

    static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func read(configFile: URL, studioFile: URL) -> SiblingTalvoLinks {
        guard let configData = try? Data(contentsOf: configFile),
              let studioData = try? Data(contentsOf: studioFile) else { return SiblingTalvoLinks() }
        return parse(config: configData, studio: studioData)
    }

    static func parse(config: Data, studio: Data) -> SiblingTalvoLinks {
        let decoder = JSONDecoder()
        guard let projects = try? decoder.decode(ConfigFile.self, from: config).projects,
              let links = try? decoder.decode(StudioFile.self, from: studio).talvoLinks else { return SiblingTalvoLinks() }
        var result = SiblingTalvoLinks()
        var ambiguous: Set<String> = []
        for project in projects {
            guard let talvoID = links[project.id] else { continue }
            let name = key(project.name)
            guard !name.isEmpty, !ambiguous.contains(name) else { continue }
            // Two projects of one name linked to different things: neither
            // can be told from the other by name.
            if let existing = result.byName[name], existing != talvoID {
                result.byName.removeValue(forKey: name)
                ambiguous.insert(name)
            } else {
                result.byName[name] = talvoID
            }
        }
        return result
    }

    /// The links to add: one per project that has a namesake linked over
    /// there and no link of its own here.
    func matching(_ projects: [Project], alreadyLinked: Set<String>) -> [String: String] {
        var adopted: [String: String] = [:]
        for project in projects where !alreadyLinked.contains(project.id) {
            if let talvoID = byName[Self.key(project.name)] { adopted[project.id] = talvoID }
        }
        return adopted
    }
}
