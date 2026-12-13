import XCTest
@testable import PortlyApp
@testable import PortlyCore

final class RemoteVariantTests: XCTestCase {
    // MARK: Variant

    func testVariantComesFromEnvironmentThenBundleThenExecutableName() {
        XCTAssertEqual(PortlyVariant.resolve(environment: [:], bundleValue: nil, executableName: "portly"), .local)
        XCTAssertEqual(PortlyVariant.resolve(environment: [:], bundleValue: nil, executableName: "portly-remote"), .remote)
        XCTAssertEqual(PortlyVariant.resolve(environment: [:], bundleValue: "remote", executableName: "Portly"), .remote)
        XCTAssertEqual(
            PortlyVariant.resolve(environment: ["PORTLY_VARIANT": "local"], bundleValue: "remote", executableName: "portly-remote"),
            .local
        )
        XCTAssertEqual(PortlyVariant.resolve(environment: ["PORTLY_VARIANT": "nonsense"], bundleValue: nil, executableName: "x"), .local)
    }

    func testTheTwoAppsShareNoIdentity() {
        let local = PortlyVariant.local
        let remote = PortlyVariant.remote
        XCTAssertNotEqual(local.appName, remote.appName)
        XCTAssertNotEqual(local.bundleIdentifier, remote.bundleIdentifier)
        XCTAssertNotEqual(local.configDirectoryName, remote.configDirectoryName)
        XCTAssertNotEqual(local.defaultAPIPort, remote.defaultAPIPort)
        XCTAssertNotEqual(local.executableName, remote.executableName)
        XCTAssertNotEqual(local.commandName, remote.commandName)
        XCTAssertNotEqual(local.foreverLabel, remote.foreverLabel)
    }

    func testTheLocalAppKeepsItsHistoricalIdentity() {
        XCTAssertEqual(PortlyVariant.local.appName, "Portly Custom")
        XCTAssertEqual(PortlyVariant.local.bundleIdentifier, "dev.portly.app")
        XCTAssertEqual(PortlyVariant.local.configDirectoryName, "portly")
        XCTAssertEqual(PortlyVariant.local.defaultAPIPort, 7737)
        XCTAssertEqual(PortlyVariant.local.commandName, "portly")
        // The test process is the local variant: its paths are the ones the
        // app has always used.
        XCTAssertEqual(PortlyVariant.current, .local)
        XCTAssertEqual(PortlyPaths.configDirectory.lastPathComponent, "portly")
        XCTAssertEqual(PortlyConfig.defaultAPIPort, 7737)
        XCTAssertEqual(StudioStore.defaultURL.deletingLastPathComponent().lastPathComponent, "portly")
    }

    // MARK: Host settings

    func testAliasCannotPassForAnOptionOrCarryShellText() {
        XCTAssertTrue(RemoteHostSettings.isValidAlias("build-box"))
        XCTAssertTrue(RemoteHostSettings.isValidAlias("me@host.example"))
        XCTAssertTrue(RemoteHostSettings.isValidAlias("[fd00::1]"))
        XCTAssertFalse(RemoteHostSettings.isValidAlias(""))
        XCTAssertFalse(RemoteHostSettings.isValidAlias("-oProxyCommand=evil"))
        XCTAssertFalse(RemoteHostSettings.isValidAlias("host; rm -rf ~"))
        XCTAssertFalse(RemoteHostSettings.isValidAlias("host name"))
        XCTAssertFalse(RemoteHostSettings.isValidAlias("host$(id)"))
    }

    func testSettingsRoundTripAndTolerateMissingKeys() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-host-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("host.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let settings = RemoteHostSettings(sshAlias: "build-box", projectsRoot: "/srv/projects")
        try settings.write(to: url)
        XCTAssertEqual(RemoteHostSettings.read(from: url), settings)

        try Data("{}".utf8).write(to: url)
        let empty = try XCTUnwrap(RemoteHostSettings.read(from: url))
        XCTAssertFalse(empty.isConfigured)
        XCTAssertEqual(empty.projectsRoot, "")
    }

    // MARK: Host answers

    func testPollAnswerGivesHomeTmuxAndSessionIdleTimes() {
        let text = """
        home\t/home/dev
        now\t1000
        tmux\t1
        session\tportly-pane_ab12\t997\t1
        session\tportly-quick_p1\t400\t0
        garbage line
        """
        let answer = RemoteHost.parsePoll(text)
        XCTAssertEqual(answer.home, "/home/dev")
        XCTAssertTrue(answer.hasTmux)
        XCTAssertEqual(answer.sessions.count, 2)
        XCTAssertEqual(answer.sessions["portly-pane_ab12"]?.idleSeconds, 3)
        XCTAssertEqual(answer.sessions["portly-pane_ab12"]?.attachedClients, 1)
        XCTAssertEqual(answer.sessions["portly-quick_p1"]?.idleSeconds, 600)
    }

    func testPollAnswerWithoutTmux() {
        let answer = RemoteHost.parsePoll("home\t/root\nnow\t5\ntmux\t0\n")
        XCTAssertFalse(answer.hasTmux)
        XCTAssertTrue(answer.sessions.isEmpty)
    }

