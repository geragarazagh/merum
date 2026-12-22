// Tests of the shared core, run on the Mac with no window and no iCloud: `./test` (all), `./test bench` (the
// timings and memory on bench/war-and-peace.txt and bench/ten-million.txt).
// Each group prints one line; a failure prints its line number and what differed, and the run exits 1.
import AppKit
import PDFKit
import CloudKit
import Darwin
import Network
import Compression

// MARK: harness

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ ok: Bool, _ what: @autoclosure () -> String = "", line: Int = #line) {
    checks += 1
    if !ok { failures += 1; print("  FAIL line \(line): \(what())") }
}

func eq<T: Equatable>(_ a: T, _ b: T, _ what: String = "", line: Int = #line) {
    check(a == b, "\(what) got «\(a)» want «\(b)»", line: line)
}

func group(_ name: String, _ body: () throws -> Void) rethrows {
    let before = failures
    try body()
    print(failures == before ? "ok   \(name)" : "FAIL \(name)")
}

@MainActor func agroup(_ name: String, _ body: () async throws -> Void) async rethrows {
    let before = failures
    try await body()
    print(failures == before ? "ok   \(name)" : "FAIL \(name)")
}

/// One run-loop pass: the UndoManager closes the group it opened for this «event», as after a key press. (Inside the
/// async sync tests a nested pass does not reach UndoManager's observer, so their groups stay open: those tests check
/// texts, not undo groups; the history's own tests run outside async code.)
func endEvent() { RunLoop.main.run(mode: .default, before: Date()) }

func ms(_ start: Date) -> String { String(format: "%.1f ms", Date().timeIntervalSince(start) * 1000) }

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return r == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

let benchDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("bench")

func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("merum-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

extension Note { var text: String { storage.string } }

/// What a text view does for one edit: report it, then make it.
@MainActor func edit(_ lib: Library, _ n: Note, _ range: NSRange, _ s: String, _ kind: History.Kind = .typing) {
    lib.history.willReplace(in: n, range: range, with: s, as: kind)
    n.storage.replaceCharacters(in: range, with: s)
}

/// Types a string one character at a time at the end, each key its own event.
@MainActor func typeAtEnd(_ lib: Library, _ n: Note, _ s: String) {
    for c in s { edit(lib, n, NSRange(location: n.length, length: 0), String(c)); endEvent() }
}

@MainActor func backspace(_ lib: Library, _ n: Note, at caret: Int) {
    let r = (n.storage.string as NSString).rangeOfComposedCharacterSequence(at: caret - 1)
    edit(lib, n, r, ""); endEvent()
}

// MARK: Ordinal

func testOrdinal() {
    group("Ordinal.words 1...200, big numbers") {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US")
        f.numberStyle = .spellOut
        // The cardinal words against Foundation's own spell-out (which writes «one hundred twenty-one»).
        for n in Array(1...2000) + [10_000, 99_999, 100_001, 1_000_000, 1_234_567, 999_999_999, 1_000_000_001] {
            eq(Ordinal.cardinal(n).lowercased(), f.string(from: NSNumber(value: n))!, "cardinal \(n)")
        }
        let known: [Int: String] = [1: "First", 2: "Second", 3: "Third", 4: "Fourth", 5: "Fifth", 8: "Eighth", 9: "Ninth",
            10: "Tenth", 11: "Eleventh", 12: "Twelfth", 13: "Thirteenth", 19: "Nineteenth", 20: "Twentieth",
            21: "Twenty-First", 22: "Twenty-Second", 23: "Twenty-Third", 30: "Thirtieth", 40: "Fortieth", 42: "Forty-Second",
            55: "Fifty-Fifth", 80: "Eightieth", 88: "Eighty-Eighth", 90: "Ninetieth", 98: "Ninety-Eighth", 99: "Ninety-Ninth",
            100: "One Hundredth", 101: "One Hundred First", 102: "One Hundred Second", 110: "One Hundred Tenth",
            111: "One Hundred Eleventh", 112: "One Hundred Twelfth", 120: "One Hundred Twentieth",
            121: "One Hundred Twenty-First", 199: "One Hundred Ninety-Ninth", 200: "Two Hundredth",
            1000: "One Thousandth", 1001: "One Thousand First", 2021: "Two Thousand Twenty-First",
            1_000_000: "One Millionth", 1_000_000_000: "One Billionth",
            1_234_567: "One Million Two Hundred Thirty-Four Thousand Five Hundred Sixty-Seventh",
            Int.max: "Nine Quintillion Two Hundred Twenty-Three Quadrillion Three Hundred Seventy-Two Trillion Thirty-Six Billion Eight Hundred Fifty-Four Million Seven Hundred Seventy-Five Thousand Eight Hundred Seventh"]
        for (n, w) in known { eq(Ordinal.words(n), w, "words \(n)") }
        var seen = Set<String>()
        for n in 1...200 {
            let w = Ordinal.words(n)
            check(seen.insert(w).inserted, "duplicate \(w)")
            check(!w.contains(" And ") && !w.contains("  "), w)
            // Every part capitalised, a hyphen only between tens and ones.
            for part in w.split(whereSeparator: { $0 == " " || $0 == "-" }) { check(part.first!.isUppercase, w) }
            if w.contains("-") { check(n % 100 > 20 && n % 10 != 0, "hyphen in \(w)") } else { check(n % 100 <= 20 || n % 10 == 0, "no hyphen in \(w)") }
        }
        eq(Ordinal.noteName(98), "Ninety-Eighth Note")
    }
}

// MARK: Library

@MainActor func testLibrary() {
    group("Library: names, sort, move, leave, ensureNote, rename") {
        let lib = Library()
        eq(lib.notes.count, 0)
        let a = lib.ensureNote()
        eq(a.title, "First Note"); eq(lib.lastOpen, a.id)
        let b = lib.newNote(), c = lib.newNote()
        eq([b.title, c.title], ["Second Note", "Third Note"])
        eq(lib.notes.map(\.title), ["First Note", "Second Note", "Third Note"], "manual order, new last")
        lib.delete([b])
        eq(lib.newNote().title, "Second Note", "the lowest free name")
        lib.rename(a, to: "  Fourth Note \n")
        eq(a.title, "Fourth Note"); check(a.renamed)
        eq(lib.newNote().title, "First Note", "a renamed note frees its default name and takes another")
        lib.rename(a, to: "   ")
        check(!a.renamed); check(lib.notes.filter { $0.title == a.title }.count == 1, "default name again, unique")
        // Move: drop row semantics.
        let l2 = Library()
        let n = (1...5).map { _ in l2.newNote() }
        l2.move([n[4]], toIndex: 0)
        eq(l2.notes.map(\.title), ["Fifth Note", "First Note", "Second Note", "Third Note", "Fourth Note"])
        l2.move([n[0], n[1]], toIndex: 5)
        eq(l2.notes.map(\.title), ["Fifth Note", "Third Note", "Fourth Note", "First Note", "Second Note"])
        l2.move([n[2]], toIndex: 2)   // before Fourth, where it already is: nothing changes
        eq(l2.notes.map(\.title), ["Fifth Note", "Third Note", "Fourth Note", "First Note", "Second Note"])
        // A thousand moves into the same gap wear out the doubles: numbering again keeps the order right.
        for _ in 0..<1000 { l2.move([l2.notes[4]], toIndex: 1) }
        eq(Set(l2.notes.map(\.title)).count, 5)
        check(zip(l2.notes, l2.notes.dropFirst()).allSatisfy { $0.position < $1.position }, "positions strictly rising")
        // Sorts.
        let l3 = Library()
        let x = l3.newNote(); let y = l3.newNote(); let z = l3.newNote()
        x.created = Date(timeIntervalSince1970: 300); y.created = Date(timeIntervalSince1970: 100); z.created = Date(timeIntervalSince1970: 200)
        l3.rename(x, to: "banana"); l3.rename(y, to: "Apple"); l3.rename(z, to: "cherry 10")
        l3.sort = .title
        eq(l3.notes.map(\.title), ["Apple", "banana", "cherry 10"])
        l3.ascending = false
        eq(l3.notes.map(\.title), ["cherry 10", "banana", "Apple"])
        l3.sort = .created
        eq(l3.notes.map(\.title), ["banana", "cherry 10", "Apple"], "newest first")
        l3.sort = .edited; l3.ascending = false
        var posted: [Library.Change] = []
        let o = NotificationCenter.default.addObserver(forName: Library.didChange, object: l3, queue: nil) { posted.append($0.userInfo![Library.changeKey] as! Library.Change) }
        edit(l3, y, NSRange(location: 0, length: 0), "x")
        eq(l3.notes.first?.id, y.id, "edited note goes to the top")
        check(posted.contains { if case .list = $0 { return true }; return false }, "list change posted")
        NotificationCenter.default.removeObserver(o)
        l3.move([x], toIndex: 0)   // not manual: ignored
        eq(l3.notes.first?.id, y.id)
        // leave
        let l4 = Library()
        let p = l4.newNote(), q = l4.newNote()
        l4.leave(p)
        eq(l4.notes.count, 1, "empty unrenamed note left: dropped"); check(!l4.contains(p))
        l4.lastOpen = q.id
        l4.leave(q)
        eq(l4.notes.count, 0, "the last note too: then there are no notes"); eq(l4.lastOpen, nil)
        let q2 = l4.ensureNote(); eq(q2.title, "First Note", "the first key makes one")
        // Renamed or pinned, an empty note goes all the same (his word 2026-12-02).
        let r = l4.newNote(); l4.rename(r, to: "Named")
        l4.leave(r); check(!l4.contains(r), "renamed and empty: goes")
        let rp = l4.newNote(); l4.rename(rp, to: "Pinned and named"); l4.pin([rp], true)
        l4.leave(rp); check(!l4.contains(rp), "renamed, pinned and empty: goes")
        edit(l4, q2, NSRange(location: 0, length: 0), " ")
        l4.leave(q2); check(l4.contains(q2), "not empty stays")
        // A note from elsewhere (disk, iCloud): stays when left empty untouched; goes once emptied here.
        let old = Note(title: "Old", position: 9, storage: NSTextStorage(string: ""))
        l4.insertRemote(old)
        l4.leave(old); check(l4.contains(old), "arrived empty, not touched here: stays")
        let older = Note(title: "Older", position: 10, storage: NSTextStorage(string: "written earlier"))
        l4.insertRemote(older)
        edit(l4, older, NSRange(location: 0, length: older.length), "", .cut)
        l4.leave(older); check(!l4.contains(older), "emptied here, then left: goes")
        // lastOpen moves to the neighbour on delete
        let l5 = Library()
        let s = (1...3).map { _ in l5.newNote() }
        l5.lastOpen = s[1].id
        l5.delete([s[1]]); eq(l5.lastOpen, s[2].id, "next note below")
        l5.delete([s[2]]); eq(l5.lastOpen, s[0].id, "then the one above")
        l5.delete([s[0]]); eq(l5.lastOpen, nil)
        let t = l5.ensureNote(); eq(t.title, "First Note"); eq(l5.lastOpen, t.id)
        // text size snaps
        l5.textSize = 110; eq(l5.textSize, 100); l5.textSize = 260; eq(l5.textSize, 250)
    }
}

@MainActor func testPinned() {
    group("Pinned: two groups, each in the sort; moves stay in their group; undo; store") {
        let lib = Library(); let um = lib.history.undoManager
        let n = (1...5).map { i -> Note in let x = lib.newNote(); x.created = Date(timeIntervalSince1970: Double(i) * 100); x.modified = x.created; return x }
        endEvent()
        lib.pin([n[3], n[1]], true); endEvent()
        eq(um.undoActionName, "Pin Notes")
        eq(lib.notes.map(\.title), ["Second Note", "Fourth Note", "First Note", "Third Note", "Fifth Note"], "pinned first, each group in manual order")
        lib.sort = .edited; lib.ascending = false
        eq(lib.notes.map(\.title), ["Fourth Note", "Second Note", "Fifth Note", "Third Note", "First Note"], "newest first inside each group")
        edit(lib, n[0], NSRange(location: 0, length: 0), "x"); endEvent()
        eq(lib.notes.map(\.title), ["Fourth Note", "Second Note", "First Note", "Fifth Note", "Third Note"], "an edited unpinned note tops its group, not the list")
        lib.sort = .manual
        lib.move([n[4]], toIndex: 0)   // an unpinned note dropped among the pinned: stops at the top of its group
        eq(lib.notes.map(\.title), ["Second Note", "Fourth Note", "Fifth Note", "First Note", "Third Note"])
        lib.move([n[1]], toIndex: 5)   // a pinned note dropped at the end: stops at the end of the pinned
        eq(lib.notes.map(\.title), ["Fourth Note", "Second Note", "Fifth Note", "First Note", "Third Note"])
        um.undo(); um.undo()
        eq(lib.notes.map(\.title), ["Second Note", "Fourth Note", "First Note", "Third Note", "Fifth Note"])
        lib.pin([n[1]], false); endEvent()
        eq(um.undoActionName, "Unpin Note")
        eq(lib.notes.first?.title, "Fourth Note")
        um.undo(); check(n[1].pinned); eq(um.redoActionName, "Unpin Note")
        um.redo(); check(!n[1].pinned)
        lib.pin([n[3]], true); check(!um.canRedo || um.redoActionName != "Unpin Note", "already pinned: no step")
        let before = n[2].modified
        lib.pin([n[2]], true); eq(n[2].modified, before, "pinning keeps the date edited")
        // notes.json keeps it.
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        do { let l = Library(store: Store(dir: dir)); let a = l.newNote(); _ = l.newNote(); l.pin([a], true); l.flush() }
        let l2 = Library(store: Store(dir: dir))
        eq(l2.notes.map(\.pinned), [true, false])
        // A record from before pinning (no field) reads as unpinned; the field round-trips.
        let rec = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: UUID().uuidString))
        rec["title"] = "Old" as NSString; rec["text"] = "t" as NSString
        eq(CloudKitDatabase.note(rec)?.pinned, false)
        rec["pinned"] = 1 as NSNumber
        eq(CloudKitDatabase.note(rec)?.pinned, true)
        // Remote pin alongside a created-date tweak must still resort and post .list under non-.created sorts (M6).
        for sort in [Library.Sort.manual, .edited] {
            let rl = Library()
            let r1 = rl.newNote(), r2 = rl.newNote()
            rl.sort = sort
            var listPosted = false
            let obs = NotificationCenter.default.addObserver(forName: Library.didChange, object: rl, queue: nil) { note in
                if case .list? = note.userInfo?[Library.changeKey] as? Library.Change { listPosted = true }
            }
            defer { NotificationCenter.default.removeObserver(obs) }
            _ = rl.updateRemote(r2, title: nil, renamed: nil, created: r2.created.addingTimeInterval(0.001),
                                modified: nil, position: nil, pinned: true)
            check(listPosted, "remote pin with created change posts .list under \(sort)")
            eq(rl.notes.map(\.id), [r2.id, r1.id], "remote pin moves note to pinned group under \(sort)")
        }
    }
}

@MainActor func testSettings() {
    group("Settings: sort syncs, text size is each device's own") {
        let mac = Library(), phone = Library()
        let ms = SettingsSync(library: mac), ps = SettingsSync(library: phone)
        mac.settingsSync = ms; phone.settingsSync = ps
        mac.textSize = 200
        eq(mac.settingsModified, 0, "a text size change is not a synced setting")
        check(ms.record()["textSize"] == nil, "not in the record")
        mac.sort = .edited; mac.ascending = false
        check(mac.settingsModified > 0)
        phone.textSize = 75
        _ = ps.apply(ms.record())
        eq(phone.sort, .edited); eq(phone.ascending, false); eq(phone.textSize, 75, "the phone keeps its own size")
        // A record an older build wrote, text size included: the size is ignored.
        var old = ms.record(); old["textSize"] = 300; old["t"] = Date().timeIntervalSince1970 + 1
        _ = ps.apply(old)
        eq(phone.textSize, 75)
        // Per device on disk.
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        do { let l = Library(store: Store(dir: dir)); l.textSize = 150; l.flush() }
        eq(Library(store: Store(dir: dir)).textSize, 150)
    }
}

// MARK: History

