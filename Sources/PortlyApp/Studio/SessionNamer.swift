import Foundation

/// Asks a small model what the conversations of a session have in common,
/// and hands the answer back as the session's name.
///
/// Only sessions with several Claude conversations get here (see
/// `SessionNaming.Source`). The model runs on this Mac, in the remote variant
/// too: what it reads is a title and one request per conversation, fetched
/// from wherever the transcripts are. A session is looked at a few seconds
/// after something moved in it, never twice at once, and the model is only
/// asked when `SessionNaming.Progress` says there is something new to say.
@MainActor
final class SessionNamer {
    /// What there is to name: nil from `subject` when the session is gone,
    /// named by the user, or no longer has several conversations.
    struct Subject {
        var projectName: String?
        /// Where the transcripts are filed under: on this Mac, or on the host.
        var projectRoot: String
        /// The name it has, when that is more than "Session 2".
        var currentName: String?
        /// One per Claude terminal, with the title its pane shows.
        var conversations: [SessionNaming.Conversation]
    }

    nonisolated static let model = "haiku"
    nonisolated static let timeout: TimeInterval = 60
    /// How long a session is left to settle before it is looked at: a title
    /// and a turn's end often come within the same second.
    nonisolated static let settleDelay: TimeInterval = 5

    /// An empty folder of its own, as the sorting agent has: no CLAUDE.md to
    /// pick up, and runs that are easy to tell apart from yours.
    nonisolated static var workingDirectory: URL {
        StudioStore.defaultURL.deletingLastPathComponent().appendingPathComponent("session-naming", isDirectory: true)
    }

    private let settleDelay: TimeInterval
    private let subject: (String) -> Subject?
    /// The conversations' transcripts, by id, as far as they can be read.
    private let read: (_ projectRoot: String, _ ids: [String]) async -> [String: ClaudeChat]
    /// The model's answer to a message, nil when it gave none.
    private let ask: (String) async -> String?
    private let apply: (_ sessionID: String, _ name: String) -> Void

    private var progress: [String: SessionNaming.Progress] = [:]
    private var settling: [String: DispatchWorkItem] = [:]
    /// Sessions being looked at, and those that moved again meanwhile.
    private var looking: Set<String> = []
    private var movedMeanwhile: Set<String> = []
    /// The last question put to the model: the next one waits for it, so a
    /// launch with many sessions to name starts one run at a time.
    private var lastQuestion: Task<String?, Never>?

    init(
        settleDelay: TimeInterval = SessionNamer.settleDelay,
        subject: @escaping (String) -> Subject?,
        read: @escaping (_ projectRoot: String, _ ids: [String]) async -> [String: ClaudeChat] = SessionNamer.readTranscripts,
        ask: @escaping (String) async -> String? = SessionNamer.askModel,
        apply: @escaping (_ sessionID: String, _ name: String) -> Void
    ) {
        self.settleDelay = settleDelay
        self.subject = subject
        self.read = read
        self.ask = ask
        self.apply = apply
    }

    /// Something moved in the session: a title, a message, its terminals.
    func sessionChanged(_ sessionID: String) {
        settling[sessionID]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.look(at: sessionID) }
        }
        settling[sessionID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: work)
    }

    /// The session was closed, or took a name of its own.
    func forget(_ sessionID: String) {
        settling.removeValue(forKey: sessionID)?.cancel()
        progress.removeValue(forKey: sessionID)
        movedMeanwhile.remove(sessionID)
    }

    private func look(at sessionID: String) {
        settling.removeValue(forKey: sessionID)
        guard !looking.contains(sessionID) else {
            movedMeanwhile.insert(sessionID)
            return
        }
        guard let subject = subject(sessionID) else { return }
        looking.insert(sessionID)
        Task {
            await self.name(sessionID, subject)
            self.looking.remove(sessionID)
            if self.movedMeanwhile.remove(sessionID) != nil { self.sessionChanged(sessionID) }
        }
    }

    private func name(_ sessionID: String, _ subject: Subject) async {
        let transcripts = await read(subject.projectRoot, subject.conversations.map(\.id))
        let conversations = subject.conversations.map { conversation in
            let transcript = transcripts[conversation.id]
            return SessionNaming.Conversation(
                id: conversation.id,
                title: conversation.title ?? SessionNaming.topic(ofTitle: transcript?.title, launchCommand: nil),
                lastPrompt: transcript?.lastPrompt
            )
        }
        let before = progress[sessionID] ?? SessionNaming.Progress()
        var next = before
        let due = next.isQuestionDue(for: conversations)
        if due { next.asked(about: conversations) }
        progress[sessionID] = next
        guard due else { return }

        let message = SessionNaming.message(
            conversations: conversations,
            currentName: subject.currentName,
            projectName: subject.projectName
        )
        guard let name = await inTurn(message) else {
            progress[sessionID]?.questionFailed(restoring: before)
            return
        }
        apply(sessionID, name)
    }

    private func inTurn(_ message: String) async -> String? {
        let previous = lastQuestion
        let ask = self.ask
        let question = Task { () -> String? in
            _ = await previous?.value
            return await ask(message)
        }
        lastQuestion = question
        return await question.value
    }

    // MARK: - The real thing

    /// Title and last request of each conversation: from this Mac's
    /// transcripts, or from the host's in the remote variant.
    nonisolated static func readTranscripts(projectRoot: String, ids: [String]) async -> [String: ClaudeChat] {
        if Workplace.isRemote {
            guard case .success(let listing) = await RemoteChats.list(projectRoot: projectRoot, only: ids) else { return [:] }
            return Dictionary(listing.chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        return await Task.detached(priority: .utility) {
            var found: [String: ClaudeChat] = [:]
            for id in ids { found[id] = ClaudeChats.chat(id: id, projectRoot: projectRoot) }
            return found
        }.value
    }

    /// One headless run of the small model; nil for any failure. A session
    /// keeps the name it has until the model can be asked again.
    nonisolated static func askModel(_ message: String) async -> String? {
        let output = try? await HeadlessClaude.run(HeadlessClaude.Request(
            model: model,
            effort: nil,
            systemPrompt: SessionNaming.systemPrompt,
            schema: SessionNaming.schema,
            message: message,
            workingDirectory: workingDirectory,
            timeout: timeout
        ))
        return output.flatMap(SessionNaming.name(fromOutput:))
    }
}
