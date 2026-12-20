import Foundation
import PortlyCore
import XCTest
@testable import PortlyApp

final class PaneLayoutTests: XCTestCase {
    private func pane(_ id: String) -> TerminalPaneConfig {
        TerminalPaneConfig(id: id, kind: .shell)
    }

    func testSplitAddsASiblingNextToTheTarget() {
        let layout = PaneLayout.leaf(pane("a"))
            .splitting("a", axis: .horizontal, adding: pane("b"))
        XCTAssertEqual(layout.paneIDs, ["a", "b"])
        guard case .split(_, let axis, let ratio, _, _) = layout else {
            return XCTFail("expected a split")
        }
        XCTAssertEqual(axis, .horizontal)
        XCTAssertEqual(ratio, 0.5)
    }

    func testSplittingBeforePutsTheNewTerminalOnTheLeft() {
        let layout = PaneLayout.leaf(pane("a"))
            .splitting("a", axis: .horizontal, adding: pane("b"), before: true)
        XCTAssertEqual(layout.paneIDs, ["b", "a"])

        let nested = layout.splitting("a", axis: .horizontal, adding: pane("c"), before: true)
        XCTAssertEqual(nested.paneIDs, ["b", "c", "a"], "the new pane lands right before its target")
    }

    func testRemovingCollapsesASingleChildSplit() {
        let layout = PaneLayout.leaf(pane("a"))
            .splitting("a", axis: .horizontal, adding: pane("b"))
            .splitting("b", axis: .vertical, adding: pane("c"))
        XCTAssertEqual(layout.paneIDs, ["a", "b", "c"])

        let withoutB = layout.removing("b")
        XCTAssertEqual(withoutB?.paneIDs, ["a", "c"])

        let onlyA = withoutB?.removing("c")
        guard case .leaf(let remaining)? = onlyA else {
            return XCTFail("expected the tree to collapse to a leaf")
        }
        XCTAssertEqual(remaining.id, "a")
        XCTAssertNil(onlyA?.removing("a"))
    }

    func testRatioUpdateTargetsOneSplit() {
        let layout = PaneLayout.leaf(pane("a"))
            .splitting("a", axis: .horizontal, adding: pane("b"))
        guard case .split(let id, _, _, _, _) = layout else { return XCTFail() }
        let updated = layout.updatingRatio(splitID: id, ratio: 0.3)
        guard case .split(_, _, let ratio, _, _) = updated else { return XCTFail() }
        XCTAssertEqual(ratio, 0.3)
    }

    func testLayoutRoundTripsThroughJSON() throws {
        let layout = PaneLayout.leaf(pane("a"))
            .splitting("a", axis: .vertical, adding: pane("b"))
        let data = try JSONEncoder().encode(layout)
        let decoded = try JSONDecoder().decode(PaneLayout.self, from: data)
        XCTAssertEqual(decoded, layout)
    }

    func testAgentPresetsResolveCommands() {
        XCTAssertEqual(AgentPreset.claudeBypass.command(custom: ""), "claude --dangerously-skip-permissions")
        XCTAssertNil(AgentPreset.shell.command(custom: "anything"))
        XCTAssertNil(AgentPreset.custom.command(custom: "   "))
        XCTAssertEqual(AgentPreset.custom.command(custom: " aider "), "aider")
    }
}

final class TerminalTabTests: XCTestCase {
    private func tabs(_ ids: String...) -> [TerminalTab] {
        ids.map { TerminalTab(id: $0) }
    }

    func testANewTabOpensNextToTheActiveOne() {
        let strip = tabs("a", "b", "c")
        let afterB = TerminalTabs.inserting(TerminalTab(id: "n"), into: strip, after: "b")
        XCTAssertEqual(afterB.map(\.id), ["a", "b", "n", "c"])
        let noActive = TerminalTabs.inserting(TerminalTab(id: "n"), into: strip, after: nil)
        XCTAssertEqual(noActive.map(\.id), ["a", "b", "c", "n"])
        XCTAssertEqual(TerminalTabs.inserting(TerminalTab(id: "n"), into: [], after: "ghost").map(\.id), ["n"])
    }