@MainActor func testHistory() {
    group("History: type in A, in B, delete A, undo x3, redo x3") {
        let lib = Library()
        var revealed: [(String, NSRange?)] = []
        lib.history.reveal = { n, r in revealed.append((n.title, r)) }
        let um = lib.history.undoManager
        let a = lib.newNote(), b = lib.newNote(); endEvent()
        typeAtEnd(lib, a, "hello")
        lib.history.breakTyping()   // a click in the list
        typeAtEnd(lib, b, "world")
        lib.delete([a]); endEvent()
        eq(um.undoActionName, "Delete Note")
        um.undo()
        check(lib.contains(a), "A back"); eq(a.text, "hello"); eq(revealed.last?.0, "First Note")
        eq(um.undoActionName, "Typing")
        um.undo()
        eq(b.text, "", "B's typing undone as one step"); eq(a.text, "hello")
        eq(revealed.last?.0, "Second Note"); eq(revealed.last?.1, NSRange(location: 0, length: 0))
        um.undo()
        eq(a.text, "", "A's typing undone"); eq(revealed.last?.0, "First Note")
        eq(um.undoActionName, "New Note")
        um.redo(); eq(a.text, "hello"); eq(revealed.last?.1, NSRange(location: 0, length: 5), "redo selects the text")
        um.redo(); eq(b.text, "world")
        um.redo(); check(!lib.contains(a), "A deleted again")
        check(!um.canRedo)
        um.undo(); check(lib.contains(a))
        // A new edit after an undo clears redo.
        edit(lib, b, NSRange(location: 5, length: 0), "!"); endEvent()
        check(!um.canRedo, "redo cleared by a new edit")
    }

    group("History: coalescing like NSTextView") {
        let lib = Library(); let um = lib.history.undoManager
        let n = lib.newNote(); endEvent()
        typeAtEnd(lib, n, "abcdef")
        backspace(lib, n, at: 6); backspace(lib, n, at: 5)
        typeAtEnd(lib, n, "XY")
        eq(n.text, "abcdXY")
        um.undo(); eq(n.text, "", "typing and Delete inside it: one step")
        um.redo(); eq(n.text, "abcdXY")
        // Delete past the start of the run takes the old text into the same step.
        lib.history.breakTyping()
        typeAtEnd(lib, n, "12")
        for i in stride(from: 8, to: 3, by: -1) { backspace(lib, n, at: i) }
        eq(n.text, "abc")
        um.undo(); eq(n.text, "abcdXY", "run of Delete back past typed text restores the original")
        // Caret moved: two steps.
        lib.history.breakTyping()
        typeAtEnd(lib, n, "1")
        lib.history.breakTyping()
        edit(lib, n, NSRange(location: 0, length: 0), "0"); endEvent()
        eq(n.text, "0abcdXY1")
        um.undo(); eq(n.text, "abcdXY1"); um.undo(); eq(n.text, "abcdXY")
        // Forward Delete run.
        lib.history.breakTyping()
        for _ in 0..<3 { edit(lib, n, NSRange(location: 1, length: 1), ""); endEvent() }
        eq(n.text, "aXY")
        um.undo(); eq(n.text, "abcdXY", "forward deletes: one step")
        // Typing over a selection: a new step that restores the selection.
        lib.history.breakTyping()
        edit(lib, n, NSRange(location: 1, length: 3), "Z"); endEvent()
        typeAtEnd(lib, n, "")   // nothing
        edit(lib, n, NSRange(location: 2, length: 0), "Q"); endEvent()
        eq(n.text, "aZQXY")
        um.undo(); eq(n.text, "abcdXY")
        // Paste and cut are steps of their own, named.
        edit(lib, n, NSRange(location: 6, length: 0), "PASTED", .paste); endEvent()
        eq(um.undoActionName, "Paste")
        edit(lib, n, NSRange(location: 0, length: 2), "", .cut); endEvent()
        eq(um.undoActionName, "Cut")
        typeAtEnd(lib, n, "t")
        eq(n.text, "cdXYPASTEDt")
        um.undo(); eq(n.text, "cdXYPASTED"); um.undo(); eq(n.text, "abcdXYPASTED"); um.undo(); eq(n.text, "abcdXY")
    }

    group("History: marked text (input method) is one step") {
        let lib = Library(); let um = lib.history.undoManager
        let n = lib.newNote(); endEvent()
        typeAtEnd(lib, n, "Hi ")
        lib.history.breakTyping()
        // Japanese: n -> に -> にほ -> にほん -> 日本 committed.
        edit(lib, n, NSRange(location: 3, length: 0), "n"); endEvent()
        edit(lib, n, NSRange(location: 3, length: 1), "に"); endEvent()
        edit(lib, n, NSRange(location: 3, length: 1), "にほ"); endEvent()
        edit(lib, n, NSRange(location: 3, length: 2), "にほん"); endEvent()
        edit(lib, n, NSRange(location: 3, length: 3), "日本"); endEvent()
        eq(n.text, "Hi 日本")
        um.undo(); eq(n.text, "Hi ", "the whole composition at once")
        um.redo(); eq(n.text, "Hi 日本")
        // A cancelled composition leaves nothing to undo: ⌘Z goes past it.
        lib.history.breakTyping()
        edit(lib, n, NSRange(location: 5, length: 0), "k"); endEvent()
        edit(lib, n, NSRange(location: 5, length: 1), ""); endEvent()
        eq(n.text, "Hi 日本")
        um.undo(); eq(n.text, "Hi ", "the empty step is passed over")
        // Emoji (surrogate pairs) typed and deleted.
        lib.history.breakTyping()
        typeAtEnd(lib, n, "😀👍🏽")
        backspace(lib, n, at: n.length)
        eq(n.text, "Hi 😀")
        um.undo(); eq(n.text, "Hi ")
    }

    group("History: a remote change drops only that note's text steps") {
        let lib = Library(); let um = lib.history.undoManager
        let a = lib.newNote(); endEvent()
        let b = lib.newNote(); endEvent()
        typeAtEnd(lib, a, "aaa"); lib.history.breakTyping()
        typeAtEnd(lib, b, "bbb"); lib.history.breakTyping()
        typeAtEnd(lib, a, "AAA")
        lib.applyRemote(a, text: "remote aaaAAA", modified: nil)
        eq(a.text, "remote aaaAAA")
        eq(um.undoActionName, "Typing", "B's typing is next")
        let c = lib.newNote(); endEvent()
        typeAtEnd(lib, c, "c")
        lib.applyRemote(c, text: "C", modified: nil)
        eq(um.undoActionName, "Typing", "neither C's typing nor its making is undone over another device's text")
        um.undo(); eq(b.text, "", "B's step undone; A's skipped"); eq(a.text, "remote aaaAAA"); check(lib.contains(c))
        um.undo()
        eq(lib.notes.map(\.text), ["remote aaaAAA", "C"], "next: New Note of B")
        check(!um.canUndo, "A and C hold another device's text")
        um.redo(); um.redo(); eq(lib.notes.count, 3); eq(b.text, "bbb")
        eq(a.text, "remote aaaAAA", "A's text untouched by redo")
    }

    group("History: leave drops an empty note; undo brings it back with its text") {
        let lib = Library(); let um = lib.history.undoManager
        let a = lib.newNote(), b = lib.newNote(); endEvent()
        typeAtEnd(lib, b, "keep")
        lib.history.breakTyping()
        edit(lib, b, NSRange(location: 0, length: 4), "", .cut); endEvent()   // ⌘A ⌘X
        lib.leave(b)
        check(!lib.contains(b), "dropped silently")
        eq(um.undoActionName, "Cut", "leaving is not an undo step")
        um.undo()
        check(lib.contains(b), "back"); eq(b.text, "keep")
        _ = a
        // An empty new note left at once: its «New Note» is passed over.
        let c = lib.newNote(); endEvent()
        lib.leave(c); check(!lib.contains(c))
        eq(um.undoActionName, "Typing", "the gone note's «New Note» left the stack: the menu names what ⌘Z does")
        um.undo()
        eq(b.text, "", "⌘Z went past the gone note's creation to B's typing")
    }

    group("History: a renamed pinned note emptied with ⌘A ⌘X goes when left; ⌘Z brings it back named and pinned") {
        let lib = Library(); let um = lib.history.undoManager
        let a = lib.newNote(); endEvent()
        typeAtEnd(lib, a, "stay")
        let b = lib.newNote(); endEvent()
        lib.rename(b, to: "ededfedf"); endEvent()
        lib.pin([b], true); endEvent()
        typeAtEnd(lib, b, "text")
        lib.history.breakTyping()
        edit(lib, b, NSRange(location: 0, length: 4), "", .cut); endEvent()
        lib.lastOpen = b.id
        lib.leave(b)
        check(!lib.contains(b), "dropped"); eq(lib.notes.map(\.title), ["First Note"])
        eq(lib.lastOpen, a.id, "the open note moves to the one left")
        eq(um.undoActionName, "Cut", "leaving is not an undo step")
        um.undo()
        check(lib.contains(b), "back"); eq(b.text, "text"); eq(b.title, "ededfedf"); check(b.renamed && b.pinned)
        eq(lib.notes.first?.id, b.id, "pinned: on top again")
        // Undo on past the cut: its typing, then A's typing and New Note. B's own steps (New Note, rename, pin) went
        // with it when it was left, so B stays, empty, as the gone note's steps did before (the menu stays true).
        var guardSteps = 0
        while um.canUndo && guardSteps < 50 { um.undo(); guardSteps += 1 }
        check(guardSteps < 50, "the undo stack ends")
        eq(lib.notes.map(\.title), ["ededfedf"], "A undone; B's own steps had gone"); eq(b.text, "")
        while um.canRedo && guardSteps < 100 { um.redo(); guardSteps += 1 }
        check(lib.contains(a) && lib.contains(b), "all redone")
        eq(b.text, "", "redo ends with the cut"); eq(a.text, "stay")
    }

    group("History: delete several notes, undo, rename, move") {
        let lib = Library(); let um = lib.history.undoManager
        let n = (1...4).map { _ in lib.newNote() }; endEvent()
        lib.delete([n[0], n[2]]); endEvent()
        eq(um.undoActionName, "Delete Notes"); eq(lib.notes.count, 2)
        um.undo(); eq(lib.notes.map(\.title), ["First Note", "Second Note", "Third Note", "Fourth Note"])
        lib.rename(n[1], to: "Plan"); endEvent()
        eq(um.undoActionName, "Rename Note")
        lib.move([n[3]], toIndex: 0); endEvent()
        eq(um.undoActionName, "Move Note")
        eq(lib.notes.first?.title, "Fourth Note")
        um.undo(); eq(lib.notes.first?.title, "First Note")
        um.undo(); eq(n[1].title, "Second Note"); check(!n[1].renamed)
        um.redo(); eq(n[1].title, "Plan")
        um.redo(); eq(lib.notes.first?.title, "Fourth Note")
    }

    group("History: ensureNote's note and the first typing") {
        let lib = Library(); let um = lib.history.undoManager
        let n = lib.ensureNote()
        edit(lib, n, NSRange(location: 0, length: 0), "x"); endEvent()
        um.undo()
        eq(lib.notes.count, 0, "created in the same event as the first key: one undo returns to no notes")
        eq(um.redoActionName, "New Note", "redo named after the creation too")
        um.redo(); eq(lib.notes.first?.text, "x")
        // A new note and a text put into it in one event (the Mac's Services item): one undo, one redo.
        let l3 = Library(); let u3 = l3.history.undoManager
        let first = l3.newNote(); endEvent()
        edit(l3, first, NSRange(location: 0, length: 0), "first"); endEvent()
        let taken = l3.newNote()
        edit(l3, taken, NSRange(location: 0, length: 0), "taken\nfrom elsewhere", .paste); endEvent()
        u3.undo(); eq(l3.notes.map(\.text), ["first"], "one undo takes the note and its text back")
        u3.redo(); eq(l3.notes.map(\.text), ["first", "taken\nfrom elsewhere"])
        // The same event later changed from another device: its text is not undone with the note.
        let m = lib.notes[0]
        lib.applyRemote(m, text: "remote", modified: nil)
        check(!um.canUndo); eq(lib.notes.map(\.text), ["remote"])
        // Deleted on another device: its own steps go too, nothing on the stack does nothing.
        let l2 = Library(); let u2 = l2.history.undoManager
        let p = l2.newNote(); endEvent()
        typeAtEnd(l2, p, "p"); l2.history.breakTyping()
        let q = l2.newNote(); endEvent()
        l2.rename(q, to: "Q"); endEvent()
        l2.removeRemote(q)
        eq(u2.undoActionName, "Typing", "Q's New Note and Rename Note left with it")
        u2.undo(); eq(p.text, "")
    }
}

// MARK: History under a storm of undo and redo

/// A small seeded generator, so a failing run can be named by its seed and run again.
struct SeededRandom: RandomNumberGenerator {
    var s: UInt64
    init(_ seed: UInt64) { s = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        s &+= 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// A call that does not come back within the bound stops the run with the seed and the operation: a hung ⌘Z must fail
/// the tests, never hang them.
final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var since: Date?
    private var what = ""
    init(bound: TimeInterval) {
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 0.25)
                lock.lock(); let s = since, w = what; lock.unlock()
                if let s, Date().timeIntervalSince(s) > bound {
                    print("  FAIL: \(w) did not return within \(bound) s"); fflush(stdout); exit(1)
                }
            }
        }
    }
    func run<T>(_ w: String, _ f: () -> T) -> T {
        lock.lock(); since = Date(); what = w; lock.unlock()
        defer { lock.lock(); since = nil; lock.unlock() }
        return f()
    }
}

/// Random sequences of every operation the core has (new, typing, cut, delete one or many, leave, rename, move, pin,
/// another device's text change, deletion and new note, ensureNote, caret moves), interleaved with bursts of ⌘Z and
/// ⇧⌘Z. Every call must return within the bound; then everything is undone and redone to the end, which must finish
/// within the stack's depth; without changes from other devices, undoing everything and redoing it must give back
/// exactly the same notes and texts.
@MainActor func testUndoStorm(seeds: Range<UInt64>, steps: Int) {
    let dog = Watchdog(bound: 2)
    group("History: \(seeds.count) random storms of \(steps) steps with undo and redo bursts, a 2 s watchdog on every call") {
        for seed in seeds {
            var g = SeededRandom(seed)
            // One run in four without the silent changes (another device's, an empty note dropped when left), for the
            // round trip check: those are not undo steps, so undoing everything cannot give back the state before them.
            let remote = seed % 4 != 0
            let lib = Library(); let um = lib.history.undoManager
            var calls = 0
            for step in 0..<steps {
                let notes = lib.notes
                let pick = notes.isEmpty ? nil : notes[Int.random(in: 0..<notes.count, using: &g)]
                let r = Int.random(in: 0..<100, using: &g)
                dog.run("seed \(seed) step \(step) op \(r)") {
                    switch r {
                    case 0..<10: _ = lib.newNote()
                    case 10..<25:
                        if let n = pick {
                            var at = Int.random(in: 0...n.length, using: &g)
                            // A text view never puts the caret inside a surrogate pair.
                            if at > 0 && at < n.length && Diff.isLow((n.text as NSString).character(at: at)) { at -= 1 }
                            edit(lib, n, NSRange(location: at, length: 0), ["a", "bc", "é", "😀", "\n"].randomElement(using: &g)!)
                        }
                    case 25..<28:
                        if let n = pick, n.length > 0 {
                            let a = Int.random(in: 0..<n.length, using: &g)
                            let range = (n.text as NSString).rangeOfComposedCharacterSequences(for: NSRange(location: a, length: min(3, n.length - a)))
                            edit(lib, n, range, "", .cut)
                        }
                    case 28..<31: if let n = pick, n.length > 0 { edit(lib, n, NSRange(location: 0, length: n.length), "", .cut) }
                    case 31..<36: lib.delete(Array(notes.shuffled(using: &g).prefix(Int.random(in: 1...3, using: &g))))
                    case 36..<40: if remote, let n = pick { lib.leave(n) }
                    case 40..<44: if let n = pick { lib.rename(n, to: Bool.random(using: &g) ? "" : "R\(step)") }
                    case 44..<47: if let n = pick { lib.move([n], toIndex: Int.random(in: 0...notes.count, using: &g)) }
                    case 47..<50: if let n = pick { lib.pin([n], Bool.random(using: &g)) }
                    case 50..<53: if remote, let n = pick { lib.applyRemote(n, text: "remote \(step)" as NSString, modified: nil) }
                    case 53..<55: if remote, let n = pick { lib.removeRemote(n) }
                    case 55..<57: if remote { lib.insertRemote(Note(title: "In \(step)", position: Double(step), storage: NSTextStorage(string: Bool.random(using: &g) ? "" : "x"))) }
                    case 57..<60: let n = lib.ensureNote(); edit(lib, n, NSRange(location: 0, length: 0), "e")
                    case 60..<64: lib.history.breakTyping()
                    case 64..<84: for _ in 0..<Int.random(in: 1...20, using: &g) { um.undo(); calls += 1 }
                    default: for _ in 0..<Int.random(in: 1...20, using: &g) { um.redo(); calls += 1 }
                    }
                }
                if ProcessInfo.processInfo.environment["STORM_TRACE"] != nil && step > steps - 12 {
                    print("   step \(step) op \(r): notes \(lib.notes.map { $0.title + "=" + $0.text.debugDescription }) undo «\(um.undoActionName)» canUndo \(um.canUndo) redo «\(um.redoActionName)» canRedo \(um.canRedo)")
                }
                for n in lib.notes { check(n.length == (n.storage.string as NSString).length) }
                if Int.random(in: 0..<3, using: &g) == 0 { endEvent() }
            }
            endEvent()
            // To the top first (the run may end with steps undone), then to the bottom and back: each ⌘Z pops at least
            // one group, so the counts are bounded by what was registered.
            var top = 0
            dog.run("seed \(seed): redo to the top") { while um.canRedo && top < steps * 4 { um.redo(); top += 1 } }
            let before = lib.notes.map { "\($0.id)|\($0.title)|\($0.pinned)|\($0.text)" }.sorted()
            var n = 0
            dog.run("seed \(seed): undo all") { while um.canUndo && n < steps * 4 { um.undo(); n += 1 } }
            check(!um.canUndo, "seed \(seed): undo reaches the bottom")
            var m = 0
            dog.run("seed \(seed): redo all") { while um.canRedo && m < steps * 4 { um.redo(); m += 1 } }
            check(!um.canRedo, "seed \(seed): redo reaches the top")
            if !remote {
                eq(lib.notes.map { "\($0.id)|\($0.title)|\($0.pinned)|\($0.text)" }.sorted(), before, "seed \(seed): undo all + redo all gives back the same notes")
            }
            check(calls > 0)
        }
    }
}

// MARK: Store

@MainActor func testStore() {
    group("Store: round trip, crash leftovers, corrupt and missing files") {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let lib = Library(store: Store(dir: dir))
            let a = lib.newNote(), b = lib.newNote(), c = lib.newNote()
            edit(lib, a, NSRange(location: 0, length: 0), "Привет, мир 😀\nline 2")
            lib.rename(b, to: "Shopping")
            edit(lib, b, NSRange(location: 0, length: 0), "milk")
            lib.sort = .title; lib.ascending = false; lib.textSize = 150
            lib.lastOpen = b.id
            lib.delete([c])
            lib.flush()
        }
        let files = try! FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("Notes").path)
        eq(files.count, 2, "deleted note's file removed")
        do {
            let lib = Library(store: Store(dir: dir))
            eq(lib.notes.map(\.title), ["Shopping", "First Note"])
            eq(lib.sort, .title); eq(lib.ascending, false); eq(lib.textSize, 150)
            eq(lib.note(id: lib.lastOpen!)?.title, "Shopping")
            eq(lib.notes.first { $0.title == "First Note" }?.text, "Привет, мир 😀\nline 2")
        }
        // A text file the list never named (crash between the text and the list): kept as a note.
        let orphan = UUID()
        try! Data("orphan text".utf8).write(to: dir.appendingPathComponent("Notes/\(orphan.uuidString).txt"))
        // A file the list names as being removed (crash before the delete): deleted, not resurrected.
        var root = try! JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("notes.json"))) as! [String: Any]
        let ghost = UUID()
        try! Data("ghost".utf8).write(to: dir.appendingPathComponent("Notes/\(ghost.uuidString).txt"))
        root["removing"] = [ghost.uuidString]
        try! JSONSerialization.data(withJSONObject: root).write(to: dir.appendingPathComponent("notes.json"))
        do {
            let lib = Library(store: Store(dir: dir))
            eq(lib.notes.count, 3)
            eq(lib.note(id: orphan)?.text, "orphan text"); eq(lib.note(id: orphan)?.title, "Second Note", "lowest free name")
            check(lib.note(id: ghost) == nil)
            check(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("Notes/\(ghost.uuidString).txt").path))
        }
        // Invalid UTF-8 and a broken list: every text still there.
        let bad = UUID()
        try! Data([0x61, 0xFF, 0x62]).write(to: dir.appendingPathComponent("Notes/\(bad.uuidString).txt"))
        try! Data("{ not json".utf8).write(to: dir.appendingPathComponent("notes.json"))
        do {
            let lib = Library(store: Store(dir: dir))
            eq(lib.notes.count, 4, "all texts kept with the list broken")
            eq(lib.note(id: bad)?.text, "a\u{FFFD}b")
            check(lib.notes.contains { $0.text == "milk" } && lib.notes.contains { $0.text == "orphan text" })
            eq(Set(lib.notes.map(\.title)).count, 4, "default names, no duplicates")
        }
        // A note in the list with its text file gone: kept (empty), reported for Sync to fetch again.
        do {
            let lib = Library(store: Store(dir: dir))
            let n = lib.notes[0]; lib.flush()
            try! FileManager.default.removeItem(at: dir.appendingPathComponent("Notes/\(n.id.uuidString).txt"))
            let store = Store(dir: dir)
            let lib2 = Library(store: store)
            check(lib2.note(id: n.id) != nil); eq(store.missingText, [n.id])
        }
        // Deleted and brought back before the write: the file stays, its last unwritten edit too.
        do {
            let d3 = tempDir(); defer { try? FileManager.default.removeItem(at: d3) }
            let lib = Library(store: Store(dir: d3))
            let n = lib.newNote(); edit(lib, n, NSRange(location: 0, length: 0), "v1"); endEvent(); lib.flush()
            edit(lib, n, NSRange(location: 2, length: 0), " v2"); endEvent()
            lib.delete([n]); endEvent(); lib.history.undoManager.undo(); lib.flush()
            eq(try? String(contentsOf: d3.appendingPathComponent("Notes/\(n.id.uuidString).txt"), encoding: .utf8), "v1 v2")
            lib.delete([n]); endEvent(); lib.flush()
            lib.history.undoManager.undo(); lib.flush()
            eq(try? String(contentsOf: d3.appendingPathComponent("Notes/\(n.id.uuidString).txt"), encoding: .utf8), "v1 v2", "written again after a real removal")
        }
        // Debounce: nothing written before the delay, written after.
        let d2 = tempDir(); defer { try? FileManager.default.removeItem(at: d2) }
        let store = Store(dir: d2); store.delay = 0.2
        let lib = Library(store: store)
        let n = lib.newNote(); edit(lib, n, NSRange(location: 0, length: 0), "x")
        check(!FileManager.default.fileExists(atPath: d2.appendingPathComponent("notes.json").path), "not yet")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        Thread.sleep(forTimeInterval: 0.1)   // the background write
        check(FileManager.default.fileExists(atPath: d2.appendingPathComponent("Notes/\(n.id.uuidString).txt").path), "written after the delay")
    }
}

