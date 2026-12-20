# Portly Studio

**A vibecoding cockpit built on top of [Portly](https://github.com/Melvynx/portly).**

Portly supervises local development servers on macOS: every command runs in a real interactive PTY,
its port is checked, and it comes back after a crash. Portly Studio keeps all of that and turns the
app into the place you actually code from — a project sidebar where each project holds split
terminals running Claude Code, Codex, Cursor Agent or Gemini CLI, and a live readout of how much of
each assistant's limit you have already burned.

Three things, in one native app:

- **Supervised dev servers** — Portly's original job, unchanged.
- **Coding sessions** — persistent split terminals per project, with agent presets, resumed
  conversations, a scratch shell, an `.env` editor and a keep-awake mug.
- **AI usage statistics** — one ring per assistant, in a screen-edge notch, in the sidebar and in
  the menu bar, with every limit window and its reset time.

macOS 14 or newer, Apple silicon or Intel. macOS only.

---

## Install

### Download

Grab the latest `Portly-Studio-macOS.zip` from
[Releases](https://github.com/Z4drus/portly-studio/releases/latest), unzip it, and move
**Portly Custom.app** to `/Applications`.

The build is signed ad-hoc rather than notarized by Apple, so macOS quarantines the download. Clear
the flag once:

```bash
xattr -dr com.apple.quarantine "/Applications/Portly Custom.app"
open "/Applications/Portly Custom.app"
```

The app lives in the menu bar. Its onboarding card installs the `portly` CLI and the agent skill,
and points at the Full Disk Access and Accessibility toggles — grant them and the agents Portly
starts inherit them.

Because the signature is ad-hoc, macOS treats each new version as a different app and asks for those
two permissions again after an update.

### Build from source

```bash
git clone https://github.com/Z4drus/portly-studio.git
cd portly-studio
./build.sh --run
```

`build.sh` builds and signs the bundle, installs `/Applications/Portly Custom.app`, drops the
`portly` CLI in the first writable bin directory on `PATH`, installs the bundled skill in
`~/.agents/skills/portly`, adds marker-delimited Portly rules to `~/.agents/AGENTS.md`, and launches
the app. Reinstalling quits the running app first, which stops every supervised server.

`build.sh` asks SwiftPM for its native build engine. The newer default engine compiles SwiftTerm's
Metal shaders and fails on a Mac without Xcode's separately downloaded Metal Toolchain; run
`swift build --build-system native` and `swift test --build-system native` by hand for the same reason.

- `./build.sh --no-install` assembles `dist/Portly Custom.app` without installing it.
- `./build.sh --release` produces the universal, ad-hoc signed `dist/Portly-Studio-macOS.zip`.
- `./build.sh --forever` also registers the LaunchAgent, so Portly starts at every login.

When a Developer certificate is present, the local build signs with it so the Full Disk Access and
Accessibility grants survive rebuilds. The release archive never uses it: an ad-hoc signature keeps
the maintainer's Apple ID and team identifier out of every downloaded copy.

---

## The coding cockpit

- **A window that is only what you work in** — no title bar, no toolbar, no header. The sidebar and
  the terminal run to the top edge, the way a minimal iTerm window does. A session on screen is its
  terminals and three small round buttons floating over the top-right corner: close (the terminal,
  and with its last one the session; the next session in the sidebar takes over), start over (a new
  chat, at once) and a menu holding everything else: chat history, Talvo, Git, environment files,
  quick terminal, transfers, Things, keep awake, the shortcut sheet. Neither close nor start over
  asks first. The close, minimise and zoom buttons of the window itself stay out of sight until
  the pointer goes to their corner, where the search field steps aside for them.
- **Coding sessions per project** — each project holds several sessions; a session is 1 to 5
  terminals split left, right or down (⌥⌘D / ⌘D / ⇧⌘D), resizable, zoomable (⇧⌘↩). The terminals
  fill the session edge to edge, with no margin and no header, parted by hairlines; with several
  side by side, the one you type in carries a thin line of accent. Splitting and zooming are
  shortcuts and a right-click, never buttons. One text size for every terminal, 12 pt, changed in
  Settings → Code only. Layouts live in `~/.config/portly/studio.json`; a shell starts the first
  time its session is opened, never before.
- **A project in its own window** — right-click a project and choose *Open in Separate Window*:
  the project leaves the sidebar for a window you can put on any screen. A thin rail on the left
  switches between the code and each server (its state as a dot, its port under it); the sessions
  sit as slim tabs along the top: ⌘1…⌘9 or a click to switch, drag to reorder, double-click to
  rename, a cross on the right on hover, **+** for a new one at the right end. The terminals fill
  the window edge to edge under the same three round buttons as in the main window; it has no
  toolbar either. The ↙ at the bottom of the rail closes the window and opens the same session or
  server in the main window; closing it otherwise brings the project back to the sidebar, sessions
  and servers still running, and a search for it meanwhile says where it went. Nothing about these
  windows is saved but their frame: after a quit or a reboot every project is back in the
  sidebar.
- **Agent presets** — a new terminal starts Claude Code (bypass permissions by default), Codex,
  Cursor Agent, Gemini CLI, a custom command, or a bare shell. Settings → Code.
- **A sidebar to glance down** — drawn in the terminal's own colours, one size below the rest of
  the app, with no icons and no indentation. A project is a band faintly washed in its colour: its
  name, then its servers and sessions, one line each, with a hairline between one project and the
  next. The session on screen is cut from the terminal's black and the line between sidebar and
  terminal opens there, so tab and terminal read as one piece. **⌘1…⌘9** jump to the first nine
  sessions counted from the top, whatever their project (the number shows beside each), and ⇧⌘] /
  ⇧⌘[ walk them. A click on a project's name opens a session in it, ready to type in; the rest
  (servers, editing, archiving, its own window) is under a right-click. Drag a project or a
  session to move it; the order is kept across launches. A server that starts, by hand or on its
  own, puts its project at the top, and it stays there once the server stops. Drag the sidebar's
  edge to resize it, ⌃⌘S to hide it. Along its foot, small buttons side by side: AI usage and (in
  Portly Remote) the host each open a card above themselves, then the free terminal, resources and
  ports, and a **+** to add a project.
- **Search** — the pill at the top of the sidebar (⌘F) narrows the list to the projects that
  match, with their open sessions. Clicking a session shows it; clicking the project's name, or
  Return, opens a new session in it. Either way the field empties and the whole sidebar is back.
- **Archive** — right-click a project and choose *Archive Project* to take it out of the sidebar. A
  project with no server started, no session opened and no agent at work for a day archives itself
  (Settings → Code → Sidebar: a day, 3 days, a week, a month, or never). What is archived is simply
  not shown: there is no archive list. Typing a project's name in the search finds it, archived or
  not, and opening it brings it back to the top with a session open on it. Archiving is state, not
  a date recomputed at launch: an archived project stays archived until you bring it back or one of
  its servers starts. "Worked on" means a real exchange in a Claude conversation, not the
  bookkeeping Claude Code appends to a transcript every time it is resumed.
- **Relaunch** — a launch puts the last run's sessions away instead of waking an agent for each of
  them: the projects worked on in the last day come back unfolded in the sidebar, each with **one**
  fresh session that starts (behind the launch screen) only when you open it. Nothing fills the
  memory until you ask for it. The old behaviour, every session respawned and resumed, is one toggle
  away in Settings → Code → Relaunch. The middle round button over a terminal (⇧⌘R) starts a fresh chat.
- **Chat history** — the menu of a session's round buttons has a *Chat History* line: rest the
  pointer on it and the project's latest Claude Code conversations open beside it, under Today /
  Yesterday / Previous 7 days and so on, each by the title Claude Code gave it (or the one you gave
  it with `/rename`). Pick one and the focused Claude terminal restarts on `claude --resume <id>`;
  the conversation that was there waits in the list in turn. *All Chats…* at the bottom opens the
  whole list, however old, with a search field, ↑↓ and ↩. A chat already open in a Portly terminal
  is shown instead, one an agent is busy in is never cut off (the chat opens in a session of its
  own), and one Claude Code runs in another terminal is greyed out.
- **Session names** — a session starts as "Session 2" and then names itself after what is done in
  it, in the language you speak to the agent. With one Claude terminal it takes the title Claude
  Code gives that terminal, cut to five words. With several, a small model (`claude -p --model
  haiku`, on this Mac, with no tools, MCP servers or settings) is asked what the conversations have
  in common, from their titles and the last request made in each: after the first message of a
  conversation, every five messages or so, and when the session's terminals change, never twice for
  the same input, and with the current name to keep if it still fits. A name you type is never
  replaced; clear it to get the automatic one back. Settings → Code → Session names turns it off.
- **Resume notes** — quitting Portly ends the agents it runs, including one that is busy replacing
  Portly itself. A one-line note left in `~/.config/portly/resume-notes.json`, keyed by Claude
  conversation id (`{"<id>": "The new build is installed, verify it."}`), is handed to that
  conversation as its first message when it resumes, and deleted as it is read. The session holding
  that conversation is the one a launch keeps, and it starts at once.
- **Option composes characters** — ⌥ types what your layout says it types (`{ } [ ] @ | ~ #` on
  Swiss, German, French and other ISO layouts) instead of acting as Meta. It stays Meta for the keys
  that produce no character, so ⌥← / ⌥→ and ⌥⌫ still move and delete by word.
- **Workspace trust** — Claude Code asks "Is this a project you created or one you trust?" the first
  time it runs in a folder, and there is no flag to skip it. Creating a project in Portly answers it
  in advance by writing the same key its dialog writes
  (`projects["<real path>"].hasTrustDialogAccepted` in `~/.claude.json`), preserving every other byte
  of that file, so a new project opens straight on a prompt. Settings → Code has the toggle and an
  *Approve every project now* button for older projects.
- **PATH** — launched from the Dock, macOS gives an app almost no PATH. Portly asks your interactive
  login shell once and hands its PATH (pnpm, bun, fnm…) to every server, terminal and install it
  starts.
- **Terminal titles** — a session takes its name from the OSC title the CLI sets (Claude Code names
  its tasks); see *Session names*.
- **Free terminal** — the terminal button at the foot of the sidebar opens the terminals that
  belong to no project: a thin strip of tabs along the top, each a login shell starting in your
  home folder, with the same three round buttons at the strip's right end. Close a tab from the
  cross that appears on it, double-click to rename it, drag to reorder, ⌘T for a new one, ⌘] / ⌘[
  to cycle. A tab remembers the folder it was in and reopens there after a relaunch. Run anything
  in it, Claude Code included.
- **Agent launch screen** — a new agent terminal hides the shell prompt and the command it types
  behind a small launch screen until Claude Code has drawn its first screen: the mascot, a pixel
  loader, and whether the chat is new or resumed. It lifts as soon as the agent is ready (its title,
  or output settling), on any key you press, and after ten seconds no matter what.
- **Quick terminal** — one scratch shell per project, floating top-right, toggled with ⌘J from any
  screen.
- **Environment files** — every `.env*` at the project root in a floating panel (⇧⌘E) with dotenv
  colouring (keys, strings, comments, `${vars}`, unclosed quotes flagged), plus "create `.env` from
  `.env.example`" and the reverse.
- **Git at a glance** — left of the mug, on every screen of a project whose folder is a
  repository: the branch glyph, the lines added and removed since the last commit (green and
  red), and how many commits wait to be pushed. The popover below it lists the changed files
  with their status mark and line counts, greys out the `.env*` files Git ignores, and draws the
  recent history as a lane graph: filled dots are on a remote, hollow ones are still only here,
  branch names ride along as badges. Nothing in it drives Git; one button types the request you
  make several times a day into the focused terminal, *commit and push everything, including the
  changes that are not yours*, and the agent does it. The readout refreshes when files change under
  the project (FSEvents, build folders ignored), every 20 s as a safety net, and whenever it opens.
- **Talvo** — Bleeze's own project tool (projects, milestones, issues, documents, Linear-style)
  mirrored in Portly, for a Portly linked to a Talvo server. Settings → Talvo takes the server
  address and a per-device token created in Talvo (*Appareils* in the account menu); the token lives
  in the keychain and nothing of it is in the repository, so a public build has no Talvo at all.
  Once connected, the menu of a session's round buttons has a Talvo line: it links the project on
  screen to one of your Talvo projects, then shows its name with its open and urgent issues. Picking it
  covers the detail area with the project: issues by status with search and filters (open, mine,
  urgent), the selected issue in full (properties, Markdown description, sub-issues, relations,
  links, comments, activity), and the project tab (description, milestones with progress, members,
  links, updates, documents). A token with the write scope can change an issue's status and comment;
  *Tell the agent* hands an issue to the focused terminal by its identifier. Changes made in Talvo
  show within a second: Portly keeps one event stream open, Talvo sends a sequence number per change,
  and Portly fetches only what moved since the one it holds, a few kilobytes an hour. A copy of the
  light records waits in `~/.config/portly/talvo-cache.json` so a relaunch asks for a delta, not the
  whole workspace; long texts are read when opened.
- **Keep awake** — *Keep Awake* in the menu of the round buttons arms it and holds its options, and it stays armed across launches. It holds the
  Mac awake whenever an agent works — a Claude Code session anywhere on the Mac whose own status says
  `busy` (`~/.claude/sessions/<pid>.json`), or a Portly terminal producing output — lets go once
  every agent has been idle for N minutes, and holds again as soon as one starts. While holding: a
  power assertion stops idle sleep, a second one keeps the screen on (optional), and
  `pmset disablesleep`, with an administrator, keeps a closed lid from cutting Wi-Fi and the agents.
  With the lid closed and no other screen connected, the built-in screen is put to sleep (dimmed to
  its minimum if it stays lit, brightness restored when the lid opens), the agents keep working, and
  the Mac is sent to sleep once they are done. It also lets go after 90 s offline, under 10 %
  battery, and always on quit. The first activation asks for your password once to install a sudo
  rule limited to those two `pmset` commands.
- **Activity** — next to a session, the glyph of Claude Code's own spinner (`· ✢ ✳ ✶ ✻ ✽`, flowing
  from one into the next, in Claude's orange) while one of its terminals works, a blue dot once it
  has finished and you have not looked yet, a red dot for as long as Claude Code has stopped on a
  question or a permission request there and waits for you. Where Claude Code runs, its own word is taken
  (`~/.claude/sessions`: busy, waiting for you, idle, read on the host by Portly Remote), so a
  screen drawn again after a resize or a reconnection never passes for work. Anything else is heard
  through its output, which has to stream for several seconds to count. Claude Code's animated
  title glyph is stripped.
- **Things to-dos** — a narrow panel floating over the right of the window (⌥⌘T, or *Things To-dos*
  in the menu of the round buttons), so opening it never resizes a terminal; drag its left edge to widen it,
  double-click that edge for the usual width. It lists the open to-dos of one Things 3 area,
  *Projets* by default, read-only from the Things database while the panel is open. When you send a
  prompt to Claude Code in a Portly terminal that is not linked yet, a sorting agent (`claude -p`,
  Sonnet at medium effort, without tools, MCP servers, hooks or your settings, answering in
  schema-checked JSON) decides which to-do it moves forward. The prompt shows at the top with a
  spinner while it is read, then either fades away or travels under its to-do as a branch: a few
  vague words and the terminal's name. A branch shows a spinner while that Claude Code is `busy`, a
  pulsing ring while it waits for you, an orange dot once it is done and yours to review; prompting
  again in that terminal puts it back to work. Clicking a branch opens its terminal, ticking it
  marks it reviewed (struck through until ×), and to-dos with branches rise to the top. Only Claude
  Code processes descending from a Portly terminal's shell are followed, and nothing runs on a
  timer: Portly reacts when Claude Code rewrites its session file. Ticking or adding a to-do goes
  through Things' URL scheme, so Things records it and syncs it to your phone; that needs *Enable
  Things URLs* in Things → Settings → General. Branches live in `~/.config/portly/things.json`;
  finishing a to-do in Things removes its branches.
- **Drop zone** — drop files anywhere on a project screen to copy them to its root, then
  *Tell the agent* types the file list into the focused terminal.
- **Plain dev commands** — *Add Server* suggests the project's scripts as everybody types them
  (`pnpm run dev`, `npm run dev`, `bun run dev`, `yarn run dev`, from the lockfile) with a free port.
  The port is never written into the command: Portly exports `PORT`, and adds `--port` when it spawns
  a bare script that starts Vite, Astro, SvelteKit, React Router, Angular or Expo, which ignore it.
- **Dependencies** — a Node server whose `node_modules` is missing shows an *Install dependencies*
  button (pnpm, bun, yarn or npm, detected from the lockfile) and greys out *Start* until the install
  finishes.
- **Icons and colours** — Nucleo glyph-duo icons everywhere, a project icon picker that searches
  3 400 glyphs in French or English, and a twenty-colour project palette.

## AI usage

How much of each coding assistant's limit you have burned, read from the credential the tool already
holds on the machine — Claude Code's keychain token by default; Codex, Cursor and Grok are opt-in in
Settings → AI Usage. Nothing is sent anywhere except to each vendor's own usage endpoint.

Claude Code's token is read the way Claude Code reads it, through `/usr/bin/security`. That is what
keeps macOS from asking: a keychain item only answers the applications on its access list, Claude
Code files a new item at every token rotation, and the application on each new list is `security`.
Read directly, the item prompted again every hour however often *Always Allow* was chosen.

A black notch on a screen edge shows one ring per assistant and unfolds on hover, with a tooltip
listing every limit window — Claude's current session, the all-models week, and per-model weekly
windows such as Fable, named after the newest model of that family (*Fable 5.1*) — and when each
resets. Clicking a ring refreshes it. The same readings sit behind a small button at the foot of
the sidebar (a mini ring per assistant; a click opens the detail above it), and as rows in the menu
bar popover.

Settings → AI Usage chooses which of the three surfaces to use, which window the ring follows
(current session, or the one closest to its limit), whether per-model weekly windows are listed, and
whether live sessions show. A thin arc turns inside the Claude ring while a Claude Code session is
working anywhere on the Mac, and goes amber when one is waiting for you.

Adapted from [Codenotch](https://github.com/vinzdg/codenotch) (MIT).

## Supervised servers and resources

Everything Portly does, kept as-is.

Projects hold long-lived, reusable services. Builds, tests, previews and other one-off commands are
**temporary jobs**, made for agents and kept out of the sidebar: `portly temp 'pnpm run build'`
starts the command in its own PTY and prints a job id, `portly wait <id>` blocks until it ends, prints
the captured output and exits with the command's own code (`124` after a timeout, which kills the
whole process group), `portly logs <id>` peeks meanwhile, `portly jobs` lists them and
`portly stop <id>` ends one early. `--port` exports `PORT` to a short preview server and refuses a
busy port. Jobs never persist; a finished one stays readable for an hour.

A busy configured port makes the server start on the next free one (`PORT` and an explicit
`-p`/`--port` are rewritten), with a banner to take the configured port back; every port the process
tree listens on shows in the sidebar and in the Open menu.

Two projects may be configured on the same port. Old projects pile up, and the one that used 3000
months ago should not keep it from everything since: `add-server` and `update-server` only refuse a
port that another Portly server holds *right now*. Whichever of the two starts second is handled as
any busy port is.

The native **Resources** screen opens on **This Mac**: live charts, two per row, of the whole
machine rather than Portly alone, sampled every second while the screen is visible and never
otherwise. CPU (user / system, every core grouped by performance and efficiency cluster, load
average), memory (app, wired, compressed, cached, pressure, swap), GPU (device, renderer and tiler
utilization, memory in use), network (download and upload, totals since the screen opened), disk
(read / write throughput, IOPS, free space), chip, SSD and battery temperatures on Apple silicon, and
power (battery, health, cycle count, adapter, system draw, thermal state). The readings follow
[exelban/stats](https://github.com/exelban/stats); a source a Mac does not offer hides its card
rather than showing zeros.

Below it, the **Portly** section samples every Portly-owned process tree every two seconds and keeps a
five-minute memory history: physical footprint, resident RAM, CPU, project trends, and the current
user's heaviest processes running outside Portly. The optional global project limit and the
per-project inherit / off / custom overrides live in **Settings → Memory**. A project restarts after
three consecutive over-limit footprint samples, then sampling starts fresh on the replacement
processes.

Those measurements turn into machine-aware recommendations rather than one fixed limit: unusually
large servers and processes, sustained growth while ignoring isolated build spikes, and duplicate dev
sessions outside Portly. Advice is tailored to common Next.js, Vite, Node, TypeScript, browser,
Docker, Redis and Postgres failure modes. Managed servers can be restarted or stopped from the
recommendation card. External process cards show the validated stop target, parent, working
directory, listening ports, and the gap between footprint and resident RAM; an explicit confirmation
can send `SIGTERM`, but Portly never terminates them automatically and never escalates to `SIGKILL`.

When Docker Desktop owns a published host port, Portly resolves the actual container through the
Docker CLI, so **Stop** and **Move to Portly** act on that container instead of signalling the global
`com.docker.backend` process.

---

## Portly Remote

The same code builds a second app, **Portly Remote**, for working from this Mac on projects that
live on another machine: a desktop that stays on, a server, anything you reach over SSH. Its
window is the coding cockpit you know, but every terminal is a shell on that host, so the agents,
the code and the conversations stay there while this Mac only shows them.

```bash
./build.sh --remote --run
```

It installs `/Applications/Portly Remote.app` beside Portly Custom and never touches it: the two
have different names, bundle identifiers, icons (violet instead of blue), settings folders
(`~/.config/portly-remote`), control ports (`7747`) and executables, and can run at the same time.
No CLI, skill or agent rule is installed for it, and rebuilding it leaves a running Portly Custom
alone. Keep Portly Custom for local work, or as the way back when the host is out of reach.

### Naming the host

Settings › Host takes what you would type after `ssh`: a `Host` from your `~/.ssh/config`, or
`user@host`. Signing in is whatever `ssh` already does for it (a key, an agent), and how the two
machines reach each other (a LAN, a VPN, a mesh network) is the system's business: Portly holds no
key, password or network credential. The setting is kept in `~/.config/portly-remote/host.json`,
on this Mac only:

```json
{
  "sshAlias": "build-box",
  "projectsRoot": "/home/me/projects"
}
```

`projectsRoot` is where **Add Project** starts looking. That sheet browses the folders of the host,
not the Finder, and a project's folder is a path on the host.

The host needs `tmux` for terminals that outlive their connection (without it they still open, and
end with it), the agent CLI you launch, and `python3` for the Chats list.

### What happens to a terminal

Each pane is a `tmux` session on the host, on a socket of its own (`tmux -L portly`) with settings
written by Portly, so it never mixes with sessions or a configuration you keep there yourself.
Opening a pane attaches to its session, creating it on the first visit and typing the agent's
command into it. From then on:

- **Quitting Portly Remote, closing the lid, losing the network** end nothing. The agent keeps
  working on the host, and the pane shows the same screen when it attaches again.
- **A dropped connection** is said in one line under the pane, never over it: the last screen
  stays readable as it was. It is retried on its own, soon at first and then every half minute;
  the host button at the foot of the sidebar shows whether it answers (green, yellow for a slow
  link, orange when unreachable; a click says more), and the pane attaches again the moment it does.
- **Waking this Mac up** attaches every pane afresh at once, instead of leaving `ssh` half a
  minute to notice a connection that died during the sleep. A network that comes back has the
  host asked right away.
- **Nothing is written to a connection that is not ready.** While `ssh` is still signing in, a
  line is in its edited, echoing mode: what a terminal sends on its own (the mouse moving over it,
  the window taking focus) would come back as `^[[<35;40;12M` scribbled on the screen, and reach
  the program on the host cut in two, typed into its prompt. So the host's side first puts its
  line in raw mode and prints a mark; until that mark, this Mac holds what is typed (and types it
  then, in order, unless it waited more than a quarter of a minute) and its emulator reports
  nothing.
- **Closing a pane or a session, or resetting a pane,** ends its session on the host. That is the
  only way one goes away, short of the host restarting.
- **Sessions are kept across launches** instead of being put away: each one attaches again when
  you open it, and the sidebar shows a spinner beside the ones still working on the host.

Colours arrive in 24 bits, as in a local pane: `tmux` is told the terminal takes them, and
Claude Code, which falls back to 256 colours under `tmux`, is told it need not.

### Writing on a slow link

Typing into a terminal on another machine makes every key a round trip: the letter shows when the
host has sent it back. On a good link nobody notices. On a train each letter lags, and with no link
there is nothing to type into. Two things answer that, and neither touches the program on the host
or needs anything installed there:

- **A word when keys are in flight.** If what you typed has not come back after 0.4 s, a small
  `syncing…` shows in the terminal's corner until it has (or until the host answers at all, for a key that draws
  nothing). No veil, no dialog. When the host itself answers late, the sidebar says *slow link*
  and a line under the pane offers the draft.
- **The draft (⌘I, or *Write Prompt on This Mac* in the menu).** A field under the terminal, in the
  terminal's own type, where the prompt is written on this Mac: no key leaves until Return. It is
  then sent whole, as a paste and a Return, by a command of its own whose answer says the host
  took it. If the host does not answer, the prompt waits (*Take Back* returns it to the field) and
  leaves the moment the host is back; the host keeps the id of each prompt it took, so one whose
  answer was lost is never typed twice. ⇧Return breaks the line, Escape hands the keyboard back to
  the terminal. With no link at all, typing in the terminal opens the draft by itself. Drafts and
  prompts still waiting are kept in `~/.config/portly-remote/drafts.json` and survive a relaunch.

### Pictures

A program in a local terminal reads the clipboard itself when asked to paste a picture; one on the
host would read the host's. So in a remote pane **⌃V** (the key Claude Code pastes a picture with)
and **⌘V** when the clipboard holds a picture and no text, or picture files copied in the Finder,
send the picture to the host first, to `~/.cache/portly/pastes` (cleared after a week), then paste
its path, which is how an agent takes a picture dropped on a terminal. A capture heavier than
1.5 MB travels as a JPEG. In the draft, pasted pictures are attached to the prompt and sent with
it.

Whether a Claude Code conversation is opened or resumed is decided on the host, where the
transcripts are. **Chat History** lists the host's conversations for the project. Adding a project
pre-approves its folder in the host's Claude Code config (the same key the local app writes
here), so the first session starts on a prompt.

### Files, both ways

**To the host.** Files and folders dropped on a project go to its root on the host, and the
window stays yours while they travel: a small ring beside the round buttons fills with their progress
(click it for the list, and to stop one), so the prompt that speaks of them can be written meanwhile. Each item
is unpacked aside on the host and moved into place whole, so an agent listing the project never
finds half a folder; a name already taken gets a number. A toast says when they are there and
offers to tell the agent.

**From the host.** An agent there has no screen you look at. With *Settings › Host › Let agents on
the host show things on this Mac* on (it is off until you say so), Portly Remote puts a
`portly-show` command in the host's `~/.local/bin`, and a skill of the same name in
`~/.claude/skills` when Claude Code is set up there, so the agent knows it exists without a line
in its standing instructions:

```bash
portly-show open shot.png report.pdf     # opens them here, in Preview
portly-show open 3020                    # a dev server of the host, in your browser
portly-show open http://localhost:3020/tarifs
portly-show download exports/ invoice.pdf  # your own copies, in Downloads
```

The command only writes a request in a folder of the host. This Mac, which already talks to the
host, finds it (within a second or two while an agent works; at once when the pane is on screen),
fetches what is named and answers, and the command prints what happened for the agent to read.
Nothing on the host ever connects to this Mac. A page on `localhost` opens as `localhost` here too,
the only name a dev server and its sign-in trust: the port is carried over the shared SSH
connection unless something on this Mac already answers on it.

What the host asks is a request, not an order. Pictures, PDFs, films and text open; anything that
could run (a script, an app, an installer, a web page saved as a file, an archive) is only fetched
and pointed at in the Finder. Only `http` and `https` addresses are opened. Whatever arrives is
marked as downloaded, as a browser would mark it, and each time is said at the foot of the window.
A request more than ten minutes old is not acted on. Opened files are kept a week in
`~/Library/Caches/dev.portly.remote/shown`.

Every request is also noted on the host, one JSON line each in
`~/.cache/portly/show/history.jsonl` (cut back to its last 400 lines past one megabyte), whichever
app it was for: Portly Remote, or a phone app that follows the same sessions through a bridge of
its own. *Transfers* in a session's menu lists what travelled **for that project only**, and under
*Shown by agents* the last twenty things shown from inside its folder, each with when and whether it
was shown here or on the phone: another project's server or last week's picture is in that project's
own list, and what a free terminal showed is in the free terminal's. A click
opens it on this Mac through the same checks as a fresh request. The host says, each time the list
is opened, whether a file is still there and whether a server still listens on the port of one of
its own pages; what is gone is greyed out.

**Conversations running on a phone.** Such a bridge says which conversations it holds in
`~/.cache/portly/phone/state.json` on the host. One in the middle of a turn there is marked
*Running on the phone* in the Chats list and cannot be resumed until the turn is over, which would
put two processes on one conversation; one that only waits there resumes as any other.

The same command serves any app that shows a session: one that starts the agent with
`PORTLY_SHOW_SPOOL` (a folder) and `PORTLY_SHOW_SESSION` (its name for the session) in its
environment finds the requests in `$PORTLY_SHOW_SPOOL/requests/<id>.json` and answers in
`$PORTLY_SHOW_SPOOL/results/<id>.json` with `{"status": "claimed" | "done" | "failed", "message": "…"}`.

### What it leaves out

Everything that would act on this Mac while pretending to be about the project is hidden rather
than shown wrong: dev servers and their logs, ports and memory, the Git readout, Reveal in Finder,
keeping the Mac awake. The `.env` editor is not left out: it reads and writes the project's
`.env*` files on the host, over the connection the terminals use (⇧⌘E, or *Environment Files* in
the menu), so a variable is set from this Mac without opening an editor in a terminal. A file is
written aside and moved into place in one step; an existing one keeps its permissions, a new one is
readable by its user alone. The loopback API of Portly Remote answers `/ping`,
`/status`, `/config`, `/projects/add`, `/projects/remove`, `/open`, `/quit`, `/reconnect` (what
waking up does, on request) and `/talvo/adopt` only. Portly Custom keeps all of these for local
projects.

AI usage is not left out: it belongs to an account, not to a machine, so the sidebar button and
the menu bar rows show the same readings as in Portly Custom, read on this Mac. Only the notch
stays with Portly Custom, so one screen never draws it twice.

### Talvo

The Talvo mirror works as in Portly Custom, with a token of this app's own. When Portly Custom is
already linked on this Mac, Settings › Talvo offers **Use That Link**: it takes the same server and
device token (macOS asks once, the keychain item being the other app's) and gives each project the
Talvo project its namesake has there. `POST /talvo/adopt` does the same from a script.

## CLI

Every CLI command launches Portly automatically when it is closed. `status` is compact by default:
only active servers and problems. Use `--details` for the full human inventory and `--json` for
complete machine-readable data.

```bash
portly status
portly status --details
portly status --json

portly memory-limit 5GB
portly memory-limit 3GB --project my-app
portly memory-limit inherit --project my-app
portly memory-limit off

portly add-project \
  --name my-app \
  --path ~/Developer/my-app \
  --icon globe \
  --color '#0A84FF' \
  --json

portly add-server \
  --project my-app \
  --name web \
  --command 'pnpm run dev' \
  --port 5173 \
  --start \
  --json

portly logs my-app/web --tail 100
portly restart my-app/web --json
portly update-server my-app/web --action 'clear-cache=trash .next/cache'
portly action my-app/web clear-cache
portly take-over my-app/web --json
portly stop --project my-app --json
```

The other commands are `action`, `memory-limit` (`ram-limit`), `start`, `stop`, `restart`,
`take-over` (`adopt`), `update-server`, `remove`, `port`, `kill-port`, `open`, `quit`, `forever` and
`config`. `action` runs a configured maintenance command beside a server without restarting it; its
output lands in that server's terminal and logs. `memory-limit` shows or changes the global default
and the project overrides, and is off by default. `take-over` stops an external listener on the
configured port and relaunches the server under Portly. `forever` manages the per-user macOS
LaunchAgent — `forever enable` preserves and restarts the servers active during the handoff to
`launchd`, `forever disable` removes the LaunchAgent recoverably and leaves them running under a
regular launch. `quit` stops every managed server, because the app is the supervisor.

Run `portly <command> --help` for the exact flags.

## Configuration

The source of truth is `~/.config/portly/config.json`, watched for external changes. Terminal
layouts live beside it in `studio.json`, and server logs in `~/.config/portly/logs/`.

```json
{
  "version": 1,
  "apiPort": 7737,
  "healthIntervalSeconds": 10,
  "maxRestartAttempts": 5,
  "logBufferLines": 5000,
  "logFileMaxMB": 10,
  "projects": [
    {
      "id": "prj_example",
      "name": "Example",
      "icon": "globe",
      "color": "#0A84FF",
      "root": "/absolute/path/to/project",
      "servers": [
        {
          "id": "srv_example",
          "name": "web",
          "command": "pnpm run dev",
          "port": 5173,
          "directory": null,
          "env": {},
          "healthURL": null,
          "healthStatus": null,
          "autoRestart": true,
          "actions": [{ "name": "clear-cache", "command": "trash .next/cache" }]
        }
      ]
    }
  ]
}
```

`directory` may be absolute or relative to the project root. Portly provides `PORT`, `PORTLY=1` and
`PORTLY_SERVER` to child processes and configured actions. Actions run beside the server, in its
working directory and with its environment, streaming into its terminal and logs without restarting
it; one action at a time per server. A bare port check connects to `localhost` over IPv4 or IPv6;
`healthURL` may be a path such as `/api/health` or a complete URL.

## Local API

The control API listens only on `127.0.0.1:7737`. It can start processes, so it is deliberately
unavailable to the network.

| Method | Route | Purpose |
| --- | --- | --- |
| `GET` | `/ping` | Version and availability |
| `GET` | `/status` | Projects and live server state |
| `GET` | `/config` | Current configuration |
| `GET` | `/logs?server=web&tail=200` | Recent output of a server or a temporary job |
| `GET` | `/temporary/status?id=tmp_…`, `/temporary/list` | One temporary job, or all of them |
| `POST` | `/temporary/run`, `/temporary/stop` | Start or end a temporary job |
| `GET` | `/ports?port=5173` | Process occupying a port |
| `POST` | `/start`, `/stop`, `/restart` | Act on a server or project |
| `POST` | `/actions/run` | Run a configured server action beside it, into its terminal |
| `POST` | `/memory-limit` | Configure the global default or a project memory guard |
| `POST` | `/projects/add`, `/projects/remove` | Mutate projects |
| `POST` | `/servers/add`, `/servers/update`, `/servers/remove` | Mutate servers |
| `POST` | `/servers/take-over` | Move an external listener under Portly |
| `POST` | `/ports/kill` | Send `SIGTERM` to a port occupant |
| `POST` | `/open`, `/quit` | Control the app |

Responses are JSON envelopes with `ok`, `data` and `error`. The CLI is the supported agent-facing
interface and handles launching the app and encoding requests.

## Agent skill

The distributable skill is in [`skills/portly`](skills/portly). The installer copies it to the
canonical personal root at `~/.agents/skills/portly`, shared by Codex and Cursor and exposed to
Claude through the standard `~/.claude/skills` compatibility link.

The installer also maintains a marker-delimited rule in `~/.agents/AGENTS.md`; the app's onboarding
adds the same rule to `~/.claude/CLAUDE.md`. During project setup the skill requires that rule in the
repository's own root `AGENTS.md`, which makes the behaviour portable to collaborators and other
machines. Every write is idempotent and preserves existing instructions.

---

## What this fork changes

Compared to upstream Portly:

- **Added** — coding sessions and split agent terminals, the free terminal with its tabs, the
  agent launch screen, workspace trust, the quick terminal, the `.env` panel, keep-awake, the drop
  zone, the Git readout and its history graph, the Talvo mirror, Nucleo icons, sidebar search,
  menu-bar-only mode, and the AI usage rings.
- **Changed** — temporary jobs (`portly temp` / `portly wait`) are headless: an agent's tool,
  never a sidebar entry; server actions run beside a server, streaming into its terminal.
- **Removed** — the Sparkle auto-updater and its feed (which would replace this build with the
  stock release), launch telemetry, the landing page, and the Mac App Store companion target.

Upstream Portly is by [Melvynx](https://github.com/Melvynx/portly). AI usage is adapted from
[Codenotch](https://github.com/vinzdg/codenotch). Both are MIT, and so is this fork — see
[LICENSE](LICENSE).
