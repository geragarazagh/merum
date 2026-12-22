// merum-cli: the notes, the window and every setting from a terminal or a language model (dev/rules.md, section 3,
// «Agent-native»; dev/apps.md, «CLI editions»: an app worked in a window keeps it and gets full command-line control
// beside it, nothing beyond what the app does). Run as merum-cli (a symlink to Merum.app/Contents/MacOS/Merum, wherever
// it lies) or as Merum with a command; `merum-cli --help` lists the commands.
//
// Reads (list, cat, search, status, a setting asked without a value) go through the running app, so they see what is on
// screen, unsaved typing included; with the app not running they read the store with the same core code. Everything
// that changes a note, a setting or the window is done by the app itself, started in the background when it does not
// run: its Library makes the change, its History makes it one undo step (⌘Z in the window, or `merum-cli undo`), its
// Store writes it and its Sync sends it to iCloud. Nothing writes the notes folder behind the app's back: a note written
// or deleted there would not be known to sync as changed, and iCloud would bring the old text or the deleted note back.
import AppKit
import Carbon.HIToolbox
import ServiceManagement

let cliName = "merum-cli"

/// The app bundle this binary belongs to, found through the real executable path: run by name from PATH (a symlink)
/// argv[0] is the bare name.
let appBundle: Bundle = {
    let real = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    let appURL = real.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return Bundle(url: appURL) ?? .main
}()

private let bundleID = appBundle.bundleIdentifier ?? "com.geragaraza.merum"
/// Per bundle id, so a test copy (TEST=1 ./build, com.geragaraza.merum.test) answers its own CLI, not the person's app.
private let portName = (bundleID + ".cli") as CFString

/// Launched as its own app or launchd job (Finder, the Dock, Open at Login), not by a terminal or script.
private func answersForItself() -> Bool {
    #if APPSTORE
    return false   // no command line in that edition, and no private name in its binary
    #else
    typealias Lookup = @convention(c) (pid_t) -> pid_t
    let me = getpid()
    if let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") {
        let r = unsafeBitCast(f, to: Lookup.self)(me)
        if r > 0 { return r == me }
    }
    return getppid() == 1
    #endif
}

private func fail(_ s: String) -> Never {
    FileHandle.standardError.write(Data((s + "\n").utf8))
    exit(1)
}

private func emit(_ data: Data) -> Never {
    FileHandle.standardOutput.write(data)
    exit(0)
}

private let usage = """
Usage: \(cliName) list [--json]                  the notes in the app's order: number, name, characters, date edited, pinned
       \(cliName) cat NOTE... | cat --all       a note's text exactly as stored (several: each under «==> name <==»)
       \(cliName) search TEXT [--json]          notes that hold every word of TEXT (any order, case and accents, as the app's search)
       \(cliName) new [NAME] < text             a new note from standard input, last in the manual order; prints its name
       \(cliName) write NOTE < text             replaces the note's text with standard input (one undo step)
       \(cliName) append NOTE < text            adds standard input at the end of the note (one undo step)
       \(cliName) rename NOTE NAME              renames a note ("" gives back its default name)
       \(cliName) pin|unpin NOTE...             pins or unpins notes
       \(cliName) delete NOTE...                deletes notes (one undo step: \(cliName) undo, or ⌘Z in the window)
       \(cliName) move NOTE PLACE               moves a note to a place in the list (Manual sort only)
       \(cliName) undo | redo                   undoes or redoes the app's last step; prints what it was
       \(cliName) save NOTE [FOLDER]            saves the note as «name.txt» (FOLDER or Save To); prints the path
       \(cliName) open NOTE                     shows the window on that note
       \(cliName) show | hide | toggle          shows or hides the window, as the shortcut does
       \(cliName) sidebar [on|off]              prints or sets whether the notes list shows
       \(cliName) shortcut [KEY]                prints or sets the shortcut that shows the window (opt+cmd+m, ⌥⌘M)
       \(cliName) keep-on-top [on|off]          prints or sets whether the window floats over other apps
       \(cliName) save-to [ask|FOLDER]          prints or sets where Save puts a note
       \(cliName) spelling|grammar [on|off]     prints or sets checking while typing
       \(cliName) sort [manual|edited|created|title] [newest|oldest|ascending|descending]   prints or sets the order
       \(cliName) text-size [PERCENT]           prints or sets the text size: 50 75 100 125 150 175 200 250 300
       \(cliName) login on|off                  turns Open at Login on or off
       \(cliName) start | stop                  starts Merum in the background / quits it
       \(cliName) update                        checks for updates (Merum's own update window answers)
       \(cliName) status [--json]               version, running, the window, every setting, notes, sync
       \(cliName) --version | --help

NOTE is a number in the list (from 1), a name (exact, then any case) or an id from list --json.
"""

/// Flags the app itself takes; anything else that starts with -- is refused without a window.
#if TRIALS
let guiFlags: Set<String> = ["--background", "--login", "--data", "--trial", "--trace"]
#else
let guiFlags: Set<String> = ["--background", "--login"]
#endif