// MARK: Diff and Merge

func ns(_ s: String) -> NSString { s as NSString }

func testMerge() {
    group("Diff.minimalReplacement") {
        func r(_ a: String, _ b: String) -> String {
            guard let x = Diff.minimalReplacement(from: ns(a), to: ns(b)) else { return "nil" }
            let applied = ns(a).replacingCharacters(in: x.range, with: x.string)
            eq(applied, b, "applies")
            return "\(x.range.location),\(x.range.length):\(x.string)"
        }
        eq(r("abc", "abc"), "nil")
        eq(r("abc", "abXc"), "2,0:X")
        eq(r("abc", "ac"), "1,1:")
        eq(r("aaa", "aaaa"), "3,0:a")
        eq(r("", "x"), "0,0:x"); eq(r("x", ""), "0,1:")
        eq(r("a😀b", "a😁b"), "1,2:😁", "a surrogate pair is replaced whole")
        eq(r("😀", "😀😀"), "2,0:😀")
        eq(r("x😀", "y😀"), "0,1:y")
        // Random pairs: always applies exactly.
        var g = SystemRandomNumberGenerator()
        let alphabet = Array("ab😀\n é")
        for _ in 0..<2000 {
            let a = String((0..<Int.random(in: 0...12, using: &g)).map { _ in alphabet.randomElement(using: &g)! })
            let b = String((0..<Int.random(in: 0...12, using: &g)).map { _ in alphabet.randomElement(using: &g)! })
            _ = r(a, b)
        }
    }

    group("Merge.threeWay: cases") {
        func m(_ b: String?, _ l: String, _ r: String) -> String { Merge.threeWay(base: b.map(ns), local: ns(l), remote: ns(r)) as String }
        eq(m("a\nb\nc\n", "a\nb\nc\n", "a\nB\nc\n"), "a\nB\nc\n", "only remote changed")
        eq(m("a\nb\nc\n", "A\nb\nc\n", "a\nb\nc\n"), "A\nb\nc\n", "only local changed")
        eq(m("a\nb\nc\n", "A\nb\nc\n", "a\nb\nC\n"), "A\nb\nC\n", "different lines")
        eq(m("one two three", "one 2 three", "one two 3"), "one 2 3", "same line, different words")
        eq(m("a\nb\nc\n", "a\nX\nc\n", "a\nX\nc\n"), "a\nX\nc\n", "same change both")
        eq(m("a\nb\nc\n", "a\nL\nc\n", "a\nR\nc\n"), "a\nL\nR\nc\n", "both changed one line: both versions")
        eq(m("a\nb\nc\n", "a\nc\n", "a\nbb\nc\n"), "a\nbb\nc\n", "deleted here, changed there: the change stays")
        eq(m("hello", "hello world", "hello there"), "hello world there", "both appended")
        eq(m("x\n", "x\nL\n", "x\nR\n"), "x\nL\nR\n", "both added a line at the end")
        eq(m(nil, "abc local", "abc remote"), "abc local\nabc remote", "no base: both lines kept whole")
        eq(m(nil, "same", "same"), "same")
        eq(m("", "L", "R"), "L\nR", "two words typed into an empty note stay two")
        eq(m("a😀b", "aL😀b", "a😀bR"), "aL😀bR", "emoji untouched")
        // One word or number changed on both sides: both versions whole, never mixed (review 2026-12-22, 14).
        eq(m("Dentist Monday\n", "Dentist Thursday\n", "Dentist Friday\n"), "Dentist Thursday\nDentist Friday\n")
        eq(m("Total 1500 due", "Total 1750 due", "Total 2100 due"), "Total 1750 due\nTotal 2100 due")
        eq(m("Call 10:30 Ann", "Call 11:30 Ann", "Call 10:45 Ann"), "Call 11:30 Ann\nCall 10:45 Ann")
        eq(m("Total 150", "Total 1500", "Total 250"), "Total 1500\nTotal 250")
        eq(m("Total 150", "Total 160", "Total 2150"), "Total 160\nTotal 2150")
        eq(m("Total 150 x", "Total 250 x", "Total 1500 x"), "Total 250 x\nTotal 1500 x")
        eq(m("Total ", "Total 15%", "Total 20%"), "Total 15%\nTotal 20%")
        eq(m("a cat sat", "a big cat sat", "a cat sat down"), "a big cat sat down")
        eq(m("Total ", "Total 15", "Total 20"), "Total 15\nTotal 20")
        eq(m("a\nPay 15.50 now\nb", "a\nPay 16.50 now\nb", "a\nPay 15.75 now\nb"), "a\nPay 16.50 now\nPay 15.75 now\nb")
        eq(m("milk and eggs\n", "milk, bread and eggs\n", "milk and ten eggs\n"), "milk, bread and ten eggs\n")
        eq(m("今日は雨", "今日は晴", "明日は雨"), "明日は晴")
        let long = String(repeating: "word ", count: 30_000)
        check(m(long + "x " + long, long + "y " + long, long + "z " + long) == long + "y\nz " + long, "a very long line is not doubled")
        eq(m(nil, "shop\nmilk\nlocal line\n", "shop\nmilk\nother device\n"), "shop\nmilk\nlocal line\nother device\n")
        eq(m(nil, "a\nb", "a\nb\nc"), "a\nb\nc", "no base, one holds the other")
        eq(m("p1\n\np2\n\np3\n", "p1 edited\n\np2\n\np3\n", "p1\n\np2\n\np3 edited\n"), "p1 edited\n\np2\n\np3 edited\n")
        eq(m("abc", "", ""), "")
        eq(m("abc", "", "abcd"), "abcd", "local deleted a word remote made longer: the change stays")
        eq(m("abc x", "", "abc x y"), " y", "local deleted what remote left alone: deleted")
        eq(m("abc", "", "abXc"), "abXc", "local deleted what remote changed: the change stays")
    }

    group("Merge.threeWay: random edits never lose an insertion") {
        var g = SystemRandomNumberGenerator()
        let words = ["alpha", "beta", "gamma", "дельта", "😀", "\n", " ", "\n\n", "epsilon"]
        for round in 0..<600 {
            let base = (0..<Int.random(in: 0...60, using: &g)).map { _ in words.randomElement(using: &g)! }.joined()
            var marker = 0
            func mutate(_ s: String, _ tag: String) -> (String, [String]) {
                var t = s as NSString
                var added: [String] = []
                for _ in 0..<Int.random(in: 1...4, using: &g) {
                    let len = t.length
                    var at = Int.random(in: 0...len, using: &g)
                    if at > 0 && at < len && Diff.isLow(t.character(at: at)) { at -= 1 }
                    // Not inside a marker: the check looks for each one whole.
                    let before = t.substring(to: at)
                    if before.filter({ $0 == "⟨" }).count != before.filter({ $0 == "⟩" }).count { continue }
                    if Bool.random(using: &g) || len == 0 {
                        marker += 1
                        let m = "⟨\(tag)\(round).\(marker)⟩"
                        t = t.replacingCharacters(in: NSRange(location: at, length: 0), with: m) as NSString
                        added.append(m)
                    } else {
                        let r = t.rangeOfComposedCharacterSequences(for: NSRange(location: at, length: min(Int.random(in: 1...6, using: &g), len - at)))
                        // Never delete inside a marker of this side: keeps the check simple.
                        let cut = t.substring(with: r)
                        if cut.contains("⟨") || cut.contains("⟩") || added.contains(where: { t.range(of: $0).intersection(r) != nil }) { continue }
                        t = t.replacingCharacters(in: r, with: "") as NSString
                    }
                }
                return (t as String, added)
            }
            let (l, la) = mutate(base, "L"), (r, ra) = mutate(base, "R")
            let out = Merge.threeWay(base: ns(base), local: ns(l), remote: ns(r)) as String
            for mk in la + ra { check(out.contains(mk), "round \(round): \(mk) lost\nbase \(base.debugDescription)\nL \(l.debugDescription)\nR \(r.debugDescription)\nout \(out.debugDescription)") }
            check(out.unicodeScalars.allSatisfy { !(0xD800...0xDFFF).contains($0.value) }, "no broken surrogates")
            if l == base { eq(out, r) }
            if r == base { eq(out, l) }
        }
    }
}

// MARK: Sync against an in-memory CloudKit

/// The server: records with versions, a change log for tokens, switches for the failures CloudKit can give.
final class FakeServer: @unchecked Sendable {
    var records: [UUID: CloudNote] = [:]
    var version: [UUID: Int] = [:]
    var log: [(seq: Int, id: UUID)] = []
    var seq = 0
    var zone = true
    var expiredBefore = 0
    var pageSize = 1000
    /// Errors the next whole operations throw, in order (fetch, modify).
    var failFetch: [CloudError] = []
    var failModify: [CloudError] = []
    /// Texts over this many UTF-16 units come down without their text (an asset not downloaded).
    var assetLimit = Int.max
    /// Texts over this many UTF-16 units lose their text on serverRecordChanged conflicts (CloudKit omits CKAsset on conflict records).
    var conflictAssetLimit = Int.max
    /// Texts over this many UTF-16 units come in conflicts as CloudKit might send a big note's record: `text` empty and
    /// no textAsset key at all, read by CloudKitDatabase.conflictNote as the app reads it (N1).
    var conflictWithoutAssetKey = Int.max
    /// Deletions the next fetch reports although the records are there (a stale tombstone, a record made again).
    var staleDeletions: [UUID] = []
    var modifies = 0, savedTexts = 0
    /// Records whose reading fails with an error of their own.
    var unreadable: Set<UUID> = []
    /// What `fetch` was asked for, whole records.
    var fetched: [[UUID]] = []
    /// Run once while the next modify is on its way: before the server takes it, and after (its answer still travelling).
    var beforeModify: (@MainActor () -> Void)?, afterModify: (@MainActor () -> Void)?
    /// The next modify is done but its answer is lost.
    var loseAnswer = false

    func bump(_ id: UUID) { seq += 1; log.append((seq, id)) }
}

final class FakeDevice: CloudDatabase, @unchecked Sendable {
    var server: FakeServer
    var accountState: CloudAccount = .available(userID: "user-1")
    /// Modifies answered before the network goes.
    var stopAfter = Int.max
    init(_ s: FakeServer) { server = s }

    func account() async -> CloudAccount { accountState }
    func ensureZone() async throws { server.zone = true }
    func ensureSubscription() async throws {}

    func fetchChanges(since token: Data?) async throws -> ZoneChanges {
        if !server.failFetch.isEmpty { throw server.failFetch.removeFirst() }
        guard server.zone else { throw CloudError.zoneNotFound }
        let from = token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        if token != nil && from < server.expiredBefore { throw CloudError.tokenExpired }
        let later = server.log.filter { $0.seq > from }
        var out = ZoneChanges()
        var seen = Set<UUID>()
        var last = from
        for e in later {
            if seen.count >= server.pageSize { out.more = true; break }
            last = e.seq
            guard seen.insert(e.id).inserted else { continue }
            // The latest state of the record, as CloudKit gives it.
            if var r = server.records[e.id] {
                if let t = r.text, t.length > server.assetLimit { r.text = nil }
                out.changed.append(r)
            } else { out.deleted.append(e.id) }
        }
        out.token = Data(String(last).utf8)
        out.deleted += server.staleDeletions; server.staleDeletions = []
        return out
    }

    func fetch(_ ids: [UUID]) async throws -> (notes: [UUID: CloudNote], unread: Set<UUID>) {
        server.fetched.append(ids)
        if ids.count > 400 { throw CloudError.limitExceeded }
        var out: [UUID: CloudNote] = [:]
        for id in ids where !server.unreadable.contains(id) {
            out[id] = server.records[id]
            if let t = out[id]?.text, t.length > server.assetLimit { out[id]?.text = nil }
        }
        return (out, server.unreadable.intersection(ids))
    }

    func fetchTags(_ ids: [UUID]) async throws -> (tags: [UUID: String?], unread: Set<UUID>) {
        let found = ids.filter { !server.unreadable.contains($0) }.compactMap { server.records[$0] }
        return (Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0.tag) }), server.unreadable.intersection(ids))
    }

    func modify(save: [CloudNote], delete: [UUID]) async throws -> (saved: [UUID: SaveOutcome], deleted: [UUID: CloudError?]) {
        server.modifies += 1
        if stopAfter <= 0 { throw CloudError.network }
        if stopAfter != .max { stopAfter -= 1 }
        if let f = server.beforeModify { server.beforeModify = nil; await f() }
        if !server.failModify.isEmpty { throw server.failModify.removeFirst() }
        guard server.zone else { throw CloudError.zoneNotFound }
        var saved: [UUID: SaveOutcome] = [:], deleted: [UUID: CloudError?] = [:]
        for n in save {
            if let current = server.records[n.id] {
                // CloudKit's ifServerRecordUnchanged: the client must name the server's current change tag.
                guard n.tag == current.tag else {
                    var s = current
                    if let t = s.text, t.length > server.conflictAssetLimit { s.text = nil }
                    if let t = current.text, t.length > server.conflictWithoutAssetKey {
                        let rec = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: n.id.uuidString))
                        rec["title"] = current.title as NSString
                        rec["text"] = "" as NSString
                        s.text = CloudKitDatabase.conflictNote(rec)!.text
                    }
                    saved[n.id] = .conflict(server: s)
                    continue
                }
                var r = n
                if r.text == nil { r.text = current.text } else { server.savedTexts += 1 }
                server.version[n.id, default: 0] += 1
                r.tag = "v\(server.version[n.id]!)"; r.meta = Data(r.tag!.utf8)
                server.records[n.id] = r; server.bump(n.id)
                saved[n.id] = .saved(meta: r.meta, tag: r.tag)
            } else if n.tag != nil {
                saved[n.id] = .gone
            } else {
                var r = n
                if r.text == nil { r.text = "" } else { server.savedTexts += 1 }
                server.version[n.id] = (server.version[n.id] ?? 0) + 1
                r.tag = "v\(server.version[n.id]!)"; r.meta = Data(r.tag!.utf8)
                server.records[n.id] = r; server.bump(n.id)
                saved[n.id] = .saved(meta: r.meta, tag: r.tag)
            }
        }
        for id in delete {
            if server.records.removeValue(forKey: id) != nil { server.bump(id) }
            deleted[id] = .some(nil)
        }
        if let f = server.afterModify { server.afterModify = nil; await f() }
        if server.loseAnswer { server.loseAnswer = false; throw CloudError.network }
        return (saved, deleted)
    }
}

@MainActor final class Device {
    let lib: Library
    let db: FakeDevice
    let sync: Sync
    var errors: [CloudError] = []
    init(_ server: FakeServer, dir: URL? = nil) {
        lib = Library(store: dir.map { Store(dir: $0) })
        db = FakeDevice(server)
        sync = Sync(library: lib, database: db)
        sync.autorun = false
        sync.anyFolder = true
        sync.onRunEnded = { [weak self] e in if let e { self?.errors.append(e) } }
        sync.start()
    }
    func run() async { await sync.run() }
    func note(_ title: String) -> Note? { lib.notes.first { $0.title == title } }
}

@MainActor func settle(_ devices: [Device]) async {
    for _ in 0..<4 { for d in devices { d.sync.fetchNow(); await d.run() } }
}

