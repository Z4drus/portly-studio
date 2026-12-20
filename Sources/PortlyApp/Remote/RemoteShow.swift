import Foundation
import PortlyCore
import UniformTypeIdentifiers

/// What the host asks this Mac to show: a file, a folder, a page.
///
/// An agent on the host has no screen the user looks at. When it has
/// something to put in front of them, a picture, a PDF, a folder of results,
/// the page it just changed, it runs `portly-show` there. That command only
/// writes a request in a folder of the host; this Mac, which already talks to
/// the host, finds the request, comes and takes what it names, and opens it
/// here. Nothing on the host ever connects to this Mac.
struct ShowRequest: Decodable, Equatable, Identifiable {
    struct Item: Decodable, Equatable {
        var kind: String
        var path: String?
        var name: String?
        var size: Int64?
        var url: String?
    }

    enum Action: String {
        /// Put it in front of the user now.
        case open
        /// Leave it in their Downloads.
        case download
    }

    static let supportedVersion = 1
    /// A request older than this is not acted on: a picture opening by
    /// itself an hour after it was asked for would only be a surprise.
    static let freshness: TimeInterval = 10 * 60

    var version: Int
    var id: String
    var createdAt: TimeInterval
    var session: String
    /// The folder the agent worked in when it asked: how the request is
    /// filed under a project. Absent from requests of an older command.
    var cwd: String?
    var action: String
    var items: [Item]

    /// The request as the host wrote it, or nil for anything else.
    static func decode(_ data: Data) -> ShowRequest? {
        try? JSONDecoder().decode(ShowRequest.self, from: data)
    }

    /// Why this request cannot be acted on, or nil when it can. Everything
    /// in it comes from the host: nothing is trusted before it is checked.
    func problem(hostNow: TimeInterval) -> String? {
        guard version == Self.supportedVersion else {
            return "This Portly Remote does not read version \(version) requests; update it."
        }
        guard Self.isSafeIdentifier(id) else { return "The request has no usable identifier." }
        guard Action(rawValue: action) != nil else { return "Unknown action: \(action)." }
        guard !items.isEmpty, items.count <= 50 else { return "The request names nothing to show, or too much at once." }
        guard hostNow - createdAt <= Self.freshness else { return "This request waited too long and was not shown." }
        for item in items {
            switch item.kind {
            case "url":
                guard let text = item.url, ShowPolicy.webURL(text) != nil else {
                    return "Only http and https addresses can be opened."
                }
            case "file", "folder":
                guard let path = item.path, path.hasPrefix("/"), !path.contains("\0"),
                      let name = item.name, ShowPolicy.isSafeName(name) else {
                    return "The request names a file without a usable path or name."
                }
            default:
                return "Unknown kind of thing to show: \(item.kind)."
            }
        }
        return nil
    }

    static func isSafeIdentifier(_ text: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return !text.isEmpty && text.count <= 80 && text.unicodeScalars.allSatisfy(allowed.contains)
    }
}

/// What this Mac accepts to do with something the host sends it.
///
/// The host is the user's own machine, but what runs there is an agent that
/// reads the web and other people's files: what it asks for is treated as a
/// request, not as an order. A document is opened; a program is not.
enum ShowPolicy {
    /// An address a browser may be handed: http or https, nothing else. A
    /// `file:` address would read this Mac, and a custom scheme can start
    /// any app with any argument.
    static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// The port of an address that means the host itself, nil for any other.
    static func hostLocalPort(of url: URL) -> Int? {
        guard let host = url.host?.lowercased(), ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) else { return nil }
        return url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    /// A name that stays inside the folder it is written to.
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0") && name.utf8.count <= 255
    }

    /// True for a file that only shows something when opened: a picture, a
    /// PDF, a film, text. Anything that could run (a script, an app, an
    /// installer, a shortcut to a location, a page with its own scripts) is
    /// fetched and pointed at in the Finder, and opening it stays the user's
    /// own gesture.
    static func opensDirectly(_ file: URL) -> Bool {
        guard let type = UTType(filenameExtension: file.pathExtension.lowercased()) else { return false }
        let runnable: [UTType] = [.executable, .script, .application, .bundle, .html, .archive, .diskImage, .internetLocation, .aliasFile]
        if runnable.contains(where: type.conforms(to:)) { return false }
        let documents: [UTType] = [.image, .pdf, .audiovisualContent, .text]
        return documents.contains(where: type.conforms(to:))
    }
}