    func testFolderListingIsSortedAndFlagsRepositories() throws {
        let text = "/srv/projects\nD\tzeta\t0\nD\tAlpha\t1\nD\tbeta 2\t0\nnot a row\n"
        let listing = try XCTUnwrap(RemoteFiles.parseListing(text))
        XCTAssertEqual(listing.path, "/srv/projects")
        XCTAssertEqual(listing.folders.map(\.name), ["Alpha", "beta 2", "zeta"])
        XCTAssertEqual(listing.folders.first?.isRepository, true)
        XCTAssertEqual(listing.parent, "/srv")
        XCTAssertNil(RemoteFiles.parseListing("relative/path\n"))
        XCTAssertNil(RemoteFiles.parseListing(""))
    }

    func testListingParentStopsAtTheRoot() {
        XCTAssertNil(RemoteDirectoryListing(path: "/", folders: []).parent)
        XCTAssertEqual(RemoteDirectoryListing(path: "/srv", folders: []).parent, "/")
    }

    func testChatListFromTheHostIsNewestFirst() throws {
        let text = #"""
        {"chats":[
          {"id":"a","title":"Older","lastPrompt":null,"lastExchange":"2026-01-02T10:00:00.000Z"},
          {"id":"b","title":null,"lastPrompt":"hello","lastExchange":"2026-01-03T10:00:00Z"},
          {"id":"c","title":"No date","lastPrompt":null,"lastExchange":"yesterday"}
        ],"running":["b"]}
        """#
        let parsed = try XCTUnwrap(RemoteChats.parse(text))
        XCTAssertEqual(parsed.chats.map(\.id), ["b", "a"])
        XCTAssertEqual(parsed.chats.first?.title, "Untitled chat")
        XCTAssertEqual(parsed.running, ["b"])
        XCTAssertNil(RemoteChats.parse("not json"))
    }

    // MARK: Terminals

    func testSessionNamesAreStableAndSafe() {
        XCTAssertEqual(RemotePane.sessionName(for: "pane_ab12cd34"), "portly-pane_ab12cd34")
        XCTAssertEqual(RemotePane.sessionName(for: "quick_proj.1:x"), "portly-quick_proj-1-x")
    }

    func testSSHArgumentsCarryEverythingAsQuotedData() {
        let arguments = RemotePane.sshArguments(
            alias: "build-box",
            sessionName: "portly-pane_1",
            directory: "/srv/it's here",
            launch: RemoteLaunch(command: "claude --dangerously-skip-permissions", conversationID: "abc-123"),
            columns: 120,
            rows: 40
        )
        XCTAssertEqual(arguments.first, "-tt")
        XCTAssertEqual(arguments[arguments.count - 2], "build-box")
        let remote = arguments[arguments.count - 1]
        XCTAssertTrue(remote.hasPrefix("exec /bin/sh -c '"))
        // The folder's quote is closed, escaped and reopened: it can never
        // end the argument early.
        XCTAssertTrue(remote.contains(#"'/srv/it'\''s here'"#))
        XCTAssertTrue(remote.hasSuffix("'claude --dangerously-skip-permissions' 'abc-123' '120' '40'"))
        XCTAssertFalse(arguments.contains("BatchMode=yes"), "a terminal may still be asked for a passphrase")
    }

    func testAShellPaneLaunchesNothing() {
        let arguments = RemotePane.sshArguments(
            alias: "h", sessionName: "portly-tab_1", directory: "", launch: nil, columns: 0, rows: 0
        )
        XCTAssertTrue(arguments[arguments.count - 1].hasSuffix("'portly-tab_1' '' '' '' '20' '5'"))
    }

    func testReconnectBacksOffAndReadsSshStatus() {
        XCTAssertLessThan(RemoteReconnect.delay(afterAttempts: 0), RemoteReconnect.delay(afterAttempts: 3))
        XCTAssertEqual(RemoteReconnect.delay(afterAttempts: 50), 30)
        XCTAssertTrue(RemoteReconnect.sessionEnded(exitCode: 0))
        XCTAssertFalse(RemoteReconnect.sessionEnded(exitCode: 255))
        XCTAssertFalse(RemoteReconnect.sessionEnded(exitCode: nil))
    }

    func testDroppedFilesGetAFreeNameOnTheHost() {
        XCTAssertEqual(RemoteFiles.uniqueName(for: "shot.png", taken: []), "shot.png")
        XCTAssertEqual(RemoteFiles.uniqueName(for: "shot.png", taken: ["shot.png"]), "shot-2.png")
        XCTAssertEqual(RemoteFiles.uniqueName(for: "notes", taken: ["notes", "notes-2"]), "notes-3")
    }

    func testHostConfigReadSplitsChecksumFromFile() throws {
        let checksum = String(repeating: "a1", count: 32)
        let parsed = try XCTUnwrap(RemoteTrust.parseRead(checksum + "\n{\"projects\":{}}\n"))
        XCTAssertEqual(parsed.checksum, checksum)
        XCTAssertEqual(String(decoding: parsed.config, as: UTF8.self), "{\"projects\":{}}\n")
        XCTAssertNil(RemoteTrust.parseRead("not a checksum\n{}"))
        XCTAssertNil(RemoteTrust.parseRead(""))
    }

    func testTrustPatchIsTheLocalOneAppliedToACopy() throws {
        let original = Data(#"{"numStartups":3,"projects":{"/srv/a":{"hasTrustDialogAccepted":true}},"ratio":0.1}"#.utf8)
        let patched = try ClaudeTrust.patching(original, keys: ["/srv/a", "/srv/b"])
        XCTAssertEqual(patched.approved, 1)
        let text = String(decoding: patched.data, as: UTF8.self)
        XCTAssertTrue(text.contains(#""ratio":0.1"#), "bytes outside the insertion are left as written")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: patched.data) as? [String: Any])
        let projects = try XCTUnwrap(object["projects"] as? [String: [String: Any]])
        XCTAssertEqual(projects["/srv/b"]?["hasTrustDialogAccepted"] as? Bool, true)
        XCTAssertEqual(try ClaudeTrust.patching(patched.data, keys: ["/srv/b"]).approved, 0)
        XCTAssertThrowsError(try ClaudeTrust.patching(Data("[1,2]".utf8), keys: ["/x"]))
    }

    func testHelperCommandQuotesItsArguments() {
        XCTAssertEqual(
            RemoteSSH.command(interpreter: "/bin/sh -s --", arguments: ["a b", "c'd"]),
            #"exec /bin/sh -s -- 'a b' 'c'\''d'"#
        )
        XCTAssertTrue(RemoteSSH.helperOptions(controlPath: "/tmp/x").contains("BatchMode=yes"))
    }

    func testResultTellsAConnectionFailureFromACommandFailure() {
        XCTAssertTrue(RemoteResult(status: 255, stdout: "", stderr: "ssh: connect to host x port 22: Operation timed out\n").connectionFailed)
        XCTAssertFalse(RemoteResult(status: 2, stdout: "", stderr: "Not a folder: /x\n").connectionFailed)
        XCTAssertEqual(RemoteResult(status: 2, stdout: "", stderr: "warning\nNot a folder: /x\n\n").failureSummary, "Not a folder: /x")
    }

    // MARK: Colours, sleep and network

    func testTheHostSessionKeepsTrueColoursAndASingleClient() {
        let script = RemotePane.attachScript
        // Claude Code falls back to 256 colours under tmux unless told not to.
        XCTAssertTrue(script.contains("-e CLAUDE_CODE_TMUX_TRUECOLOR=1"))
        XCTAssertTrue(script.contains("-e COLORTERM=truecolor"))
        XCTAssertTrue(script.contains("xterm-256color:RGB"))
        // Italics are drawn as reverse video under a `screen` terminal name.
        XCTAssertTrue(script.contains(#"set -g default-terminal "tmux-256color""#))
        XCTAssertTrue(script.contains("attach-session -d -t"))
    }

    func testOnlyAConnectionThatHeldStartsTheSpacingOver() {
        XCTAssertFalse(RemoteReconnect.held(for: 0.4))
        XCTAssertFalse(RemoteReconnect.held(for: 4.9))
        XCTAssertTrue(RemoteReconnect.held(for: 5))
        XCTAssertEqual((0..<7).map(RemoteReconnect.delay(afterAttempts:)), [1.5, 3, 6, 12, 20, 30, 30])
    }

    func testAnotherSshIsOnlyTakenWhenItCanRun() {
        XCTAssertEqual(RemoteSSH.resolveExecutable(environment: [:]), "/usr/bin/ssh")
        XCTAssertEqual(RemoteSSH.resolveExecutable(environment: ["PORTLY_REMOTE_SSH": "/bin/sh"]), "/bin/sh")
        XCTAssertEqual(RemoteSSH.resolveExecutable(environment: ["PORTLY_REMOTE_SSH": "sh"]), "/usr/bin/ssh")
        XCTAssertEqual(RemoteSSH.resolveExecutable(environment: ["PORTLY_REMOTE_SSH": "/nowhere/ssh"]), "/usr/bin/ssh")
    }

    func testWakingUpIsHeard() {
        let watcher = RemoteLinkWatcher()
        var wakes = 0
        watcher.onWake = { wakes += 1 }
        watcher.start()
        defer { watcher.stop() }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        XCTAssertEqual(wakes, 1)
        watcher.stop()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        XCTAssertEqual(wakes, 1)
    }

    func testOnlyANetworkSeenLeavingCountsAsReturning() {
        let watcher = RemoteLinkWatcher()
        var returns = 0
        watcher.onNetworkReturn = { returns += 1 }
        watcher.networkChanged(isUp: true)
        XCTAssertEqual(returns, 0)
        watcher.networkChanged(isUp: false)
        watcher.networkChanged(isUp: false)
        XCTAssertEqual(returns, 0)
        watcher.networkChanged(isUp: true)
        watcher.networkChanged(isUp: true)
        XCTAssertEqual(returns, 1)
    }
}