private let readCommands: Set<String> = ["list", "cat", "search", "status"]
/// Settings: a value given changes it (through the app), none prints it.
private let settingCommands: Set<String> = ["sidebar", "shortcut", "keep-on-top", "save-to", "spelling", "grammar", "sort", "text-size"]
private let writeCommands: Set<String> = ["new", "write", "append", "rename", "pin", "unpin", "delete", "move", "undo", "redo",
                                          "save", "open", "show", "hide", "toggle", "login", "update", "stop"]

// MARK: the commands, the same in the app and in the CLI

/// A command's outcome: what goes to standard output, or the message for standard error.
enum Outcome {
    case ok(Data)
    case error(String)
    static let none = Outcome.ok(Data())
    static func line(_ s: String) -> Outcome { .ok(Data((s + "\n").utf8)) }
}

@MainActor enum Commands {
    static func json(_ o: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    private static let iso = ISO8601DateFormatter()
    private static let local: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// A number is a place in the list; then an id; otherwise the exact name, then the name in any case.
    static func find(_ lib: Library, _ sel: String) -> Note? {
        find(lib.notes.map { (title: $0.title, id: $0.id) }, sel).map { lib.notes[$0] }
    }

    /// The same over the list as `list --json` gives it (save, in the CLI's own process): the index in `notes`.
    nonisolated static func find(_ notes: [(title: String, id: UUID)], _ sel: String) -> Int? {
        if !sel.isEmpty, sel.allSatisfy(\.isASCII), sel.allSatisfy(\.isNumber), let i = Int(sel), i >= 1, i <= notes.count {
            return i - 1
        }
        if let id = UUID(uuidString: sel), let i = notes.firstIndex(where: { $0.id == id }) { return i }
        return notes.firstIndex { $0.title == sel } ?? notes.firstIndex { $0.title.caseInsensitiveCompare(sel) == .orderedSame }
    }

    /// Before a change to one note: a name that two notes carry names neither. nil when `sel` names one or none.
    static func ambiguous(_ lib: Library, _ sel: String) -> String? {
        guard let n = find(lib, sel), n.id != UUID(uuidString: sel) else { return nil }
        let place = Int(sel).map { $0 >= 1 && $0 <= lib.notes.count && lib.notes[$0 - 1] === n } ?? false
        guard !place else { return nil }
        let same = lib.notes.enumerated().filter { n.title == sel ? $0.element.title == sel : $0.element.title.caseInsensitiveCompare(sel) == .orderedSame }
        guard same.count > 1 else { return nil }
        return "\(same.count) notes are named \(oneLine(sel)): \(same.map { String($0.offset + 1) }.joined(separator: ", ")). Use the number or the id."
    }

    static func notes(_ lib: Library, _ sels: [String]) -> Result<[Note], CLIError> {
        var out: [Note] = []
        for s in sels {
            guard let n = find(lib, s) else { return .failure(CLIError("No note \(s).")) }
            if !out.contains(where: { $0 === n }) { out.append(n) }
        }
        return .success(out)
    }

    static func list(_ lib: Library, json asJSON: Bool) -> Outcome {
        let items = lib.notes.enumerated().map { i, n in
            ["number": i + 1, "name": n.title, "characters": n.storage.length, "id": n.id.uuidString, "pinned": n.pinned,
             "created": iso.string(from: n.created), "modified": iso.string(from: n.modified)] as [String: Any]
        }
        if asJSON { return .ok(json(items) + Data("\n".utf8)) }
        var s = ""
        for (i, n) in lib.notes.enumerated() {
            s += "\(i + 1)\t\(oneLine(n.title))\t\(n.storage.length)\t\(local.string(from: n.modified))\(n.pinned ? "\tpinned" : "")\n"
        }
        return .ok(Data(s.utf8))
    }

    /// A name for a line of a terminal: a tab would shift the columns, and an escape sequence in a pasted name would be
    /// obeyed (control characters, the line and paragraph separators and the bidi overrides each as a space).
    nonisolated static func oneLine(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { u in
            switch u.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: " "
            case .format where (0x202A...0x202E).contains(u.value) || (0x2066...0x2069).contains(u.value): " "
            default: u
            }
        }))
    }

    static func cat(_ lib: Library, _ sels: [String]) -> Outcome {
        let picked: [Note]
        if sels == ["--all"] { picked = lib.notes } else {
            switch notes(lib, sels) {
            case .failure(let e): return .error(e.message)
            case .success(let n): picked = n
            }
        }
        if sels != ["--all"] && picked.count == 1 { return .ok(Store.utf8(picked[0].textSnapshot)) }
        // As head(1) does for several files: a header line, the text, a blank line between.
        var out = Data()
        for (i, n) in picked.enumerated() {
            out += Data(((i > 0 ? "\n" : "") + "==> \(oneLine(n.title)) <==\n").utf8)
            let text = Store.utf8(n.textSnapshot)
            out += text
            if let last = text.last, last != 0x0A { out += Data("\n".utf8) }
        }
        return .ok(out)
    }

    static func search(_ lib: Library, _ query: String, json asJSON: Bool) -> Outcome {
        let wanted = Search(query)
        guard !wanted.isEmpty else { return .error("Nothing to search for.") }
        let notes = lib.notes.map { ($0.id, $0.title, $0.textSnapshot) }
        let found = wanted.find(in: notes)
        var items: [[String: Any]] = []
        var plain = ""
        for (i, (id, title, text)) in notes.enumerated() where found.contains(id) {
            let inName = wanted.place(title: title, text: title as NSString) != nil
            // Each line that holds the words just as typed, or any of them where they never stand so, numbered from 1 as
            // grep -n does; at most 20, each shown as up to 300 characters around its first match. One pass over the text: a
            // note of ten million characters may be one line, so a line is never measured whole per match (that held the
            // app for minutes, 2026-12-09).
            var lines: [[String: Any]] = [], count = 0
            var lineNo = 1, lineStart = 0, scanned = 0, listed = 0
            let breaks = CharacterSet.newlines
            for r in wanted.places(title: title, text: text) {
                count += 1
                while scanned < r.location {
                    let b = text.rangeOfCharacter(from: breaks, options: [], range: NSRange(location: scanned, length: r.location - scanned))
                    guard b.location != NSNotFound else { scanned = r.location; break }
                    var next = NSMaxRange(b)
                    // CR LF is one break, as NSString's lines count it.
                    if text.character(at: b.location) == 13, next < text.length, text.character(at: next) == 10 { next += 1 }
                    lineNo += 1; lineStart = next; scanned = next
                }
                if lines.count < 20, listed != lineNo {
                    listed = lineNo
                    let end = text.rangeOfCharacter(from: breaks, options: [], range: NSRange(location: r.location, length: text.length - r.location))
                    let lineEnd = end.location == NSNotFound ? text.length : end.location
                    let start = max(lineStart, r.location - 150), stop = min(lineEnd, start + 300)
                    let piece = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: stop - start))
                    let shown = (start > lineStart ? "…" : "") + text.substring(with: piece) + (stop < lineEnd ? "…" : "")
                    lines.append(["line": lineNo, "text": shown])
                }
            }
            items.append(["number": i + 1, "name": title, "id": id.uuidString, "inName": inName, "matches": count, "lines": lines])
            plain += "\(i + 1)\t\(oneLine(title))\t\(count)\n"
        }
        return .ok(asJSON ? json(items) + Data("\n".utf8) : Data(plain.utf8))
    }

    /// A new note with the text, last in the manual order. Returns its name. Not opened: the person's window stays on
    /// what it shows.
    static func new(_ lib: Library, text: String, name: String?) -> String {
        let n = lib.newNote()
        if let name, !name.isEmpty { lib.rename(n, to: name) }
        if !text.isEmpty { n.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text) }
        return n.title
    }

    /// Every setting the app has, as status prints it; `app` is nil when Merum does not run (then from its defaults).
    static func status(_ lib: Library, app: App?) -> [String: Any] {
        var s: [String: Any] = [
            "version": appBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            "running": app != nil,
            "notesFolder": (lib.store?.dir ?? Store.defaultDirectory).path,
            "notes": lib.notes.count,
            "sort": sortName(lib),
            "textSize": lib.textSize,
            "shortcut": Setting.shortcut(app).title,
            "keepOnTop": Setting.bool("keepOnTop", true),
            "saveTo": Setting.string("saveFolder") ?? "ask",
            "spelling": Setting.bool("spellCheck", true),
            "grammar": Setting.bool("grammarCheck", false),
            "sidebar": app.map { $0.main.sidebarShown } ?? Setting.sidebarShown,
            "login": loginItem.status == .enabled,
        ]
        if let app {
            s["shown"] = app.shown
            s["open"] = app.main.current?.title ?? ""
            s["iCloud"] = app.sync != nil
            s["synced"] = app.sync?.caughtUp ?? false
        }
        return s
    }

    static func sortName(_ lib: Library) -> String {
        switch lib.sort {
        case .manual: "manual"
        case .title: "title " + (lib.ascending ? "ascending" : "descending")
        default: lib.sort.rawValue + " " + (lib.ascending ? "oldest" : "newest")
        }
    }

    static func onOff(_ b: Bool) -> String { b ? "on" : "off" }
}