/// Something an agent on the host showed, as the journal `portly-show` keeps
/// there tells it: on this Mac, or on a phone that follows the same sessions.
///
/// The journal is how what went to the phone is found again here. An entry is
/// only a record: showing it again makes a new request out of it, which goes
/// through every check a request from the host goes through.
struct ShownEntry: Decodable, Equatable, Identifiable {
    struct Item: Decodable, Equatable {
        var kind: String
        var path: String?
        var name: String?
        var size: Int64?
        var url: String?
        /// What the host found when it was asked just now: whether the file
        /// is still there, whether a server still listens on the port of a
        /// page of its own. Nil for what it cannot tell (a page elsewhere).
        var available: Bool?

        /// The name to list it under: the file's, or the address without
        /// its scheme.
        var label: String {
            if let name, !name.isEmpty { return name }
            guard let url, let parts = URLComponents(string: url), let host = parts.host else { return url ?? kind }
            return host + (parts.port.map { ":\($0)" } ?? "") + (parts.path == "/" ? "" : parts.path)
        }

        var request: ShowRequest.Item {
            ShowRequest.Item(kind: kind, path: path, name: name, size: size, url: url)
        }
    }

    var version: Int
    var id: String
    var createdAt: TimeInterval
    var session: String
    var cwd: String
    var action: String
    /// `phone` or `remote`: who the request was for.
    var audience: String
    var items: [Item]

    var wasShownOnPhone: Bool { audience == "phone" }

    /// The folder the agent worked in, which is how a project is told.
    var origin: String {
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? cwd : name
    }

    var title: String {
        guard let first = items.first else { return "Nothing" }
        return items.count == 1 ? first.label : "\(first.label) and \(items.count - 1) more"
    }

    /// What can still be shown: everything the host did not say is gone.
    var availableItems: [Item] { items.filter { $0.available != false } }

    /// Why nothing of it can be shown any more, or what is missing from it;
    /// nil when all of it is still there.
    var missing: String? {
        let gone = items.filter { $0.available == false }
        guard let first = gone.first else { return nil }
        if gone.count == items.count, items.count == 1 {
            if first.kind == "url", let port = first.url.flatMap(URL.init(string:)).flatMap(ShowPolicy.hostLocalPort(of:)) {
                return "No server listens on port \(port) any more"
            }
            return "No longer on the host"
        }
        return gone.count == items.count ? "None of it is there any more" : "\(gone.count) of \(items.count) no longer there"
    }

    /// How long ago it was shown, in a few letters. Counted on the host's
    /// clock, which this Mac's may not agree with.
    func age(hostNow: TimeInterval) -> String {
        let seconds = Int(max(0, hostNow - createdAt))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86400) d ago"
        }
    }

    /// A new request to open, here and now, what is left of this one.
    func request(id: String, hostNow: TimeInterval) -> ShowRequest {
        ShowRequest(
            version: version,
            id: id,
            createdAt: hostNow,
            session: session,
            cwd: cwd,
            action: ShowRequest.Action.open.rawValue,
            items: availableItems.map(\.request)
        )
    }
}

/// Reads the journal of what agents showed, on the host.
enum ShowHistory {
    static let limit = 20

    struct Listing: Equatable {
        /// The host's clock when it answered, in seconds: ages are counted
        /// against it, not against this Mac's.
        var now: TimeInterval
        /// Newest first.
        var entries: [ShownEntry]
    }

    /// Python 3, on the host. Arguments: how many entries, counted from the
    /// newest, the version of them this app reads, then which ones: `in`
    /// and a folder (what was shown from inside it), or `out` and folders
    /// (what was shown from outside all of them). Prints one JSON object:
    /// the host's clock, and each entry as the command wrote it, every item
    /// with what was found of it just now.
    static let listScript = #"""
    import json, os, socket, sys, time
    from urllib.parse import urlsplit

    limit, version = int(sys.argv[1]), int(sys.argv[2])
    mode, roots = sys.argv[3], [root.rstrip("/") or "/" for root in sys.argv[4:]]

    def inside(cwd, root):
        return cwd == root or cwd.startswith(root + "/")

    def wanted(entry):
        cwd = entry.get("cwd")
        if not isinstance(cwd, str):
            return mode == "out"
        within = any(inside(cwd, root) for root in roots)
        return within if mode == "in" else not within
    cache = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    journal = os.path.join(cache, "portly", "show", "history.jsonl")
    # The journal is cut back once it weighs a megabyte: its end is enough.
    TAIL = 512 * 1024

