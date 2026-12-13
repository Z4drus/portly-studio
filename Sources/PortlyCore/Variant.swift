import Foundation

/// Which Portly this process is.
///
/// The same code builds two apps that can run side by side. The local one
/// supervises this Mac, as it always did. The remote one shows the same
/// workspace, but its projects live on another machine: every terminal is a
/// shell on that host, reached over SSH. Each keeps its own identity, settings
/// folder and control port, so neither can disturb the other.
public enum PortlyVariant: String, Sendable {
    case local
    case remote

    /// Resolved once: the environment wins (tests, a binary run from the build
    /// folder), then the bundle the build script stamped, then the name the
    /// command line tool was installed under.
    public static let current: PortlyVariant = resolve(
        environment: ProcessInfo.processInfo.environment,
        bundleValue: Bundle.main.object(forInfoDictionaryKey: infoKey) as? String,
        executableName: URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent
    )

    /// The Info.plist key the build script writes into each app bundle.
    public static let infoKey = "PortlyVariant"
    public static let environmentKey = "PORTLY_VARIANT"

    static func resolve(
        environment: [String: String],
        bundleValue: String?,
        executableName: String
    ) -> PortlyVariant {
        if let named = environment[environmentKey].flatMap(PortlyVariant.init(rawValue:)) { return named }
        if let stamped = bundleValue.flatMap(PortlyVariant.init(rawValue:)) { return stamped }
        return executableName.hasSuffix("-remote") ? .remote : .local
    }

    public var isRemote: Bool { self == .remote }

    /// The name in the Dock, the menu bar and the window title.
    public var appName: String {
        switch self {
        case .local: return "Portly Custom"
        case .remote: return "Portly Remote"
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .local: return "dev.portly.app"
        case .remote: return "dev.portly.remote"
        }
    }

    /// The folder under `~/.config` that holds everything this app writes.
    public var configDirectoryName: String {
        switch self {
        case .local: return "portly"
        case .remote: return "portly-remote"
        }
    }

    /// The loopback port of the control API when the configuration names none.
    public var defaultAPIPort: Int {
        switch self {
        case .local: return 7737
        case .remote: return 7747
        }
    }

    /// The executable inside the app bundle. Different for each app, so a
    /// process search for one never matches the other.
    public var executableName: String {
        switch self {
        case .local: return "Portly"
        case .remote: return "PortlyRemote"
        }
    }

    /// The command line tool that talks to this app.
    public var commandName: String {
        switch self {
        case .local: return "portly"
        case .remote: return "portly-remote"
        }
    }

    /// The launchd label of the launch-at-login agent.
    public var foreverLabel: String {
        switch self {
        case .local: return "dev.portly.forever"
        case .remote: return "dev.portly.remote.forever"
        }
    }
}
