import Foundation

/// What a remote terminal starts with: the agent's command, and the Claude Code
/// conversation it should open or bring back. Whether that conversation already
/// has a transcript is decided on the host, where the transcripts are.
struct RemoteLaunch: Equatable {
    /// The preset's command, without any conversation flag.
    var command: String
    var conversationID: String?

    init(command: String, conversationID: String? = nil) {
        self.command = command
        self.conversationID = conversationID
    }
}

/// A terminal on the host: a `tmux` session that outlives the connection, and
/// the `ssh` command that attaches this Mac to it.
///
/// `tmux` runs on a socket of its own (`-L portly`) with settings written by
/// Portly, so nothing here touches the sessions or the configuration the host's
/// owner keeps for themselves.
enum RemotePane {
    /// The host session behind a pane, the quick terminal of a project or a
    /// tab of the free terminal. Stable across launches: that is how a
    /// relaunched app finds its terminals again.
    static func sessionName(for id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = String(id.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return "portly-" + cleaned
    }

    /// Printed by the host as the first thing it does on a new connection,
    /// once its side of the line has stopped echoing: from there on, what is
    /// typed reaches the session and nothing else. An operating system
    /// command no terminal knows, so it draws nothing.
    static let readyMarker = "\u{1B}]7737;portly-ready\u{07}"

    /// The arguments `ssh` is started with to show the terminal.
    static func sshArguments(
        alias: String,
        sessionName: String,
        directory: String,
        launch: RemoteLaunch?,
        columns: Int,
        rows: Int
    ) -> [String] {
        let positional = [
            sessionName,
            directory,
            launch?.command ?? "",
            launch?.conversationID ?? "",
            String(max(columns, 20)),
            String(max(rows, 5)),
        ]
        let remote = (["exec", "/bin/sh", "-c", RemoteSSH.quoted(attachScript), "portly"] + positional.map(RemoteSSH.quoted))
            .joined(separator: " ")
        return RemoteSSH.terminalOptions + [alias, remote]
    }

    /// Runs on the host, as `sh -c`, with a terminal attached.
    ///
    /// A session that already exists is simply attached: its shell and its
    /// agent never stopped. A new one starts a login shell in the project and
    /// types the agent's command into it, resuming the conversation when the
    /// host has its transcript. A host without `tmux` still gets a shell, with
    /// a line saying it will not survive the connection.
    ///
    /// Colours reach this Mac in 24 bits: `tmux` is told the terminal takes
    /// them, and Claude Code, which falls back to the 256-colour palette as
    /// soon as it sees `tmux` (its orange turns pink, its greys shift), is
    /// told through `CLAUDE_CODE_TMUX_TRUECOLOR` that it need not.
    ///
    /// The window title is passed on to this Mac, which is how Claude Code's
    /// name for a conversation reaches the pane header; a title that is only
    /// the host's name (what a bare shell reports) is passed on as empty, so
    /// the pane keeps its own.
    ///
    /// The line is put in raw mode before anything else, and the mark that
    /// says so is what this Mac waits for before it sends a key: until
    /// `tmux` takes the line over, a cooked one would echo every byte back
    /// and hand `tmux` whatever fitted in an edited line.
    static let attachScript = #"""
    stty raw -echo 2>/dev/null
    printf '\033]7737;portly-ready\007'
    NAME=$1; ROOT=$2; LAUNCH=$3; CONVERSATION=$4; COLUMNS_WANTED=$5; ROWS_WANTED=$6
    PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; export PATH
    if [ -n "$ROOT" ] && [ ! -d "$ROOT" ]; then
      printf '\033[2m[portly] %s is not a folder on this host; starting in the home folder.\033[0m\r\n' "$ROOT"
    fi
    if ! command -v tmux >/dev/null 2>&1; then
      printf '\033[2m[portly] tmux is not installed on this host: this terminal ends with the connection.\033[0m\r\n'
      cd "$ROOT" 2>/dev/null || cd
      stty sane 2>/dev/null
      exec "${SHELL:-/bin/sh}" -l
    fi
    CONF="${TMPDIR:-/tmp}/portly-tmux-$(id -u).conf"
    cat > "$CONF" <<'PORTLY_TMUX'
    set -g status off
    set -g mouse on
    set -g history-limit 50000
    set -s escape-time 0
    set -g focus-events on
    set -g set-titles on
    set -g set-titles-string "#{?#{||:#{==:#{pane_title},#{host}},#{==:#{pane_title},#{host_short}}},,#{pane_title}}"
    set -s terminal-features[90] "xterm-256color:RGB:clipboard:title"
    set -s set-clipboard on
    set -g window-size latest
    setw -g aggressive-resize on
    PORTLY_TMUX
    # Under a `screen` terminal name tmux draws italics as reverse video, so
    # the `tmux` one is used wherever the host's terminal database has it.
    INFOCMP=/usr/bin/infocmp; [ -x "$INFOCMP" ] || INFOCMP=infocmp
    if "$INFOCMP" tmux-256color >/dev/null 2>&1; then
      echo 'set -g default-terminal "tmux-256color"' >> "$CONF"
    else
      echo 'set -g default-terminal "screen-256color"' >> "$CONF"
    fi
    t() { tmux -L portly -f "$CONF" "$@"; }
    # A server already running read an older copy of these settings.
    t source-file "$CONF" 2>/dev/null
    if ! t has-session -t "=$NAME" 2>/dev/null; then
      cd "$ROOT" 2>/dev/null || cd
      t new-session -d -s "$NAME" -x "$COLUMNS_WANTED" -y "$ROWS_WANTED" -c "$PWD" \
        -e PORTLY=1 -e PORTLY_STUDIO=1 -e PORTLY_REMOTE=1 \
        -e COLORTERM=truecolor -e CLAUDE_CODE_TMUX_TRUECOLOR=1 \
        -e "PORTLY_PROJECT_ROOT=$PWD" || exit 1
      if [ -n "$LAUNCH" ]; then
        COMMAND=$LAUNCH
        if [ -n "$CONVERSATION" ]; then
          if ls "$HOME"/.claude/projects/*/"$CONVERSATION".jsonl >/dev/null 2>&1; then
            COMMAND="$LAUNCH --resume $CONVERSATION"
          else
            COMMAND="$LAUNCH --session-id $CONVERSATION"
          fi
        fi
        # Give the login shell a moment to draw its prompt, so the command
        # reads as typed there rather than echoed twice.
        sleep 0.4
        t send-keys -t "=$NAME:" -l "$COMMAND"
        t send-keys -t "=$NAME:" Enter
      fi
    fi
    # One terminal, one client: a connection that died without a word (a
    # sleep, a network that changed) would otherwise stay attached on the
    # host until its own timeout, long after this one took over.
    exec tmux -L portly -f "$CONF" attach-session -d -t "=$NAME"
    """#

    /// Ends a session for good. Argument: its name.
    static let endScript = #"""
    PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
    tmux -L portly kill-session -t "=$1" 2>/dev/null
    exit 0
    """#
}

// MARK: - Folders on the host

struct RemoteFolder: Identifiable, Equatable {
    var name: String
    /// A repository, as far as a `.git` entry tells.
    var isRepository: Bool
    var id: String { name }
}

struct RemoteDirectoryListing: Equatable {
    /// The folder that was listed, resolved by the host.
    var path: String
    var folders: [RemoteFolder]

    /// The folder above, nil at the root.
    var parent: String? {
        guard path != "/" else { return nil }
        let up = (path as NSString).deletingLastPathComponent
        return up.isEmpty ? "/" : up
    }
}

enum RemoteFiles {
    /// Lists the folders of `$1` (the home folder when it is empty). The first
    /// line is the path with every link resolved, which is the form Claude
    /// Code files a project under; each folder follows as `D`, name, and 1
    /// when it holds a `.git`.
    static let listScript = #"""
    if [ -n "$1" ]; then cd -- "$1" 2>/dev/null || { echo "Not a folder: $1" >&2; exit 2; }; else cd || exit 2; fi
    pwd -P
    for entry in *; do
      [ -d "$entry" ] || continue
      if [ -e "$entry/.git" ]; then repo=1; else repo=0; fi
      printf 'D\t%s\t%s\n' "$entry" "$repo"
    done
    exit 0
    """#

    static func parseListing(_ text: String) -> RemoteDirectoryListing? {
        var lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard !lines.isEmpty else { return nil }
        let path = lines.removeFirst()
        guard path.hasPrefix("/") else { return nil }
        let folders = lines.compactMap { line -> RemoteFolder? in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3, fields[0] == "D", !fields[1].isEmpty else { return nil }
            return RemoteFolder(name: fields[1], isRepository: fields[2] == "1")
        }
        return RemoteDirectoryListing(
            path: path,
            folders: folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        )
    }

    static func list(_ path: String, on host: RemoteHost = .shared) async -> Result<RemoteDirectoryListing, RemoteFailure> {
        let result = await host.run(script: listScript, arguments: [path])
        guard result.succeeded, let listing = parseListing(result.stdout) else {
            return .failure(RemoteFailure(message: result.failureSummary, hostUnreachable: result.connectionFailed))
        }
        return .success(listing)
    }
}

extension RemoteFiles {
    /// The names already at the root of `$1`, one per line.
    static let namesScript = #"""
    cd -- "$1" 2>/dev/null || exit 2
    ls -1A
    """#

    /// A name no entry of `taken` has: `shot.png`, then `shot-2.png`…
    static func uniqueName(for original: String, taken: Set<String>) -> String {
        guard taken.contains(original) else { return original }
        let base = (original as NSString).deletingPathExtension
        let ext = (original as NSString).pathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            if !taken.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// Sends dropped files to the project root on the host, over the shared
    /// connection. Name clashes get a numeric suffix, as on this Mac. Off the
    /// main thread only.
    static func upload(urls: [URL], toRoot root: String, alias: String) -> DropOutcome {
        var outcome = DropOutcome(copied: [], skipped: [], failed: [])
        let listing = RemoteSSH.run(alias: alias, script: namesScript, arguments: [root], timeout: 15)
        guard listing.succeeded else {
            outcome.failed = urls.map(\.lastPathComponent)
            return outcome
        }
        var taken = Set(listing.stdout.split(whereSeparator: \.isNewline).map(String.init))
        for url in urls {
            let name = uniqueName(for: url.lastPathComponent, taken: taken)
            let destination = (root.hasSuffix("/") ? root : root + "/") + name
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/scp")
            process.arguments = [
                "-q", "-r", "-p",
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=8",
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(RemoteSSH.controlPath)",
                "-o", "ControlPersist=300",
                "--", url.path, "\(alias):\(destination)",
            ]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                outcome.failed.append(url.lastPathComponent)
                continue
            }
            if process.terminationStatus == 0 {
                taken.insert(name)
                outcome.copied.append(name)
            } else {
                outcome.failed.append(url.lastPathComponent)
            }
        }
        return outcome
    }
}

struct RemoteFailure: Error, Equatable {
    var message: String
    var hostUnreachable: Bool
}

// MARK: - Conversations on the host

enum RemoteChats {
    /// Python 3, on the host: the same reading of the transcripts' head and
    /// tail that `ClaudeChats` does on this Mac, printed as one JSON object.
    /// Argument: the project root.
    static let listScript = #"""
    import glob, json, os, sys

    root = sys.argv[1]
    base = os.path.join(os.path.expanduser("~"), ".claude", "projects")
    names = [root.replace("/", "-"), "".join(c if (c.isascii() and c.isalnum()) else "-" for c in root)]
    LIMIT = 140

    def one_line(text):
        flat = " ".join(part.strip() for part in text.splitlines() if part.strip())
        if not flat:
            return None
        return flat[: LIMIT - 1] + "…" if len(flat) > LIMIT else flat

    def field(line, keys):
        try:
            entry = json.loads(line)
        except Exception:
            return None
        for key in keys:
            value = entry.get(key) if isinstance(entry, dict) else None
            if isinstance(value, str) and one_line(value):
                return one_line(value)
        return None

    def stamp(line):
        try:
            entry = json.loads(line)
        except Exception:
            return None
        if isinstance(entry, dict) and entry.get("type") in ("user", "assistant"):
            value = entry.get("timestamp")
            return value if isinstance(value, str) else None
        return None

    def prompt(line):
        try:
            entry = json.loads(line)
        except Exception:
            return None
        if not isinstance(entry, dict) or entry.get("type") != "user" or entry.get("isMeta") is True:
            return None
        message = entry.get("message")
        if not isinstance(message, dict):
            return None
        content = message.get("content")
        text = None
        if isinstance(content, str):
            text = content
        elif isinstance(content, list):
            for part in content:
                if isinstance(part, dict) and part.get("type") == "text" and isinstance(part.get("text"), str):
                    text = part["text"]
                    break
        if not text or text.strip().startswith("<"):
            return None
        return one_line(text)

    def read(path):
        size = os.path.getsize(path)
        if size <= 0:
            return None
        found = {}
        with open(path, "rb") as handle:
            for window in (128 * 1024, 1024 * 1024, 8 * 1024 * 1024):
                start = size - window if size > window else 0
                handle.seek(start)
                lines = [line for line in handle.read().split(b"\n") if line]
                if start != 0 and lines:
                    lines = lines[1:]
                found = {}
                for line in reversed(lines):
                    if "custom" not in found and b'"type":"custom-title"' in line:
                        found["custom"] = field(line, ["customTitle", "title"])
                    elif "ai" not in found and b'"type":"ai-title"' in line:
                        found["ai"] = field(line, ["aiTitle", "title"])
                    elif "prompt" not in found and b'"type":"last-prompt"' in line:
                        found["prompt"] = field(line, ["lastPrompt"])
                    elif "last" not in found and (b'"type":"user"' in line or b'"type":"assistant"' in line):
                        value = stamp(line)
                        if value:
                            found["last"] = value
                    if all(key in found for key in ("custom", "ai", "prompt", "last")):
                        break
                if "last" in found or start == 0:
                    break
            if "last" not in found:
                return None
            title = found.get("custom") or found.get("ai")
            if not title:
                handle.seek(0)
                head = handle.read(256 * 1024)
                lines = [line for line in head.split(b"\n") if line]
                if not head.endswith(b"\n") and lines:
                    lines = lines[:-1]
                first = None
                for line in lines:
                    if b'"type":"custom-title"' in line:
                        title = field(line, ["customTitle", "title"])
                    elif b'"type":"ai-title"' in line:
                        title = field(line, ["aiTitle", "title"])
                    elif first is None and b'"type":"user"' in line:
                        first = prompt(line)
                    if title:
                        break
                title = title or first
        return {"title": title, "lastPrompt": found.get("prompt"), "lastExchange": found["last"]}

    chats, seen = [], set()
    for name in dict.fromkeys(names):
        for path in glob.glob(os.path.join(base, name, "*.jsonl")):
            identifier = os.path.basename(path)[: -len(".jsonl")]
            if identifier in seen:
                continue
            seen.add(identifier)
            try:
                summary = read(path)
            except Exception:
                summary = None
            if summary:
                summary["id"] = identifier
                chats.append(summary)

    running = []
    for path in glob.glob(os.path.join(os.path.expanduser("~"), ".claude", "sessions", "*.json")):
        try:
            with open(path) as handle:
                entry = json.load(handle)
            os.kill(int(entry["pid"]), 0)
            running.append(entry["sessionId"])
        except Exception:
            continue

    json.dump({"chats": chats, "running": running}, sys.stdout)
    """#

    private struct Payload: Decodable {
        struct Chat: Decodable {
            var id: String
            var title: String?
            var lastPrompt: String?
            var lastExchange: String
        }
        var chats: [Chat]
        var running: [String]
    }

    static func parse(_ text: String) -> (chats: [ClaudeChat], running: Set<String>)? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(text.utf8)) else { return nil }
        let chats = payload.chats.compactMap { chat -> ClaudeChat? in
            guard let date = ClaudeTranscripts.parseTimestamp(chat.lastExchange) else { return nil }
            return ClaudeChat(
                id: chat.id,
                title: chat.title ?? "Untitled chat",
                lastPrompt: chat.lastPrompt,
                lastExchange: date
            )
        }
        return (chats.sorted { $0.lastExchange > $1.lastExchange }, Set(payload.running))
    }

    /// The project's past conversations and the ones running right now, as
    /// the host tells them.
    static func list(
        projectRoot: String,
        on host: RemoteHost = .shared
    ) async -> Result<(chats: [ClaudeChat], running: Set<String>), RemoteFailure> {
        let result = await host.run(
            script: listScript,
            arguments: [projectRoot],
            interpreter: "python3 -",
            timeout: 30
        )
        guard result.succeeded, let parsed = parse(result.stdout) else {
            let message = result.status == 127
                ? "Python 3 is needed on the host to list its conversations."
                : result.failureSummary
            return .failure(RemoteFailure(message: message, hostUnreachable: result.connectionFailed))
        }
        return .success(parsed)
    }
}

// MARK: - Workspace trust on the host

/// The remote counterpart of `ClaudeTrust`: answers Claude Code's "do you
/// trust this folder?" for a project just added, in the host's own config.
///
/// Without it the first agent terminal of a new project opens on that dialog,
/// and Claude Code then starts over under a conversation id of its own, which
/// the pane can no longer resume. The host's file is fetched, patched here by
/// the same byte-splicing code the local app uses, and written back only if
/// nobody touched it meanwhile.
enum RemoteTrust {
    /// Prints the SHA-256 of Claude Code's global config, a newline, then the
    /// file itself. Exit 3 when the host has no such file.
    static let readScript = #"""
    f="$HOME/.claude/.config.json"; [ -f "$f" ] || f="$HOME/.claude.json"
    [ -f "$f" ] || exit 3
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f" | cut -d" " -f1; else shasum -a 256 "$f" | cut -d" " -f1; fi
    cat "$f"
    """#

    /// Reads the new file from its standard input and puts it in place when
    /// the one on disk still has the SHA-256 given as `$1`. Exit 4 when it
    /// changed meanwhile: nothing is written.
    static let writeScript = #"""
    f="$HOME/.claude/.config.json"; [ -f "$f" ] || f="$HOME/.claude.json"
    [ -f "$f" ] || exit 3
    tmp="$f.portly.$$"; umask 077
    cat > "$tmp" || { rm -f "$tmp"; exit 1; }
    if command -v sha256sum >/dev/null 2>&1; then now=$(sha256sum "$f" | cut -d" " -f1); else now=$(shasum -a 256 "$f" | cut -d" " -f1); fi
    if [ "$now" != "$1" ] || [ ! -s "$tmp" ]; then rm -f "$tmp"; exit 4; fi
    chmod 600 "$tmp" && mv "$tmp" "$f"
    """#

    enum Outcome: Equatable {
        case approved
        case alreadyApproved
        /// No Claude Code config on the host, or its home folder itself.
        case nothingToDo
        case failed(String)
    }

    /// Splits what `readScript` printed into the checksum and the file.
    static func parseRead(_ output: String) -> (checksum: String, config: Data)? {
        guard let newline = output.firstIndex(of: "\n") else { return nil }
        let checksum = String(output[..<newline])
        guard checksum.count == 64, checksum.allSatisfy(\.isHexDigit) else { return nil }
        return (checksum, Data(output[output.index(after: newline)...].utf8))
    }

    /// `root` is the folder as the host resolved it, which is the key Claude
    /// Code files it under.
    static func approve(root: String, on host: RemoteHost = .shared) async -> Outcome {
        if let home = host.homeDirectory, root == home { return .nothingToDo }
        // Twice at most: the second try is for a file Claude Code rewrote
        // between the read and the write.
        for _ in 0..<2 {
            let read = await host.run(script: readScript)
            if read.status == 3 { return .nothingToDo }
            guard read.succeeded, let current = parseRead(read.stdout) else {
                return .failed(read.failureSummary)
            }
            guard let patched = try? ClaudeTrust.patching(current.config, keys: [root]) else {
                return .failed("The host's Claude Code config is not a JSON object Portly can extend.")
            }
            if patched.approved == 0 { return .alreadyApproved }
            guard let text = String(data: patched.data, encoding: .utf8) else {
                return .failed("The host's Claude Code config is not valid UTF-8.")
            }
            let write = await host.run(
                script: text,
                arguments: [current.checksum],
                interpreter: "/bin/sh -c " + RemoteSSH.quoted(writeScript) + " portly"
            )
            if write.succeeded { return .approved }
            if write.status != 4 { return .failed(write.failureSummary) }
        }
        return .failed("The host's Claude Code config kept changing; the folder was left as it was.")
    }
}
