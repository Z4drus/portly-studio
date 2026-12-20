import AppKit
import Combine
import Foundation
import PortlyCore

/// A prompt written on this Mac, on its way to a terminal of the host.
struct PendingPrompt: Codable, Equatable, Identifiable {
    /// Unique, and the host's proof that it already has this prompt.
    var id: String
    var text: String
    /// Pictures already on the host, by path, pasted before the text.
    var pictures: [String]
    var createdAt: Date

    init(id: String = UUID().uuidString.lowercased(), text: String, pictures: [String] = [], createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.pictures = pictures
        self.createdAt = createdAt
    }

    /// The first line, cut short, for the row that says it is waiting.
    var preview: String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let shown = line.count > 72 ? String(line.prefix(71)) + "…" : line
        if shown.isEmpty { return pictures.count == 1 ? "1 picture" : "\(pictures.count) pictures" }
        return shown
    }
}

/// Hands a prompt to the program running in a terminal of the host, once.
///
/// The prompt does not go through the terminal's own connection, which gives
/// no sign of what arrived: it is carried by a command of its own, whose
/// answer says the host took it. An answer lost on the way back is no reason
/// to type the prompt twice: the host keeps the id of each prompt it took and
/// turns a second copy away.
enum RemotePromptDelivery {
    enum Outcome: Equatable {
        case delivered
        /// The host did not answer: the prompt waits and is tried again.
        case unreachable(String)
        /// The terminal's session is not on the host (yet, or any more).
        case sessionMissing
        case failed(String)
    }