    func testClosingTheActiveTabShowsItsRightNeighbourThenItsLeftOne() {
        let strip = tabs("a", "b", "c")
        let middle = TerminalTabs.removing("b", from: strip, active: "b")
        XCTAssertEqual(middle.tabs.map(\.id), ["a", "c"])
        XCTAssertEqual(middle.active, "c")

        let last = TerminalTabs.removing("c", from: strip, active: "c")
        XCTAssertEqual(last.active, "b")

        let inactive = TerminalTabs.removing("a", from: strip, active: "c")
        XCTAssertEqual(inactive.tabs.map(\.id), ["b", "c"])
        XCTAssertEqual(inactive.active, "c", "closing another tab leaves the active one alone")

        let only = TerminalTabs.removing("a", from: tabs("a"), active: "a")
        XCTAssertTrue(only.tabs.isEmpty)
        XCTAssertNil(only.active)

        let unknown = TerminalTabs.removing("zzz", from: strip, active: "a")
        XCTAssertEqual(unknown.tabs.map(\.id), ["a", "b", "c"])
    }

    func testDraggingTakesThePlaceOfTheTabPassedOver() {
        let strip = tabs("a", "b", "c", "d")
        XCTAssertEqual(TerminalTabs.moving("a", onto: "c", in: strip).map(\.id), ["b", "c", "a", "d"])
        XCTAssertEqual(TerminalTabs.moving("d", onto: "b", in: strip).map(\.id), ["a", "d", "b", "c"])
        XCTAssertEqual(TerminalTabs.moving("b", onto: "b", in: strip).map(\.id), ["a", "b", "c", "d"])
    }

    func testAdjacentTabsWrapAround() {
        let strip = tabs("a", "b", "c")
        XCTAssertEqual(TerminalTabs.adjacent(to: "c", by: 1, in: strip), "a")
        XCTAssertEqual(TerminalTabs.adjacent(to: "a", by: -1, in: strip), "c")
        XCTAssertEqual(TerminalTabs.adjacent(to: nil, by: 1, in: strip), "b")
        XCTAssertNil(TerminalTabs.adjacent(to: "a", by: 1, in: []))
    }

