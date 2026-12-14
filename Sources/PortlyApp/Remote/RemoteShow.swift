import Foundation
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
    itself: the app comes and takes what it was asked to show.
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


    def audience():
        """Where requests go and which session they speak for.

        The app that started this session says so in the environment. A session
        of Portly Remote started before it did is known by the name of its tmux
        session. Anything else has nobody watching.
        """
        spool = os.environ.get("PORTLY_SHOW_SPOOL", "")
        session = os.environ.get("PORTLY_SHOW_SESSION", "")
        if spool:
            return spool, session
        pane = os.environ.get("TMUX_PANE", "")
        name = tmux("display-message", "-p", "-t", pane, "#{session_name}") if pane else None
        if os.environ.get("PORTLY_REMOTE") == "1" or (name or "").startswith("portly-"):
            cache = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
            return os.path.join(cache, "portly", "show"), name or ""
        return None, None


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

        spool, session = audience()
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
