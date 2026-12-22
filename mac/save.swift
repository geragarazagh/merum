// ⌘S: the open note as «<name>.txt», UTF-8. Settings > Save To decides where: Ask Each Time (a save panel on the
// window) or one folder chosen once, where a name already taken gets « 2», « 3» as Finder names a copy. merum-cli save
// writes its file from the CLI's own process through `create` (cli.swift, saveFile), never through the app.
import AppKit
import UniformTypeIdentifiers

@MainActor enum Saver {
    /// The folder chosen once, or nil for Ask Each Time.
    #if APPSTORE
    // Sandboxed: the folder the person chose is kept as a security-scoped bookmark and opened for the app's lifetime
    // (com.apple.security.files.bookmarks.app-scope); a path alone would be refused after a relaunch.
    private static var opened: URL?
    static var folder: URL? {
        get {
            if let opened { return opened }
            guard let data = UserDefaults.standard.data(forKey: "saveFolderBookmark") else { return nil }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { return nil }
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) {
                UserDefaults.standard.set(fresh, forKey: "saveFolderBookmark")
            }
            opened = url
            return url
        }
        set {
            opened?.stopAccessingSecurityScopedResource()
            opened = nil
            if let url = newValue, let data = try? url.bookmarkData(options: .withSecurityScope) {
                UserDefaults.standard.set(data, forKey: "saveFolderBookmark")
            } else {
                UserDefaults.standard.removeObject(forKey: "saveFolderBookmark")
            }
        }
    }
    #else
    static var folder: URL? {
        get { UserDefaults.standard.string(forKey: "saveFolder").map { URL(fileURLWithPath: $0, isDirectory: true) } }
        set { UserDefaults.standard.set(newValue?.path, forKey: "saveFolder") }
    }
    #endif

    /// The note's name as a file name: «/» and «:» are the only characters macOS refuses in a name; a leading dot would
    /// hide the file.
    static func fileName(_ title: String) -> String {
        var s = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        // Dots and spaces in any order («. .foo» made a hidden file); control characters are no part of a file's name.
        s = String(s.unicodeScalars.filter { $0.properties.generalCategory != .control }.map(Character.init))
        while let c = s.first, c == "." || c.isWhitespace { s.removeFirst() }
        // APFS takes 255 UTF-8 bytes; the suffix « 99.txt» needs 7.
        while s.utf8.count > 240 { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "Note" : s
    }

    /// The text as a new file «Name.txt» in `dir`, else «Name 2.txt», «Name 3.txt»…; returns where it went. Each name
    /// is created with O_CREAT | O_EXCL | O_NOFOLLOW: a file or a symbolic link that takes the name meanwhile is passed
    /// over, never written over or through (a check for the name and an atomic write after it left that moment open:
    /// security pass 2026-12-14, N2).
    static func create(_ data: Data, named title: String, in dir: URL) throws -> URL {
        let base = fileName(title)
        var i = 1
        while true {
            let url = dir.appendingPathComponent(i == 1 ? base + ".txt" : "\(base) \(i).txt")
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
            if fd < 0 {
                let e = errno
                // ELOOP: some systems answer a symbolic link under O_NOFOLLOW so; passed over like a taken name.
                if (e == EEXIST || e == ELOOP) && i < 10_000 { i += 1; continue }
                throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
            }
            var failed: Int32 = 0
            data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                guard let start = buf.baseAddress else { return }   // an empty note: the empty file is all
                var done = 0
                while done < buf.count {
                    let n = Darwin.write(fd, start + done, buf.count - done)
                    if n < 0 { if errno == EINTR { continue }; failed = errno; return }
                    done += n
                }
            }
            if failed != 0 { close(fd) } else if close(fd) != 0 { failed = errno }
            if failed != 0 {
                // Only the file made here, half written: removed.
                unlink(url.path)
                throw POSIXError(POSIXErrorCode(rawValue: failed) ?? .EIO)
            }
            return url
        }
    }

    static func save(_ note: Note, from window: NSWindow) {
        let text = note.textSnapshot
        if let dir = folder, FileManager.default.fileExists(atPath: dir.path) {
            do { _ = try create(Store.utf8(text), named: note.title, in: dir) } catch { failed(dir.appendingPathComponent(fileName(note.title) + ".txt"), error, window) }
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName(note.title) + ".txt"
        panel.allowedContentTypes = [.plainText]
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { r in
            guard r == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                // The name the person chose in the panel (which asked before replacing a file): written as it is.
                do { try Store.utf8(text).write(to: url, options: .atomic) } catch { failed(url, error, window) }
            }
        }
    }

    private static func failed(_ url: URL, _ error: Error, _ window: NSWindow) {
        let a = NSAlert()
        a.messageText = "The note could not be saved."
        a.informativeText = "\(url.path): \(error.localizedDescription)"
        a.beginSheetModal(for: window)
    }
}