    func testOlderConfigsDecodeWithoutTabs() throws {
        let json = Data(#"{"version":2,"sessions":[]}"#.utf8)
        let config = try JSONDecoder().decode(StudioConfig.self, from: json)
        XCTAssertEqual(config.terminalTabs, [])
        XCTAssertNil(config.activeTerminalTabID)
    }

    func testEveryTerminalGoesBackToOneTextSize() throws {
        // A file from before version 3: a default of 13, and sizes of their
        // own for a session, a project and the free terminal.
        let json = Data(#"""
        {"version":2,"fontSize":15,"terminalFontSize":14,"projectFontSizes":{"prj_a":16},
         "sessions":[{"id":"ses_1","projectID":"prj_a","name":"Session 1","createdAt":"2026-12-19T17:08:13Z","fontSize":11,
                      "layout":{"leaf":{"_0":{"id":"pane_1","kind":"shell"}}}}]}
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let config = try decoder.decode(StudioConfig.self, from: json)
        XCTAssertEqual(config.fontSize, 12, "the one size, wherever a terminal is")
        XCTAssertEqual(StudioConfig.defaultFontSize, 12)
        XCTAssertEqual(config.version, 3)
        XCTAssertEqual(config.sessions.map(\.id), ["ses_1"], "the old sizes are read past, not tripped over")

        // Written back, the sizes of their own are gone for good; the size
        // set in the settings afterwards is kept.
        var changed = config
        changed.fontSize = 14
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let written = try encoder.encode(changed)
        let text = String(decoding: written, as: UTF8.self)
        XCTAssertFalse(text.contains("projectFontSizes"))
        XCTAssertFalse(text.contains("terminalFontSize"))
        XCTAssertEqual(try decoder.decode(StudioConfig.self, from: written).fontSize, 14)

        // A version 1 file keeps its number until the workspace has rebuilt
        // its activity dates, but its text size is reset all the same.
        let old = try decoder.decode(StudioConfig.self, from: Data(#"{"version":1,"fontSize":16,"sessions":[]}"#.utf8))
        XCTAssertEqual(old.fontSize, 12)
        XCTAssertEqual(old.version, 1)
    }

    func testTheSidebarReadsAsOneListOfSessions() {
        func session(_ id: String, _ project: String) -> TerminalSession {
            TerminalSession(id: id, projectID: project, name: id, layout: .leaf(TerminalPaneConfig(kind: .shell)))
        }
        // Stored in the order they were made; the sidebar groups them by
        // project, in the projects' own order.
        let sessions = [session("a1", "a"), session("b1", "b"), session("a2", "a"), session("c1", "c"), session("b2", "b")]
        let order = SidebarSessions.ordered(projectIDs: ["b", "a", "archived"], sessions: sessions)
        XCTAssertEqual(order, ["b1", "b2", "a1", "a2"], "a project out of the sidebar has no place in the count")

        // ⌘⇧] and ⌘⇧[ walk it and wrap around.
        XCTAssertEqual(SidebarSessions.adjacent(to: "b2", by: 1, in: order), "a1")
        XCTAssertEqual(SidebarSessions.adjacent(to: "a2", by: 1, in: order), "b1")
        XCTAssertEqual(SidebarSessions.adjacent(to: "b1", by: -1, in: order), "a2")
        XCTAssertEqual(SidebarSessions.adjacent(to: nil, by: 1, in: order), "b1")
        XCTAssertEqual(SidebarSessions.adjacent(to: "gone", by: -1, in: order), "a2")
        XCTAssertNil(SidebarSessions.adjacent(to: "b1", by: 1, in: []))
    }

    func testAClosedSessionHandsOverToItsNeighbour() {
        let before = ["a", "b", "c", "d"]
        // The one that slides into its place: the next one down.
        XCTAssertEqual(SidebarSessions.successor(of: "b", before: before, after: ["a", "c", "d"]), "c")
        // The last one closed: the one above.
        XCTAssertEqual(SidebarSessions.successor(of: "d", before: before, after: ["a", "b", "c"]), "c")
        // Its whole project went with it: the nearest one still there.
        XCTAssertEqual(SidebarSessions.successor(of: "b", before: before, after: ["a", "d"]), "d")
        XCTAssertEqual(SidebarSessions.successor(of: "c", before: before, after: ["a"]), "a")
        // Nothing left: nothing to show.
        XCTAssertNil(SidebarSessions.successor(of: "a", before: ["a"], after: []))
        // One the list never held (shown from elsewhere): the top of the list.
        XCTAssertEqual(SidebarSessions.successor(of: "x", before: before, after: before), "a")
    }

    func testTabsSurviveARoundTrip() throws {
        var config = StudioConfig()
        config.terminalTabs = [TerminalTab(id: "tab_1", name: "Deploy", lastDirectory: "/Users/me/app")]
        config.activeTerminalTabID = "tab_1"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(StudioConfig.self, from: encoder.encode(config))
        XCTAssertEqual(decoded.terminalTabs.map(\.name), ["Deploy"])
        XCTAssertEqual(decoded.terminalTabs.first?.lastDirectory, "/Users/me/app")
        XCTAssertEqual(decoded.activeTerminalTabID, "tab_1")
    }
}

final class AgentLaunchGateTests: XCTestCase {
    func testTheCoverLiftsOnceAScreenHasBeenDrawnAndTheStreamSettled() {
        // The shell prompt and the echoed command: small and early.
        XCTAssertFalse(AgentLaunchGate.revealsAfterQuiet(elapsed: 0.6, bytes: 400))
        // Big output, but too early to be the agent.
        XCTAssertFalse(AgentLaunchGate.revealsAfterQuiet(elapsed: 0.9, bytes: 4_000))
        // A drawn screen.
        XCTAssertTrue(AgentLaunchGate.revealsAfterQuiet(elapsed: 1.5, bytes: 4_000))
        // Nothing much ever came: show whatever there is.
        XCTAssertTrue(AgentLaunchGate.revealsAfterQuiet(elapsed: 3.2, bytes: 120))
        XCTAssertLessThan(AgentLaunchGate.giveUpAfter, AgentLaunchGate.hardCap)
    }

    func testTheAgentNamingItsWindowLiftsTheCoverButTheShellEchoDoesNot() {
        let command = "claude --dangerously-skip-permissions --session-id abc"
        XCTAssertTrue(AgentLaunchGate.titleAnnouncesAgent("✳ Claude Code (portly)", agentName: "Claude Code", launchCommand: command))
        XCTAssertTrue(AgentLaunchGate.titleAnnouncesAgent("claude code", agentName: "Claude Code", launchCommand: command))
        XCTAssertFalse(AgentLaunchGate.titleAnnouncesAgent(command, agentName: "Claude Code", launchCommand: command))
        XCTAssertFalse(AgentLaunchGate.titleAnnouncesAgent("claude --resume abc", agentName: "Claude", launchCommand: nil))
        XCTAssertFalse(AgentLaunchGate.titleAnnouncesAgent("codex", agentName: "Codex", launchCommand: "codex"))
        XCTAssertFalse(AgentLaunchGate.titleAnnouncesAgent("~/Documents/app", agentName: "Claude Code", launchCommand: command))
    }
}

final class TerminalEnvironmentTests: XCTestCase {
    func testInheritedAgentMarkersAreDropped() {
        let env = TerminalStyling.sanitized([
            "PATH": "/usr/bin",
            "CLAUDE_CODE_CHILD_SESSION": "1",
            "CLAUDECODE": "1",
            "CODEX_SANDBOX": "1",
            "TERM_SESSION_ID": "x",
            "HOME": "/Users/x",
        ])
        XCTAssertEqual(Set(env.keys), ["PATH", "HOME"])
    }
}

final class IconCatalogTests: XCTestCase {
    func testCatalogLoadsTheWholeSet() {
        XCTAssertGreaterThan(IconCatalog.shared.icons.count, 3000)
        XCTAssertNotNil(IconCatalog.shared.icon("design-development/code"))
        XCTAssertNotNil(IconImageCache.image(for: "design-development/code"))
    }

    func testEveryAppIconExists() {
        let missing = AppIcon.allCases.filter { !IconCatalog.shared.contains($0.rawValue) }
        XCTAssertEqual(missing.map(\.rawValue), [])
        let legacyMissing = LegacyProjectIcons.map.values.filter { !IconCatalog.shared.contains($0) }
        XCTAssertEqual(legacyMissing, [])
    }

    func testSearchRanksExactNamesFirstAndSpeaksFrench() {
        XCTAssertEqual(IconCatalog.shared.search("code").first?.id, "design-development/code")
        let french = IconCatalog.shared.search("développeur")
        XCTAssertTrue(french.contains { $0.id == "design-development/code" })
        let folded = IconCatalog.shared.search("developpeur")
        XCTAssertEqual(folded.map(\.id), french.map(\.id))
        XCTAssertTrue(IconCatalog.shared.search("dossier").contains { $0.id == "files/folder" })
        XCTAssertTrue(IconCatalog.shared.search("zzzz-nothing").isEmpty)
    }
}

final class EnvFileTests: XCTestCase {
    func testScanFindsOnlyEnvFilesAtRootInAStableOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("portly-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in [".env.example", ".env.local", ".env", ".environment", "env", "README.md"] {
            try "".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".env.d"), withIntermediateDirectories: true)

        let names = EnvFile.scan(root: root.path).map(\.name)
        XCTAssertEqual(names, [".env", ".env.local", ".env.example"])
    }

    func testDropCopiesWithUniqueNamesAndSkipsFilesAlreadyInside() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("portly-drop-\(UUID().uuidString)")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("portly-src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let source = outside.appendingPathComponent("photo.png")
        try Data([1, 2, 3]).write(to: source)
        try Data([9]).write(to: root.appendingPathComponent("photo.png"))
        let inside = root.appendingPathComponent("inside.txt")
        try "x".write(to: inside, atomically: true, encoding: .utf8)

        let outcome = ProjectFileDrop.copy(urls: [source, inside], toRoot: root.path)
        XCTAssertEqual(outcome.copied, ["photo-2.png"])
        XCTAssertEqual(outcome.skipped, ["inside.txt"])
        XCTAssertEqual(outcome.failed, [])
        XCTAssertTrue(ProjectFileDrop.agentMessage(for: outcome.copied).contains("photo-2.png"))
    }
}

final class DependencyInspectorTests: XCTestCase {
    private func makeProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("portly-deps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testNoPackageJSONMeansNothingToGate() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(DependencyInspector.inspect(workingDirectory: root.path, projectRoot: root.path))
    }

    func testDetectsManagerFromLockfileAndMissingModules() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try "{}".write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "".write(to: root.appendingPathComponent("bun.lock"), atomically: true, encoding: .utf8)

        let status = try XCTUnwrap(DependencyInspector.inspect(workingDirectory: root.path, projectRoot: root.path))
        XCTAssertEqual(status.manager, .bun)
        XCTAssertFalse(status.installed)
        XCTAssertEqual(status.manager.installCommand, "bun install")

        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/.bin"), withIntermediateDirectories: true)
        XCTAssertFalse(try XCTUnwrap(DependencyInspector.inspect(workingDirectory: root.path, projectRoot: root.path)).installed)

        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/react"), withIntermediateDirectories: true)
        XCTAssertTrue(try XCTUnwrap(DependencyInspector.inspect(workingDirectory: root.path, projectRoot: root.path)).installed)
    }

    func testWorkspacePackageInheritsRootModulesAndLockfile() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("apps/web")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try "{}".write(to: app.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "".write(to: root.appendingPathComponent("pnpm-lock.yaml"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/next"), withIntermediateDirectories: true)

        let status = try XCTUnwrap(DependencyInspector.inspect(workingDirectory: app.path, projectRoot: root.path))
        XCTAssertEqual(status.manager, .pnpm)
        XCTAssertTrue(status.installed)
        XCTAssertEqual(status.packageDirectory, app.path)
    }

    func testPackageManagerFieldWins() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try #"{"packageManager":"yarn@4.1.0"}"#.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(DependencyInspector.inspect(workingDirectory: root.path, projectRoot: root.path)?.manager, .yarn)
    }
}

final class EnvHighlighterTests: XCTestCase {
    private func tokens(_ text: String) -> [EnvHighlighter.Token] {
        EnvHighlighter.spans(in: text).map(\.token)
    }

    func testTokenisesKeysValuesAndComments() {
        XCTAssertEqual(tokens("# hello"), [.comment])
        XCTAssertEqual(tokens("API_KEY=abc"), [.key, .punctuation, .value])
        XCTAssertEqual(tokens("NAME=\"quoted\""), [.key, .punctuation, .string])
        XCTAssertEqual(tokens("export PORT=3000"), [.keyword, .key, .punctuation, .value])
        XCTAssertEqual(tokens("URL=http://x # trailing"), [.key, .punctuation, .value, .comment])
        XCTAssertEqual(tokens("A=${B}/path"), [.key, .punctuation, .value, .interpolation])
    }

    func testFlagsUnclosedQuotesAndBrokenLines() {
        XCTAssertEqual(tokens("SECRET=\"oops"), [.key, .punctuation, .error])
        XCTAssertEqual(tokens("NAME=\"ok\" junk"), [.key, .punctuation, .string, .error])
        XCTAssertEqual(tokens("just words"), [.error])
        XCTAssertEqual(tokens("9BAD=1"), [.error, .punctuation, .value])
    }

    func testRangesLineUpWithTheSource() {
        let text = "A=1\nB=\"two\""
        let spans = EnvHighlighter.spans(in: text)
        let ns = text as NSString
        XCTAssertEqual(ns.substring(with: spans[0].range), "A")
        XCTAssertEqual(ns.substring(with: spans[3].range), "B")
        XCTAssertEqual(ns.substring(with: spans[5].range), "\"two\"")
    }
}

final class PortFallbackTests: XCTestCase {
    func testNextFreePortSkipsListenersAndReservedPorts() {
        let busy: Set<Int> = [3001, 3002]
        let next = ServerRuntime.nextFreePort(after: 3000, reserved: [3003]) { busy.contains($0) }
        XCTAssertEqual(next, 3004)
        XCTAssertNil(ServerRuntime.nextFreePort(after: 65_535, reserved: []) { _ in false })
    }

    func testRewritingPortTouchesOnlyExplicitPortFlags() {
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "next dev -p 3000", from: 3000, to: 3001), "next dev -p 3001")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "vite --port=3000 --host", from: 3000, to: 3002), "vite --port=3002 --host")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "PORT=3000 bun run dev", from: 3000, to: 3001), "PORT=3001 bun run dev")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "pnpm dev", from: 3000, to: 3001), "pnpm dev")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "serve -p 30000", from: 3000, to: 3001), "serve -p 30000")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "open http://localhost:3000/admin", from: 3000, to: 3001), "open http://localhost:3001/admin")
    }

    func testConfigDefaultsAutoPortOnForOlderFiles() throws {
        let json = #"{"projects":[]}"#.data(using: .utf8)!
        let config = try JSONDecoder().decode(PortlyConfig.self, from: json)
        XCTAssertTrue(config.autoSelectFreePort)
    }
}