@MainActor func testSync() async {
    await agroup("Sync: create, edit, rename, move, delete travel between two devices") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote()
        edit(a.lib, n, NSRange(location: 0, length: 0), "from A")
        await settle([a, b])
        eq(b.lib.notes.count, 1); eq(b.lib.notes.first?.text, "from A"); eq(b.lib.notes.first?.title, "First Note")
        let nb = b.lib.notes[0]
        edit(b.lib, nb, NSRange(location: 6, length: 0), ", and B")
        b.lib.rename(nb, to: "Shared")
        await settle([a, b])
        eq(n.text, "from A, and B"); eq(n.title, "Shared"); check(n.renamed)
        let m = a.lib.newNote()
        a.lib.move([m], toIndex: 0)
        await settle([a, b])
        eq(b.lib.notes.map(\.title), ["First Note", "Shared"], "order follows")
        a.lib.pin([m], true)
        await settle([a, b])
        eq(b.lib.notes.first?.pinned, true, "pinned follows"); eq(b.lib.notes.first?.title, "First Note")
        a.lib.delete([m])
        await settle([a, b])
        eq(b.lib.notes.map(\.title), ["Shared"])
        check(a.sync.idle && b.sync.idle)
        eq(a.errors + b.errors, [])
    }

    await agroup("Sync: the caret's text stays, minimal replacement, undo steps of that note dropped") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote(); endEvent()
        edit(a.lib, n, NSRange(location: 0, length: 0), "line one\nline two\nline three\n"); endEvent()
        await settle([a, b])
        let nb = b.lib.notes[0]
        var changes: [Library.Change] = []
        let o = NotificationCenter.default.addObserver(forName: Library.didChange, object: a.lib, queue: nil) { changes.append($0.userInfo![Library.changeKey] as! Library.Change) }
        edit(b.lib, nb, NSRange(location: 14, length: 0), "2 ")
        await settle([a, b])
        NotificationCenter.default.removeObserver(o)
        eq(n.text, "line one\nline 2 two\nline three\n")
        let ranges = changes.compactMap { if case .text(_, let r, let d) = $0 { return (r, d) } else { return nil } }
        eq(ranges.count, 1); eq(ranges.first?.0, NSRange(location: 14, length: 2)); eq(ranges.first?.1, 2)
        a.lib.history.undoManager.undo()
        eq(a.lib.notes.map(\.text), ["line one\nline 2 two\nline three\n"], "neither A's typing nor the note's making can be undone over B's text")
    }

    await agroup("Sync: concurrent edits merge three ways, offline edits catch up") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote()
        edit(a.lib, n, NSRange(location: 0, length: 0), "alpha\nbeta\ngamma\n")
        await settle([a, b])
        let nb = b.lib.notes[0]
        // Both offline, both edit.
        a.db.accountState = .unavailable; b.db.accountState = .unavailable
        edit(a.lib, n, NSRange(location: 0, length: 5), "ALPHA")
        edit(b.lib, nb, NSRange(location: 11, length: 5), "GAMMA")
        await a.run(); await b.run()
        eq(server.records[n.id]?.text, "alpha\nbeta\ngamma\n", "nothing went while offline")
        a.db.accountState = .available(userID: "user-1"); b.db.accountState = .available(userID: "user-1")
        // The account came back: CKAccountChanged.
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        await settle([a, b])
        eq(n.text, "ALPHA\nbeta\nGAMMA\n"); eq(nb.text, "ALPHA\nbeta\nGAMMA\n")
        // Same line on both: both versions.
        edit(a.lib, n, NSRange(location: 6, length: 4), "BETA-A")
        edit(b.lib, nb, NSRange(location: 6, length: 4), "BETA-B")
        await a.run(); await b.run(); await settle([a, b])
        eq(n.text, nb.text); check(n.text.contains("BETA-A") && n.text.contains("BETA-B"), n.text)
        eq(a.errors.filter { $0 != .notAuthenticated } + b.errors.filter { $0 != .notAuthenticated }, [])
    }

    await agroup("Sync: an account not known at launch (no network) is asked again, with no account change announced") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote()
        a.db.accountState = .unavailable
        edit(a.lib, n, NSRange(location: 0, length: 0), "written offline")
        await a.run()
        eq(server.records.count, 0)
        a.db.accountState = .available(userID: "user-1")
        await a.run(); await settle([b])
        eq(b.lib.notes.first?.text, "written offline")
        // No account at all still waits for one to be announced.
        check(a.sync.caughtUp)
        a.db.accountState = .none; a.sync.fetchNow(); await a.run()
        check(!a.sync.caughtUp, "nothing waits, and nothing is known to be up")
        edit(a.lib, n, NSRange(location: 0, length: 0), "x "); await a.run()
        a.db.accountState = .available(userID: "user-1"); await a.run()
        eq(server.records[n.id]?.text, "written offline")
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        await settle([a, b])
        eq(b.lib.notes.first?.text, "x written offline")
        // By its own timer: the first retry comes 5 s after the failure.
        a.db.accountState = .unavailable; a.sync.autorun = true
        edit(a.lib, n, NSRange(location: 0, length: 0), "y "); await a.run()
        a.db.accountState = .available(userID: "user-1")
        for _ in 0..<80 where server.records[n.id]?.text != "y x written offline" { try? await Task.sleep(nanoseconds: 100_000_000) }
        eq(server.records[n.id]?.text, "y x written offline", "the retry came by itself")
        a.sync.autorun = false
    }

    await agroup("Sync: a big merge runs off the main thread; typing during it is kept") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote()
        let base = (0..<20_000).map { "line \($0) of the big note" }.joined(separator: "\n")
        edit(a.lib, n, NSRange(location: 0, length: 0), base)
        await settle([a, b])
        let nb = b.lib.notes[0]
        edit(b.lib, nb, NSRange(location: nb.length - 4, length: 4), "NOTE FROM B")
        await b.run()
        a.db.accountState = .unavailable
        edit(a.lib, n, NSRange(location: 0, length: 4), "LINE"); await a.run()
        a.db.accountState = .available(userID: "user-1"); NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        a.sync.fetchNow()
        let job = Task { await a.run() }
        var typed = 0
        for _ in 0..<40 {
            await Task.yield()
            edit(a.lib, n, NSRange(location: 0, length: 0), "K"); typed += 1
        }
        await job.value
        check(n.text.hasPrefix(String(repeating: "K", count: typed) + "LINE 0"), String(n.text.prefix(60)))
        check(n.text.hasSuffix("big NOTE FROM B"), String(n.text.suffix(30)))
        await settle([a, b])
        eq(nb.text, n.text)
    }

    await agroup("Sync: a fresh client deletes nothing it was not told to") {
        let server = FakeServer()
        let a = Device(server)
        for i in 0..<6 {
            let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), i == 0 ? "Осиль… Тильд… Оро" : "note \(i)")
        }
        let empty = a.lib.newNote()   // an empty note A has open, about to be typed into
        a.lib.lastOpen = empty.id
        await settle([a])
        var all = Set(server.records.keys)
        eq(all.count, 7)
        func intact(_ what: String, line: Int = #line) { eq(Set(server.records.keys), all, what, line: line) }
        // 1. A fresh client (empty store, new sync.json) that only fetches and looks around.
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let b = Device(server, dir: dir)
        await settle([b])
        eq(b.lib.notes.count, 7)
        for n in b.lib.notes { b.lib.lastOpen = n.id; b.lib.leave(n) }   // clicking through every note
        b.lib.flush(); await settle([b])
        intact("clicking through, the empty note from A included")
        check(b.lib.note(id: empty.id) != nil, "A's empty note is not dropped on B")
        // 2. Its own empty note, made before the first fetch, left: nothing of A's goes.
        let c = Device(server)
        let own = c.lib.ensureNote(); _ = c.lib.newNote()
        await settle([c])
        c.lib.leave(own)
        await settle([c])
        all.formUnion(c.lib.notes.map(\.id))   // C's other note went up: added, nothing deleted
        intact("a fresh client's own empty note dropped")
        // 3. Select-all delete while the first fetch is still coming in pages: only what it held goes.
        server.pageSize = 2
        let d = Device(server)
        d.sync.fetchNow()
        d.db.accountState = .available(userID: "user-1")
        server.failFetch = []
        // One page only: the fetch is cut by a network error after it.
        let firstPage = try! await d.db.fetchChanges(since: nil)
        for r in firstPage.changed { await d.sync.receive(r) }
        let held = Set(d.lib.notes.map(\.id))
        eq(held.count, 2)
        d.lib.delete(d.lib.notes); endEvent()
        await settle([d])
        eq(Set(server.records.keys), all.subtracting(held), "only the two it held and the person deleted")
        server.pageSize = 1000
        d.lib.history.undoManager.undo()
        await settle([d])
        intact("undo brings them back")
        // 4. Zone made again, token reset, another account: no record deleted.
        let e = Device(server)
        await settle([e])
        server.expiredBefore = server.seq + 1
        await settle([e])
        intact("token expired")
        server.zone = false
        await settle([e])
        eq(Set(server.records.keys).isSuperset(of: Set(e.lib.notes.map(\.id))), true)
        e.db.accountState = .available(userID: "user-2")
        await settle([e])
        e.db.accountState = .available(userID: "user-1")
        await settle([e, a])
        check(Set(server.records.keys).isSuperset(of: Set(a.lib.notes.map(\.id))), "all of A's notes still there")
        // 5. A note whose text file was lost here is never dropped as empty, and gets its text back.
        let dir2 = tempDir(); defer { try? FileManager.default.removeItem(at: dir2) }
        var f: Device? = Device(server, dir: dir2)
        await settle([f!])
        let lost = f!.lib.notes.first { $0.text == "note 1" }!.id
        f!.lib.flush(); f = nil
        try! FileManager.default.removeItem(at: dir2.appendingPathComponent("Notes/\(lost.uuidString).txt"))
        let f2 = Device(server, dir: dir2)
        let shell = f2.lib.note(id: lost)!
        f2.lib.lastOpen = shell.id
        _ = f2.lib.notes.first { $0.id != lost }.map { f2.lib.lastOpen = $0.id }
        f2.lib.leave(shell)
        check(f2.lib.contains(shell), "not dropped while its text is missing")
        await settle([f2])
        eq(shell.text, "note 1"); check(server.records[lost] != nil)
        // 6. A copy on a scratch folder does not sync unless told to.
        let dir3 = tempDir(); defer { try? FileManager.default.removeItem(at: dir3) }
        let g = Library(store: Store(dir: dir3))
        let gs = Sync(library: g, database: FakeDevice(server))
        gs.autorun = false
        gs.start(); await gs.run()
        eq(g.notes.count, 0, "nothing fetched into a scratch folder"); check(g.sync == nil)
    }

    await agroup("Sync: ⌘A ⌘⌫ then ⌘Z before the deletes went sends nothing") {
        let server = FakeServer()
        let a = Device(server)
        for i in 0..<5 { let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "n\(i)") }
        endEvent(); await a.run()
        let unsynced = a.lib.notes[0]
        a.db.accountState = .unavailable
        edit(a.lib, unsynced, NSRange(location: 0, length: 0), "edited "); await a.run()
        a.db.accountState = .available(userID: "user-1"); NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        let before = server.savedTexts
        a.lib.delete(a.lib.notes); endEvent()
        a.lib.history.undoManager.undo()
        await a.run()
        eq(server.records.count, 5, "nothing deleted")
        eq(server.savedTexts - before, 1, "only the edit that waited goes up")
        eq(server.records[unsynced.id]?.text, "edited n0")
        check(a.sync.idle)
        // Deleted for real, then undone: up again as new records; then nothing waits.
        a.lib.delete(a.lib.notes); endEvent(); await a.run()
        eq(server.records.count, 0); check(a.sync.idle, "nothing left waiting for deleted notes")
        a.lib.history.undoManager.undo(); await a.run()
        eq(server.records.count, 5); check(a.sync.idle)
    }

    await agroup("Sync: a newer text that has not come down blocks uploads and deletes of that note") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "line one\nline two\n"); endEvent()
        await settle([a, b])
        let nb = b.lib.note(id: n.id)!
        // B edits offline; A changes another line; its text then fails to come down to B.
        b.db.accountState = .unavailable
        edit(b.lib, nb, NSRange(location: 0, length: 4), "LINE"); await b.run()
        edit(a.lib, n, NSRange(location: 9, length: 4), "LINE"); await a.run()
        server.assetLimit = 5
        b.db.accountState = .available(userID: "user-1"); NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        await b.run()
        eq(server.records[n.id]?.text, "line one\nLINE two\n", "B's upload waited: A's text not overwritten")
        // B deletes it meanwhile: the delete waits too.
        b.lib.delete([nb]); endEvent(); await b.run()
        check(server.records[n.id] != nil, "not deleted unseen")
        server.assetLimit = .max
        await settle([a, b])
        eq(b.lib.note(id: n.id)?.text, "line one\nLINE two\n", "A's change wins over the delete it had not seen")
        // And without the delete: an unsynced edit merges once the text comes.
        let m = a.lib.newNote(); edit(a.lib, m, NSRange(location: 0, length: 0), "a\nb\n"); endEvent()
        await settle([a, b])
        let mb = b.lib.note(id: m.id)!
        b.db.accountState = .unavailable
        edit(b.lib, mb, NSRange(location: 0, length: 1), "A"); await b.run()
        edit(a.lib, m, NSRange(location: 2, length: 1), "B"); await a.run()
        server.assetLimit = 1
        b.db.accountState = .available(userID: "user-1"); NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        await b.run()
        eq(server.records[m.id]?.text, "a\nB\n")
        server.assetLimit = .max
        await settle([a, b])
        eq(mb.text, "A\nB\n"); eq(server.records[m.id]?.text, "A\nB\n")
    }

    await agroup("Sync: impossible numbers from iCloud are not taken") {
        let server = FakeServer()
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "x"); await a.run()
        let b = Device(server, dir: dir)
        await settle([b])
        for bad in [Double.infinity, -.infinity, .nan, 1e300] {
            server.records[n.id]!.position = bad
            server.records[n.id]!.created = Date(timeIntervalSinceReferenceDate: .nan)
            server.records[n.id]!.modified = Date(timeIntervalSinceReferenceDate: .infinity)
            server.version[n.id]! += 1; server.records[n.id]!.tag = "v\(server.version[n.id]!)"; server.bump(n.id)
            b.sync.fetchNow(); await b.run()
            let nb = b.lib.note(id: n.id)!
            check(nb.position.isFinite && nb.created.timeIntervalSinceReferenceDate.isFinite && nb.modified.timeIntervalSinceReferenceDate.isFinite, "\(bad)")
            b.lib.flush()   // writing notes.json must not stop the process
        }
        // A note new to this device with such numbers: placed last, dated now.
        let fresh = UUID()
        server.records[fresh] = CloudNote(id: fresh, title: "Odd", created: Date(timeIntervalSinceReferenceDate: .nan), modified: .distantFuture,
                                          position: .nan, renamed: true, text: "odd", meta: Data("v1".utf8), tag: "v1")
        server.version[fresh] = 1; server.bump(fresh)
        b.sync.fetchNow(); await b.run()
        let o = b.lib.note(id: fresh)!
        check(o.position.isFinite && o.modified < Date().addingTimeInterval(60)); eq(b.lib.notes.last?.id, fresh)
        b.lib.flush()
        // notes.json with impossible numbers (written by anything) loads repaired.
        var root = try! JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("notes.json"))) as! [String: Any]
        var list = root["notes"] as! [[String: Any]]
        list[0]["position"] = 1e300; list[0]["created"] = -1e300
        root["notes"] = list
        try! JSONSerialization.data(withJSONObject: root).write(to: dir.appendingPathComponent("notes.json"))
        let l = Library(store: Store(dir: dir))
        check(l.notes.allSatisfy { abs($0.position) <= 1e12 && $0.created.timeIntervalSinceReferenceDate >= 0 }); l.flush()
    }

    await agroup("Sync: a deletion from the server is checked before a note goes") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "still here"); endEvent()
        await settle([a, b])
        // A stale deletion for a record that is there: the note stays.
        server.staleDeletions = [n.id]
        b.sync.fetchNow(); await b.run()
        eq(b.lib.note(id: n.id)?.text, "still here", "the record is there: kept")
        // Changed and deleted in one fetch (made again by an undo somewhere): kept, with the change.
        edit(a.lib, n, NSRange(location: 0, length: 0), "again: "); await a.run()
        server.staleDeletions = [n.id]
        b.sync.fetchNow(); await b.run()
        eq(b.lib.note(id: n.id)?.text, "again: still here")
        // A real deletion still takes it.
        a.lib.delete([n]); endEvent(); await a.run()
        b.sync.fetchNow(); await b.run()
        check(b.lib.note(id: n.id) == nil, "truly gone: goes")
    }

    await agroup("Sync: a delete never removes a version it did not see; unsynced edits survive a delete") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "v1"); endEvent()
        await settle([a, b])
        let nb = b.lib.notes[0]
        // B's edit reaches iCloud; A deletes before it has fetched it.
        edit(b.lib, nb, NSRange(location: 2, length: 0), " + B's newer text")
        await b.run()
        a.lib.delete([n]); endEvent()
        await a.run()
        eq(server.records[n.id]?.text, "v1 + B's newer text", "not deleted")
        eq(a.lib.note(id: n.id)?.text, "v1 + B's newer text", "back on A with B's text")
        // Unsynced edits on B, A deletes, B uploads before it fetches (the server says gone): B's note goes up again.
        await settle([a, b])
        b.db.accountState = .unavailable
        edit(b.lib, nb, NSRange(location: 0, length: 0), "offline: ")
        await b.run()
        let na = a.lib.note(id: n.id)!
        a.lib.delete([na]); endEvent()
        await a.run()
        check(server.records[n.id] == nil, "deleted: A had the latest version")
        b.db.accountState = .available(userID: "user-1")
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        await b.run()
        eq(server.records[n.id]?.text, "offline: v1 + B's newer text", "B's unsynced edit kept and up again")
        await settle([a, b])
        eq(a.lib.note(id: n.id)?.text, "offline: v1 + B's newer text", "and back on A")
    }

    await agroup("Sync: in front, a fetch every 15 s") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        a.sync.autorun = true
        eq(a.sync.pollInterval, 15)
        let n = b.lib.newNote(); edit(b.lib, n, NSRange(location: 0, length: 0), "from B"); await b.run()
        a.sync.pollInterval = 0.3
        a.sync.setForeground(true)
        // The first fetch goes at once.
        for _ in 0..<10 where a.lib.notes.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
        eq(a.lib.notes.first?.text, "from B")
        // Then again by itself, with no push.
        edit(b.lib, n, NSRange(location: 6, length: 0), " again"); await b.run()
        for _ in 0..<50 where a.lib.notes.first?.text != "from B again" { try? await Task.sleep(nanoseconds: 20_000_000) }
        eq(a.lib.notes.first?.text, "from B again")
        a.sync.setForeground(false)
        edit(b.lib, n, NSRange(location: 0, length: 0), "> "); await b.run()
        try? await Task.sleep(nanoseconds: 700_000_000)
        eq(a.lib.notes.first?.text, "from B again", "behind: no polling")
    }

    await agroup("Sync: delete vs edit, undo of a delete after it reached iCloud") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote()
        edit(a.lib, n, NSRange(location: 0, length: 0), "precious"); endEvent()
        await settle([a, b])
        let nb = b.lib.notes[0]
        // A deletes; B edits before hearing of it: the edit wins.
        a.lib.delete([n]); endEvent()
        edit(b.lib, nb, NSRange(location: 8, length: 0), " text")
        await a.run()
        check(server.records[n.id] == nil)
        await settle([a, b])
        check(b.lib.contains(nb), "kept on B"); eq(nb.text, "precious text")
        eq(a.lib.notes.first?.text, "precious text", "and back on A")
        // Undo of a delete whose record is gone: goes up as a new record.
        let c = a.lib.notes[0]
        a.lib.delete([c]); endEvent()
        await settle([a, b])
        eq(b.lib.notes.count, 0)
        a.lib.history.undoManager.undo()
        check(a.lib.contains(c))
        await settle([a, b])
        eq(b.lib.notes.first?.text, "precious text", "restored note re-uploaded")
        // Delete then undo before the delete went: nothing lost, nothing sent twice.
        a.lib.delete([c]); a.lib.history.undoManager.undo()
        await settle([a, b])
        eq(b.lib.notes.count, 1)
    }

    await agroup("Sync: token expired, zone deleted, rate limit, batch too big, account switched") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        for i in 0..<5 { let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "note \(i)") }
        await settle([a, b])
        eq(b.lib.notes.count, 5)
        // Token expired: everything fetched again, nothing duplicated.
        server.expiredBefore = server.seq + 1
        edit(a.lib, a.lib.notes[0], NSRange(location: 0, length: 0), ">")
        await a.run()
        server.expiredBefore = server.seq + 1
        await settle([b])
        eq(b.lib.notes.count, 5); eq(b.lib.notes[0].text, ">note 0")
        // Zone deleted (iCloud settings): made again, every note goes up again.
        server.zone = false; server.records = [:]; server.log = []
        await settle([a, b])
        eq(server.records.count, 5, "all notes up again"); eq(b.lib.notes.count, 5)
        // Rate limit: the run ends with the wait CloudKit named, and the next run goes.
        server.failModify = [.retryAfter(30)]
        edit(a.lib, a.lib.notes[1], NSRange(location: 0, length: 0), "!")
        a.errors = []
        await a.run()
        eq(a.errors, [.retryAfter(30)])
        check(server.records[a.lib.notes[1].id]?.text == "note 1")
        await a.run()
        eq(server.records[a.lib.notes[1].id]?.text, "!note 1")
        // Batch too big: halved until it goes.
        server.failModify = [.limitExceeded, .limitExceeded]
        for n in a.lib.notes { edit(a.lib, n, NSRange(location: 0, length: 0), "#") }
        a.errors = []
        await a.run()
        eq(a.errors, []); check(a.lib.notes.allSatisfy { (server.records[$0.id]?.text as String?) == $0.text }, "all went")
        // Another account: starts over, the notes here go up to it.
        let other = FakeServer()
        let c = Device(other)
        let cn = c.lib.newNote(); edit(c.lib, cn, NSRange(location: 0, length: 0), "c")
        await c.run()
        c.db.accountState = .available(userID: "user-2")
        let second = FakeServer()
        c.db.server = second
        await c.run()
        eq(second.records[cn.id]?.text, "c", "up to the second account's own iCloud"); eq(other.records[cn.id]?.text, "c")
    }

    await agroup("Sync: big text as a file, a record whose file did not come, many notes in pages") {
        let server = FakeServer()
        server.pageSize = 3
        let a = Device(server), b = Device(server)
        let big = String(repeating: "Война и мир. ", count: 100_000)   // 1.3 M characters, ~2.4 MB of UTF-8
        let n = a.lib.newNote()
        edit(a.lib, n, NSRange(location: 0, length: 0), big)
        for i in 0..<10 { let m = a.lib.newNote(); edit(a.lib, m, NSRange(location: 0, length: 0), "small \(i)") }
        server.assetLimit = 1000
        await settle([a])
        await b.run()
        eq(b.lib.notes.count, 10, "the big note waits for its file")
        server.assetLimit = .max
        await settle([b])
        eq(b.lib.notes.count, 11); eq(b.lib.note(id: n.id)?.length, (big as NSString).length)
        // A rename of the big note sends no text.
        let before = server.savedTexts
        a.lib.rename(n, to: "Tolstoy")
        await a.run()
        eq(server.savedTexts, before, "fields only")
        await settle([b]); eq(b.lib.note(id: n.id)?.title, "Tolstoy")
    }

    await agroup("Sync: state survives a quit (dirty notes, bases, token)") {
        let server = FakeServer()
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var a: Device? = Device(server, dir: dir)
        let b = Device(server)
        let n = a!.lib.newNote(); edit(a!.lib, n, NSRange(location: 0, length: 0), "one\ntwo\nthree\n")
        await settle([a!, b])
        let id = n.id
        // A edits offline and quits; B edits another line meanwhile.
        a!.db.accountState = .unavailable
        edit(a!.lib, n, NSRange(location: 0, length: 3), "ONE")
        await a!.run()
        a!.lib.flush(); a = nil
        let nb = b.lib.notes[0]
        edit(b.lib, nb, NSRange(location: 8, length: 5), "THREE")
        await settle([b])
        let a2 = Device(server, dir: dir)
        await settle([a2, b])
        eq(a2.lib.note(id: id)?.text, "ONE\ntwo\nTHREE\n", "merged with the base kept on disk")
        eq(nb.text, "ONE\ntwo\nTHREE\n")
    }

    await agroup("Sync: background push awaits fetch, flushes disk, and reports outcome") {
        let server = FakeServer()
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = Device(server)
        let b = Device(server, dir: dir)
        await settle([a, b])

        // Non-matching push payload returns noData immediately.
        let ignored = await b.sync.handlePushAndWait(["aps": ["content-available": 1]])
        eq(ignored, .noData, "non-zone push is ignored")

        // New note on A: B's fetchForPush pulls it, flushes it to disk, and reports newData.
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "pushed from Mac")
        await a.run()
        let gotNew = await b.sync.fetchForPush()
        eq(gotNew, .newData, "new note reports newData")
        eq(b.lib.note(id: n.id)?.text, "pushed from Mac", "note present before handler returns")
        let reloaded = Library(store: Store(dir: dir))
        eq(reloaded.note(id: n.id)?.text, "pushed from Mac", "note flushed to disk before suspend")

        // Second push with nothing new reports noData.
        let gotNone = await b.sync.fetchForPush()
        eq(gotNone, .noData, "repeat push with no changes reports noData")

        // Edit on A while B fails: reports failed.
        edit(a.lib, n, NSRange(location: 0, length: 0), "again ")
        await a.run()
        server.failFetch.append(.retryAfter(5))
        let gotFail = await b.sync.fetchForPush()
        eq(gotFail, .failed, "fetch error reports failed")

        // Next push recovers and delivers the edit.
        let gotRecovered = await b.sync.fetchForPush()
        eq(gotRecovered, .newData, "recovery push reports newData")
        eq(b.lib.note(id: n.id)?.text, "again pushed from Mac")

        // Push arriving while a run is already in flight waits for the queued re-fetch.
        let n2 = a.lib.newNote(); edit(a.lib, n2, NSRange(location: 0, length: 0), "while running")
        await a.run()
        let inFlight = Task { @MainActor in await b.sync.run() }
        let concurrent = await b.sync.fetchForPush()
        await inFlight.value
        eq(concurrent, .newData, "push during active run waits for re-fetch")
        eq(b.lib.note(id: n2.id)?.text, "while running")
    }

    await agroup("Sync: a conflict record with no textAsset key at all loses no text (N1)") {
        // An empty text with no asset beside it is missing in a conflict; fetched, it is an empty note; inline text stays.
        let rec = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: UUID().uuidString))
        rec["text"] = "" as NSString
        check(CloudKitDatabase.conflictNote(rec) != nil && CloudKitDatabase.conflictNote(rec)?.text == nil, "empty, no asset: missing")
        eq(CloudKitDatabase.note(rec)?.text as String?, "", "a fetched record with an empty text is an empty note")
        rec["text"] = "inline" as NSString
        eq(CloudKitDatabase.conflictNote(rec)?.text as String?, "inline")
        // A's change is up; B's edit meets it as a conflict whose record carries an empty text and no textAsset key.
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote()
        edit(a.lib, n, NSRange(location: 0, length: 0), "line one\nline two\n"); endEvent()
        await settle([a, b])
        guard let nb = b.lib.note(id: n.id) else { check(false, "note synced to B"); return }
        edit(a.lib, n, NSRange(location: 9, length: 4), "LINE"); await a.run()
        edit(b.lib, nb, NSRange(location: 0, length: 4), "LINE")
        server.conflictWithoutAssetKey = 5
        await b.run()
        eq(nb.text, "LINE one\nLINE two\n", "fetched whole and merged: A's change kept, not read as deleted")
        eq(server.records[n.id]?.text, "LINE one\nLINE two\n", "the merge went up")
        check(b.sync.idle, "nothing stranded")
        server.conflictWithoutAssetKey = .max
        await settle([a, b])
        eq(n.text, "LINE one\nLINE two\n")
        // A note really emptied on A, met the same way: one fetch, then empty on both, B's edit merged in.
        edit(a.lib, n, NSRange(location: 0, length: n.length), ""); await a.run()
        edit(b.lib, nb, NSRange(location: nb.length, length: 0), "tail")
        server.conflictWithoutAssetKey = -1
        await b.run()
        server.conflictWithoutAssetKey = .max
        await settle([a, b])
        eq(nb.text, n.text); check(b.sync.idle && a.sync.idle, "settled")
        eq(a.errors + b.errors, [])
    }

    await agroup("Sync: big-note conflict without CKAsset fetches missing text and retries if still unavailable") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote()
        edit(a.lib, n, NSRange(location: 0, length: 0), "line one\nline two\n"); endEvent()
        await settle([a, b])
        guard let nb = b.lib.note(id: n.id) else { check(false, "note synced to B"); return }
        // A uploads a new version; B edits locally without fetching first, so B's upload hits a conflict whose
        // serverRecord omits the CKAsset (text == nil), while db.fetch returns the full asset.
        edit(a.lib, n, NSRange(location: 9, length: 4), "LINE"); await a.run()
        edit(b.lib, nb, NSRange(location: 0, length: 4), "LINE")
        server.conflictAssetLimit = 5
        await b.run()
        eq(nb.text, "LINE one\nLINE two\n", "conflict fetches missing asset and merges in the same pass")
        eq(server.records[n.id]?.text, "LINE one\nLINE two\n", "merged text uploaded without stranding")
        check(b.sync.idle, "nothing left stranded after conflict resolution")
        // If db.fetch also drops the asset transiently, Sync schedules a retry instead of going idle forever.
        edit(a.lib, n, NSRange(location: 9, length: 4), "L2"); await a.run()
        edit(b.lib, nb, NSRange(location: 0, length: 4), "L1")
        server.assetLimit = 5
        b.sync.autorun = true
        await b.run()
        check(b.sync.retryScheduled, "schedules a backoff retry when asset stays unavailable")
        check(!b.sync.idle, "still not idle while asset is missing and retry is scheduled")
        b.sync.autorun = false
        server.assetLimit = .max
        server.conflictAssetLimit = .max
        await b.run()
        eq(nb.text, "L1 one\nL2 two\n", "recovers and merges once asset becomes available")
    }

    await agroup("Sync: deleting a large note during off-thread merge does not erase remote edits") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let pad = String(repeating: "alpha beta gamma delta\n", count: 5_000)   // ~115 K chars (>200 K combined)
        let n = a.lib.newNote()
        edit(a.lib, n, NSRange(location: 0, length: 0), pad + "TAIL"); endEvent()
        await settle([a, b])
        guard let nb = b.lib.note(id: n.id) else { check(false, "note synced to B"); return }
        // A edits the tail and uploads v2; B edits the head so B has dirtyText.
        edit(a.lib, n, NSRange(location: n.length - 4, length: 4), "REMOTE_EDIT"); await a.run()
        edit(b.lib, nb, NSRange(location: 0, length: 5), "LOCAL")
        guard let remoteRec = server.records[n.id] else { check(false, "server record exists"); return }
        // Start receive (which hops off the main thread to merge >200 K chars), then delete the note locally mid-merge.
        let task = Task { @MainActor in await b.sync.receive(remoteRec) }
        await Task.yield()
        b.lib.delete([nb]); endEvent()
        await task.value
        // B now runs upload: pre-delete check must see the server tag is newer than B's last merged tag and preserve A's edit.
        await b.run()
        check(server.records[n.id] != nil, "remote unmerged edits must not be deleted on the server")
        check((server.records[n.id]?.text as String?)?.hasSuffix("REMOTE_EDIT") == true, "server keeps A's edit")
        check(b.lib.note(id: n.id)?.text.hasSuffix("REMOTE_EDIT") == true, "A's edit restored locally")
    }

    // MARK: the review of 2026-12-22, each case as it lost or brought back a text

    await agroup("Sync: undo of a delete while the delete travels, or after its answer was lost") {
        for lost in [false, true] {
            let server = FakeServer()
            let a = Device(server), b = Device(server)
            let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "precious"); endEvent()
            await settle([a, b])
            a.lib.delete([n])
            if lost { server.loseAnswer = true } else { server.afterModify = { a.lib.restore([n]) } }
            await a.run()
            if lost { eq(server.records.count, 0); a.lib.restore([n]) }
            edit(a.lib, n, NSRange(location: 8, length: 0), " text")
            await settle([a, b])
            eq(a.lib.notes.map(\.text), ["precious text"], "lost \(lost)"); eq(b.lib.notes.map(\.text), ["precious text"], "lost \(lost)")
            check(a.sync.idle)
        }
    }

    await agroup("Sync: a new note deleted while its first upload travels stays deleted") {
        for lost in [false, true] {
            let server = FakeServer()
            let a = Device(server), b = Device(server)
            let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "secret")
            if lost { server.loseAnswer = true } else { server.afterModify = { a.lib.delete([n]) } }
            await a.run()
            if lost { a.lib.delete([n]) }
            await settle([a, b])
            eq(a.lib.notes.count, 0); eq(b.lib.notes.count, 0); eq(server.records.count, 0); check(a.sync.idle)
            // ⌘N left empty at once.
            let e = a.lib.newNote()
            server.afterModify = { a.lib.leave(e) }
            await a.run(); await settle([a, b])
            eq(server.records.count, 0); eq(b.lib.notes.count, 0)
            // Undone meanwhile: it stays.
            let u = a.lib.newNote(); edit(a.lib, u, NSRange(location: 0, length: 0), "back")
            server.afterModify = { a.lib.delete([u]); a.lib.restore([u]) }
            await a.run(); await settle([a, b])
            eq(b.lib.notes.map(\.text), ["back"])
        }
    }

    await agroup("Sync: a rename there and a pin here both stay, a big note's too") {
        for big in [false, true] {
            let server = FakeServer()
            if big { server.conflictAssetLimit = 3 }
            let a = Device(server), b = Device(server)
            let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "some text")
            await settle([a, b])
            let nb = b.lib.notes[0]
            b.lib.rename(nb, to: "Shared"); a.lib.pin([n], true)
            if big { edit(a.lib, n, NSRange(location: 0, length: 0), "x") }
            await b.run(); await a.run()   // a has not fetched: a conflict
            await settle([a, b])
            for d in [a, b] { eq(d.lib.notes[0].title, "Shared"); eq(d.lib.notes[0].pinned, true) }
        }
    }

    await agroup("Sync: a deleted note leaves no text behind; a big one is not fetched to be deleted") {
        let d1 = tempDir()
        let server = FakeServer()
        let a = Device(server, dir: d1), b = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "my secret")
        await settle([a, b])
        edit(a.lib, n, NSRange(location: 0, length: 0), "x"); a.lib.flush()
        check(FileManager.default.fileExists(atPath: d1.appendingPathComponent("Base/\(n.id.uuidString).txt").path))
        a.lib.delete([n]); b.lib.delete(b.lib.notes); await b.run()
        await settle([a, b]); a.lib.flush()
        eq((try? FileManager.default.contentsOfDirectory(atPath: d1.appendingPathComponent("Base").path)) ?? [], []); check(a.sync.idle)
        let m = a.lib.newNote(); edit(a.lib, m, NSRange(location: 0, length: 0), "big"); await settle([a, b])
        server.fetched = []
        a.lib.delete([m]); await a.run()
        eq(server.fetched.count, 0, "only its tag is asked for"); eq(server.records.count, 0)
    }

    await agroup("Sync: a record that cannot be read is not a deleted one; hundreds at once") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "kept"); await settle([a, b])
        server.unreadable = [n.id]
        a.lib.delete([n]); await a.run()
        eq(server.records.count, 1); check(!a.sync.idle, "the delete waits")
        server.unreadable = []
        await settle([a, b]); eq(server.records.count, 0); eq(b.lib.notes.count, 0)
        for _ in 0..<450 { a.lib.newNote() }
        await settle([a, b]); eq(b.lib.notes.count, 450)
        a.lib.delete(a.lib.notes); await settle([a, b])
        eq(b.lib.notes.count, 0); eq(server.records.count, 0)
    }

    await agroup("Sync: killed between the text and sync.json, the edit still goes up and merges") {
        let d1 = tempDir()
        let server = FakeServer()
        var a: Device? = Device(server, dir: d1)
        let b = Device(server)
        let n = a!.lib.newNote(); edit(a!.lib, n, NSRange(location: 0, length: 0), "one\ntwo\nthree\n")
        await settle([a!, b]); a!.lib.flush()
        let before = try! Data(contentsOf: d1.appendingPathComponent("sync.json"))
        edit(a!.lib, n, NSRange(location: 0, length: 3), "ONE"); a!.lib.flush()
        try! before.write(to: d1.appendingPathComponent("sync.json"))   // as if the app had died before writing it
        a = nil
        edit(b.lib, b.lib.notes[0], NSRange(location: 8, length: 5), "THREE"); await b.run()
        let c = Device(server, dir: d1)
        await settle([c, b])
        eq(c.lib.notes.map(\.text), ["ONE\ntwo\nTHREE\n"]); eq(b.lib.notes.map(\.text), ["ONE\ntwo\nTHREE\n"])
    }

    await agroup("Sync: a text file gone or a broken list never overwrites iCloud") {
        let d1 = tempDir()
        let server = FakeServer()
        var a: Device? = Device(server, dir: d1)
        let b = Device(server)
        let n = a!.lib.newNote(); edit(a!.lib, n, NSRange(location: 0, length: 0), "whole text"); a!.lib.rename(n, to: "Named")
        await settle([a!, b])
        edit(a!.lib, n, NSRange(location: 0, length: 0), "x"); a!.lib.flush(); a = nil
        try! FileManager.default.removeItem(at: d1.appendingPathComponent("Notes/\(n.id.uuidString).txt"))
        var c: Device? = Device(server, dir: d1); await settle([c!, b])
        eq(c!.lib.notes.map(\.text), ["whole text"]); eq(b.lib.notes.map(\.text), ["whole text"])
        c!.lib.flush(); c = nil
        try! Data("{broken".utf8).write(to: d1.appendingPathComponent("notes.json"))
        let e = Device(server, dir: d1)
        edit(e.lib, e.lib.notes[0], NSRange(location: 0, length: 0), "y ")
        await settle([e, b])
        eq(e.lib.notes.map(\.title), ["Named"]); eq(b.lib.notes.map(\.title), ["Named"]); eq(b.lib.notes.map(\.text), ["y whole text"])
        e.lib.flush()
        check(try! FileManager.default.contentsOfDirectory(atPath: d1.path).contains { $0.hasPrefix("notes.unreadable") }, "the broken list is set aside")
    }

    await agroup("Sync: a big note that did not come down comes after a restart; a build without iCloud keeps the marks") {
        let d1 = tempDir()
        let server = FakeServer()
        let b = Device(server)
        var a: Device? = Device(server, dir: d1)
        await a!.run()
        let n = b.lib.newNote(); edit(b.lib, n, NSRange(location: 0, length: 0), "a long text"); await b.run()
        server.assetLimit = 3
        a!.sync.fetchNow(); await a!.run(); eq(a!.lib.notes.count, 0); a!.lib.flush(); a = nil
        server.assetLimit = .max
        a = Device(server, dir: d1); await a!.run()
        eq(a!.lib.notes.map(\.text), ["a long text"]); a!.lib.flush(); a = nil
        // The same folder in a build that has no iCloud.
        var plain: Library? = Library(store: Store(dir: d1))
        var none: Sync? = Sync(library: plain!, database: NoCloud()); none!.autorun = false; none!.anyFolder = true; none!.start(); await none!.run()
        edit(plain!, plain!.notes[0], NSRange(location: 0, length: 0), "here: "); plain!.flush(); none = nil; plain = nil
        edit(b.lib, n, NSRange(location: n.length, length: 0), ", there"); await b.run()
        a = Device(server, dir: d1); await settle([a!, b])
        eq(a!.lib.notes.map(\.text), ["here: a long text, there"]); eq(b.lib.notes.map(\.text), ["here: a long text, there"])
    }

    await agroup("Store: a failed write is kept, tried again, and never called synced") {
        let d1 = tempDir(), fm = FileManager.default
        let server = FakeServer()
        var a: Device? = Device(server, dir: d1)
        let n = a!.lib.newNote(); edit(a!.lib, n, NSRange(location: 0, length: 0), "old"); await settle([a!]); a!.lib.flush()
        let sync = d1.appendingPathComponent("sync.json"), text = d1.appendingPathComponent("Notes/\(n.id.uuidString).txt")
        let was = try! Data(contentsOf: sync)
        // As a full disk: nothing can be made in the folder of texts.
        try! fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: d1.appendingPathComponent("Notes").path)
        edit(a!.lib, n, NSRange(location: 3, length: 0), " new"); await a!.run(); a!.lib.flush()
        eq(a!.lib.trouble, "Not saved")
        eq(try! String(contentsOf: text, encoding: .utf8), "old"); eq(try! Data(contentsOf: sync), was, "sync.json waits for the text")
        try! fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d1.appendingPathComponent("Notes").path)
        a!.lib.flush()
        eq(a!.lib.trouble, nil)
        eq(try! String(contentsOf: text, encoding: .utf8), "old new", "written once there is room"); check(try! Data(contentsOf: sync) != was)
        // A pass that changes nothing writes nothing.
        a!.sync.fetchNow(); await a!.run(); a!.lib.flush()   // its own upload comes back, the token moves
        let stamp = { (try! fm.attributesOfItem(atPath: sync.path)[.systemFileNumber] as! NSNumber).intValue }
        let inode = stamp()
        for _ in 0..<3 { a!.sync.fetchNow(); await a!.run(); a!.lib.flush() }
        eq(stamp(), inode, "sync.json is not written again")
        a = nil
    }

    await agroup("Sync: a named wait and a full iCloud are waited out; a big note waits for a pause, not for ever") {
        let server = FakeServer()
        let a = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "x"); await a.run()
        a.sync.autorun = true; a.sync.delay = 0.02; a.sync.pollInterval = 0.05
        func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        server.failModify = [.retryAfter(1.5)]
        a.sync.setForeground(true)
        edit(a.lib, n, NSRange(location: 0, length: 0), "1"); await pause(0.6)
        let after = server.modifies
        edit(a.lib, n, NSRange(location: 0, length: 0), "2"); await pause(0.4)
        eq(server.modifies, after, "neither the poll nor a key cuts the wait short")
        for _ in 0..<30 where server.records[n.id]?.text != "21x" { await pause(0.1) }
        eq(server.records[n.id]?.text, "21x", "then it goes")
        let other = a.lib.newNote(); await pause(0.3)
        server.failModify = [.quotaExceeded]
        edit(a.lib, n, NSRange(location: 0, length: 0), "3"); await pause(0.5)
        let full = server.modifies
        edit(a.lib, n, NSRange(location: 0, length: 0), "4"); await pause(0.4)
        eq(server.modifies, full, "no upload while iCloud is full"); eq(a.lib.trouble, "Not in iCloud: its storage is full")
        a.lib.delete([other]); for _ in 0..<30 where server.records[n.id]?.text != "4321x" { await pause(0.1) }
        eq(server.records[other.id] == nil, true, "a delete goes"); eq(server.records[n.id]?.text, "4321x", "and makes room"); eq(a.lib.trouble, nil)
        a.sync.bigDelay = 0.8; a.sync.bigDelayMost = 1.6
        let big = String(repeating: "word ", count: 40_000)
        edit(a.lib, n, NSRange(location: 0, length: 0), big); await pause(0.1)
        let start = server.savedTexts
        for _ in 0..<8 { edit(a.lib, n, NSRange(location: 0, length: 0), "k"); await pause(0.08) }
        eq(server.savedTexts, start, "still typing")
        for _ in 0..<16 { edit(a.lib, n, NSRange(location: 0, length: 0), "k"); await pause(0.08) }
        check((1...3).contains(server.savedTexts - start), "gone within the most, not at every key: \(server.savedTexts - start)")
        edit(a.lib, n, NSRange(location: 0, length: 0), "z")
        a.sync.setForeground(false)
        a.sync.bigDelay = 60; edit(a.lib, n, NSRange(location: 0, length: 0), "z")
        check(await a.sync.sendNow(), "leaving sends at once"); eq(server.records[n.id]?.text?.hasPrefix("zz"), true)
        a.sync.autorun = false
    }

    await agroup("Second round: one bad file or record holds nothing else back") {
        let fm = FileManager.default, d1 = tempDir()
        let server = FakeServer()
        var a: Device? = Device(server, dir: d1)
        let b = Device(server)
        let n = a!.lib.newNote(), m = a!.lib.newNote()
        edit(a!.lib, n, NSRange(location: 0, length: 0), "n"); edit(a!.lib, m, NSRange(location: 0, length: 0), "m")
        await settle([a!, b]); a!.lib.flush()
        // One text file locked: a directory stands in its place.
        let path = d1.appendingPathComponent("Notes/\(n.id.uuidString).txt")
        try! fm.removeItem(at: path); try! fm.createDirectory(at: path.appendingPathComponent("x"), withIntermediateDirectories: true)
        edit(a!.lib, n, NSRange(location: 1, length: 0), "1"); edit(a!.lib, m, NSRange(location: 1, length: 0), "2"); a!.lib.rename(m, to: "Kept")
        a!.lib.flush()
        eq(try? String(contentsOf: d1.appendingPathComponent("Notes/\(m.id.uuidString).txt"), encoding: .utf8), "m2")
        check((try! String(contentsOf: d1.appendingPathComponent("notes.json"), encoding: .utf8)).contains("Kept"))
        try! fm.removeItem(at: path); a!.lib.flush()
        eq(try? String(contentsOf: path, encoding: .utf8), "n1"); eq(a!.lib.trouble, nil)
        // A deletion whose record cannot be asked for: the rest goes on, the note goes once it is known.
        await settle([a!, b])
        b.lib.delete(b.lib.notes.filter { $0.id == n.id }); await b.run()
        server.unreadable = [n.id]
        edit(a!.lib, m, NSRange(location: 0, length: 0), "x"); a!.sync.fetchNow(); await a!.run()
        eq(server.records[m.id]?.text, "xm2", "uploads go on"); check(a!.lib.contains(n))
        server.unreadable = []; await a!.run()
        check(!a!.lib.contains(n), "gone once its record is known to be")
        // A name that went up while its note was typed in does not win over a later one from elsewhere.
        a!.lib.rename(m, to: "Mine")
        server.afterModify = { edit(a!.lib, m, NSRange(location: 0, length: 0), "k") }
        a!.db.stopAfter = 1; await a!.run(); a!.db.stopAfter = .max
        b.sync.fetchNow(); await b.run(); b.lib.rename(b.lib.notes[0], to: "Theirs"); await b.run()
        await settle([a!, b]); eq(a!.lib.notes.map(\.title), ["Theirs"])
        // A new note sent, the answer lost, the app ended, the note deleted offline: it stays deleted.
        let s = a!.lib.newNote(); edit(a!.lib, s, NSRange(location: 0, length: 0), "secret")
        server.loseAnswer = true; await a!.run(); a!.lib.flush(); a = nil
        let c = Device(server, dir: d1)
        c.lib.delete(c.lib.notes.filter { $0.id == s.id })
        await settle([c, b]); eq(c.lib.notes.map(\.title), ["Theirs"]); eq(server.records.count, 1)
        // While a character is being composed another device's text waits, and nothing else does.
        c.lib.composing = { $0.id == m.id }
        edit(b.lib, b.lib.notes[0], NSRange(location: 0, length: 0), "far "); await b.run()
        let o = c.lib.newNote(); c.sync.fetchNow(); await c.run()
        check(!c.lib.note(id: m.id)!.text.hasPrefix("far")); check(server.records[o.id] != nil)
        c.lib.composing = { _ in false }; await c.run(); check(c.lib.note(id: m.id)!.text.hasPrefix("far"))
    }

    await agroup("Paste: pictures land in the order pasted, and in a note deleted meanwhile") {
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let n = a.lib.newNote(); edit(a.lib, n, NSRange(location: 0, length: 0), "ab"); await settle([a, b])
        let at = NSRange(location: 1, length: 0)
        let p = a.lib.beginPaste(in: n, replacing: at), q = a.lib.beginPaste(in: n, replacing: at), r = a.lib.beginPaste(in: n, replacing: at)
        a.lib.finishPaste(p, with: "1"); a.lib.finishPaste(r, with: "3"); a.lib.finishPaste(q, with: "2")
        eq(n.text, "a123b")
        await settle([a, b])
        let late = a.lib.beginPaste(in: n, replacing: NSRange(location: 5, length: 0))
        a.lib.delete([n]); a.lib.finishPaste(late, with: " picture"); a.lib.restore([n])
        await settle([a, b])
        eq(b.lib.notes.map(\.text), ["a123b picture"])
        // Attributes written over the whole paragraph do not move a waiting paste.
        let o = NotificationCenter.default.addObserver(forName: NSTextStorage.willProcessEditingNotification, object: n.storage, queue: nil) { _ in
            MainActor.assumeIsolated {
                a.lib.willSettle(n.storage)
                n.storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: NSRange(location: 0, length: n.storage.length))
            }
        }
        let w = a.lib.beginPaste(in: n, replacing: NSRange(location: 5, length: 0))
        edit(a.lib, n, NSRange(location: 0, length: 0), "x")
        eq(w.range, NSRange(location: 6, length: 0)); a.lib.cancelPaste(w)
        NotificationCenter.default.removeObserver(o)
    }
}

