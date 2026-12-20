import Foundation

/// How Portly knows that a terminal is at work.
///
/// Two sources, the first always preferred. Claude Code keeps its own account
/// of every conversation it runs (`~/.claude/sessions/<pid>.json`: busy,
/// waiting for you, idle): that is a fact, and nothing the screen does can
/// blur it. Anything else that runs in a terminal (another agent, a build, a
/// log) is only heard through what it prints, which is a guess: a screen
/// drawn again after a window changed size prints as much as an agent does.
enum AgentSignals {
    /// What Claude Code says of the conversations held in this Mac's
    /// terminals, by terminal. Reads files and the process table: call it off
    /// the main thread.
    ///
    /// - Parameter shells: the terminal each shell belongs to, by process id.
    static func local(shells: [Int32: String]) -> [String: AgentStatus] {
        var statuses: [String: AgentStatus] = [:]
        for session in ClaudeActivity.liveSessions() {
            guard let terminal = ClaudeActivity.terminal(of: session.pid, shells: shells) else { continue }
            statuses[terminal] = strongest(statuses[terminal], session.status)
        }
        return statuses
    }

    /// The lines a host adds to its answer, one per Claude Code that runs in
    /// one of Portly's terminals there: `claude`, the terminal's name, what
    /// Claude Code says of itself. One `awk` over every file, and no process
    /// started per conversation: this runs every few seconds.
    static let hostScript = #"""
    awk '
      function flush() { if (name != "") printf "%s\t%s\t%s\n", pid, name, state }
      FILENAME != file {
        flush(); file = FILENAME; name = ""; state = "idle"
        pid = file; sub(/.*\//, "", pid); sub(/\.json$/, "", pid)
      }
      match($0, /"tmux"[ \t]*:[ \t]*"portly-[A-Za-z0-9_-]+/) {
        name = substr($0, RSTART, RLENGTH); sub(/.*"/, "", name)
      }
      match($0, /"status"[ \t]*:[ \t]*"[a-z]+/) {
        state = substr($0, RSTART, RLENGTH); sub(/.*"/, "", state)
      }
      match($0, /"tempo"[ \t]*:[ \t]*"blocked/) { state = "waiting" }
      match($0, /"tempo"[ \t]*:[ \t]*"active/) { state = "busy" }
      END { flush() }
    ' "$HOME"/.claude/sessions/*.json 2>/dev/null | while IFS="$(printf '\t')" read -r pid name state; do
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      kill -0 "$pid" 2>/dev/null && printf 'claude\t%s\t%s\n' "$name" "$state"
    done
    """#

    /// One of the host's `claude` lines, already split: the terminal's name
    /// and what Claude Code says there.
    static func hostEntry(fields: [String]) -> (terminal: String, status: AgentStatus)? {
        guard fields.count >= 3, fields[0] == "claude", !fields[1].isEmpty else { return nil }
        return (fields[1], status(named: fields[2]))
    }

    static func status(named name: String) -> AgentStatus {
        switch name {
        case "busy": return .busy
        case "waiting": return .waiting
        default: return .idle
        }
    }

    /// Two Claude Code in one terminal: the one at work is the news, then the
    /// one that waits for you.
    static func strongest(_ known: AgentStatus?, _ other: AgentStatus) -> AgentStatus {
        guard let known else { return other }
        func rank(_ status: AgentStatus) -> Int {
            switch status {
            case .busy: return 3
            case .waiting: return 2
            case .idle: return 1
            case .gone: return 0
            }
        }
        return rank(other) > rank(known) ? other : known
    }
}

/// The seconds in which a terminal printed something.
///
/// Work is told from a repaint by its length, not by its volume: an agent
/// that thinks or writes prints second after second, a screen drawn again
/// prints everything at once and falls silent.
struct OutputPulse: Equatable {
    /// Whole seconds in which output arrived, oldest first, each once.
    private(set) var seconds: [Int] = []

    /// Seconds kept: twice the longest stretch anybody reads.
    static let capacity = 16
    /// In how many seconds of the stretch read output must have arrived for
    /// it to count as streaming.
    static let streamingSeconds = 4

    mutating func record(at date: Date) {
        let second = Int(date.timeIntervalSinceReferenceDate.rounded(.down))
        guard seconds.last != second else { return }
        seconds.append(second)
        if seconds.count > Self.capacity { seconds.removeFirst(seconds.count - Self.capacity) }
    }

    /// Whether output arrived in enough of the last `window` seconds.
    func isStreaming(within window: TimeInterval, now: Date) -> Bool {
        let current = Int(now.timeIntervalSinceReferenceDate.rounded(.down))
        let oldest = current - Int(window.rounded(.up)) + 1
        return seconds.filter { $0 >= oldest && $0 <= current }.count >= Self.streamingSeconds
    }
}

extension PaneActivity {
    /// What a terminal's mark becomes, a second later.
    ///
    /// Finishing is an event: it leaves its mark until you look. Waiting is
    /// a state: its mark is there, away from your eyes, for as long as the
    /// agent waits, whether or not it was seen to work before, and goes with
    /// the question.
    ///
    /// - Parameters:
    ///   - working: whether it is at work now.
    ///   - waiting: whether it stopped on a question or a permission request.
    ///   - onScreen: whether you are looking at it.
    func following(working: Bool, waiting: Bool = false, onScreen: Bool) -> PaneActivity {
        if working { return .working }
        if waiting { return onScreen ? .idle : .waiting }
        switch self {
        case .working: return onScreen ? .idle : .finished
        case .finished: return onScreen ? .idle : .finished
        case .waiting, .idle: return .idle
        }
    }

    /// The mark, for VoiceOver.
    var spokenValue: String {
        switch self {
        case .working: return "Working"
        case .finished: return "Finished, not seen yet"
        case .waiting: return "Waiting for your answer"
        case .idle: return ""
        }
    }
}