final class PaneTitleTests: XCTestCase {
    func testSpinnerGlyphsAreStripped() {
        XCTAssertEqual(TerminalPaneRuntime.cleanTitle("✳ Fixing the sidebar"), "Fixing the sidebar")
        XCTAssertEqual(TerminalPaneRuntime.cleanTitle("⠋ ✶  Refactor auth"), "Refactor auth")
        XCTAssertEqual(TerminalPaneRuntime.cleanTitle("Claude Code"), "Claude Code")
        XCTAssertEqual(TerminalPaneRuntime.cleanTitle("  zsh  "), "zsh")
        XCTAssertEqual(TerminalPaneRuntime.cleanTitle("✳ ✶"), "✳ ✶")
        XCTAssertEqual(TerminalPaneRuntime.cleanTitle("[web] build"), "web] build")
    }
}

final class ClaudeTranscriptTests: XCTestCase {
    func testEncodedDirectoryMatchesClaudeLayout() {
        XCTAssertEqual(
            ClaudeTranscripts.encodedDirectoryName(forProjectRoot: "/Users/noe/Documents/app"),
            "-Users-noe-Documents-app"
        )
    }

    func testLaunchCommandResumesOnlyWhenATranscriptExists() {
        let base = "claude --dangerously-skip-permissions"
        XCTAssertEqual(
            ClaudeTranscripts.launchCommand(base: base, sessionID: "abc", hasTranscript: false),
            "claude --dangerously-skip-permissions --session-id abc"
        )
        XCTAssertEqual(
            ClaudeTranscripts.launchCommand(base: base, sessionID: "abc", hasTranscript: true),
            "claude --dangerously-skip-permissions --resume abc"
        )
        XCTAssertEqual(ClaudeTranscripts.launchCommand(base: "codex", sessionID: "abc", hasTranscript: true), "codex")
        XCTAssertEqual(ClaudeTranscripts.launchCommand(base: base, sessionID: nil, hasTranscript: true), base)
        XCTAssertEqual(
            ClaudeTranscripts.launchCommand(base: base, sessionID: "abc", hasTranscript: true, resumeNote: "it's done"),
            "\(base) --resume abc 'it'\\''s done'"
        )
        XCTAssertEqual(
            ClaudeTranscripts.launchCommand(base: base, sessionID: "abc", hasTranscript: false, resumeNote: "ignored"),
            "\(base) --session-id abc",
            "a note only makes sense to a conversation that exists"
        )
    }