func card(_ text: String, points: CGFloat = 26) -> CGImage {
    let a = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: points), .foregroundColor: NSColor.black])
    let s = a.boundingRect(with: NSSize(width: 4000, height: 4000), options: [.usesLineFragmentOrigin]).size
    let size = NSSize(width: ceil(s.width) + 80, height: ceil(s.height) + 60)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
    a.draw(in: NSRect(x: 40, y: 30, width: s.width + 2, height: s.height + 2))
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}

@MainActor func testPaste() async {
    await agroup("Paste: files, text, rich text, PDF, colour, picture through Vision") {
        let pb = NSPasteboard(name: NSPasteboard.Name("merum-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        // Files as Finder copies them: URLs plus their names as strings; the paths win.
        pb.clearContents()
        let f1 = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), f2 = URL(fileURLWithPath: "/etc/hosts")
        pb.writeObjects([f1 as NSURL, f2 as NSURL])
        eq(Paste.content(of: pb), .text("/System/Library/CoreServices/Finder.app\n/etc/hosts"))
        pb.clearContents(); pb.setString("plain ✓ текст", forType: .string)
        eq(Paste.content(of: pb), .text("plain ✓ текст"))
        // Rich text with no plain string beside it.
        pb.clearContents()
        let rich = NSAttributedString(string: "bold words", attributes: [.font: NSFont.boldSystemFont(ofSize: 20), .link: URL(string: "https://example.com")!])
        pb.setData(try! rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]), forType: .rtf)
        eq(Paste.content(of: pb), .text("bold words"))
        pb.clearContents(); pb.setData(Data("<p>Hello <b>web</b> &amp; more</p>".utf8), forType: .html)
        if case .text(let s) = Paste.content(of: pb) { eq(s.trimmingCharacters(in: .whitespacesAndNewlines), "Hello web & more") } else { check(false, "html") }
        // A web link that is not a file.
        pb.clearContents(); pb.writeObjects([URL(string: "https://example.com/a?b=c")! as NSURL])
        // NSURL writes a string form too; either way the address comes out.
        eq(Paste.content(of: pb), .text("https://example.com/a?b=c"))
        // A colour from the colour panel.
        pb.clearContents(); pb.writeObjects([NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)])
        eq(Paste.content(of: pb), .text("#FF8000"))
        // A PDF with text.
        let pdfData = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 100)
        let ctx = CGContext(consumer: CGDataConsumer(data: pdfData)!, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSAttributedString(string: "PDF words", attributes: [.font: NSFont.systemFont(ofSize: 18)]).draw(at: NSPoint(x: 10, y: 40))
        NSGraphicsContext.restoreGraphicsState(); ctx.endPDFPage(); ctx.closePDF()
        pb.clearContents(); pb.setData(pdfData as Data, forType: .pdf)
        if case .text(let s) = Paste.content(of: pb) { check(s.contains("PDF words"), s) } else { check(false, "pdf") }
        // A screenshot straight to the clipboard: PNG only.
        let text = "Ещё вчера съёмка шла по плану\nThe quick brown fox jumps"
        let image = card(text)
        pb.clearContents()
        pb.setData(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!, forType: .png)
        guard case .image(let got) = Paste.content(of: pb) else { check(false, "image"); return }
        eq(got.width, image.width)
        let t = Date()
        let read = await Paste.recognize(got)
        print("    Vision read the card in \(ms(t)) (the first time includes Vision's model preparation)")
        eq(read, text)
        let t2 = Date(); _ = await Paste.recognize(got); print("    again: \(ms(t2))")
        // ⌘V held down on one copy: one decode (the same CGImage each time) and one Vision reading for all of them at
        // once, each paste still getting the text (stress matrix 2026-11-27: 205 readings at once, 190 MB → 2.6 GB).
        if case .image(let same) = Paste.content(of: pb) { check(same === got, "one decode per copy") } else { check(false, "image again") }
        let t3 = Date()
        let many = await withTaskGroup(of: String.self) { g in
            for _ in 0..<50 { g.addTask { await Paste.recognize(got) } }
            var all: [String] = []; for await s in g { all.append(s) }; return all
        }
        print("    50 at once: \(ms(t3))")
        eq(many, Array(repeating: text, count: 50))
        // A picture with no text: nothing to put in.
        eq(await Paste.recognize(card(" ")), "")
        // HTML is read offline: nothing it names is fetched (a listener counts any connection).
        let listener = try! NWListener(using: .tcp, on: .any)
        final class Count: @unchecked Sendable { var n = 0 }
        let hits = Count()
        listener.newConnectionHandler = { c in hits.n += 1; c.cancel() }
        listener.start(queue: .global())
        for _ in 0..<100 where listener.port == nil || listener.port!.rawValue == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        let port = listener.port!.rawValue
        let page = """
            <!DOCTYPE html><html><head><title>T</title><link rel=stylesheet href="http://127.0.0.1:\(port)/a.css">
            <style>body{background:url(http://127.0.0.1:\(port)/bg.png)} @import url(http://127.0.0.1:\(port)/b.css);</style>
            <script src="http://127.0.0.1:\(port)/s.js"></script></head>
            <body><h1>Title &amp; more</h1><p>Hello   <b>web</b>&nbsp;page.<br>Line&#160;two &#x2014; &laquo;ok&raquo;</p>
            <img src="http://127.0.0.1:\(port)/x.png" srcset="http://127.0.0.1:\(port)/y.png 2x"><!-- a comment -->
            <ul><li>one</li><li>two</li></ul><ol start="3"><li>three</li><li>four</li></ol>
            <table><tr><td>a</td><td>b</td></tr><tr><td>c</td><td>d</td></tr></table>
            <pre>  keep   spaces
            here</pre><iframe src="http://127.0.0.1:\(port)/f.html"></iframe><video src="http://127.0.0.1:\(port)/v.mp4"></video></body></html>
            """
        pb.clearContents(); pb.setData(Data(page.utf8), forType: .html)
        guard case .text(let got) = Paste.content(of: pb) else { check(false, "html"); return }
        let archive = try! PropertyListSerialization.data(fromPropertyList: ["WebMainResource": ["WebResourceData": Data(page.utf8),
            "WebResourceURL": "http://127.0.0.1:\(port)/", "WebResourceMIMEType": "text/html"]], format: .binary, options: 0)
        pb.clearContents(); pb.setData(archive, forType: NSPasteboard.PasteboardType("com.apple.webarchive"))
        eq(Paste.content(of: pb), .text(got), "a web archive reads as its page")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        eq(hits.n, 0, "no connection made")
        listener.cancel()
        eq(got, "Title & more\nHello web page.\nLine two — «ok»\n• one\n• two\n3. three\n4. four\na\tb\nc\td\n  keep   spaces\nhere")
        // Something with no text form at all.
        pb.clearContents(); pb.setData(Data([0xFF, 0x00, 0xFE]), forType: NSPasteboard.PasteboardType("com.example.binary"))
        eq(Paste.content(of: pb), nil)
    }
}