struct CLIError: Error { let message: String; init(_ m: String) { message = m } }

/// The app's settings read from outside the app (its defaults domain; the CLI may run through a symlink, so the domain
/// is named, not taken from the main bundle).
@MainActor enum Setting {
    static func value(_ key: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, bundleID as CFString) }
    static func bool(_ key: String, _ standard: Bool) -> Bool { value(key) as? Bool ?? standard }
    static func string(_ key: String) -> String? { value(key) as? String }
    static func shortcut(_ app: App?) -> Shortcut {
        if let app { return app.hotKey.shortcut }
        guard let k = value("hotKeyCode") as? Int else { return .standard }
        return Shortcut(key: k, mods: value("hotKeyMods") as? Int ?? 0)
    }
    /// NSSplitView's autosave: the sidebar's frame carries «YES» as its collapsed flag (the 5th field).
    static var sidebarShown: Bool {
        guard let frames = value("NSSplitView Subview Frames Merum Sidebar") as? [String], let first = frames.first else { return true }
        let parts = first.components(separatedBy: ", ")
        return parts.count < 5 || parts[4] != "YES"
    }
}

/// «opt+cmd+m», «⌥⌘M», «ctrl+shift+f5», «cmd+opt+space» → a Shortcut; nil when it reads as no key.
func parseShortcut(_ s: String) -> Shortcut? {
    var mods = 0
    var rest = s.trimmingCharacters(in: .whitespaces)
    // The symbols first, as the window writes them.
    for (sym, m) in [("⌃", controlKey), ("⌥", optionKey), ("⇧", shiftKey), ("⌘", cmdKey)] where rest.contains(sym) {
        mods |= m; rest = rest.replacingOccurrences(of: sym, with: "")
    }
    var parts = rest.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    // «cmd++» names the plus key: an empty last part after a «+».
    if parts.count >= 2 && parts[parts.count - 1].isEmpty && parts[parts.count - 2].isEmpty { parts.removeLast(2); parts.append("+") }
    guard let keyWord = parts.popLast(), !keyWord.isEmpty else { return nil }
    let modWords: [String: Int] = ["cmd": cmdKey, "command": cmdKey, "opt": optionKey, "option": optionKey, "alt": optionKey,
                                   "ctrl": controlKey, "control": controlKey, "shift": shiftKey]
    for p in parts {
        guard let m = modWords[p] else { return nil }
        mods |= m
    }
    let named: [String: Int] = [
        "space": kVK_Space, "return": kVK_Return, "enter": kVK_ANSI_KeypadEnter, "tab": kVK_Tab, "esc": kVK_Escape,
        "escape": kVK_Escape, "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow, "home": kVK_Home,
        "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "←": kVK_LeftArrow, "→": kVK_RightArrow, "↑": kVK_UpArrow, "↓": kVK_DownArrow, "⌫": kVK_Delete, "⌦": kVK_ForwardDelete,
        "↩": kVK_Return, "⇥": kVK_Tab, "⎋": kVK_Escape]
    if let k = named[keyWord] { return Shortcut(key: k, mods: mods) }
    if keyWord.hasPrefix("f"), let n = Int(keyWord.dropFirst()), (1...20).contains(n) {
        let f = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
                 kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        return Shortcut(key: f[n - 1], mods: mods)
    }
    // A character: the physical key that types it in the ASCII layout, as the window names keys (keyName).
    guard keyWord.count == 1 else { return nil }
    for k in 0..<128 where keyName(k).lowercased() == keyWord { return Shortcut(key: k, mods: mods) }
    return nil
}