    func testPaneConfigWithoutSessionIDStillDecodes() throws {
        let json = #"{"id":"pane_1","kind":"agent","launchCommand":"claude"}"#.data(using: .utf8)!
        let pane = try JSONDecoder().decode(TerminalPaneConfig.self, from: json)
        XCTAssertNil(pane.agentSessionID)
        XCTAssertEqual(pane.kind, .agent)
    }
}

final class LoginEnvironmentTests: XCTestCase {
    func testMergedPathKeepsShellOrderAndDeduplicates() {
        let merged = LoginEnvironment.merged(shellPath: "/opt/homebrew/bin:/usr/bin:/custom", home: "/Users/x")
        let parts = merged.split(separator: ":").map(String.init)
        XCTAssertEqual(Array(parts.prefix(3)), ["/opt/homebrew/bin", "/usr/bin", "/custom"])
        XCTAssertEqual(parts.filter { $0 == "/usr/bin" }.count, 1)
        XCTAssertTrue(parts.contains("/Users/x/Library/pnpm"))
        XCTAssertTrue(parts.contains("/sbin"))
    }

    func testShellPathIsResolvedFromTheLoginShell() {
        let path = LoginEnvironment.queryShellPath(timeout: 10)
        XCTAssertNotNil(path)
        XCTAssertTrue(path?.contains("/usr/bin") ?? false)
    }

