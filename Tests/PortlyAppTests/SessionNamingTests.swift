import Foundation
import XCTest
@testable import PortlyApp

final class SessionNamingTests: XCTestCase {
    // MARK: Who chose the name

    private func session(named name: String, isNamedByUser: Bool = false) -> TerminalSession {
        TerminalSession(
            id: "ses_1", projectID: "prj_a", name: name, isNamedByUser: isNamedByUser,
            layout: .leaf(TerminalPaneConfig(id: "pane_1", kind: .agent))
        )
    }

    /// The session as a `studio.json` written before sessions named
    /// themselves holds it: without a word on who chose its name.
    private func decodedFromAnOlderFile(_ session: TerminalSession) throws -> TerminalSession {
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "isNamedByUser"))
        return try JSONDecoder().decode(TerminalSession.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testOnlyTheNameASessionIsCreatedWithIsAPlaceholder() {
        XCTAssertTrue(SessionNaming.isPlaceholder(SessionNaming.placeholder(number: 1)))
        XCTAssertTrue(SessionNaming.isPlaceholder("Session 12"))
        for name in ["Session", "Session 2 bis", "session 2", "My Session 2", "Session two", "MAJ Packages", ""] {
            XCTAssertFalse(SessionNaming.isPlaceholder(name), name)
        }
    }

    func testAnOlderFileIsReadAndANameThatIsNotAPlaceholderWasTyped() throws {
        XCTAssertFalse(try decodedFromAnOlderFile(session(named: "Session 2")).isNamedByUser)
        XCTAssertTrue(try decodedFromAnOlderFile(session(named: "MAJ Packages")).isNamedByUser)
        let old = try decodedFromAnOlderFile(session(named: "MAJ Packages"))
        XCTAssertEqual(old.name, "MAJ Packages")
        XCTAssertEqual(old.panes.map(\.id), ["pane_1"])
    }

    func testWhoChoseTheNameSurvivesARoundTrip() throws {
        // A name Portly gave looks like one that was typed: only the file tells.
        let given = session(named: "Checkout and invoices")
        let typed = session(named: "Session 2", isNamedByUser: true)
        for original in [given, typed] {
            let decoded = try JSONDecoder().decode(TerminalSession.self, from: JSONEncoder().encode(original))
            XCTAssertEqual(decoded, original)
        }
    }

    func testNamingIsOnUntilTurnedOffAlsoForOlderFiles() throws {
        XCTAssertTrue(StudioConfig().nameSessionsAfterConversations)
        let old = try JSONDecoder().decode(StudioConfig.self, from: Data(#"{"version":2,"sessions":[]}"#.utf8))
        XCTAssertTrue(old.nameSessionsAfterConversations)
        var config = StudioConfig()
        config.nameSessionsAfterConversations = false
        let decoded = try JSONDecoder().decode(StudioConfig.self, from: JSONEncoder().encode(config))
        XCTAssertFalse(decoded.nameSessionsAfterConversations)
    }

    // MARK: Terminal titles

    func testOnlyASubjectClaudeCodeGaveCountsAsATitle() {
        let command = "claude --dangerously-skip-permissions"
        func topic(_ title: String?) -> String? { SessionNaming.topic(ofTitle: title, launchCommand: command) }
        XCTAssertEqual(topic("Pages légales et lien de pied de page"), "Pages légales et lien de pied de page")
        XCTAssertEqual(topic("  Refactoring  "), "Refactoring")
        XCTAssertEqual(topic("Claude API migration"), "Claude API migration", "a subject may start with the agent's name")
        XCTAssertEqual(topic("CI/CD pipeline: staging"), "CI/CD pipeline: staging")
        for standing in [nil, "", "  ", "Claude Code", "claude code", "Codex", "Shell", "Untitled chat"] {
            XCTAssertNil(topic(standing), standing ?? "nil")
        }
        // The shell, before the agent or after it.
        for shell in [command, "claude", "claude --resume 0b1c", "me@box:~/site", "me@box", "~/site", "/srv/site", "-zsh", "zsh"] {
            XCTAssertNil(topic(shell), shell)
        }
    }

    func testATitleIsCutBetweenWordsAndLeavesNothingHanging() {
        XCTAssertEqual(SessionNaming.shortened("Mise à jour des dépendances"), "Mise à jour des dépendances")
        XCTAssertEqual(SessionNaming.shortened("Accueil mobile, menu et recherche"), "Accueil mobile, menu et recherche")
        XCTAssertEqual(SessionNaming.shortened("  Next.js   16 et\nmodèles d'emails "), "Next.js 16 et modèles d'emails")
        XCTAssertEqual(SessionNaming.shortened("Application de suivi des commandes clients"), "Application de suivi des commandes")
        // A linking word, a comma or a dash left at the end goes too.
        XCTAssertEqual(SessionNaming.shortened("Tableau clients et factures dans l'admin"), "Tableau clients et factures")
        XCTAssertEqual(SessionNaming.shortened("Fix the login form, and the signup page"), "Fix the login form")
        XCTAssertEqual(SessionNaming.shortened("Billing export to CSV - second pass needed"), "Billing export to CSV")
        XCTAssertEqual(SessionNaming.shortened("Audit of the and for the rest"), "Audit")
        XCTAssertEqual(SessionNaming.shortened("one two three four five six", words: 3), "one two three")
        XCTAssertEqual(SessionNaming.shortened(""), "")
        for title in ["Aperçu multi-branches sur serveur partagé et sauvegardes", "a b c d e f g h"] {
            XCTAssertLessThanOrEqual(SessionNaming.shortened(title).split(separator: " ").count, SessionNaming.maximumWords)
        }
    }

    func testOneSubjectNamesTheSessionAndSeveralTakeAModel() {
        XCTAssertEqual(SessionNaming.source(topics: []), .none)
        XCTAssertEqual(SessionNaming.source(topics: [nil, nil]), .none)
        XCTAssertEqual(SessionNaming.source(topics: ["Photos produits sur fond blanc, deuxième lot"]),
                       .title("Photos produits sur fond blanc"))
        // A second terminal nobody spoke in yet changes nothing.
        XCTAssertEqual(SessionNaming.source(topics: [nil, "Export du catalogue"]), .title("Export du catalogue"))
        XCTAssertEqual(SessionNaming.source(topics: ["Photos produits", "Export du catalogue"]), .model)
    }

    // MARK: When the model is asked

    private func conversation(_ id: String, _ title: String? = nil, prompt: String? = nil) -> SessionNaming.Conversation {
        SessionNaming.Conversation(id: id, title: title, lastPrompt: prompt)
    }

    func testTheModelIsAskedOnceForWhatItWasShown() {
        var progress = SessionNaming.Progress()
        let both = [conversation("a", "Checkout", prompt: "fix the total"), conversation("b", "Invoices", prompt: "add the VAT")]
        XCTAssertTrue(progress.isQuestionDue(for: both), "never asked")
        progress.asked(about: both)
        XCTAssertFalse(progress.isQuestionDue(for: both), "nothing changed")
        XCTAssertFalse(progress.isQuestionDue(for: both.reversed()), "the order of the terminals is not a change")
    }

    func testFewerThanTwoConversationsThatSpokeIsNotAQuestion() {
        var progress = SessionNaming.Progress()
        XCTAssertFalse(progress.isQuestionDue(for: []))
        XCTAssertFalse(progress.isQuestionDue(for: [conversation("a", "Checkout"), conversation("b")]))
    }

    func testItIsAskedAgainEveryFewMessagesNotAtEachOne() {
        var progress = SessionNaming.Progress()
        var a = conversation("a", "Checkout", prompt: "p0")
        let b = conversation("b", "Invoices", prompt: "q0")
        XCTAssertTrue(progress.isQuestionDue(for: [a, b]))
        progress.asked(about: [a, b])
        for message in 1..<SessionNaming.messagesBetweenQuestions {
            a.lastPrompt = "p\(message)"
            XCTAssertFalse(progress.isQuestionDue(for: [a, b]), "message \(message)")
            // Looking again without a new message counts nothing.
            XCTAssertFalse(progress.isQuestionDue(for: [a, b]))
        }
        a.lastPrompt = "p\(SessionNaming.messagesBetweenQuestions)"
        XCTAssertTrue(progress.isQuestionDue(for: [a, b]))
        progress.asked(about: [a, b])
        XCTAssertEqual(progress.messagesSinceAsked, 0)
        // A title that moved on its own is no reason either.
        a.title = "Checkout total"
        XCTAssertFalse(progress.isQuestionDue(for: [a, b]))
    }

    func testAChangeOfConversationsIsAskedAboutAtOnce() {
        var progress = SessionNaming.Progress()
        let a = conversation("a", "Checkout", prompt: "p")
        let b = conversation("b", "Invoices", prompt: "q")
        var c = conversation("c")
        progress.asked(about: [a, b])
        XCTAssertFalse(progress.isQuestionDue(for: [a, b, c]), "a terminal nobody spoke in says nothing new")
        c.lastPrompt = "the first message"
        XCTAssertTrue(progress.isQuestionDue(for: [a, b, c]), "the first message of a conversation")
        progress.asked(about: [a, b, c])
        XCTAssertTrue(progress.isQuestionDue(for: [b, c]), "a terminal was closed")
        progress.asked(about: [b, c])
        XCTAssertTrue(progress.isQuestionDue(for: [b, conversation("d", "Another chat")]), "another chat was resumed in one")
    }

    func testAQuestionThatFailedIsAskedAgainOnlyOnceSomethingMoves() {
        var progress = SessionNaming.Progress()
        var a = conversation("a", "Checkout", prompt: "p0")
        let b = conversation("b", "Invoices", prompt: "q0")
        XCTAssertTrue(progress.isQuestionDue(for: [a, b]))
        let before = progress
        progress.asked(about: [a, b])
        progress.questionFailed(restoring: before)
        XCTAssertFalse(progress.isQuestionDue(for: [a, b]), "not at every glance")
        a.lastPrompt = "p1"
        XCTAssertTrue(progress.isQuestionDue(for: [a, b]), "but at the next message")
    }

    // MARK: The question and its answer

    func testTheMessageGivesEachConversationAndTheNameToKeep() {
        let conversations = [
            conversation("a", "Checkout total", prompt: "fix the total"),
            conversation("b"),
            conversation("c", prompt: "add the VAT line"),
        ]
        let message = SessionNaming.message(conversations: conversations, currentName: "Checkout and invoices", projectName: "Shop")
        XCTAssertEqual(message, """
        Project: Shop
        Current name: Checkout and invoices

        Conversation 1
        Title: Checkout total
        Last request: \"\"\"fix the total\"\"\"

        Conversation 2
        Last request: \"\"\"add the VAT line\"\"\"
        """)
        XCTAssertTrue(SessionNaming.message(conversations: conversations, currentName: nil, projectName: nil).hasPrefix("Current name: none yet\n"))
        XCTAssertTrue(SessionNaming.systemPrompt.contains("current name"))
    }

    func testTheAnswerIsHeldToAFewWords() {
        func name(_ json: String) -> String? { SessionNaming.name(fromOutput: Data(json.utf8)) }
        XCTAssertEqual(name(#"{"is_error":false,"structured_output":{"name":"« Paiement et factures. »"}}"#), "Paiement et factures")
        XCTAssertEqual(name(#"{"is_error":false,"structured_output":{"name":"Checkout total, invoices and the VAT line of exports"}}"#),
                       "Checkout total, invoices")
        XCTAssertNil(name(#"{"is_error":false,"structured_output":{"name":"  "}}"#))
        XCTAssertNil(name(#"{"is_error":false,"structured_output":{"name":"Session 2"}}"#), "no better than what it had")
        XCTAssertNil(name(#"{"is_error":true,"result":"rate limited"}"#))
        XCTAssertNil(name(#"{"is_error":false,"result":"Checkout"}"#))
        XCTAssertNil(name("not json"))
    }

    func testTheNamingRunIsTheSmallModelWithNothingToActWith() {
        let arguments = HeadlessClaude.arguments(
            model: SessionNamer.model, effort: nil, systemPrompt: SessionNaming.systemPrompt, schema: SessionNaming.schema
        )
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).map { arguments[$0 + 1] }
        }
        XCTAssertEqual(arguments.first, "-p")
        XCTAssertEqual(value(after: "--model"), "haiku")
        XCTAssertFalse(arguments.contains("--effort"))
        XCTAssertEqual(value(after: "--tools"), "")
        XCTAssertEqual(value(after: "--setting-sources"), "")
        XCTAssertEqual(value(after: "--output-format"), "json")
        XCTAssertTrue(arguments.contains("--strict-mcp-config"))
        XCTAssertTrue(arguments.contains("--no-session-persistence"))
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(SessionNaming.schema.utf8)))

        // Its runs, like the sorting agent's, are told apart from the user's.
        XCTAssertTrue(HeadlessClaude.isPortlyRun(cwd: SessionNamer.workingDirectory.path))
        XCTAssertTrue(HeadlessClaude.isPortlyRun(cwd: ThingsTriage.workingDirectory.path))
        XCTAssertFalse(HeadlessClaude.isPortlyRun(cwd: "/Users/me/site"))
        XCTAssertFalse(HeadlessClaude.isPortlyRun(cwd: nil))
    }
}

/// The namer itself, with a model and transcripts of the test's own.
@MainActor
final class SessionNamerTests: XCTestCase {
    private final class World {
        var prompts = ["a": "fix the total", "b": "add the VAT"]
        var subject: SessionNamer.Subject? = SessionNamer.Subject(
            projectName: "Shop",
            projectRoot: "/srv/shop",
            currentName: nil,
            conversations: [
                SessionNaming.Conversation(id: "a", title: "Checkout"),
                SessionNaming.Conversation(id: "b", title: "Invoices"),
            ]
        )
        var answer: String? = "Checkout and invoices"
        var questions: [String] = []
        var asking = 0
        var mostAskingAtOnce = 0
        var applied: [String] = []
    }

    private func makeNamer(in world: World) -> SessionNamer {
        SessionNamer(
            settleDelay: 0.02,
            subject: { _ in world.subject },
            read: { @MainActor _, ids in
                var chats: [String: ClaudeChat] = [:]
                for id in ids {
                    chats[id] = ClaudeChat(id: id, title: "From the transcript", lastPrompt: world.prompts[id], lastExchange: Date())
                }
                return chats
            },
            ask: { @MainActor message in
                world.questions.append(message)
                world.asking += 1
                world.mostAskingAtOnce = max(world.mostAskingAtOnce, world.asking)
                try? await Task.sleep(nanoseconds: 80_000_000)
                world.asking -= 1
                return world.answer
            },
            apply: { _, name in world.applied.append(name) }
        )
    }

    private func settle(_ seconds: Double = 0.4) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func testChangesInARowMakeOneQuestionAndTheAnswerIsApplied() async {
        let world = World()
        let namer = makeNamer(in: world)
        namer.sessionChanged("s")
        namer.sessionChanged("s")
        namer.sessionChanged("s")
        await settle()
        XCTAssertEqual(world.questions.count, 1)
        XCTAssertTrue(world.questions[0].contains("Title: Checkout\nLast request: \"\"\"fix the total\"\"\""))
        XCTAssertEqual(world.applied, ["Checkout and invoices"])

        // Nothing new to go by: the model is left alone.
        namer.sessionChanged("s")
        await settle()
        XCTAssertEqual(world.questions.count, 1)
    }

    func testASessionIsNeverAskedAboutTwiceAtOnce() async {
        let world = World()
        let namer = makeNamer(in: world)
        namer.sessionChanged("s")
        // While the model answers, the session moves again, enough to ask.
        try? await Task.sleep(nanoseconds: 60_000_000)
        world.subject?.conversations.append(SessionNaming.Conversation(id: "c", title: "Exports"))
        namer.sessionChanged("s")
        namer.sessionChanged("other")
        await settle(0.8)
        XCTAssertEqual(world.mostAskingAtOnce, 1, "one run at a time, across sessions too")
        // The session once before and once after it moved, the other once.
        XCTAssertEqual(world.questions.count, 3)
        XCTAssertEqual(world.questions.filter { $0.contains("Title: Exports") }.count, 2)
    }

    func testASessionThatIsNoLongerOneToNameIsLeftAlone() async {
        let world = World()
        let namer = makeNamer(in: world)
        world.subject = nil
        namer.sessionChanged("s")
        await settle()
        XCTAssertEqual(world.questions, [])
        XCTAssertEqual(world.applied, [])
    }

    func testAModelThatGivesNoAnswerChangesNothingAndIsAskedAgainLater() async {
        let world = World()
        let namer = makeNamer(in: world)
        world.answer = nil
        namer.sessionChanged("s")
        await settle()
        XCTAssertEqual(world.questions.count, 1)
        XCTAssertEqual(world.applied, [])

        namer.sessionChanged("s")
        await settle()
        XCTAssertEqual(world.questions.count, 1, "the same question is not repeated")

        world.answer = "Checkout and invoices"
        world.prompts["a"] = "now the rounding"
        namer.sessionChanged("s")
        await settle()
        XCTAssertEqual(world.questions.count, 2)
        XCTAssertEqual(world.applied, ["Checkout and invoices"])
    }
}