/// In the app: answers merum-cli on a local Mach port.
@MainActor final class CommandServer {
    private var port: CFMessagePort?
    private var source: CFRunLoopSource?
    private static weak var app: App?

    init(app: App) {
        Self.app = app
        var context = CFMessagePortContext()
        port = CFMessagePortCreateLocal(nil, portName, { _, _, data, _ in
            let input = data.map { $0 as Data } ?? Data()
            let out: Data = MainActor.assumeIsolated { CommandServer.handle(input) }
            return Unmanaged.passRetained(out as CFData)
        }, &context, nil)
        if let port {
            source = CFMessagePortCreateRunLoopSource(nil, port, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    /// The request: the arguments as a JSON array, a 0 byte, standard input. The reply: 0 and the output, or 1 and the
    /// error message.
    private static func handle(_ input: Data) -> Data {
        let split = input.firstIndex(of: 0) ?? input.endIndex
        guard let app, let args = (try? JSONSerialization.jsonObject(with: input[..<split])) as? [String], !args.isEmpty else {
            return Data([1]) + Data("Unknown command.".utf8)
        }
        let text = split < input.endIndex ? input[input.index(after: split)...] : Data()
        switch run(app, args[0], Array(args.dropFirst()), Data(text)) {
        case .ok(let d): return Data([0]) + d
        case .error(let s): return Data([1]) + Data(s.utf8)
        }
    }

    private static func run(_ app: App, _ cmd: String, _ a: [String], _ input: Data) -> Outcome {
        let lib = app.library
        guard let win = app.main as MainWindow? else { return .error("Merum is still starting.") }
        func note(_ s: String) -> Note? { Commands.find(lib, s) }
        func text() -> String { String(decoding: input, as: UTF8.self) }
        func flag(_ v: String) -> Bool? { v == "on" ? true : v == "off" ? false : nil }
        let usageError = Outcome.error(usage)
        // The CLI checks before it sends; checked again here, since any local process can write to the port.
        guard argumentsValid(cmd, a) else { return usageError }
        // Nothing is changed, least of all deleted, on a guess.
        if ["write", "append", "rename", "pin", "unpin", "delete", "move"].contains(cmd) {
            for s in ["rename", "move"].contains(cmd) ? Array(a.prefix(1)) : a { if let why = Commands.ambiguous(lib, s) { return .error(why) } }
        }

        switch cmd {
        case "list": return Commands.list(lib, json: a == ["--json"])
        case "cat": return Commands.cat(lib, a)
        case "search": return Commands.search(lib, a[0], json: a.count > 1)
        case "status": return .ok(Commands.json(Commands.status(lib, app: app)))
        case "new":
            let title = Commands.new(lib, text: text(), name: a.first)
            lib.flush()
            return .line(Commands.oneLine(title))
        case "write", "append":
            guard let n = note(a[0]) else { return .error("No note \(a[0]).") }
            let new = text()
            let range: NSRange, string: String
            if cmd == "append" {
                guard !new.isEmpty else { return .none }
                range = NSRange(location: n.storage.length, length: 0); string = new
            } else {
                // A command that failed upstream, an unset variable: not a wish to empty the note.
                guard !Paste.blank(new) else { return .error("Nothing to write: standard input is empty. (delete removes a note.)") }
                // The smallest replacement, as a change from another device is applied: the caret and scroll of the note
                // on screen stay, and the undo step holds only what changed.
                guard let r = Diff.minimalReplacement(from: n.storage.mutableString, to: new as NSString) else { return .none }
                range = r.range; string = r.string
            }
            lib.history.willReplace(in: n, range: range, with: string, as: cmd == "append" ? .paste : .named("Replace"))
            n.storage.replaceCharacters(in: range, with: string)
            lib.flush()
            return .none
        case "rename":
            guard let n = note(a[0]) else { return .error("No note \(a[0]).") }
            lib.rename(n, to: a[1])
            lib.flush()
            return .none
        case "pin", "unpin", "delete":
            switch Commands.notes(lib, a) {
            case .failure(let e): return .error(e.message)
            case .success(let list): if cmd == "delete" { lib.delete(list) } else { lib.pin(list, cmd == "pin") }
            }
            lib.flush()
            return .none
        case "move":
            guard let n = note(a[0]) else { return .error("No note \(a[0]).") }
            guard lib.sort == .manual else { return .error("Notes are sorted by \(Commands.sortName(lib)); a note is moved in the manual order (\(cliName) sort manual).") }
            guard let place = Int(a[1]), place >= 1 else { return usageError }
            guard let from = lib.notes.firstIndex(where: { $0 === n }) else { return .error("No note \(a[0]).") }
            let to = min(place, lib.notes.count) - 1
            // Library.move takes a table's drop row: the note goes before the note now at that row.
            lib.move([n], toIndex: to > from ? to + 1 : to)
            lib.flush()
            // Pinned notes stand first and the rest after them: a note stops at its group's edge, and says so.
            guard let now = lib.notes.firstIndex(where: { $0 === n }), now == to else {
                return .error("\(n.pinned ? "Pinned notes stand first" : "Notes that are not pinned stand after the pinned ones"): the note is number \((lib.notes.firstIndex { $0 === n } ?? 0) + 1).")
            }
            return .none
        case "undo", "redo":
            let m = lib.history.undoManager
            guard cmd == "undo" ? m.canUndo : m.canRedo else { return .error("Nothing to \(cmd).") }
            let name = cmd == "undo" ? m.undoMenuItemTitle : m.redoMenuItemTitle
            if cmd == "undo" { m.undo() } else { m.redo() }
            lib.flush()
            return .line(name)
        // No «save» here: the CLI writes that file itself (saveFile). The port answers any process of this user, and a
        // save made by the app would put a file wherever it is told with the app's own folder permissions (F1).
        case "open":
            guard let n = note(a[0]) else { return .error("No note \(a[0]).") }
            app.show()
            win.open(n, focus: true)
            return .none
        case "show": app.show(); return .none
        case "hide": app.hide(); return .none
        case "toggle": app.toggle(); return .none
        case "sidebar":
            if let v = a.first.flatMap(flag) { win.sidebarShown = v; return .none }
            return .line(Commands.onOff(win.sidebarShown))
        case "shortcut":
            guard let k = a.first else { return .line(app.hotKey.shortcut.title) }
            guard let s = parseShortcut(k) else { return .error("Not a shortcut: \(k). Examples: opt+cmd+m, ctrl+opt+n, ⌃⌥⌘N, cmd+shift+f5.") }
            if let why = refusal(s) { return .error("\(s.title): \(why).") }
            if !app.hotKey.register(s) {
                app.hotKey.register(.saved)
                return .error("\(s.title): This shortcut can’t be used.")
            }
            s.save()
            app.settings?.refresh()
            return .none
        case "keep-on-top":
            if let v = a.first.flatMap(flag) {
                if v != MainWindow.keepOnTop { win.toggleKeepOnTop(nil) }
                return .none
            }
            return .line(Commands.onOff(MainWindow.keepOnTop))
        case "save-to":
            guard let v = a.first else { return .line(Saver.folder?.path ?? "ask") }
            if v == "ask" { Saver.folder = nil } else {
                let url = URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
                var dir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), dir.boolValue else { return .error("No folder \(v).") }
                Saver.folder = url
            }
            app.settings?.refresh()
            return .none
        case "spelling", "grammar":
            let key = cmd == "spelling" ? "spellCheck" : "grammarCheck"
            if let v = a.first.flatMap(flag) {
                win.editor.setChecking(spelling: cmd == "spelling" ? v : nil, grammar: cmd == "grammar" ? v : nil)
                return .none
            }
            return .line(Commands.onOff(Setting.bool(key, cmd == "spelling")))
        case "sort":
            if a.isEmpty { return .line(Commands.sortName(lib)) }
            var sort: Library.Sort?, ascending: Bool?
            for w in a {
                if let s = Library.Sort(rawValue: w) { sort = s } else if let d = ["newest": false, "oldest": true, "descending": false, "ascending": true][w] {
                    ascending = d
                } else { return .error("Not a sort: \(w). Sorts: manual, edited, created, title; orders: newest, oldest, ascending, descending.") }
            }
            if let sort { lib.sort = sort }
            if let ascending { lib.ascending = ascending }
            lib.flush()
            return .none
        case "text-size":
            guard let v = a.first else { return .line("\(lib.textSize)") }
            guard let p = Int(v.trimmingCharacters(in: CharacterSet(charactersIn: "%"))), Library.textSizes.contains(p) else {
                return .error("Text size is one of \(Library.textSizes.map(String.init).joined(separator: " ")).")
            }
            lib.textSize = p
            lib.flush()
            return .none
        case "login":
            do {
                if a[0] == "on" {
                    if loginItem.status == .requiresApproval {
                        SMAppService.openSystemSettingsLoginItems()
                        return .error("Open at Login waits for approval in System Settings > General > Login Items.")
                    }
                    try loginItem.register()
                } else {
                    try loginItem.unregister()
                }
            } catch {
                return .error("Open at Login could not be changed. \(error.localizedDescription)")
            }
            app.settings?.refresh()
            return .none
        case "update":
            Updates.shared.check()
            return .none
        case "stop":
            lib.flush()
            // After the reply has gone: quitting inside the port's callback would leave the CLI without an answer.
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return .none
        default:
            return usageError
        }
    }

    /// From the CLI: the running app's answer, or nil when no app answers.
    nonisolated static func send(_ args: [String], _ text: Data = Data()) -> Data? {
        guard let remote = CFMessagePortCreateRemote(nil, portName) else { return nil }
        let head = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("[]".utf8)
        var reply: Unmanaged<CFData>?
        // A new note of 10 M characters takes the app a moment; ten minutes is the outer limit of a hung app.
        let r = CFMessagePortSendRequest(remote, 1, (head + Data([0]) + text) as CFData, 10, 600, CFRunLoopMode.defaultMode.rawValue, &reply)
        guard r == kCFMessagePortSuccess, let d = reply?.takeRetainedValue() as Data? else { return nil }
        return d
    }

    nonisolated static var answering: Bool { CFMessagePortCreateRemote(nil, portName) != nil }
}

/// Handles a CLI invocation and exits; returns false when the arguments are the app's own (launch the GUI).
@MainActor func runCLI(_ raw: [String]) -> Bool {
    let exe = appBundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? "Merum"
    let named = URL(fileURLWithPath: raw[0]).lastPathComponent != exe
    // macOS and Xcode may pass their own single-dash arguments (-psn_…, -NSDocumentRevisionsDebugMode YES): not ours.
    var rest = Array(raw.dropFirst()).filter { !$0.hasPrefix("-psn_") }
    #if TRIALS
    // A test build's CLI can be pointed at a scratch folder: read there, and the app it starts keeps its notes there.
    var data: String?
    if let c = rest.first, !guiFlags.contains(c), let i = rest.firstIndex(of: "--data"), i + 1 < rest.count {
        data = rest[i + 1]; rest.removeSubrange(i...(i + 1))
    }
    #else
    let data: String? = nil
    #endif
    guard let cmd = rest.first else {
        if named { print(usage); exit(0) }
        return false
    }
    // A single-dash word: the system's to the app (above); as merum-cli only -h and -V are known, anything else is
    // refused like an unknown --flag (it printed the usage and exited 0).
    if cmd.hasPrefix("-") && !cmd.hasPrefix("--") && !(named && ["-h", "-V"].contains(cmd)) {
        if named { fail(usage) }
        return false
    }
    switch cmd {
    case "--help", "-h", "help": print(usage); exit(0)
    case "--version", "-V":
        let v = appBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let n = appBundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Merum"
        print("\(n) \(v)"); exit(0)
    case _ where readCommands.contains(cmd) || settingCommands.contains(cmd) || writeCommands.contains(cmd) || cmd == "start": break
    default:
        if named || !guiFlags.contains(cmd) { fail(usage) }
        // The app's own flags: anything after them must be known too.
        for a in rest where a.hasPrefix("--") && !guiFlags.contains(a) { fail(usage) }
        return false
    }
    if answersForItself() { fail("\(cliName) runs from a terminal or script, not launched as an app or launchd job.") }
    let tail = Array(rest.dropFirst())
    if !argumentsValid(cmd, tail) { fail(usage) }

    func reply(_ r: Data) -> Data {
        let payload = Data(r.dropFirst())
        if r.first != 0 { fail(String(decoding: payload, as: UTF8.self)) }
        return payload
    }
    // Not running: the store as the app would read it (no sync, nothing written).
    func offline() -> Library {
        let dir = data.map { URL(fileURLWithPath: $0) } ?? Store.defaultDirectory
        if !FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.json").path) { return Library(store: nil) }
        return Library(store: Store(dir: dir))
    }
    func finish(_ o: Outcome) -> Never {
        switch o {
        case .ok(let d): emit(d)
        case .error(let s): fail(s)
        }
    }
    // save: written by this process (saveFile), never by the app.
    if cmd == "save" { saveFile(tail, offline) }
    // A folder for Save To is resolved here, against this process's current folder (the app's is /), and checked
    // before the app is started for it; the app checks it again.
    if cmd == "save-to", let v = tail.first, v != "ask" {
        let url = URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), dir.boolValue else { fail("No folder \(v).") }
        rest = [cmd, url.path]
    }
    let changes = writeCommands.contains(cmd) || (settingCommands.contains(cmd) && !tail.isEmpty)

    // Reads: from the app when it runs, else from the store.
    if !changes && cmd != "start" {
        if let r = CommandServer.send(rest) {
            let d = reply(r)
            if cmd != "status" { emit(d) }
            printStatus((try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:], json: tail == ["--json"])
        }
        let lib = offline()
        switch cmd {
        case "list": finish(Commands.list(lib, json: tail == ["--json"]))
        case "cat": finish(Commands.cat(lib, tail))
        case "search": finish(Commands.search(lib, tail[0], json: tail.count > 1))
        case "status": printStatus(Commands.status(lib, app: nil), json: tail == ["--json"])
        case "sort": finish(.line(Commands.sortName(lib)))
        case "text-size": finish(.line("\(lib.textSize)"))
        case "shortcut": finish(.line(Setting.shortcut(nil).title))
        case "keep-on-top": finish(.line(Commands.onOff(Setting.bool("keepOnTop", true))))
        case "save-to": finish(.line(Setting.string("saveFolder") ?? "ask"))
        case "spelling": finish(.line(Commands.onOff(Setting.bool("spellCheck", true))))
        case "grammar": finish(.line(Commands.onOff(Setting.bool("grammarCheck", false))))
        case "sidebar": finish(.line(Commands.onOff(Setting.sidebarShown)))
        default: fail(usage)
        }
    }

    // Quitting or hiding an app that does not run: nothing to do.
    if (cmd == "stop" || cmd == "hide") && !CommandServer.answering { exit(0) }
    if cmd == "start" || !CommandServer.answering { startApp(data: data) }
    if cmd == "start" { exit(0) }

    var input = Data()
    if ["new", "write", "append"].contains(cmd) {
        input = FileHandle.standardInput.readDataToEndOfFile()
        guard String(data: input, encoding: .utf8) != nil else { fail("The text is not UTF-8.") }
    }
    guard let r = CommandServer.send(rest, input) else { fail("Merum did not answer.") }
    let out = reply(r)
    if cmd == "stop" {
        // Until the app has gone, so a start right after finds none.
        let until = Date().addingTimeInterval(10)
        while CommandServer.answering && Date() < until { usleep(50_000) }
        // A panel or a question is open: the app stays until it is answered.
        if CommandServer.answering { fail("Merum did not quit.") }
    }
    emit(out)
}

/// merum-cli save NOTE [FOLDER]: the note's text as cat reads it (from the running app, unsaved typing included, else
/// from the store), written by this process into FOLDER or Save To as «name.txt», never over a file (Saver.create).
/// Why here and not in the app: the app's port answers any process of this user, and a save made by the app would put
/// a file wherever it is told with the app's own folder permissions (security pass 2026-12-14, F1). Written from here,
/// the file goes where this process itself may write, as with cp.
@MainActor private func saveFile(_ a: [String], _ offline: () -> Library) -> Never {
    let dir: URL
    if a.count > 1 {
        dir = URL(fileURLWithPath: (a[1] as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    } else {
        guard let f = Setting.string("saveFolder") else { fail("Save To is Ask Each Time: name a folder (\(cliName) save NOTE FOLDER).") }
        dir = URL(fileURLWithPath: f, isDirectory: true)
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { fail("No folder \(dir.path).") }
    func reply(_ r: Data) -> Data {
        if r.first != 0 { fail(String(decoding: r.dropFirst(), as: UTF8.self)) }
        return Data(r.dropFirst())
    }
    let title: String, text: Data
    if let r = CommandServer.send(["list", "--json"]) {
        // The running app: the note found as the app finds it, its text by id (as cat gives it).
        let items = (try? JSONSerialization.jsonObject(with: reply(r))) as? [[String: Any]] ?? []
        let notes = items.compactMap { i in (i["name"] as? String).flatMap { n in (i["id"] as? String).flatMap(UUID.init).map { (title: n, id: $0) } } }
        guard let i = Commands.find(notes, a[0]) else { fail("No note \(a[0]).") }
        guard let t = CommandServer.send(["cat", notes[i].id.uuidString]) else { fail("Merum did not answer.") }
        title = notes[i].title; text = reply(t)
    } else {
        let lib = offline()
        guard let n = Commands.find(lib, a[0]) else { fail("No note \(a[0]).") }
        title = n.title; text = Store.utf8(n.textSnapshot)
    }
    do { emit(Data((try Saver.create(text, named: title, in: dir).path + "\n").utf8)) }
    catch { fail("The note could not be saved. \(error.localizedDescription)") }
}

/// Each command's arguments, checked before anything starts, so a wrong call never launches the app.
private func argumentsValid(_ cmd: String, _ a: [String]) -> Bool {
    let onOff: Set<String> = ["on", "off"]
    let ok: Bool
    switch cmd {
    case "list", "status": ok = a.isEmpty || a == ["--json"]
    case "cat": ok = !a.isEmpty && (a == ["--all"] || !a.contains("--all"))
    case "search": ok = a.count == 1 || (a.count == 2 && a[1] == "--json")
    case "new": ok = a.count <= 1
    case "write", "append", "open": ok = a.count == 1
    case "rename": ok = a.count == 2
    case "pin", "unpin", "delete": ok = !a.isEmpty
    case "move": ok = a.count == 2 && Int(a[1]).map { $0 >= 1 } == true
    case "save": ok = a.count == 1 || a.count == 2
    case "sidebar", "keep-on-top", "spelling", "grammar": ok = a.isEmpty || (a.count == 1 && onOff.contains(a[0]))
    case "shortcut", "save-to", "text-size": ok = a.count <= 1
    case "sort": ok = a.count <= 2
    case "login": ok = a.count == 1 && onOff.contains(a[0])
    default: ok = a.isEmpty   // undo, redo, show, hide, toggle, update, start, stop
    }
    // A flag is taken only by the commands that take it, in its place (list --json, status --json, search TEXT --json,
    // cat --all); any other word starting with -- is refused (rename 1 --json renamed the note to «--json», delete
    // --all started the app before failing). A note named «--x» is still reached by its number.
    var words = a
    switch cmd {
    case "list", "status", "cat": if words.count == 1 && words[0] == (cmd == "cat" ? "--all" : "--json") { words = [] }
    case "search": if words.count == 2 { words.removeLast() }
    default: break
    }
    return ok && !words.contains(where: { $0.hasPrefix("--") })
}

/// Starts the app in the background (as Open at Login does) and waits until it answers.
@MainActor private func startApp(data: String?) {
    if CommandServer.answering { return }
    // One caller at a time: a second `open` that finds the app still starting is a click on its icon to it, and the
    // window came up over whatever the person was typing in.
    let lock = open(appBundle.bundlePath + "/Contents/Info.plist", O_RDONLY | O_CLOEXEC)   // only locked: nothing is left behind
    if lock >= 0 { flock(lock, LOCK_EX) }
    defer { if lock >= 0 { close(lock) } }
    func wait() {
        // The first launch after an install can take Gatekeeper's and iCloud's time; 30 s is the outer limit.
        let until = Date().addingTimeInterval(30)
        while !CommandServer.answering {
            if Date() > until { fail("Merum did not start.") }
            usleep(50_000)
        }
    }
    if CommandServer.answering { return }
    // On its way up already (Open at Login): its port comes with the end of its launch.
    if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { $0 != .current && !$0.isFinishedLaunching && !$0.isTerminated }) { wait(); return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    var args = ["-g", appBundle.bundlePath, "--args", "--background"]
    if let data { args += ["--data", data] }
    p.arguments = args
    do { try p.run() } catch { fail("Merum could not be started: \(error.localizedDescription)") }
    p.waitUntilExit()
    wait()
}

@MainActor private func printStatus(_ s: [String: Any], json: Bool) -> Never {
    if json { emit(Commands.json(s) + Data("\n".utf8)) }
    var out = ""
    for k in ["version", "running", "shown", "open", "notesFolder", "notes", "sort", "textSize", "shortcut", "keepOnTop",
              "saveTo", "spelling", "grammar", "sidebar", "login", "iCloud", "synced"] {
        guard let v = s[k] else { continue }
        let shown: String
        // A true or false (CFBoolean), not a number that happens to be 0 or 1.
        if CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID(), let b = v as? Bool {
            shown = ["running", "shown", "iCloud", "synced"].contains(k) ? (b ? "yes" : "no") : (b ? "on" : "off")
        } else { shown = Commands.oneLine("\(v)") }
        out += "\(k): \(shown)\n"
    }
    emit(Data(out.utf8))
}