    func testAProgramInItsOwnSessionIsReadAndBounded() {
        let environment = ["PATH": "/usr/bin:/bin", "GREETING": "bonjour"]
        let printed = LoginEnvironment.outputInOwnSession(
            executable: "/bin/sh", arguments: ["-c", "printf '%s' \"$GREETING\"; echo ignored >&2"],
            environment: environment, timeout: 5
        )
        XCTAssertEqual(printed.map { String(decoding: $0, as: UTF8.self) }, "bonjour")

        // One that never ends is ended at the deadline, with what it said.
        let started = Date()
        let stuck = LoginEnvironment.outputInOwnSession(
            executable: "/bin/sh", arguments: ["-c", "echo before; sleep 30"], environment: environment, timeout: 0.5
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(stuck.map { String(decoding: $0, as: UTF8.self) }, "before\n")

        XCTAssertNil(LoginEnvironment.outputInOwnSession(executable: "/nonexistent/shell", arguments: [], environment: [:], timeout: 1))
    }
}

final class LoginEnvironmentStabilityTests: XCTestCase {
    func testMultishellEntriesResolveToTheirInstallation() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("portly-fnm-\(UUID().uuidString)")
        let installation = base.appendingPathComponent("node-versions/v22/installation/bin")
        let multishell = base.appendingPathComponent("fnm_multishells/123_456")
        try FileManager.default.createDirectory(at: installation, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: multishell.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: multishell, withDestinationURL: installation.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: base) }