/// A PNG that declares w x h one-bit grey pixels, all black, built without ever holding them: a few KB that decode to
/// w x h bytes or more (the security pass's «small PNG declaring 30 000 x 30 000»).
func declaredPNG(_ w: Int, _ h: Int) -> Data {
    func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
    func crc(_ d: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in d { c ^= UInt32(b); for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 } }
        return ~c
    }
    func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] { let t = Array(type.utf8); return be(UInt32(body.count)) + t + body + be(crc(t + body)) }
    // Each row: filter byte 0 and (w + 7) / 8 zero bytes, deflated by zlib 64 rows at a time.
    let row = (w + 7) / 8 + 1
    var s = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                               src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
    compression_stream_init(&s, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
    defer { compression_stream_destroy(&s) }
    let zeros = [UInt8](repeating: 0, count: row * 64)
    var deflated: [UInt8] = [], buf = [UInt8](repeating: 0, count: 1 << 16), left = h
    zeros.withUnsafeBufferPointer { z in
        repeat {
            let n = min(left, 64); left -= n
            s.src_ptr = z.baseAddress!; s.src_size = n * row
            let flags = left == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            var status: compression_status
            repeat {
                status = buf.withUnsafeMutableBufferPointer { b in s.dst_ptr = b.baseAddress!; s.dst_size = b.count; return compression_stream_process(&s, flags) }
                deflated += buf[0..<(buf.count - s.dst_size)]
            } while s.src_size > 0 || (left == 0 && status == COMPRESSION_STATUS_OK)
        } while left > 0
    }
    // zlib's wrapper around the raw deflate stream: header, and Adler-32 of all-zero data (a = 1, b = length).
    let adler = 1 | UInt32(UInt64(row) * UInt64(h) % 65521) << 16
    return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", be(UInt32(w)) + be(UInt32(h)) + [1, 0, 0, 0, 0])
                + chunk("IDAT", [0x78, 0x01] + deflated + be(adler)) + chunk("IEND", []))
}