    lines = []
    try:
        with open(journal, "rb") as handle:
            start = max(0, os.path.getsize(journal) - TAIL)
            handle.seek(start)
            lines = handle.read().split(b"\n")
            if start:
                lines = lines[1:]
    except OSError:
        pass

    ports = {}

    def listening(port):
        if port not in ports:
            try:
                socket.create_connection(("localhost", port), timeout=0.4).close()
                ports[port] = True
            except OSError:
                ports[port] = False
        return ports[port]

    def available(item):
        kind = item.get("kind")
        if kind in ("file", "folder"):
            path = item.get("path")
            if not isinstance(path, str):
                return False
            return os.path.isdir(path) if kind == "folder" else os.path.isfile(path)
        if kind == "url" and isinstance(item.get("url"), str):
            try:
                parts = urlsplit(item["url"])
                if (parts.hostname or "").lower() in ("localhost", "127.0.0.1", "::1"):
                    return listening(parts.port or (443 if parts.scheme.lower() == "https" else 80))
            except ValueError:
                pass
        return None

    entries = []
    for line in reversed(lines):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if not isinstance(entry, dict) or entry.get("version") != version or not isinstance(entry.get("items"), list):
            continue
        if not wanted(entry):
            continue
        entry["items"] = [dict(item, available=available(item)) for item in entry["items"] if isinstance(item, dict)]
        if not entry["items"]:
            continue
        entries.append(entry)
        if len(entries) >= limit:
            break

