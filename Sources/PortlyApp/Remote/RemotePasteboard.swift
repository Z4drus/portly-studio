import AppKit
import Foundation

/// The pictures on this Mac's clipboard.
///
/// A program in a local terminal reads the clipboard itself when asked to
/// paste a picture. One on the host would read the host's, which holds
/// nothing of what was copied here: the picture has to be sent over, and the
/// program handed its path, the way a terminal hands over a dropped file.
enum RemotePasteboard {
    /// A picture ready to travel: its bytes, in a format every agent reads.
    struct Item: Equatable {
        var data: Data
        var fileExtension: String
    }

    /// Formats sent as they are.
    static let directExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    /// Formats converted first: an agent may not read them.
    static let convertedExtensions: Set<String> = ["heic", "heif", "tiff", "tif", "bmp"]
    /// Past this, a PNG is tried as a JPEG: a full-screen capture of a Retina
    /// display weighs several megabytes, a long wait on a phone's connection.
    static let largePicture = 1_500_000
    static let jpegQuality = 0.85
    /// A file larger than this is not a picture to paste.
    static let maximumFileSize = 30_000_000

    static func isPicture(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return directExtensions.contains(ext) || convertedExtensions.contains(ext)
    }

    /// Files copied in the Finder, when every one of them is a picture.
    static func pictureFiles(on pasteboard: NSPasteboard = .general) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty, urls.allSatisfy(isPicture) else { return [] }
        return urls
    }

    static func hasText(on pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.string(forType: .string)?.isEmpty == false
    }

    /// What was on the clipboard, taken as it is. Reading it is quick and
    /// has to happen at once, before the clipboard changes; turning it into
    /// pictures ready to travel is the slow part, and can wait off the main
    /// thread.
    enum Clip: Equatable {
        case files([URL])
        case png(Data)
        case tiff(Data)
    }

    /// The pictures a paste should send to the host, or nil for an ordinary
    /// paste.
    ///
    /// ⌘V pastes text when there is text, as any terminal does: pictures go
    /// only when files copied in the Finder are all pictures (their names
    /// sit beside them as text), or when a picture is all the clipboard
    /// holds. With `preferringPictures`, which is ⌃V, the key agents paste a
    /// picture with, any picture goes, whatever text came with it.
    static func clip(preferringPictures: Bool, on pasteboard: NSPasteboard = .general) -> Clip? {
        let files = pictureFiles(on: pasteboard)
        if !files.isEmpty { return .files(files) }
        if !preferringPictures, hasText(on: pasteboard) { return nil }
        if let png = pasteboard.data(forType: .png) { return .png(png) }
        if let tiff = pasteboard.data(forType: .tiff) { return .tiff(tiff) }
        return nil
    }

    /// The pictures of a clip, each in a format an agent reads and no
    /// heavier than it has to be. Slow for a large capture.
    static func items(from clip: Clip) -> [Item] {
        switch clip {
        case .files(let urls):
            return urls.compactMap(item(fromFile:))
        case .png(let data):
            return [slimmed(png: data)]
        case .tiff(let data):
            guard let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { return [] }
            return [slimmed(png: png)]
        }
    }

    static func item(fromFile url: URL) -> Item? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= maximumFileSize, let data = try? Data(contentsOf: url) else { return nil }
        let ext = url.pathExtension.lowercased()
        if directExtensions.contains(ext) {
            return ext == "png" ? slimmed(png: data) : Item(data: data, fileExtension: ext == "jpeg" ? "jpg" : ext)
        }
        guard let bitmap = NSBitmapImageRep(data: data),
              let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return slimmed(png: png)
    }

    /// A PNG as it is while it is small; as a JPEG when that makes a large
    /// one lighter, which it does for anything but flat drawings.
    static func slimmed(png: Data) -> Item {
        guard png.count > largePicture, let bitmap = NSBitmapImageRep(data: png),
              let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: jpegQuality]),
              jpeg.count < png.count else {
            return Item(data: png, fileExtension: "png")
        }
        return Item(data: jpeg, fileExtension: "jpg")
    }
}

/// Sends a pasted picture to the host, into a folder of its own outside any
/// project, and tells where it landed.
enum RemotePaste {
    /// Argument: the file's name. Standard input: its bytes. Prints the
    /// path. Pictures pasted more than a week ago are cleared on the way.
    static let uploadScript = #"""
    umask 077
    DIR="${XDG_CACHE_HOME:-$HOME/.cache}/portly/pastes"
    mkdir -p "$DIR" || exit 1
    find "$DIR" -type f -mtime +7 -exec rm -f {} + 2>/dev/null
    cat > "$DIR/$1" || { rm -f "$DIR/$1"; exit 1; }
    [ -s "$DIR/$1" ] || { rm -f "$DIR/$1"; exit 1; }
    printf '%s\n' "$DIR/$1"
    """#

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// `paste-20261214-153012-4f2a.png`: sortable, and never the same twice.
    static func fileName(fileExtension: String, now: Date = Date(), salt: String = UUID().uuidString) -> String {
        "paste-\(stamp.string(from: now))-\(salt.prefix(4).lowercased()).\(fileExtension)"
    }

    static func upload(_ item: RemotePasteboard.Item, on host: RemoteHost = .shared) async -> Result<String, RemoteFailure> {
        let result = await host.run(
            script: uploadScript,
            arguments: [fileName(fileExtension: item.fileExtension)],
            input: item.data,
            // A few megabytes over a phone's connection take a while.
            timeout: 180
        )
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, path.hasPrefix("/") else {
            return .failure(RemoteFailure(message: result.failureSummary, hostUnreachable: result.connectionFailed))
        }
        return .success(path)
    }
}