@MainActor func testBigPictures() async {
    group("Paste: a picture beside rich text that holds only it; HTML the browsers let through") {
        let pb = NSPasteboard(name: .init("merum-test-\(UUID().uuidString)")); defer { pb.releaseGlobally() }
        let png = NSBitmapImageRep(cgImage: card("Copied")).representation(using: .png, properties: [:])!
        pb.clearContents()
        pb.setData(Data("<meta charset='utf-8'><img src=\"https://example.com/a.png\"/>".utf8), forType: .html)
        pb.setData(png, forType: .png)
        if case .image? = Paste.content(of: pb) { check(true) } else { check(false, "Chrome's Copy Image gives the picture") }
        func h(_ s: String) -> String { HTMLText.text(Data(s.utf8)) }
        eq(h("<head><meta charset=utf-8><title>T</title><body><p>Hello"), "Hello", "no </head>")
        eq(h("<script>if (a<b) { s = \"it's\" }</script><p>Hello</p>"), "Hello")
        eq(h("<style>a > b { }</STYLE><p>Hello</p>"), "Hello")
        eq(h("<p title=it's>One</p><p>Two</p>"), "One\nTwo")
        eq(h("<p title=\"a > b\" class='x'>One</p>"), "One")
        eq(h("<p>1 < 2 and 3 > 2</p><p>x <3</p>"), "1 < 2 and 3 > 2\nx <3")
        eq(h("<head><title>T</title><p>Hello"), "Hello", "neither </head> nor <body>")
        eq(h("<head><script>var a=\"<body>\"; more()</script><style>p > a {}</style><title>T</title></head><body>B"), "B")
        // Rich text with no words and no picture beside it: nothing, never its source.
        pb.clearContents(); pb.setData(Data("<img src=x>".utf8), forType: .html)
        check(Paste.content(of: pb) == nil, "markup is not pasted as text")
        eq(h("<head><title>x</title></head><body>B<!-- c > d -->C</body>"), "BC")
    }

    await agroup("Paste: a picture is read at most at 40 M pixels; one declaring over 100 M is not decoded") {
        let pb = NSPasteboard(name: NSPasteboard.Name("merum-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        // Declares 900 M pixels in 109 KB: not decoded at all, by the bytes or by NSImage, and nothing goes in.
        let bomb = declaredPNG(30_000, 30_000)
        check(bomb.count < 200_000, "\(bomb.count) bytes")
        let before = footprintMB()
        if case .tooBig = Paste.picture(bomb) {} else { check(false, "30 000 x 30 000 is too big") }
        eq(Paste.cgImage(bomb) == nil, true)
        pb.clearContents(); pb.setData(bomb, forType: .png)
        eq(Paste.content(of: pb), nil, "nothing reads as text")
        check(footprintMB() - before < 100, "not decoded: \(Int(footprintMB() - before)) MB more")
        // 81 M declared: a copy reduced to 40 M, the aspect kept.
        guard let reduced = Paste.cgImage(declaredPNG(9_000, 9_000)) else { check(false, "9 000 x 9 000 decodes"); return }
        check(reduced.width * reduced.height <= Recognition.maxPixels && reduced.width * reduced.height > Recognition.maxPixels * 99 / 100,
              "\(reduced.width) x \(reduced.height)")
        eq(reduced.width, reduced.height)
        let wide = Paste.cgImage(declaredPNG(16_000, 3_000))!
        check(wide.width * wide.height <= Recognition.maxPixels, "\(wide.width) x \(wide.height)")
        check(abs(Double(wide.width) / Double(wide.height) - 16.0 / 3) < 0.01, "aspect \(wide.width) x \(wide.height)")
        // The upscale for Vision never grows a picture past the limit; a small one still gets its 1.5x.
        let up = Recognition.upscaled(reduced, 1.5)
        check(up.width * up.height <= Recognition.maxPixels, "upscaled \(up.width) x \(up.height)")
        let x = card("x"), small = Recognition.upscaled(x, 1.5)
        check(abs(Double(small.width) - Double(x.width) * 1.5) <= 1, "\(x.width) → \(small.width)")
        // A real picture over the limit (48 M, 8 000 x 6 000, text in it) pasted as PNG: read reduced, its text found.
        let text = "Merum reads it smaller"
        let ctx = CGContext(data: nil, width: 8_000, height: 6_000, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 8_000, height: 6_000))
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 400), .foregroundColor: NSColor.black])
            .draw(at: NSPoint(x: 300, y: 2_800))
        NSGraphicsContext.restoreGraphicsState()
        let png = NSMutableData()
        let dest = CGImageDestinationCreateWithData(png as CFMutableData, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
        pb.clearContents(); pb.setData(png as Data, forType: .png)
        guard case .image(let got) = Paste.content(of: pb) else { check(false, "the big picture pasted"); return }
        check(got.width * got.height <= Recognition.maxPixels && got.width > 7_000, "\(got.width) x \(got.height)")
        let t = Date()
        let read = await Paste.recognize(got)
        print("    Vision read the 48 M picture reduced to \(got.width) x \(got.height) in \(ms(t))")
        eq(read, text)
    }
}

// MARK: Line breaks

/// Every kind of break a text can carry: LF, CR LF, CR, U+2028, U+2029, NEL, vertical tab, form feed.
let allBreaks = "LF\nCRLF\r\nCR\rLS\u{2028}PS\u{2029}NEL\u{85}VT\u{0B}FF\u{0C}end"

/// What a plain text view of the system's keeps from a pasteboard (TextEdit in plain-text mode): the reference.
@MainActor func systemPlainPaste(_ pb: NSPasteboard) -> String? {
    let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
    tv.isRichText = false
    tv.importsGraphics = false
    return tv.readSelection(from: pb) ? tv.string : nil
}

/// Line breaks must behave as in Apple's own apps: Merum keeps what the system's text system keeps, invents none and
/// loses none (the owner's rule, 2026-12-02). The reference is a plain NSTextView reading the same pasteboard.
@MainActor func testLineBreaks() async {
    await agroup("Line breaks: paste keeps what a system text view keeps; store and sync keep every break") {
        _ = NSApplication.shared
        let pb = NSPasteboard(name: NSPasteboard.Name("merum-test-\(UUID().uuidString)"))
        @MainActor func same(_ what: String, line: Int = #line) {
            guard case .text(let got)? = Paste.content(of: pb) else { check(false, "\(what): no text", line: line); return }
            eq(got, systemPlainPaste(pb) ?? "<refused>", what, line: line)
        }
        // Plain text with each kind of break, alone and all together.
        for b in ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{0B}", "\u{0C}"] {
            pb.clearContents(); pb.setString("a\(b)b", forType: .string)
            eq(Paste.content(of: pb), .text("a\(b)b"), "kept as it came")
            same("plain \(b.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        pb.clearContents(); pb.setString(allBreaks, forType: .string); same("all breaks")
        eq(Paste.content(of: pb), .text(allBreaks))
        // Several text items: AppKit's own string of the pasteboard (one per line), as TextEdit pastes them.
        pb.clearContents()
        pb.writeObjects(["one", "two\n", "three"].map { t -> NSPasteboardItem in let i = NSPasteboardItem(); i.setString(t, forType: .string); return i })
        same("several items")
        // A web page copied in Safari: the browser's own plain text beside HTML, RTF and a web archive; the plain text wins.
        let page = "<p>First para, a long line a browser wraps softly.</p><p>Second<br>after br</p><div>d1</div><div>d2</div><ul><li>i1</li><li>i2</li></ul>"
        let safariPlain = "First para, a long line a browser wraps softly.\n\nSecond\nafter br\n\nd1\nd2\ni1\ni2"
        let pageRTF = try! NSAttributedString(data: Data("<p>First</p>".utf8), options: [.documentType: NSAttributedString.DocumentType.html], documentAttributes: nil)
        pb.clearContents()
        pb.setString(safariPlain, forType: .string)
        pb.setData(Data(page.utf8), forType: .html)
        pb.setData(pageRTF.rtf(from: NSRange(location: 0, length: pageRTF.length))!, forType: .rtf)
        same("Safari: plain + HTML + RTF")
        eq(Paste.content(of: pb), .text(safariPlain))
        // Telegram Desktop (Qt): UTF-8 plain text beside Mac Roman text with CR and its own field types.
        pb.clearContents()
        pb.setString("line1\nline2\n\nline4", forType: .string)
        pb.setData(Data("line1\rline2\r\rline4".utf8), forType: NSPasteboard.PasteboardType("com.apple.traditional-mac-plain-text"))
        pb.setData(Data("line1\nline2\n\nline4".utf8), forType: NSPasteboard.PasteboardType("application/x-td-field-text"))
        same("Telegram Desktop"); eq(Paste.content(of: pb), .text("line1\nline2\n\nline4"))
        // TextEdit or Notes (rich): RTF beside the plain string; the plain string keeps CR LF and U+2028 as they were.
        let rich = NSAttributedString(string: "Para one\nPara two\u{2028}soft line\r\nCRLF line\u{2029}after PS",
                                      attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let rtf = rich.rtf(from: NSRange(location: 0, length: rich.length))!
        pb.clearContents(); pb.setData(rtf, forType: .rtf); pb.setString(rich.string, forType: .string)
        same("RTF + plain"); eq(Paste.content(of: pb), .text(rich.string))
        // RTF alone: the text the system's RTF reader makes of it (the pasteboard and the text view read it the same).
        pb.clearContents(); pb.setData(rtf, forType: .rtf); same("RTF only")
        // A scan of three pages: every page's text, in order.
        let scan = NSMutableData()
        var sheet = CGRect(x: 0, y: 0, width: 400, height: 200)
        let sc = CGContext(consumer: CGDataConsumer(data: scan)!, mediaBox: &sheet, nil)!
        for w in ["Alpha", "Bravo", "Charlie"] { sc.beginPDFPage(nil); sc.draw(card(w, points: 40), in: sheet); sc.endPDFPage() }
        sc.closePDF()
        if case .scan(let s)? = Paste.pdf(scan as Data) {
            let t = await s.text()
            check(t.contains("Alpha") && t.contains("Charlie") && t.range(of: "Alpha")!.lowerBound < (t.range(of: "Bravo")?.lowerBound ?? t.startIndex), "every page: \(t)")
        } else { check(false, "a scan of several pages") }
        // A PDF: PDFKit's text, a break at every line end as PDFKit (Preview, Notes) has it; nothing joined.
        let pv = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        pv.string = "A long paragraph that wraps over several lines in the PDF because the page is narrow.\nSecond paragraph."
        let pdfData = pv.dataWithPDF(inside: pv.bounds)
        let doc = PDFDocument(data: pdfData)!
        let pdfKit = doc.selectionForEntireDocument!.string!
        check(pdfKit.components(separatedBy: "\n").count > 2, "PDFKit breaks the wrapped lines: \(pdfKit)")
        pb.clearContents(); pb.setString(pdfKit, forType: .string); same("PDFView copy")
        pb.clearContents(); pb.setData(pdfData, forType: .pdf)
        eq(Paste.content(of: pb), .text(doc.string!), "a PDF's own text, PDFKit's breaks")

        // Copy of several selected ranges: NSTextView's own copy in a laid-out view joins them by line breaks, and
        // NoteTextView.copy (mac/editor.swift) does the same; checked here so a change in AppKit shows up.
        do {
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)); tv.isRichText = false
            tv.string = "alpha beta gamma"
            tv.layoutManager!.ensureLayout(for: tv.textContainer!)
            tv.selectedRanges = [NSValue(range: NSRange(location: 0, length: 5)), NSValue(range: NSRange(location: 11, length: 5))]
            pb.clearContents(); check(tv.writeSelection(to: pb, types: tv.writablePasteboardTypes), "AppKit wrote the selection")
            eq(pb.string(forType: .string), "alpha\ngamma", "AppKit's join of several ranges")
        }

        // The store keeps every break byte for byte, through a save and a load.
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id: UUID
        do {
            let lib = Library(store: Store(dir: dir))
            let n = lib.newNote(); id = n.id
            edit(lib, n, NSRange(location: 0, length: 0), allBreaks, .paste)
            lib.flush()
        }
        let onDisk = try! Data(contentsOf: dir.appendingPathComponent("Notes/\(id.uuidString).txt"))
        eq(onDisk, Data(allBreaks.utf8), "UTF-8 on disk, nothing normalised")
        eq(Library(store: Store(dir: dir)).note(id: id)?.text, allBreaks, "loaded back")
        eq(Store.decode(Store.utf8(allBreaks as NSString)) as String, allBreaks)
        // A CloudKit record: the text as a String field, archived and read back as CloudKit's client does.
        let rec = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: id.uuidString))
        rec["text"] = allBreaks as NSString
        rec["title"] = "T" as NSString
        let archived = try! NSKeyedArchiver.archivedData(withRootObject: rec, requiringSecureCoding: true)
        let back = try! NSKeyedUnarchiver.unarchivedObject(ofClass: CKRecord.self, from: archived)!
        eq(CloudKitDatabase.note(back)?.text as String?, allBreaks, "record field")
        // A big text goes as a file (UTF-8, read with Store.decode).
        let asset = FileManager.default.temporaryDirectory.appendingPathComponent("merum-test-\(UUID().uuidString).txt")
        try! Store.utf8(allBreaks as NSString).write(to: asset)
        defer { try? FileManager.default.removeItem(at: asset) }
        rec["text"] = "" as NSString; rec["textAsset"] = CKAsset(fileURL: asset)
        eq(CloudKitDatabase.note(rec)?.text as String?, allBreaks, "record asset")
        // Two devices: typed on one, the same characters on the other; an edit on each merges without touching a break.
        let server = FakeServer()
        let a = Device(server), b = Device(server)
        let na = a.lib.newNote()
        edit(a.lib, na, NSRange(location: 0, length: 0), allBreaks)
        await settle([a, b])
        eq(b.lib.notes.first?.text, allBreaks, "synced")
        let nb = b.lib.notes[0]
        edit(a.lib, na, NSRange(location: 0, length: 0), "A\r\n")
        edit(b.lib, nb, NSRange(location: nb.length, length: 0), "\u{2028}B")
        await settle([a, b])
        eq(na.text, "A\r\n" + allBreaks + "\u{2028}B", "merged on A"); eq(nb.text, na.text, "merged on B")
    }
}

// MARK: what a search shows

@MainActor func testFound() {
    group("Found: the first match, any case and accents, and a row's worth of text around it") {
        func row(_ q: String, _ s: String) -> String? {
            let t = s as NSString
            return Found.first(q, in: t).map { Found.line(at: $0, in: t) }
        }
        eq(row("absent", "some text"), nil)
        eq(row("some", "some text"), "some text", "at the very start")
        eq(row("TÉXT", "Some  text,\n\tand more"), "Some text, and more", "near its start the line is whole, then goes on folded")
        eq(row("rate", "Bank:\nour rate is 41.5"), "our rate is 41.5", "the match's own line, not the note's first")
        eq(row("dentist", "call the plumber, then the dentist about Friday"), "…then the dentist about Friday", "far in: a word or two before")
        eq(row("dentist", "0123456789\n01234567890123dentist"), "01234567890123dentist", "a line that begins exactly at the reach is not cut")
        eq(row("dentist", "0123456789 01234567890123dentist"), "…01234567890123dentist")
        eq(row("zebra", "https://example.com/a/very/long/path/zebra.html"), "…ery/long/path/zebra.html", "inside one long word")
        eq(row("x", String(repeating: "👍🏽", count: 9) + "x"), "…" + String(repeating: "👍🏽", count: 4) + "x", "no character is cut in half")
        eq(row("ночь", "Добрый день\nДобрая ночь"), "Добрая ночь")
        let long = String(repeating: "a", count: 3_000_000) + "needle" + String(repeating: "b", count: 3_000_000)
        eq(row("needle", long)?.count, 1 + Found.lead + 6 + Found.tail, "one line of millions: only a row's worth is read")
        var g = SystemRandomNumberGenerator()
        let pool = Array("ab ё👍🏽\n\r\te\u{301}x")
        for _ in 0..<2000 {
            let s = String((0..<Int.random(in: 1...60, using: &g)).map { _ in pool.randomElement(using: &g)! })
            if let r = row("x", s) { check(r.contains("x") && !r.contains("\n") && !r.contains("\u{FFFD}"), s.debugDescription) }
        }
    }
}

// MARK: the search

@MainActor func testSearch() {
    group("Search: every word in any order, name and text together, the other keyboard when nothing is found") {
        let notes: [(Int, String, NSString)] = [
            (1, "Trip", "Flight to Lisbon on Friday, hotel Aurora"), (2, "Bills", "rent, water; the Lisbon flat"),
            (3, "Привет", "Встреча в пятницу: звонок врачу"), (4, "Ідеї", "їжак і пісня"), (5, "Merum", ""),
        ]
        func ids(_ q: String) -> [Int] { Search(q).find(in: notes).sorted() }
        func at(_ q: String, _ id: Int) -> String? {
            let n = notes[id - 1]
            return Search(q).place(title: n.1, text: n.2).map { n.2.substring(with: $0) }
        }
        eq(ids("lisbon"), [1, 2]); eq(ids("  FRIDAY   lisbon "), [1], "any order, spaces and case")
        eq(ids("lisbon rome"), [], "every word, not any"); eq(ids("trip hotel"), [1], "one word in the name, one in the text")
        eq(ids(""), []); eq(ids(" \n"), []); check(Search(" ").isEmpty)
        eq(at("to Lisbon", 1), "to Lisbon", "the words as typed first"); eq(at("hotel lisbon", 1), "Lisbon", "else the longest word")
        eq(at("trip", 1), nil, "only in the name: the note opens as always"); eq(at("trip hotel", 1), "hotel")
        eq(ids("ghbdtn"), [3], "привет typed in English"); eq(ids("dhfxe pdjyjr"), [3], "врачу звонок")
        eq(ids(",jkm"), [], "боль"); eq(ids("ьукгь"), [5], "merum typed in Russian"); eq(ids("дшыищт"), [1, 2], "lisbon")
        eq(ids("]frsd"), [], "no such word on any keyboard"); eq(ids("]ber"), [], "їжук is not there"); eq(ids("];fr"), [4], "їжак typed in English")
        eq(at("];fr", 4), "їжак")
        eq(Search.otherKeyboard("flight рейс"), [], "letters of both: as typed only"); eq(Search.otherKeyboard("42"), [])
        eq(Search.otherKeyboard("s"), ["ы", "і"], "Russian, then Ukrainian")
        let t = "ab a b ab" as NSString
        eq(Array(Search("b a").places(title: "", text: t)).map(\.location), [1, 5], "the words as typed, where they stand so")
        eq(Array(Search("b zz").places(title: "zz", text: t)).map(\.location), [1, 5, 8])
        // One word: found exactly where the old search found it.
        var g = SystemRandomNumberGenerator()
        let pool = Array("abé ЙйЁе\n1👍🏽e\u{301}")
        func word(_ n: Int) -> String { String((0..<n).map { _ in pool.randomElement(using: &g)! }) }
        let opts: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        for _ in 0..<3000 {
            let text = word(Int.random(in: 0...30, using: &g)) as NSString, q = word(Int.random(in: 1...3, using: &g))
            guard !q.contains(where: \.isWhitespace) else { continue }
            let old = text.range(of: q, options: opts), s = Search(q)
            if old.location != NSNotFound {
                check(s.place(title: "", text: text) == old, "\(q.debugDescription) in \((text as String).debugDescription)")
                var all: [NSRange] = [], from = 0
                while case let r = text.range(of: q, options: opts, range: NSRange(location: from, length: text.length - from)),
                      r.location != NSNotFound { all.append(r); from = NSMaxRange(r) }
                eq(Array(s.places(title: "", text: text)), all)
            }
        }
        let big = (String(repeating: "Война и мир, том первый. ", count: 400_000) + "конец") as NSString
        let start = Date()
        eq(Search("конец мир война").find(in: [(1, "Book", big)]), [1])
        print("    three words in 10 M characters in \(ms(start))")
    }
}

