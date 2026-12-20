import AppKit
import PortlyCore
import SwiftUI

/// One of the `.env*` files at a project root: on this Mac's disk, or on the
/// host in the remote variant.
struct EnvFile: Identifiable, Hashable {
    /// The project's folder, as the machine that holds it spells it.
    let root: String
    let name: String

    var id: String { path }
    var path: String { root.hasSuffix("/") ? root + name : root + "/" + name }
    /// Where the file is on this Mac. Meaningless for a file of the host.
    var url: URL { URL(fileURLWithPath: path) }
    var isExample: Bool { name.contains("example") || name.contains("sample") || name.contains("template") }

    /// `.env`, or `.env.` and something: nothing else is listed, read or
    /// written by the editor, whatever a host answers.
    static func isEnvName(_ name: String) -> Bool {
        (name == ".env" || (name.hasPrefix(".env.") && name.count > 5))
            && !name.contains("/") && !name.contains("\0") && name.utf8.count <= 255
    }

    /// `.env` first, then its variants, then the examples.
    static func ordered(_ names: [String], root: String) -> [EnvFile] {
        names
            .filter(isEnvName)
            .map { EnvFile(root: root, name: $0) }
            .sorted { lhs, rhs in
                if lhs.name == ".env" { return true }
                if rhs.name == ".env" { return false }
                if lhs.isExample != rhs.isExample { return !lhs.isExample }
                return lhs.name < rhs.name
            }
    }

    /// The files at a root on this Mac's disk.
    static func scan(root: String) -> [EnvFile] {
        let expanded = NSString(string: root).expandingTildeInPath
        let directory = URL(fileURLWithPath: expanded)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else { return [] }
        let names = entries
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map(\.lastPathComponent)
        return ordered(names, root: expanded)
    }
}

/// Reads and writes a project's `.env` files where the project lives: this
/// Mac's disk for the local app, the host for the remote one, over the same
/// shared connection its terminals use. The editor is the same either way.
///
/// On the host, a file is only ever named by the project's root and a name
/// that passed `EnvFile.isEnvName`; its content goes and comes on standard
/// input and output, never through a shell, and is never logged.
enum EnvFileAccess {
    struct Failure: Error, Equatable {
        var message: String
    }

    // MARK: Scripts, on the host

