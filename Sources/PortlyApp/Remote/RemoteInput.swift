import Foundation

/// What a terminal says on its own, as opposed to what its user types.
///
/// Mouse reports, focus reports and the answers to a program's questions leave
/// through the same pipe as the keyboard. While a connection is being made
/// they have nowhere to go: `ssh` has not put the line in raw mode yet, so
/// they come back as `^[[<35;40;12M` scribbled over the screen, and the part
/// that does get through reaches the program on the host cut in two, typed
/// into its prompt as if it were text.
enum TerminalReports {
    /// Turns off, in the emulator on this Mac, every mode that makes it send
    /// something without a key being pressed: mouse tracking in all its
    /// encodings, and focus reports. The host turns back on what it needs
    /// when it attaches; the screen is left as it is. Bracketed paste stays:
    /// a paste held back must still arrive as one.
    static let silence = [1000, 1002, 1003, 1005, 1006, 1015, 1016, 1004]
        .map { "\u{1B}[?\($0)l" }
        .joined()

    private static let escape: UInt8 = 0x1B

    /// True for a sequence the emulator sends by itself. Everything a key or
    /// a paste produces is false, arrows and function keys included.
    static func isReport(_ bytes: ArraySlice<UInt8>) -> Bool {
        let data = Array(bytes)
        guard data.count >= 2, data[0] == escape else { return false }
        switch data[1] {
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"):
            // An answer to a colour, capability or status question.
            return true
        case UInt8(ascii: "["):
            return isControlReport(data)
        default:
            return false
        }
    }

    private static func isControlReport(_ data: [UInt8]) -> Bool {
        guard data.count >= 3, let final = data.last else { return false }
        let first = data[2]
        // Device attributes and mode reports carry a private marker no key has.
        if first == UInt8(ascii: "?") || first == UInt8(ascii: ">") { return true }
        // Mouse, in the SGR encoding.
        if first == UInt8(ascii: "<") { return final == UInt8(ascii: "M") || final == UInt8(ascii: "m") }
        // Mouse, in the original encoding: three raw bytes after the M.
        if first == UInt8(ascii: "M") { return data.count == 6 }
        // Focus gained, focus lost.
        if data.count == 3 { return first == UInt8(ascii: "I") || first == UInt8(ascii: "O") }
        let parameters = data[2..<(data.count - 1)]
        let numeric = parameters.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == UInt8(ascii: ";") }
        if numeric {
            // Cursor position, status, window size, and mouse as urxvt writes it.
            return [UInt8(ascii: "R"), UInt8(ascii: "n"), UInt8(ascii: "t"), UInt8(ascii: "M")].contains(final)
        }
        // A mode report without the private marker: `CSI Ps ; Pm $ y`.
        return final == UInt8(ascii: "y") && parameters.last == UInt8(ascii: "$")
    }
}

/// Holds what is typed into a remote terminal while its connection is not
/// ready to take it, and hands it over, in order, once it is.
///
/// Reports are never held: by the time the host is attached they describe a
/// mouse and a focus that have moved on.
struct RemoteInputGate {
    enum Disposition: Equatable {
        /// The link is ready: write it now.
        case pass
        /// Kept for when the link is ready.
        case held
        case dropped
    }

    /// Generous for typing ahead and for a paste; a runaway source stops here.
    static let capacity = 256 * 1024
    /// Keys older than this are not typed into a terminal that may have
    /// moved on since: after a long outage they would land anywhere.
    static let patience: TimeInterval = 15

    private(set) var isHolding = false
    private var held: [UInt8] = []
    private var heldSince: Date?

    var isEmpty: Bool { held.isEmpty }

    /// From now on, input waits. What already waits is kept.
    mutating func hold() {
        isHolding = true
    }

    mutating func take(_ bytes: ArraySlice<UInt8>, now: Date = Date()) -> Disposition {
        guard isHolding else { return .pass }
        if TerminalReports.isReport(bytes) { return .dropped }
        guard held.count + bytes.count <= Self.capacity else { return .dropped }
        if held.isEmpty { heldSince = now }
        held.append(contentsOf: bytes)
        return .held
    }

    /// The link is ready: returns what waited, unless it waited too long.
    mutating func open(now: Date = Date()) -> [UInt8] {
        isHolding = false
        defer { discard() }
        guard let heldSince, now.timeIntervalSince(heldSince) <= Self.patience else { return [] }
        return held
    }

    /// Forget what waits, without changing whether input is held.
    mutating func discard() {
        held = []
        heldSince = nil
    }
}

/// Tells a slow link from one slow answer.
///
/// Asking the host costs a shell there whatever the network is like, so what
/// counts is how much longer than the quickest answer one takes. Two in a
/// row either way before the verdict changes: a host busy for a second is
/// not a train, and a train that answers once in time is still a train.
struct SlowLinkDetector: Equatable {
    /// An answer this much slower than the quickest one is a slow one.
    static let margin: TimeInterval = 0.6
    static let streak = 2

    private(set) var isSlow = false
    private var quickest: TimeInterval?
    private var run = 0

    mutating func record(answer: TimeInterval) {
        let best = min(quickest ?? answer, answer)
        quickest = best
        let slowNow = answer - best > Self.margin
        guard slowNow != isSlow else {
            run = 0
            return
        }
        run += 1
        if run >= Self.streak {
            isSlow = slowNow
            run = 0
        }
    }

    /// The host stopped answering: that is not slow, it is away.
    mutating func recordSilence() {
        isSlow = false
        run = 0
    }
}

/// Finds a mark in a terminal's output: the one the host prints once its
/// side of the line no longer echoes what it is sent, or the one that says
/// an agent there asks this Mac to show something. The output arrives in
/// pieces of any size, so a mark may straddle two of them. A mark starts
/// with an escape and holds no other.
struct TerminalMarkScanner {
    private let marker: [UInt8]
    private var matched = 0

    init(mark: String) {
        marker = Array(mark.utf8)
    }

    mutating func reset() {
        matched = 0
    }

    /// True when the mark ends inside `bytes`.
    mutating func sees(_ bytes: ArraySlice<UInt8>) -> Bool {
        for byte in bytes {
            if byte == marker[matched] {
                matched += 1
                if matched == marker.count {
                    matched = 0
                    return true
                }
            } else {
                // The mark starts with an escape that appears nowhere else
                // in it: a mismatch can only restart on that byte.
                matched = byte == marker[0] ? 1 : 0
            }
        }
        return false
    }
}

/// When a remote terminal says it is waiting for its host.
enum RemoteSync {
    /// A key whose effect has not come back after this long may be in flight
    /// on a slow link, or may be one that draws nothing: the host is asked.
    static let echoGrace: TimeInterval = 0.4
    /// No effect and no answer after this much longer: the pane says so.
    static let answerGrace: TimeInterval = 0.45
    /// Output that came without the host's mark for this long is `ssh`
    /// itself asking something (a password, a host key): let the answer in.
    static let promptGrace: TimeInterval = 1.5
}