        let stable = LoginEnvironment.stabilised(multishell.appendingPathComponent("bin").path)
        XCTAssertEqual(URL(fileURLWithPath: stable).resolvingSymlinksInPath().path, installation.resolvingSymlinksInPath().path)
        XCTAssertFalse(stable.contains("fnm_multishells"))
        XCTAssertEqual(LoginEnvironment.stabilised("/usr/bin"), "/usr/bin")
    }
}

final class ResumeNotesTests: XCTestCase {
    func testANoteIsReadOnceAndLeavesTheOthersAlone() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("resume-notes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode(["one": "carry on\nfrom step 3", "two": "other"]).write(to: url)

        XCTAssertEqual(ResumeNotes.take(sessionID: "one", url: url), "carry on from step 3")
        XCTAssertNil(ResumeNotes.take(sessionID: "one", url: url), "a note is delivered once")
        XCTAssertEqual(ResumeNotes.take(sessionID: "two", url: url), "other")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "an emptied file is removed")
        XCTAssertNil(ResumeNotes.take(sessionID: "missing", url: url))
    }

    func testNotesAreBoundedAndQuotedForTheShell() {
        XCTAssertEqual(ResumeNotes.sanitized(String(repeating: "a", count: 5000)).count, ResumeNotes.maximumLength)
        XCTAssertEqual(ResumeNotes.shellQuoted("$(rm -rf ~) `x` 'y'"), "'$(rm -rf ~) `x` '\\''y'\\'''")
    }
}


final class SessionOrderTests: XCTestCase {
    private func session(_ id: String, project: String = "prj") -> TerminalSession {
        TerminalSession(id: id, projectID: project, name: id, layout: .leaf(TerminalPaneConfig(id: "p_" + id, kind: .shell)))
    }

    func testDraggingTakesThePlaceOfTheTabPassedOverAndLeavesOtherProjectsAlone() {
        let sessions = [session("a"), session("x", project: "other"), session("b"), session("c")]
        let moved = SessionOrder.moving("c", onto: "a", in: sessions)
        XCTAssertEqual(moved.map(\.id), ["c", "a", "x", "b"])
        XCTAssertEqual(moved.filter { $0.projectID == "prj" }.map(\.id), ["c", "a", "b"])
        XCTAssertEqual(SessionOrder.moving("a", onto: "a", in: sessions), sessions)
    }

    func testClosingATabShowsTheOneThatSlidesIntoItsPlace() {
        let sessions = [session("a"), session("b"), session("c")]
        XCTAssertEqual(SessionOrder.successor(afterRemoving: "b", from: sessions), "c")
        XCTAssertEqual(SessionOrder.successor(afterRemoving: "c", from: sessions), "b", "the last tab falls back to its left neighbour")
        XCTAssertNil(SessionOrder.successor(afterRemoving: "a", from: [session("a")]))
    }
}