    /// Argument: the project root. Prints the `.env*` files there, one a line.
    static let listScript = #"""
    cd -- "$1" 2>/dev/null || { echo "Not a folder on the host: $1" >&2; exit 2; }
    for entry in .env .env.*; do
      [ -f "$entry" ] && printf '%s\n' "$entry"
    done
    exit 0
    """#

    /// Arguments: the project root and the file's name. Prints the file.
    static let readScript = #"""
    FILE="$1/$2"
    [ -f "$FILE" ] || { echo "$2 is no longer there" >&2; exit 2; }
    cat -- "$FILE"
    """#

    /// Arguments: the project root, the file's name, and `new` when the file
    /// must not exist yet. Standard input: its content. Written aside, then
    /// moved into place in one step, so a server reading it never finds half
    /// a file; an existing file keeps its permissions, a new one is the
    /// user's alone, as secrets should be.
    static let writeScript = #"""
    FILE="$1/$2"
    [ -d "$1" ] || { echo "Not a folder on the host: $1" >&2; exit 2; }
    if [ "$3" = new ] && { [ -e "$FILE" ] || [ -L "$FILE" ]; }; then
      echo "$2 already exists" >&2
      exit 3
    fi
    umask 077
    PART="$FILE.portly.$$"
    cat > "$PART" || { rm -f "$PART"; echo "$2 could not be written" >&2; exit 1; }
    if [ -f "$FILE" ]; then
      MODE=$(stat -f %Lp "$FILE" 2>/dev/null || stat -c %a "$FILE" 2>/dev/null)
      [ -n "$MODE" ] && chmod "$MODE" "$PART"
    fi
    mv -f "$PART" "$FILE" || { rm -f "$PART"; echo "$2 could not be written" >&2; exit 1; }
    """#

    // MARK: Access

    static func list(root: String) async -> Result<[EnvFile], Failure> {
        guard Workplace.isRemote else { return .success(EnvFile.scan(root: root)) }
        let result = await RemoteHost.shared.run(script: listScript, arguments: [root])
        guard result.succeeded else { return .failure(Failure(message: result.failureSummary)) }
        let names = result.stdout.split(whereSeparator: \.isNewline).map(String.init)
        return .success(EnvFile.ordered(names, root: root))
    }

    static func read(_ file: EnvFile) async -> Result<String, Failure> {
        guard EnvFile.isEnvName(file.name) else { return .failure(Failure(message: "Not an environment file.")) }
        guard Workplace.isRemote else {
            do {
                return .success(try String(contentsOf: file.url, encoding: .utf8))
            } catch {
                return .failure(Failure(message: error.localizedDescription))
            }
        }
        let result = await RemoteHost.shared.run(script: readScript, arguments: [file.root, file.name])
        return result.succeeded ? .success(result.stdout) : .failure(Failure(message: result.failureSummary))
    }

    /// Writes `content` to the file. With `mustBeNew`, a file already there
    /// is left alone and the write fails.
    static func write(_ content: String, to file: EnvFile, mustBeNew: Bool = false) async -> Result<Void, Failure> {
        guard EnvFile.isEnvName(file.name) else { return .failure(Failure(message: "Not an environment file.")) }
        guard Workplace.isRemote else {
            if mustBeNew, FileManager.default.fileExists(atPath: file.path) {
                return .failure(Failure(message: "\(file.name) already exists"))
            }
            do {
                try content.write(to: file.url, atomically: true, encoding: .utf8)
                return .success(())
            } catch {
                return .failure(Failure(message: error.localizedDescription))
            }
        }
        let result = await RemoteHost.shared.run(
            script: writeScript,
            arguments: [file.root, file.name, mustBeNew ? "new" : "keep"],
            input: Data(content.utf8)
        )
        return result.succeeded ? .success(()) : .failure(Failure(message: result.failureSummary))
    }
}

// MARK: - Panel

/// Environment files in a floating panel, the same shape as the quick
/// terminal: pick a file from the tabs, edit with dotenv colouring, ⌘S saves.
/// In the remote variant the files are the host's, read and written over the
/// connection its terminals use: a variable is set from this Mac without a
/// trip through `vim` in a terminal.
struct EnvEditorPanel: View {
    let project: Project

    @ObservedObject private var workspace = StudioWorkspace.shared
    @AppStorage("envEditorMonospace") private var monospace = false
    @State private var files: [EnvFile] = []
    @State private var selected: EnvFile?
    @State private var text = ""
    @State private var original = ""
    @State private var status: String?
    @State private var errorMessage: String?
    /// True until the files have been listed once.
    @State private var isLoading = true
    /// Readings and writings under way: more than a blink on a remote link.
    @State private var pending = 0
    @State private var size: CGSize = .zero
    @State private var dragStartSize: CGSize?

    private let minimumSize = CGSize(width: 520, height: 320)
    private var isDirty: Bool { text != original }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if selected != nil {
                EnvHighlightingEditor(text: $text, monospace: monospace)
            } else {
                emptyState
            }
            Divider()
            footer
        }
        .frame(
            width: max(size.width, minimumSize.width),
            height: max(size.height, minimumSize.height)
        )
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1))
        }
        .overlay(alignment: .bottomLeading) { resizeHandle }
        .shadow(color: .black.opacity(0.22), radius: 24, y: 10)
        .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
        .onAppear { size = workspace.config.envPanelSize }
        .task { await reload() }
        .alert("The environment file could not be read or written", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            NucleoIconView(.key, size: 13)
                .foregroundStyle(Color(hex: project.color))
            Text(project.name)
                .font(PortlyTypography.bodyMedium)
                .lineLimit(1)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(files) { file in
                        tab(file)
                    }
                    createMenu
                }
            }

            Spacer(minLength: 4)

            if pending > 0 {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: 16, height: 16)
                    .transition(.opacity)
                    .accessibilityLabel(Workplace.isRemote ? "Talking to the host" : "Working")
            }

            Toggle(isOn: $monospace) {
                NucleoIconView(.textSize, size: 12)
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .help(monospace ? "Use the app font" : "Use a monospaced font")
            .accessibilityLabel("Monospaced font")

            headerButton(.xmark, help: "Close (⇧⌘E)") { close() }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 40)
    }

    private func tab(_ file: EnvFile) -> some View {
        let isSelected = selected?.id == file.id
        return Button {
            Task { await select(file) }
        } label: {
            HStack(spacing: 5) {
                NucleoIconView(file.isExample ? .file : .key, size: 10)
                    .foregroundStyle(isSelected ? Color(hex: project.color) : Color.secondary)
                Text(file.name)
                    .font(.system(size: 12, weight: isSelected ? .medium : .regular, design: .rounded))
                if isSelected, isDirty {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 5, height: 5)
                        .accessibilityLabel("Unsaved changes")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(isSelected ? Color.primary.opacity(0.1) : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(Motion.hover, value: isSelected)
        .help(file.path)
    }

    private var createMenu: some View {
        Menu {
            if !files.contains(where: { $0.name == ".env" }) {
                if let example = files.first(where: \.isExample) {
                    Button("Create .env from \(example.name)") { Task { await create(named: ".env", from: example) } }
                }
                Button("Create empty .env") { Task { await create(named: ".env") } }
            }
            if !files.contains(where: { $0.name == ".env.local" }) {
                Button("Create .env.local") { Task { await create(named: ".env.local") } }
            }
            if !files.contains(where: { $0.name == ".env.example" }) {
                if let env = files.first(where: { $0.name == ".env" }) {
                    Button("Create .env.example from .env (values stripped)") { Task { await createExample(from: env) } }
                }
                Button("Create empty .env.example") { Task { await create(named: ".env.example") } }
            }
        } label: {
            NucleoIconView(.plus, size: 11)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Create an environment file")
    }

    private func headerButton(_ icon: AppIcon, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            NucleoIconView(icon, size: 11)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: Body & footer

    private var emptyState: some View {
        VStack(spacing: 10) {
            NucleoIconView(.key, size: 28)
                .foregroundStyle(.tertiary)
            Text(files.isEmpty ? "No .env files at the project root." : "Pick a file above.")
                .foregroundStyle(.secondary)
            if files.isEmpty {
                Button("Create .env") { Task { await create(named: ".env") } }
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let selected {
                if Workplace.isRemote {
                    NucleoIconView(.server, size: 10)
                        .foregroundStyle(RemoteTint.color)
                        .help("A file on \(RemoteHost.shared.alias)")
                        .accessibilityLabel("On the host")
                }
                Text(Workplace.isRemote ? selected.path : NSString(string: selected.path).abbreviatingWithTildeInPath)
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if let status {
                Text(status)
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.green)
                    .transition(.opacity)
            }
            Spacer()
            if selected != nil {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    flash("Copied")
                } label: {
                    NucleoLabel("Copy", icon: .copy, size: 11)
                }
                if Workplace.readsProjectFiles {
                    Button {
                        if let selected { NSWorkspace.shared.activateFileViewerSelecting([selected.url]) }
                    } label: {
                        NucleoLabel("Reveal", icon: .folder, size: 11)
                    }
                }
                Button("Revert") { text = original }
                    .disabled(!isDirty)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!isDirty)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 38)
    }

    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if dragStartSize == nil { dragStartSize = size }
                        guard let start = dragStartSize else { return }
                        size = CGSize(
                            width: max(minimumSize.width, start.width - value.translation.width),
                            height: max(minimumSize.height, start.height + value.translation.height)
                        )
                    }
                    .onEnded { _ in
                        dragStartSize = nil
                        workspace.setEnvPanelSize(size)
                    }
            )
            .accessibilityLabel("Resize panel")
    }

    // MARK: Actions

    /// What is typed is never thrown away by closing: it is saved first, and
    /// the panel stays if that fails.
    private func close() {
        Task {
            if isDirty, await !save() { return }
            workspace.envPanelProjectID = nil
        }
    }

    /// Runs one reading or writing, with the header's spinner on meanwhile.
    private func working<Value>(_ operation: () async -> Value) async -> Value {
        pending += 1
        defer { pending -= 1 }
        return await operation()
    }

    private func reload() async {
        let listed = await working { await EnvFileAccess.list(root: project.root) }
        isLoading = false
        switch listed {
        case .success(let found):
            files = found
            await select(found.first { $0.id == selected?.id } ?? found.first, savingFirst: false)
        case .failure(let failure):
            errorMessage = failure.message
        }
    }

    private func select(_ file: EnvFile?, savingFirst: Bool = true) async {
        if savingFirst, isDirty, await !save() { return }
        guard let file else {
            selected = nil
            text = ""
            original = ""
            return
        }
        switch await working({ await EnvFileAccess.read(file) }) {
        case .success(let content):
            selected = file
            text = content
            original = content
        case .failure(let failure):
            errorMessage = failure.message
        }
    }

    /// True when there was nothing to save, or it was saved.
    @discardableResult
    private func save() async -> Bool {
        guard let selected, isDirty else { return true }
        let content = text
        switch await working({ await EnvFileAccess.write(content, to: selected) }) {
        case .success:
            // What was typed while the write travelled is still unsaved.
            original = content
            flash("Saved")
            return true
        case .failure(let failure):
            errorMessage = failure.message
            return false
        }
    }

    private func create(named name: String, from template: EnvFile? = nil) async {
        var content = ""
        if let template {
            switch await working({ await EnvFileAccess.read(template) }) {
            case .success(let found): content = found
            case .failure(let failure):
                errorMessage = failure.message
                return
            }
        }
        await write(name: name, content: content)
    }

    /// `.env.example` from `.env`: same keys and comments, values blanked.
    private func createExample(from env: EnvFile) async {
        // The file on screen may hold changes not saved yet: the example is
        // made from what is typed, not from what was last written.
        let content: String
        if env.id == selected?.id {
            content = text
        } else {
            switch await working({ await EnvFileAccess.read(env) }) {
            case .success(let found): content = found
            case .failure(let failure):
                errorMessage = failure.message
                return
            }
        }
        let stripped = content.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { return String(line) }
            return String(line[..<equals]) + "="
        }.joined(separator: "\n")
        await write(name: ".env.example", content: stripped)
    }

    private func write(name: String, content: String) async {
        let root = Workplace.isRemote ? project.root : NSString(string: project.root).expandingTildeInPath
        let file = EnvFile(root: root, name: name)
        switch await working({ await EnvFileAccess.write(content, to: file, mustBeNew: true) }) {
        case .success:
            if case .success(let found) = await working({ await EnvFileAccess.list(root: project.root) }) {
                files = found
            }
            await select(files.first { $0.name == name })
        case .failure(let failure):
            errorMessage = failure.message
        }
    }

    private func flash(_ message: String) {
        withAnimation(Motion.state) { status = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(Motion.state) {
                if status == message { status = nil }
            }
        }
    }
}

// MARK: - Highlighting

/// dotenv colouring: keys, quoted values, comments, `${interpolation}`, and
/// a red mark on the one mistake that silently breaks everything, an unclosed
/// quote.
enum EnvHighlighter {
    struct Palette {
        var key: NSColor
        var string: NSColor
        var value: NSColor
        var comment: NSColor
        var punctuation: NSColor
        var keyword: NSColor
        var interpolation: NSColor
        var error: NSColor

        static let standard = Palette(
            key: .systemBlue,
            string: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.62, green: 0.83, blue: 0.55, alpha: 1)
                : NSColor(srgbRed: 0.10, green: 0.50, blue: 0.22, alpha: 1) },
            value: .labelColor,
            comment: .secondaryLabelColor,
            punctuation: .tertiaryLabelColor,
            keyword: .systemPurple,
            interpolation: .systemTeal,
            error: .systemRed
        )
    }

    enum Token: Equatable {
        case key, string, value, comment, punctuation, keyword, interpolation, error
    }

    struct Span: Equatable {
        let range: NSRange
        let token: Token
    }

    /// Pure: line ranges to tokens, so it can be unit-tested without AppKit.
    static func spans(in text: String) -> [Span] {
        let ns = text as NSString
        var spans: [Span] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines]) { line, range, _, _ in
            guard let line else { return }
            spans.append(contentsOf: lineSpans(line, offset: range.location))
        }
        return spans
    }

    private static func lineSpans(_ line: String, offset: Int) -> [Span] {
        let ns = line as NSString
        let trimmedStart = ns.rangeOfCharacter(from: CharacterSet.whitespaces.inverted)
        guard trimmedStart.location != NSNotFound else { return [] }
        let content = ns.substring(from: trimmedStart.location)
        let base = offset + trimmedStart.location

        if content.hasPrefix("#") {
            return [Span(range: NSRange(location: base, length: (content as NSString).length), token: .comment)]
        }

        let cns = content as NSString
        let equals = cns.range(of: "=")
        guard equals.location != NSNotFound else {
            return [Span(range: NSRange(location: base, length: cns.length), token: .error)]
        }

        var spans: [Span] = []
        var keyStart = 0
        if content.hasPrefix("export ") {
            spans.append(Span(range: NSRange(location: base, length: 6), token: .keyword))
            keyStart = 7
        }
        let keyLength = max(0, equals.location - keyStart)
        let key = cns.substring(with: NSRange(location: keyStart, length: keyLength)).trimmingCharacters(in: .whitespaces)
        let keyValid = !key.isEmpty && key.range(of: "^[A-Za-z_][A-Za-z0-9_.-]*$", options: .regularExpression) != nil
        spans.append(Span(range: NSRange(location: base + keyStart, length: keyLength), token: keyValid ? .key : .error))
        spans.append(Span(range: NSRange(location: base + equals.location, length: 1), token: .punctuation))

        let valueStart = equals.location + 1
        let value = cns.substring(from: valueStart)
        spans.append(contentsOf: valueSpans(value, offset: base + valueStart))
        return spans
    }

    private static func valueSpans(_ rawValue: String, offset: Int) -> [Span] {
        let ns = rawValue as NSString
        let firstNonSpace = ns.rangeOfCharacter(from: CharacterSet.whitespaces.inverted)
        guard firstNonSpace.location != NSNotFound else { return [] }
        let start = firstNonSpace.location
        let opener = ns.character(at: start)

        if opener == 0x22 || opener == 0x27 { // " or '
            let closing = ns.range(of: String(UnicodeScalar(UInt8(opener))), options: [], range: NSRange(location: start + 1, length: ns.length - start - 1))
            guard closing.location != NSNotFound else {
                return [Span(range: NSRange(location: offset + start, length: ns.length - start), token: .error)]
            }
            let stringRange = NSRange(location: offset + start, length: closing.location + 1 - start)
            var spans = [Span(range: stringRange, token: .string)]
            spans.append(contentsOf: interpolations(in: ns.substring(with: NSRange(location: start, length: stringRange.length)), offset: offset + start))
            let rest = ns.substring(from: closing.location + 1)
            let restNS = rest as NSString
            let hash = restNS.range(of: "#")
            if hash.location != NSNotFound {
                spans.append(Span(range: NSRange(location: offset + closing.location + 1 + hash.location, length: restNS.length - hash.location), token: .comment))
            } else if !rest.trimmingCharacters(in: .whitespaces).isEmpty {
                spans.append(Span(range: NSRange(location: offset + closing.location + 1, length: restNS.length), token: .error))
            }
            return spans
        }

        // Unquoted: a ` #` starts a trailing comment.
        let commentMarker = ns.range(of: " #", options: [], range: NSRange(location: start, length: ns.length - start))
        let valueEnd = commentMarker.location == NSNotFound ? ns.length : commentMarker.location
        var spans = [Span(range: NSRange(location: offset + start, length: valueEnd - start), token: .value)]
        spans.append(contentsOf: interpolations(in: ns.substring(with: NSRange(location: start, length: valueEnd - start)), offset: offset + start))
        if commentMarker.location != NSNotFound {
            spans.append(Span(range: NSRange(location: offset + commentMarker.location + 1, length: ns.length - commentMarker.location - 1), token: .comment))
        }
        return spans
    }

    private static func interpolations(in text: String, offset: Int) -> [Span] {
        guard let regex = try? NSRegularExpression(pattern: "\\$\\{[^}]*\\}|\\$[A-Za-z_][A-Za-z0-9_]*") else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            Span(range: NSRange(location: offset + $0.range.location, length: $0.range.length), token: .interpolation)
        }
    }

    static func apply(to storage: NSTextStorage, font: NSFont, palette: Palette = .standard) {
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: palette.value], range: full)
        for span in spans(in: storage.string) {
            guard span.range.location + span.range.length <= storage.length else { continue }
            switch span.token {
            case .key: storage.addAttribute(.foregroundColor, value: palette.key, range: span.range)
            case .string: storage.addAttribute(.foregroundColor, value: palette.string, range: span.range)
            case .value: storage.addAttribute(.foregroundColor, value: palette.value, range: span.range)
            case .comment: storage.addAttribute(.foregroundColor, value: palette.comment, range: span.range)
            case .punctuation: storage.addAttribute(.foregroundColor, value: palette.punctuation, range: span.range)
            case .keyword: storage.addAttribute(.foregroundColor, value: palette.keyword, range: span.range)
            case .interpolation: storage.addAttribute(.foregroundColor, value: palette.interpolation, range: span.range)
            case .error:
                storage.addAttributes([
                    .foregroundColor: palette.error,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: palette.error,
                    .backgroundColor: palette.error.withAlphaComponent(0.12),
                ], range: span.range)
            }
        }
        storage.endEditing()
    }
}

/// `NSTextView` with dotenv colouring and none of the prose helpers: no smart
/// quotes, dashes or spell-check, so `KEY="value"` stays exactly what you typed.
struct EnvHighlightingEditor: NSViewRepresentable {
    @Binding var text: String
    var monospace: Bool

    private var font: NSFont {
        monospace
            ? NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            : NSFont.systemFont(ofSize: 13)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.usesFontPanel = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.allowsUndo = true
        textView.textContainerInset = NSSize(width: 12, height: 14)
        textView.font = font
        textView.typingAttributes = [.font: font, .foregroundColor: NSColor.labelColor]
        textView.string = text
        context.coordinator.font = font
        context.coordinator.highlight(textView)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        let fontChanged = context.coordinator.font != font
        context.coordinator.font = font
        if textView.string != text {
            let selection = textView.selectedRanges
            textView.string = text
            textView.selectedRanges = selection
            context.coordinator.highlight(textView)
        } else if fontChanged {
            textView.typingAttributes = [.font: font, .foregroundColor: NSColor.labelColor]
            context.coordinator.highlight(textView)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, font: font) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        private var text: Binding<String>
        var font: NSFont

        init(text: Binding<String>, font: NSFont) {
            self.text = text
            self.font = font
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
            highlight(view)
        }

        func highlight(_ view: NSTextView) {
            guard let storage = view.textStorage else { return }
            EnvHighlighter.apply(to: storage, font: font)
            view.typingAttributes = [.font: font, .foregroundColor: NSColor.labelColor]
        }
    }
}