    /// Arguments: the session, the prompt's id, then the pictures' paths.
    /// Standard input: the text. Each picture is pasted on its own, which is
    /// how Claude Code attaches a file dragged onto a terminal; the text
    /// follows as one paste, then Return.
    static let script = #"""
    PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
    NAME=$1; ID=$2; shift 2
    t() { tmux -L portly "$@"; }
    t has-session -t "=$NAME" 2>/dev/null || exit 3
    TAKEN="${TMPDIR:-/tmp}/portly-delivered-$(id -u)"
    mkdir -p "$TAKEN" 2>/dev/null
    find "$TAKEN" -mindepth 1 -maxdepth 1 -mmin +2880 -exec rm -rf {} + 2>/dev/null
    # Taking the id is what makes a prompt arrive once: a second try, after
    # an answer lost on its way back, finds it taken and stops here.
    mkdir "$TAKEN/$ID" 2>/dev/null || exit 0
    fail() { rm -rf "$TAKEN/$ID"; exit 4; }
    cat > "$TAKEN/$ID/text" || fail
    for FILE in "$@"; do
      t set-buffer -b "portly-$ID" -- "$FILE" || fail
      t paste-buffer -p -d -b "portly-$ID" -t "=$NAME:" || fail
      sleep 0.25
    done
    if [ -s "$TAKEN/$ID/text" ]; then
      t load-buffer -b "portly-$ID" "$TAKEN/$ID/text" || fail
      t paste-buffer -p -d -b "portly-$ID" -t "=$NAME:" || fail
    fi
    rm -f "$TAKEN/$ID/text"
    # The program reads a paste as one event; Return right behind it would
    # be read as part of it.
    sleep 0.25
    t send-keys -t "=$NAME:" Enter || fail
    exit 0
    """#

    /// What is typed after the pictures: a space keeps the first word off
    /// the last picture's tag.
    static func body(of prompt: PendingPrompt) -> String {
        let text = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompt.pictures.isEmpty || text.isEmpty ? text : " " + text
    }

    static func outcome(of result: RemoteResult) -> Outcome {
        switch result.status {
        case 0: return .delivered
        case 3: return .sessionMissing
        case 255: return .unreachable(result.failureSummary)
        default: return .failed(result.failureSummary)
        }
    }

    static func deliver(_ prompt: PendingPrompt, toSession name: String, on host: RemoteHost = .shared) async -> Outcome {
        let result = await host.run(
            script: script,
            arguments: [name, prompt.id] + prompt.pictures,
            input: Data(body(of: prompt).utf8),
            timeout: 25
        )
        let outcome = outcome(of: result)
        // The agent has its prompt: it is about to work.
        if case .delivered = outcome { DispatchQueue.main.async { host.expectActivity() } }
        return outcome
    }
}

/// A picture pasted into the draft, while and after it travels to the host.
struct RemotePicture: Identifiable, Equatable {
    enum State: Equatable {
        case sending
        /// On the host, at this path.
        case ready(String)
        case failed(String)
    }

    let id: String
    var state: State
}

/// The draft of a remote terminal: a prompt written on this Mac, where
/// typing costs nothing, and sent whole.
///
/// Typing into the terminal itself makes every key a round trip to the host.
/// On a good link nobody notices; on a train each letter comes back late, and
/// with no link at all there is nothing to type into. The draft never leaves
/// this Mac until Return: it is sent in one piece, and when the host does not
/// answer it waits here and goes as soon as it does. The program on the host
/// is untouched: it receives a paste and a Return, as from any terminal.
///
/// Main thread only.
final class RemoteComposer: ObservableObject {
    let paneID: String
    let sessionName: String

    @Published var isOpen = false
    @Published var draft = "" {
        didSet { if draft != oldValue { persist() } }
    }
    @Published private(set) var pictures: [RemotePicture] = []
    /// Prompts sent from here that the host has not taken yet, oldest first.
    @Published private(set) var outbox: [PendingPrompt] = []
    /// What went wrong with a prompt, said under the field until the next one.
    @Published private(set) var notice: String?
    /// Bumped each time the field should take the keyboard.
    @Published private(set) var focusRequest = 0

    /// Asked of the field while it is on screen: does it have its window's
    /// keyboard? Nil while there is no field.
    var fieldHasKeyboard: (() -> Bool)?

    /// Keys pressed in the terminal while it had no link: the field types
    /// them itself when it appears, accents and all.
    private var pendingKeys: [NSEvent] = []
    private var delivering = false
    private var failures = 0
    private var missing = 0
    private var retryWork: DispatchWorkItem?
    private var hostObservation: AnyCancellable?
    private let host: RemoteHost
    private let store: RemoteDraftStore

    init(paneID: String, sessionName: String, host: RemoteHost = .shared, store: RemoteDraftStore = .shared) {
        self.paneID = paneID
        self.sessionName = sessionName
        self.host = host
        self.store = store
        if let saved = store.entry(for: paneID) {
            draft = saved.draft
            outbox = saved.outbox
        }
        // A prompt that was waiting when the app quit goes on waiting, and
        // leaves the moment the host answers.
        hostObservation = host.$reachability
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reachability in
                guard reachability.isOnline else { return }
                self?.deliverNext(now: true)
            }
    }

    // MARK: Opening and closing

    func open() {
        if !isOpen { isOpen = true }
        focusRequest += 1
    }

    /// What ⌘I and the pen do: open the draft, bring the keyboard back to
    /// it when it is open but the terminal has it, and close it otherwise.
    /// Returns true when the draft was closed and the terminal should take
    /// the keyboard.
    @discardableResult
    func toggle() -> Bool {
        if isOpen, fieldHasKeyboard?() == true {
            close()
            return true
        }
        open()
        return false
    }

    /// Open on a key that was meant for a terminal with no link.
    func open(replaying event: NSEvent) {
        pendingKeys.append(event)
        open()
    }

    func close() {
        pendingKeys = []
        if isOpen { isOpen = false }
    }

    func takePendingKeys() -> [NSEvent] {
        defer { pendingKeys = [] }
        return pendingKeys
    }

    /// True for a key that types something, dead keys included: the ones
    /// worth opening a draft for. Arrows, Return, Escape and shortcuts are not.
    static func typesText(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.isDisjoint(with: [.command, .control]) else { return false }
        // A dead key has no character yet, only the one it will combine.
        let characters = (event.characters?.isEmpty == false ? event.characters : event.charactersIgnoringModifiers) ?? ""
        guard let scalar = characters.unicodeScalars.first else { return false }
        if scalar.value < 0x20 || scalar.value == 0x7F { return false }
        // The private range AppKit reports arrows and function keys in.
        return !(0xF700...0xF8FF).contains(scalar.value)
    }

    // MARK: Pictures

    var isSendingPictures: Bool {
        pictures.contains { $0.state == .sending }
    }

    /// Send pasted pictures to the host; each shows in the draft while it
    /// travels and is pasted with the prompt once there.
    func attach(_ clip: RemotePasteboard.Clip) {
        let ids: [String]
        if case .files(let urls) = clip {
            ids = urls.map { _ in UUID().uuidString }
        } else {
            ids = [UUID().uuidString]
        }
        pictures += ids.map { RemotePicture(id: $0, state: .sending) }
        Task.detached(priority: .userInitiated) { [weak self, host] in
            let items = RemotePasteboard.items(from: clip)
            for (index, id) in ids.enumerated() {
                let state: RemotePicture.State
                if items.count == ids.count {
                    switch await RemotePaste.upload(items[index], on: host) {
                    case .success(let path): state = .ready(path)
                    case .failure(let failure): state = .failed(failure.message)
                    }
                } else {
                    state = .failed("This picture could not be read.")
                }
                await MainActor.run { [weak self] in
                    guard let self, let slot = self.pictures.firstIndex(where: { $0.id == id }) else { return }
                    self.pictures[slot].state = state
                }
            }
        }
    }

    func removePicture(_ id: String) {
        pictures.removeAll { $0.id == id }
    }

    // MARK: Sending

    var canSubmit: Bool {
        guard !isSendingPictures else { return false }
        let hasPictures = pictures.contains { if case .ready = $0.state { return true } else { return false } }
        return hasPictures || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Return was pressed: the draft becomes a prompt on its way.
    func submit() {
        guard canSubmit else { return }
        let ready = pictures.compactMap { picture -> String? in
            if case .ready(let path) = picture.state { return path }
            return nil
        }
        outbox.append(PendingPrompt(text: draft, pictures: ready))
        pictures = []
        notice = nil
        draft = ""
        persist()
        deliverNext(now: true)
    }

    /// Take a waiting prompt back into the field, to change it or drop it.
    func recall(_ id: String) {
        // The one being handed over right now may already be on the host.
        guard !(delivering && outbox.first?.id == id),
              let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        let prompt = outbox.remove(at: index)
        restore(prompt)
        persist()
        open()
    }

    /// True while the first prompt of the outbox is with `ssh`: it can no
    /// longer be taken back.
    func isBeingDelivered(_ id: String) -> Bool {
        delivering && outbox.first?.id == id
    }

    private func restore(_ prompt: PendingPrompt) {
        draft = draft.isEmpty ? prompt.text : prompt.text + "\n" + draft
        pictures = prompt.pictures.map { RemotePicture(id: UUID().uuidString, state: .ready($0)) } + pictures
    }

    private func deliverNext(now: Bool = false) {
        if now {
            retryWork?.cancel()
            retryWork = nil
        }
        guard !delivering, retryWork == nil, let next = outbox.first else { return }
        delivering = true
        objectWillChange.send()
        Task { [weak self, host, sessionName] in
            let outcome = await RemotePromptDelivery.deliver(next, toSession: sessionName, on: host)
            await MainActor.run { [weak self] in self?.finish(next, outcome) }
        }
    }

    private func finish(_ prompt: PendingPrompt, _ outcome: RemotePromptDelivery.Outcome) {
        delivering = false
        switch outcome {
        case .delivered:
            outbox.removeAll { $0.id == prompt.id }
            failures = 0
            missing = 0
            persist()
            deliverNext()
        case .unreachable:
            // Kept, and tried again: at once when the host answers, and on a
            // timer for a link that drops packets without ever going down.
            host.refresh()
            retry(after: RemoteReconnect.delay(afterAttempts: failures))
            failures += 1
        case .sessionMissing:
            // A terminal whose pane is attaching right now has its session a
            // moment later; one that ended for good never does.
            missing += 1
            if missing <= 6 {
                retry(after: 2)
            } else {
                giveBack(prompt, saying: "This terminal ended on the host before the prompt reached it. Open a new one, then send it again.")
            }
        case .failed(let reason):
            giveBack(prompt, saying: "The host could not take this prompt: \(reason)")
        }
    }

    private func retry(after delay: TimeInterval) {
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.retryWork = nil
            self?.deliverNext()
        }
        retryWork = work
        objectWillChange.send()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func giveBack(_ prompt: PendingPrompt, saying reason: String) {
        outbox.removeAll { $0.id == prompt.id }
        missing = 0
        restore(prompt)
        notice = reason
        persist()
        open()
    }

    // MARK: Keeping

    private func persist() {
        store.set(RemoteDraftStore.Entry(draft: draft, outbox: outbox), for: paneID)
    }

    /// The pane is closed for good: nothing of it is kept.
    func forget() {
        retryWork?.cancel()
        retryWork = nil
        hostObservation = nil
        store.set(nil, for: paneID)
    }
}

/// Drafts and prompts on their way, kept in a file beside the app's other
/// settings so that quitting loses neither. Main thread only.
final class RemoteDraftStore {
    struct Entry: Codable, Equatable {
        var draft: String
        var outbox: [PendingPrompt]

        var isEmpty: Bool { draft.isEmpty && outbox.isEmpty }
    }

    static let shared = RemoteDraftStore(url: PortlyPaths.configDirectory.appendingPathComponent("drafts.json"))

    private let url: URL
    private var entries: [String: Entry]
    private var saveWork: DispatchWorkItem?

    init(url: URL) {
        self.url = url
        entries = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func entry(for paneID: String) -> Entry? {
        entries[paneID]
    }

    /// Nil, or an entry with nothing in it, removes the pane's.
    func set(_ entry: Entry?, for paneID: String) {
        let next = entry.flatMap { $0.isEmpty ? nil : $0 }
        guard entries[paneID] != next else { return }
        entries[paneID] = next
        // Typing changes the draft at every key: one write once it pauses.
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Write now: the app is quitting.
    func flush() {
        saveWork?.cancel()
        saveWork = nil
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        // Prompts are the user's own words: nobody else on this Mac reads them.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