    json.dump({"now": time.time(), "entries": entries}, sys.stdout)
    """#

    /// An entry that does not read as one is left out, not the whole list.
    private struct Lenient: Decodable {
        var entry: ShownEntry?
        init(from decoder: Decoder) throws { entry = try? ShownEntry(from: decoder) }
    }

    private struct Payload: Decodable {
        var now: TimeInterval
        var entries: [Lenient]
    }

    static func parse(_ text: String) -> Listing? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(text.utf8)) else { return nil }
        let entries = payload.entries
            .compactMap(\.entry)
            .filter { $0.version == ShowRequest.supportedVersion && !$0.items.isEmpty }
        return Listing(now: payload.now, entries: entries)
    }

    /// What the script is told to keep: the entries shown from inside a
    /// project's folder, or the ones shown from outside every project.
    static func filterArguments(scope: TransferScope, projects: [Project]) -> [String] {
        switch scope {
        case .project(let id):
            // A project that is gone has nothing: a folder nothing is in.
            return ["in", projects.first { $0.id == id }?.root ?? "/dev/null/portly"]
        case .unfiled:
            return ["out"] + projects.map(\.root).filter { !$0.isEmpty }
        }
    }

    static func list(
        scope: TransferScope,
        projects: [Project],
        on host: RemoteHost = .shared
    ) async -> Result<Listing, RemoteFailure> {
        let result = await host.run(
            script: listScript,
            arguments: [String(limit), String(ShowRequest.supportedVersion)] + filterArguments(scope: scope, projects: projects),
            interpreter: "python3 -",
            timeout: 20
        )
        guard result.succeeded, let listing = parse(result.stdout) else {
            let message = result.status == 127
                ? "Python 3 is needed on the host to list what its agents showed."
                : result.failureSummary
            return .failure(RemoteFailure(message: message, hostUnreachable: result.connectionFailed))
        }
        return .success(listing)
    }
}

/// The files Portly Remote keeps on the host for this, and the commands that
/// put them there, list what waits and answer it.
enum RemoteShowScripts {
    /// The request folder, as every script here and the command itself spell it.
    static let spool = #"${XDG_CACHE_HOME:-$HOME/.cache}/portly/show"#

    /// Printed to a pane by the command, through tmux, to say a request
    /// waits: this Mac looks at once instead of at its next round. An
    /// operating system command no terminal knows, so it draws nothing.
    static let nudge = "\u{1B}]7738;show\u{07}"

    /// Lines for the host's poll: each waiting request as `show`, a tab, and
    /// the request in base64 on one line.
    static let pendingLines = #"""
    SHOW="${XDG_CACHE_HOME:-$HOME/.cache}/portly/show/requests"
    if [ -d "$SHOW" ]; then
      for request in "$SHOW"/*.json; do
        [ -f "$request" ] && printf 'show\t%s\n' "$(base64 < "$request" | tr -d '\n')"
      done
    fi
    """#

    /// Arguments: the request's id and a status. Standard input: the line
    /// the agent reads. The request is taken off the pile: it is answered.
    static let answer = #"""
    SPOOL="${XDG_CACHE_HOME:-$HOME/.cache}/portly/show"
    mkdir -p "$SPOOL/results" || exit 1
    MESSAGE=$(cat)
    PART="$SPOOL/results/$1.json.part"
    python3 - "$2" "$MESSAGE" > "$PART" <<'PORTLY_ANSWER' || { rm -f "$PART"; exit 1; }
    import json, sys
    json.dump({"status": sys.argv[1], "message": sys.argv[2]}, sys.stdout)
    PORTLY_ANSWER
    mv "$PART" "$SPOOL/results/$1.json" || exit 1
    rm -f "$SPOOL/requests/$1.json"
    """#

    /// Argument: `command` or `skill`. Standard input: the file. Written
    /// only when it differs from what is there. The skill goes in only where
    /// Claude Code is set up.
    static let install = #"""
    case "$1" in
      command) DIR="$HOME/.local/bin"; FILE="$DIR/portly-show"; MODE=755 ;;
      skill) [ -d "$HOME/.claude" ] || exit 0; DIR="$HOME/.claude/skills/portly-show"; FILE="$DIR/SKILL.md"; MODE=644 ;;
      *) exit 2 ;;
    esac
    mkdir -p "$DIR" || exit 1
    PART="$FILE.portly.$$"
    cat > "$PART" || { rm -f "$PART"; exit 1; }
    [ -s "$PART" ] || { rm -f "$PART"; exit 1; }
    if [ -f "$FILE" ] && cmp -s "$PART" "$FILE"; then
      rm -f "$PART"
    else
      chmod "$MODE" "$PART" && mv "$PART" "$FILE"
    fi
    """#

    static let uninstall = #"""
    rm -f "$HOME/.local/bin/portly-show"
    rm -rf "$HOME/.claude/skills/portly-show"
    exit 0
    """#

    /// What tells Claude Code on the host that the command exists, and when
    /// it is worth using. A skill costs one line of context until it is
    /// needed, which a paragraph in the agent's standing instructions would
    /// not.
    static let skill = #"""
    ---
    name: portly-show
    description: Show something on the user's own device, the Mac or the phone they watch this session from - open a picture, a PDF, a folder, a web page or a local dev server there, or put files in their Downloads. Use when the user asks to see, open, receive or download something, or when a visual result is worth putting in front of them. Not for every file you touch.
    ---

    # Showing something to the user

    The user is not at this machine. They follow this session from their own Mac (Portly Remote) or from their phone. Opening a file here, with `open` or in a browser, shows it to nobody. `portly-show` puts it in front of them instead: their device comes and takes what you name.

    ```bash
    portly-show open <file|folder|url|port>...    # open it on their device now
    portly-show download <file|folder>...         # leave it in their Downloads (on a phone: in the chat's resources)
    ```

    - `portly-show open shot.png report.pdf` opens the picture and the PDF in their viewer.
    - `portly-show open 3020` or `portly-show open http://localhost:3020/tarifs` opens that page of a server running here, in their browser. `localhost` is right: their device reaches this machine's port by itself.
    - `portly-show open exports/` shows a folder; `portly-show download exports/ invoice.pdf` gives them their own copies.

    The command prints what happened: shown, still on its way (a large folder), or nobody watching right now, in which case the request waits a few minutes and is shown when they are back. Say what you showed in one line; do not describe the content at length if they can see it.

    What you show stays listed on their Mac (Portly Remote, Transfers, "Shown by agents"), whichever device it went to, and they can open it again from there: no need to show the same thing twice so that they find it later.

    Use it when they ask to see, open, get or download something, and when a result is visual enough that looking beats reading (a design, a chart, a page you changed). Do not use it to announce every file you write, and never to open things they did not ask for more than once. A script, an app or an installer is never opened on their Mac, only delivered: say so if that is what they asked for.
    """#

    /// The command the agent runs on the host. Python, which the host already
    /// needs for the Chats list; standard library only.
    static let command = #"""
    #!/usr/bin/env python3
    """portly-show: show something to the person at the other end of this session.

    That person is not at this machine. They watch this session from a Mac
    (Portly Remote) or a phone, and this is how a file, a folder, a web page or a
    local server is put in front of them there.

        portly-show open <file|folder|url|port>...    open it on their device now
        portly-show download <file|folder>...         put it in their Downloads

    A request is written where the app that shows this session looks for it, and
    the answer is waited for a moment. Nothing is sent anywhere by this command
    itself: the app comes and takes what it was asked to show. Every request is
    also noted in a journal on this machine, so what was shown on one device can
    be found again from another.
    """
    import json
    import os
    import re
    import subprocess
    import sys
    import time
    import uuid

    VERSION = 1
    ACTIONS = ("open", "download")
    # How long an answer is waited for, in seconds, unless --wait says otherwise.
    DEFAULT_WAIT = 12.0
    # Requests and answers nobody came for are cleared after this long.
    STALE_AFTER = 24 * 3600
    # A folder is measured up to this many files: past that, its size is a floor.
    MEASURED_FILES = 20000
    # The journal of everything shown is cut back to its last lines once it
    # weighs this much.
    JOURNAL_LIMIT = 1024 * 1024
    JOURNAL_KEPT = 400


    def fail(message, code=2):
        sys.stderr.write("portly-show: %s\n" % message)
        sys.exit(code)


    def tmux(*arguments):
        """Asks the tmux server this session runs under; None outside tmux."""
        socket = os.environ.get("TMUX", "").split(",")[0]
        if not socket:
            return None
        try:
            done = subprocess.run(["tmux", "-S", socket] + list(arguments), capture_output=True, text=True, timeout=3)
        except (OSError, subprocess.SubprocessError):
            return None
        return done.stdout.strip() if done.returncode == 0 else None


    def shared_folder():
        """Portly Remote's own folder, which also holds the journal."""
        cache = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
        return os.path.join(cache, "portly", "show")


    def audience():
        """Where requests go, which session they speak for, and who reads them.

        The app that started this session says so in the environment: a phone
        names a folder of its own. A session of Portly Remote started before it
        did is known by the name of its tmux session. Anything else has nobody
        watching.
        """
        spool = os.environ.get("PORTLY_SHOW_SPOOL", "")
        session = os.environ.get("PORTLY_SHOW_SESSION", "")
        if spool:
            return spool, session, "phone"
        pane = os.environ.get("TMUX_PANE", "")
        name = tmux("display-message", "-p", "-t", pane, "#{session_name}") if pane else None
        if os.environ.get("PORTLY_REMOTE") == "1" or (name or "").startswith("portly-"):
            return shared_folder(), name or "", "remote"
        return None, None, None


    def measure(path):
        """Size in bytes and number of files of a folder, without following links."""
        total = files = 0
        for folder, _, names in os.walk(path):
            for name in names:
                try:
                    total += os.lstat(os.path.join(folder, name)).st_size
                except OSError:
                    continue
                files += 1
                if files >= MEASURED_FILES:
                    return total, files
        return total, files


    def item(target):
        """One thing to show: a page, a file or a folder."""
        if re.fullmatch(r"\d{1,5}", target) and 0 < int(target) < 65536 and not os.path.exists(target):
            return {"kind": "url", "url": "http://localhost:%s" % target}
        if re.match(r"https?://", target, re.IGNORECASE):
            return {"kind": "url", "url": target}
        if re.match(r"(localhost|127\.0\.0\.1)(:\d+)?(/|$)", target) and not os.path.exists(target):
            return {"kind": "url", "url": "http://" + target}
        path = os.path.realpath(os.path.expanduser(target))
        if not os.path.exists(path):
            fail("%s is neither a file, a folder, a web address nor a port" % target)
        name = os.path.basename(path.rstrip("/")) or path
        if os.path.isdir(path):
            size, files = measure(path)
            return {"kind": "folder", "path": path, "name": name, "size": size, "files": files}
        if not os.access(path, os.R_OK):
            fail("%s cannot be read" % target)
        return {"kind": "file", "path": path, "name": name, "size": os.path.getsize(path)}


    def clear_stale(folder):
        now = time.time()
        try:
            names = os.listdir(folder)
        except OSError:
            return
        for name in names:
            path = os.path.join(folder, name)
            try:
                if now - os.lstat(path).st_mtime > STALE_AFTER:
                    os.remove(path)
            except OSError:
                continue


    def note(request, watcher):
        """Adds the request to the journal of everything agents showed.

        One line of JSON per request, in one place whichever app the request
        was for, so what went to the phone can be found again on the Mac. Each
        line is one write to a file opened for appending, which keeps lines
        whole when two agents show something at once. Only a record: failing
        to keep it changes nothing to the request.
        """
        folder = shared_folder()
        journal = os.path.join(folder, "history.jsonl")
        entry = {
            "version": request["version"],
            "id": request["id"],
            "createdAt": request["createdAt"],
            "session": request["session"],
            "cwd": request["cwd"],
            "action": request["action"],
            "audience": watcher,
            "items": request["items"],
        }
        try:
            os.makedirs(folder, mode=0o700, exist_ok=True)
            # It lists what the user was shown: theirs alone to read, also
            # where the folder was there first.
            os.chmod(folder, 0o700)
            descriptor = os.open(journal, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            try:
                os.write(descriptor, (json.dumps(entry) + "\n").encode("utf-8"))
            finally:
                os.close(descriptor)
            if os.path.getsize(journal) > JOURNAL_LIMIT:
                with open(journal, "rb") as handle:
                    kept = handle.readlines()[-JOURNAL_KEPT:]
                draft = "%s.%d.part" % (journal, os.getpid())
                with open(os.open(draft, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as handle:
                    handle.writelines(kept)
                os.replace(draft, journal)
        except (OSError, ValueError):
            pass


    def nudge():
        """Tells the terminal showing this pane, at once, that a request waits.

        An escape sequence no terminal draws, written to the pane and passed on
        by tmux to whoever is attached. Purely a hint: the app looks on its own
        a few seconds later, and a tmux that does not pass it on changes nothing.
        """
        pane = os.environ.get("TMUX_PANE", "")
        tty = tmux("display-message", "-p", "-t", pane, "#{pane_tty}") if pane else None
        if not tty:
            return
        try:
            with open(tty, "wb", buffering=0) as terminal:
                terminal.write(b"\033Ptmux;\033\033]7738;show\007\033\\")
        except OSError:
            pass


    def main(arguments):
        wait = DEFAULT_WAIT
        targets = []
        index = 0
        while index < len(arguments):
            argument = arguments[index]
            if argument in ("-h", "--help"):
                sys.stdout.write(__doc__)
                return 0
            if argument == "--wait":
                index += 1
                try:
                    wait = float(arguments[index])
                except (IndexError, ValueError):
                    fail("--wait takes a number of seconds")
            elif argument == "--":
                targets.extend(arguments[index + 1:])
                break
            else:
                targets.append(argument)
            index += 1

        if not targets or targets[0] not in ACTIONS:
            sys.stderr.write(__doc__)
            return 2
        action, targets = targets[0], targets[1:]
        if not targets:
            fail("%s what? Give a file, a folder%s." % (action, ", a web address or a port" if action == "open" else ""))

        items = [item(target) for target in targets]
        if action == "download" and any(entry["kind"] == "url" for entry in items):
            fail("download takes files and folders; use open for a web address or a port")

        spool, session, watcher = audience()
        if spool is None:
            fail("nobody is watching this session from Portly Remote or a phone: there is no one to show it to", 3)

        requests = os.path.join(spool, "requests")
        results = os.path.join(spool, "results")
        for folder in (requests, results):
            os.makedirs(folder, mode=0o700, exist_ok=True)
            clear_stale(folder)

        identifier = "%s-%s" % (time.strftime("%Y%m%dT%H%M%S"), uuid.uuid4().hex[:8])
        request = {
            "version": VERSION,
            "id": identifier,
            "createdAt": time.time(),
            "session": session,
            "cwd": os.getcwd(),
            "action": action,
            "items": items,
        }
        pending = os.path.join(requests, identifier + ".json")
        draft = pending + ".part"
        with open(os.open(draft, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as handle:
            json.dump(request, handle)
        os.replace(draft, pending)
        note(request, watcher)
        nudge()

        answer = os.path.join(results, identifier + ".json")
        deadline = time.time() + max(wait, 0)
        status, message = "pending", ""
        while True:
            try:
                with open(answer) as handle:
                    result = json.load(handle)
                status, message = result.get("status", "pending"), result.get("message", "")
            except (OSError, ValueError):
                pass
            if status in ("done", "failed") or time.time() >= deadline:
                break
            time.sleep(0.2)

        if status == "done":
            sys.stdout.write((message or "Shown.") + "\n")
            return 0
        if status == "failed":
            sys.stderr.write("portly-show: %s\n" % (message or "it could not be shown"))
            return 1
        if status == "claimed":
            sys.stdout.write((message or "Taken, still on its way.") + "\n")
            return 0
        sys.stdout.write("No answer yet: the app showing this session is closed or out of reach. "
                         "The request waits and is shown when it is back.\n")
        return 0


    if __name__ == "__main__":
        sys.exit(main(sys.argv[1:]))
    """#
}