// MARK: Facts and a paste that waits

/// The counter as it stood in mac/facts.swift before it moved here, to prove the shared one counts the same.
func oldFacts(_ s: String) -> (Int, Int, Int) {
    var chars = 0, words = 0, inWord = false
    for ch in s {
        chars += 1
        let w = ch.isLetter || ch.isNumber
        if w && !inWord { words += 1 }
        inWord = w || (inWord && (ch == "-" || ch == "'" || ch == "’"))
    }
    var cyr = 0, other = 0
    for u in s.unicodeScalars { if (0x0400...0x04FF).contains(u.value) { cyr += 1 } else { other += 1 } }
    return (chars, words, Facts.roundUp(Double(cyr) / 2.8 + Double(other) / 4))
}

@MainActor func testFacts() async {
    await agroup("Facts: same counts as before, lines, off the main thread, cancellable") {
        let f = Facts("Hello, world! It's a well-known fact: 42.")
        eq(f.characters, 41); eq(f.words, 7)
        eq(Facts("").line, "0 characters · 0 words · ≈\u{00A0}0 tokens")
        eq(Facts("a").lines, ["1 Character", "1 Word", "≈\u{00A0}1 Token"])
        eq(Facts("e\u{301}👍🏽 щ").characters, 4, "what a person sees as one character counts once")
        eq(Facts.roundUp(2416), 2450); eq(Facts.roundUp(19941), 20000)
        let part = await Facts.of(selection: ["well-known" as NSString, "fact" as NSString, "Привет" as NSString])
        eq(part.map { [$0.characters, $0.words, $0.tokens] }, [20, 3, 6], "the pieces of a selection: each ends its own word")
        eq(part?.line, "Selected: 20 characters · 3 words · ≈\u{00A0}6 tokens")
        eq(part?.lines, ["Selected: 20 Characters", "3 Words", "≈\u{00A0}6 Tokens"])
        check(part != Facts(characters: 20, words: 3, tokens: 6), "a selection's counts are not the note's, even when equal")
        var g = SystemRandomNumberGenerator()
        let pool = Array("abc Привет 'ё-’ 12 😀👍🏽\n\te\u{301}")
        for _ in 0..<500 {
            let s = String((0..<Int.random(in: 0...80, using: &g)).map { _ in pool.randomElement(using: &g)! })
            let a = Facts(s), b = oldFacts(s)
            check(a.characters == b.0 && a.words == b.1 && a.tokens == b.2, s.debugDescription)
        }
        let big = try! String(contentsOf: benchDir.appendingPathComponent("ten-million.txt"), encoding: .utf8) as NSString
        var t = Date()
        let facts = await Facts.of(big)
        print("    10 M characters counted off the main thread in \(ms(t)): \(facts?.line ?? "nil")")
        let o = oldFacts(big as String)
        eq(facts.map { [$0.characters, $0.words, $0.tokens] }, [o.0, o.1, o.2])
        t = Date()
        let task = Task { await Facts.of(big) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        let cancelled = await task.value
        eq(cancelled, nil, "a newer count was asked for: given up"); print("    cancelled after \(ms(t))")
    }

    await agroup("A paste that waits for Vision: its place, its note, one undo step") {
        let lib = Library(); let um = lib.history.undoManager
        let a = lib.newNote(); endEvent()
        let b = lib.newNote(); endEvent()
        edit(lib, b, NSRange(location: 0, length: 0), "hello world"); endEvent()
        lib.history.breakTyping()
        let p = lib.beginPaste(in: b, replacing: NSRange(location: 5, length: 0))
        edit(lib, b, NSRange(location: 0, length: 0), "AB"); endEvent()          // typed before its place
        lib.history.breakTyping()
        edit(lib, b, NSRange(location: 7, length: 0), "X"); endEvent()           // typed at its place, after it in time
        lib.history.breakTyping()
        edit(lib, b, NSRange(location: b.length, length: 0), "!"); endEvent()   // typed after it
        eq(b.text, "ABhelloX world!")
        let r = lib.finishPaste(p, with: "[OCR]")
        eq(b.text, "ABhello[OCR]X world!"); eq(r, NSRange(location: 7, length: 5))
        eq(um.undoActionName, "Paste")
        um.undo(); eq(b.text, "ABhelloX world!", "one step")
        um.redo(); eq(b.text, "ABhello[OCR]X world!")
        // Over a selection: replaced if untouched, kept if edited meanwhile.
        let q = lib.beginPaste(in: b, replacing: NSRange(location: 0, length: 2))
        lib.finishPaste(q, with: "ab"); eq(b.text, "abhello[OCR]X world!")
        let q2 = lib.beginPaste(in: b, replacing: NSRange(location: 0, length: 2))
        lib.history.breakTyping()
        edit(lib, b, NSRange(location: 1, length: 0), "Z"); endEvent()
        lib.finishPaste(q2, with: "P"); eq(b.text, "PaZbhello[OCR]X world!", "edited selection: nothing removed")
        // The empty note it goes into is not dropped while it waits.
        let p2 = lib.beginPaste(in: a, replacing: NSRange(location: 0, length: 0))
        lib.lastOpen = b.id
        lib.leave(a); check(lib.contains(a), "kept while the paste waits")
        lib.finishPaste(p2, with: "late text"); eq(a.text, "late text")
        // A picture with no text: nothing goes in, and the spared empty note goes as it would have.
        let c = lib.newNote(); endEvent()
        let p3 = lib.beginPaste(in: c, replacing: NSRange(location: 0, length: 0))
        lib.leave(c); check(lib.contains(c))
        eq(lib.finishPaste(p3, with: ""), nil); check(!lib.contains(c), "then dropped")
        // Deleted meanwhile: the text goes in anyway, and undoing the delete brings both back.
        let p4 = lib.beginPaste(in: a, replacing: NSRange(location: 0, length: 0))
        lib.delete([a]); endEvent()
        lib.finishPaste(p4, with: ">> ")
        um.undo(); check(lib.contains(a)); eq(a.text, ">> late text")
        // The real thing: a screenshot read by Vision while the person types on.
        let text = "Pasted while typing"
        let task = Task { await lib.paste(.image(card(text)), into: b, replacing: NSRange(location: 0, length: 0)) }
        lib.history.breakTyping()
        for _ in 0..<5 { await Task.yield(); edit(lib, b, NSRange(location: 0, length: 0), "t"); endEvent() }
        let range = await task.value
        check(b.text.hasPrefix(text + "ttttt"), "typed during the read, after the paste in time: \(b.text.prefix(40))")
        um.undo(); check(b.text.hasPrefix("ttttt"), "the paste undone in one step")
        check(range != nil)
    }
}

// MARK: speed

@MainActor func bench() {
    print("bench (\(ProcessInfo.processInfo.processorCount) cores)")
    print(String(format: "  memory at start: %.0f MB", footprintMB()))
    for name in ["war-and-peace", "ten-million"] {
        let data = try! Data(contentsOf: benchDir.appendingPathComponent("\(name).txt"))
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try! FileManager.default.createDirectory(at: dir.appendingPathComponent("Notes"), withIntermediateDirectories: true)
        let id = UUID()
        try! data.write(to: dir.appendingPathComponent("Notes/\(id.uuidString).txt"))
        let m0 = footprintMB()
        var t = Date()
        let lib = Library(store: Store(dir: dir))
        let loadTime = ms(t)
        let n = lib.note(id: id)!
        let m1 = footprintMB()
        print("  \(name): \(n.length) UTF-16 units, \(data.count) bytes")
        print("    load (read, decode, storage): \(loadTime); memory +\(Int(m1 - m0)) MB")
        t = Date(); _ = n.textSnapshot; print("    snapshot on the main thread: \(ms(t))")
        edit(lib, n, NSRange(location: n.length / 2, length: 0), "x")
        t = Date(); lib.flush(); print("    save (snapshot + UTF-8 + atomic write): \(ms(t))")
        // Typing in the middle of the big text through the history.
        var times: [Double] = []
        for i in 0..<200 {
            let s = Date(); edit(lib, n, NSRange(location: n.length / 2 + i, length: 0), "y"); times.append(Date().timeIntervalSince(s) * 1000)
        }
        endEvent()
        times.sort()
        print(String(format: "    keystroke through History + storage, median %.3f ms, max %.3f ms", times[100], times.last!))
        lib.history.breakTyping()
        t = Date(); edit(lib, n, NSRange(location: 0, length: n.length), "", .cut); endEvent(); print("    ⌘A ⌘X recorded: \(ms(t))")
        t = Date(); lib.history.undoManager.undo(); print("    undo of that: \(ms(t))")
        t = Date(); lib.history.undoManager.redo(); lib.history.undoManager.undo(); print("    redo + undo: \(ms(t))")
        let base = n.textSnapshot
        let mid = base.length / 2
        let local = base.replacingCharacters(in: NSRange(location: base.length / 10, length: 5), with: "LOCAL") as NSString
        let remote = base.replacingCharacters(in: NSRange(location: base.length * 9 / 10, length: 5), with: "REMOTE") as NSString
        t = Date(); _ = Diff.minimalReplacement(from: base, to: local); print("    minimal replacement: \(ms(t))")
        t = Date(); let merged = Merge.threeWay(base: base, local: local, remote: remote); print("    three-way merge, edits far apart: \(ms(t))")
        check(merged.range(of: "LOCAL").location != NSNotFound && merged.range(of: "REMOTE").location != NSNotFound)
        let l2 = base.replacingCharacters(in: NSRange(location: mid, length: 3), with: "L") as NSString
        let r2 = base.replacingCharacters(in: NSRange(location: mid + 1, length: 3), with: "R") as NSString
        t = Date(); let m2 = Merge.threeWay(base: base, local: l2, remote: r2); print("    three-way merge, edits overlapping in one line: \(ms(t))")
        check(m2.range(of: "L").location != NSNotFound)
        // A big rewrite on both sides: a thousand lines changed differently in the middle.
        let lines = (base as String).components(separatedBy: "\n")
        var lw = lines, rw = lines
        let start = lines.count / 2 - 500
        for i in start..<(start + 1000) where i % 2 == 0 { lw[i] = "L" + lw[i] }
        for i in start..<(start + 1000) where i % 3 == 0 { rw[i] = rw[i] + "R" }
        t = Date(); let m3 = Merge.threeWay(base: base, local: lw.joined(separator: "\n") as NSString, remote: rw.joined(separator: "\n") as NSString)
        print("    three-way merge, 1000 lines rewritten on both sides: \(ms(t)), \(m3.length) units")
        t = Date(); _ = lib.applyRemote(n, text: remote, modified: nil); print("    apply a remote change (diff + replace): \(ms(t))")
        print(String(format: "    memory now: %.0f MB", footprintMB()))
    }
    benchWholeLibrary()
}

/// ⌘A ⌘⌫ of every note, then ⌘Z and ⇧⌘Z: what the core spends on the main thread, with a store and sync attached.
@MainActor func benchWholeLibrary() {
    let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
    let big = try! String(contentsOf: benchDir.appendingPathComponent("ten-million.txt"), encoding: .utf8)
    let store = Store(dir: dir)
    let lib = Library(store: store)
    let sync = Sync(library: lib, database: FakeDevice(FakeServer()))
    sync.autorun = false; sync.anyFolder = true; sync.start()
    for i in 0..<100 { let n = lib.newNote(); n.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: i == 0 ? big : "note \(i) " + String(repeating: "text ", count: 200)) }
    endEvent(); lib.flush()
    var lists = 0
    let o = NotificationCenter.default.addObserver(forName: Library.didChange, object: lib, queue: nil) { _ in lists += 1 }
    defer { NotificationCenter.default.removeObserver(o) }
    print("  whole library, 100 notes (one of 10 M characters), store and sync attached:")
    var t = Date(); lists = 0
    lib.delete(lib.notes); endEvent()
    print("    ⌘A ⌘⌫: \(ms(t)) on the main thread, \(lists) change notifications")
    t = Date(); lib.flush(); print("    its write (flush, waits for the disk): \(ms(t))")
    t = Date(); lists = 0
    lib.history.undoManager.undo()
    print("    ⌘Z: \(ms(t)) on the main thread, \(lists) change notifications, \(lib.notes.count) notes back")
    t = Date(); lib.flush(); print("    its write: \(ms(t))")
    t = Date(); lists = 0
    lib.history.undoManager.redo()
    print("    ⇧⌘Z: \(ms(t)), \(lists) change notifications")
    t = Date(); lib.history.undoManager.undo(); print("    ⌘Z again: \(ms(t))")
    lib.flush()
}

// MARK: paragraph direction

/// Direction (shared/direction.swift): UBA P2/P3 per paragraph, and fix keeping it through edits as both editors call it.
@MainActor func testDirection() {
    func dirs(_ s: String) -> [Bool] {
        var out: [Bool] = []
        let ns = s as NSString
        Direction.paragraphs(ns, NSRange(location: 0, length: ns.length)) { _, rtl in out.append(rtl) }
        return out
    }
    func styled(_ st: NSTextStorage) -> [Int] {
        // Each paragraph's direction as set: 1 right to left, 0 left to right, -1 none or mixed inside it.
        var out: [Int] = []
        let ns = st.mutableString
        var at = 0
        while at < ns.length {
            let p = ns.paragraphRange(for: NSRange(location: at, length: 0))
            var eff = NSRange()
            let ps = st.attribute(.paragraphStyle, at: p.location, longestEffectiveRange: &eff, in: p) as? NSParagraphStyle
            out.append(NSMaxRange(eff) < NSMaxRange(p) || ps == nil ? -1 : ps!.baseWritingDirection == .rightToLeft ? 1 : 0)
            at = NSMaxRange(p)
        }
        return out
    }
    group("Direction: UBA P2/P3 per paragraph") {
        eq(dirs("Hello"), [false])
        eq(dirs("שלום עולם"), [true], "Hebrew")
        eq(dirs("مرحبا بالعالم"), [true], "Arabic")
        eq(dirs("123, «مرحبا» and more"), [true], "neutrals before the first strong letter")
        eq(dirs("Привет مرحبا"), [false], "Cyrillic first")
        eq(dirs("مرحبا Hello"), [true], "Arabic first")
        eq(dirs("   ...  "), [false], "no strong letter: left to right")
        eq(dirs("\u{2068}مرحبا\u{2069} Hello"), [false], "an isolate skipped (FSI…PDI)")
        eq(dirs("\u{2067}abc\u{2069}שלום"), [true], "an isolate skipped (RLI…PDI)")
        eq(dirs("a\nש\r\nb\rم\u{2029}x"), [false, true, false, true, false], "LF, CR LF, CR, U+2029")
        eq(dirs("ש\n"), [true], "a break ends the paragraph; nothing after it is another")
        eq(dirs("😀𞤀"), [true], "Adlam past the BMP (a surrogate pair) is right to left")
        eq(dirs("😀𝐀"), [false], "a mathematical bold A past the BMP is left to right")
        // Chunk edges (16,384 units): a surrogate pair and a CR LF split by one.
        let pad = String(repeating: " ", count: 16_383)
        eq(dirs(pad + "𞤀"), [true], "surrogate pair across the chunk's end")
        eq(dirs(pad + "\r\nש"), [false, true], "CR LF across the chunk's end")
        eq(dirs(String(repeating: "x\n", count: 20_000) + "ש").count, 20_001)
    }
    group("Direction: fix keeps each paragraph's direction through edits") {
        let st = NSTextStorage(string: "Hello\nשלום\nمرحبا Hi\n")
        Direction.fix(st, around: NSRange(location: 0, length: st.length))
        eq(styled(st), [0, 1, 1])
        // Typing at a paragraph's start, as an editor does: the characters come without a style, fix gives them one.
        @MainActor func type(_ s: String, at i: Int) {
            st.replaceCharacters(in: NSRange(location: i, length: 0), with: s)
            Direction.fix(st, around: NSRange(location: i, length: (s as NSString).length))
        }
        @MainActor func delete(_ r: NSRange) {
            st.replaceCharacters(in: r, with: "")
            Direction.fix(st, around: NSRange(location: r.location, length: 0))
        }
        type("ש", at: 0); eq(styled(st), [1, 1, 1], "a Hebrew letter first turns the paragraph")
        delete(NSRange(location: 0, length: 1)); eq(styled(st), [0, 1, 1], "and its deletion turns it back")
        type("x", at: 3); eq(styled(st), [0, 1, 1], "typing inside keeps it")
        let afterHello = ("Helxlo" as NSString).length
        delete(NSRange(location: afterHello, length: 1)); eq(styled(st), [0, 1], "two paragraphs joined take the first's")
        type("\n", at: afterHello); eq(styled(st), [0, 1, 1], "Return splits; the new paragraph is its own")
        type("abc\nمرحبا\n", at: 0); eq(styled(st), [0, 1, 0, 1, 1], "a paste of several paragraphs")
        st.replaceCharacters(in: NSRange(location: 0, length: st.length), with: "")
        Direction.fix(st, around: NSRange(location: 0, length: 0)); eq(st.length, 0, "empty text: nothing to do")
    }
}

// MARK: run

@MainActor func main() async {
    if CommandLine.arguments.dropFirst().first == "bench" {
        bench()
    } else if CommandLine.arguments.dropFirst().first == "stormone" {
        let a = CommandLine.arguments
        testUndoStorm(seeds: UInt64(a[2])!..<(UInt64(a[2])! + 1), steps: Int(a[3])!)
    } else if CommandLine.arguments.dropFirst().first == "storm" {
        testUndoStorm(seeds: 0..<400, steps: 4000)
    } else {
        // Four parts that share nothing: `./test` runs them side by side, each its own process.
        let part = CommandLine.arguments.dropFirst().first
        if part == nil || part == "core" {
            testOrdinal()
            testDirection()
            testMerge()
            testLibrary()
            testPinned()
            testSettings()
            testHistory()
            testStore()
            testFound()
            testSearch()
        }
        if part == nil || part == "storm24" { testUndoStorm(seeds: 0..<24, steps: 2500) }
        if part == nil || part == "sync" { await testSync() }
        if part == nil || part == "paste" {
            await testPaste()
            await testBigPictures()
            await testLineBreaks()
            await testFacts()
        }
        if checks == 0 { failures = 1; print("no such part") }
    }
    print(failures == 0 ? "All \(checks) checks passed." : "\(failures) of \(checks) checks failed.")
    exit(failures == 0 ? 0 : 1)
}
await main()
