// What the screens show, read from the Library and kept in step with it.
import SwiftUI
import UIKit

enum Route: Hashable { case editor }

struct Row: Identifiable, Hashable {
    let id: UUID
    let title: String
    let pinned: Bool
    let modified: Date
    /// The note's first text, folded to one line, as much as a row shows.
    let preview: String
}

@MainActor @Observable final class Model {
    @ObservationIgnored let library: Library
    @ObservationIgnored private(set) var editors: Editors!

    /// The notes in the current sort, names only.
    private(set) var rows: [Row] = []
    var path: [Route] = []
    /// The note in the editor. nil only while there are no notes at all: then `draft` is shown, a note not yet in
    /// the library that joins it with its first edit (input never goes nowhere, nothing appears by itself).
    private(set) var open: Note?
    private(set) var draft: Note?
    var current: Note? { open ?? draft }
    /// Bumped when a title changes, so the navigation title reads it again.
    private(set) var titleVersion = 0

    /// The iPad's two columns are in front (Split.swift): the note stays on screen beside or under the list, so there
    /// is no push, no pop and no Back; `path` stays [.editor] for the stack the split collapses to. False on the iPhone
    /// and in a compact width, where everything below works as it always has.
    private(set) var split = false
    func setSplit(_ on: Bool) {
        guard on != split else { return }
        split = on
        if on {
            opening = nil
            unheardSince = nil
            if path.isEmpty { path = [.editor] }
        }
        editors.splitChanged(on)
    }

    var selecting = false { didSet { if !selecting { selection = [] } } }
    var selection = Set<UUID>()
    private(set) var keyboardUp = false
    /// The list's bottom bar: off from launch until the list is first in front or a second has passed (ListScreen).
    private(set) var listBarShown = false
    /// Writes it only when it changes: Observation notifies on every write, the same value too, and ListScreen's
    /// toolbar and search were rebuilt for nothing; the launch's one-second timer landing in a pop to the list was one
    /// way into the iOS 26.0 freeze (ListScreen.ListSearch).
    func showListBar() { if !listBarShown { listBarShown = true } }
    /// Counts text fields and views ending their editing (the rename field, a note): the list's undo responder takes
    /// over then.
    private(set) var editingEnded = 0
    private(set) var canUndo = false
    private(set) var canRedo = false
    /// The open note's characters, words and tokens (counted off the main thread; nil while counting).
    private(set) var facts: Facts? { didSet { editors?.showFacts(selected ?? facts) } }
    /// The same of what is selected in it, shown in their place while something is.
    @ObservationIgnored private var selected: Facts? { didSet { if selected != oldValue { editors?.showFacts(selected ?? facts) } } }
    @ObservationIgnored private var selectedTask: Task<Void, Never>?
    @ObservationIgnored private var factsTask: Task<Void, Never>?
    /// The list's search: names and texts that hold its words (the core's rule, shared/search.swift).
    var query = "" { didSet { if query != oldValue { search() } } }
    private(set) var found: Set<UUID>?
    /// The text around a found note's first match, for its row (none when only the name matches).
    private var foundLines: [UUID: String] = [:]
    /// Note List Search (⌃⌘F, the iPad's menu bar): each request puts the keys in the list's search field (ListSearch).
    private(set) var searchRequests = 0
    func searchList() { searchRequests += 1 }
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    private(set) var textSize: Int
    private(set) var sort: Library.Sort
    private(set) var ascending: Bool

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(library: Library) {
        self.library = library
        sort = library.sort
        ascending = library.ascending
        textSize = library.textSize
        editors = Editors(model: self)
        refreshRows()
        // Opens straight on the last note open, always.
        if let id = library.lastOpen, let n = library.note(id: id) { open = n } else { draft = makeDraft() }
        path = [.editor]
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showListBar() }
        editors.focusNext = true
        if let c = current {
            editors.openAtEnd(c)
            // Counted before the first frame, so the counter rises with the keyboard, never blank first.
            facts = c.length < 50_000 ? Facts(c.storage.string) : nil
            editors.showFacts(facts)   // observers do not run inside init
            count(after: 0)
        }
        library.history.reveal = { [weak self] note, range in self?.reveal(note, range) }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: Library.didChange, object: library, queue: nil) { [weak self] n in
            let change = n.userInfo?[Library.changeKey] as? Library.Change
            MainActor.assumeIsolated { self?.changed(change) }
        })
        // Typing in a note, not the keyboard on screen: with the keyboard down the editor's bar is an input of its own
        // (EditorDock), which UIKit also reports as a keyboard.
        observers.append(nc.addObserver(forName: UITextView.textDidBeginEditingNotification, object: nil, queue: nil) { [weak self] n in
            let note = n.object is NoteTextView
            MainActor.assumeIsolated { if note { self?.keyboardUp = true } }
        })
        observers.append(nc.addObserver(forName: UITextView.textDidEndEditingNotification, object: nil, queue: nil) { [weak self] n in
            let note = n.object is NoteTextView
            MainActor.assumeIsolated { if note { self?.keyboardUp = false } }
        })
        // Posted inside the keyboard's animation, so the text's room changes along with it.
        observers.append(nc.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: nil) { [weak self] n in
            let end = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            let duration = (n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            let curve = (n.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
            MainActor.assumeIsolated { if let end { self?.editors.keyboard(frame: end, duration: duration, curve: curve) } }
        })
        // After the move: the room checked against where the bar really stands (Editors.keyboardSettled).
        observers.append(nc.addObserver(forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.editors.keyboardSettled() }
        })
        for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.editingEnded += 1 }
            })
        }
        let um = library.history.undoManager
        // Not NSUndoManagerCheckpoint: reading canUndo or canRedo posts it, so listening to it looped for ever (a
        // spinning main thread, found by the stress pass 2026-11-25).
        for name in [Notification.Name.NSUndoManagerDidCloseUndoGroup, .NSUndoManagerDidUndoChange,
                     .NSUndoManagerDidRedoChange] {
            observers.append(nc.addObserver(forName: name, object: um, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.undoChanged() }
            })
        }
        observers.append(nc.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: nil, queue: nil) { [weak self] n in
            // Every text storage of the process, the system's own too: one edited on another thread is none of ours.
            guard Thread.isMainThread else { return }
            let st = n.object as? NSTextStorage
            MainActor.assumeIsolated {
                if let self, st != nil, st === self.current?.storage { self.count(after: 0.3); self.freshenOpenRow() }
            }
        })
        observers.append(nc.addObserver(forName: UIContentSizeCategory.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.editors.applyTextSize() }
        })
    }

    @ObservationIgnored private var undoReadPending = false
    private func undoChanged() {
        let um = library.history.undoManager
        // The manager posts mid-step too; read it once the step has settled, at most once a turn of the run loop.
        guard !undoReadPending else { return }
        undoReadPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.undoReadPending = false
            if self.canUndo != um.canUndo { self.canUndo = um.canUndo }
            if self.canRedo != um.canRedo { self.canRedo = um.canRedo }
        }
    }

    func undo() { editors.undo() }
    func redo() { editors.redo() }

    /// Counts the open note again after a pause in typing.
    func count(after delay: Double) {
        factsTask?.cancel()
        countSelection()
        guard let n = current else { facts = nil; return }
        // Waits for a pause in typing before it copies the text (~1 ms per 10 M characters) and counts it off the
        // main thread, so a keystroke costs only this restart.
        factsTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            guard let f = await Facts.of(n.textSnapshot), !Task.isCancelled, let self, self.current === n else { return }
            self.facts = f
        }
    }

    /// While text is selected the counter counts the selection («Selected: 24 chars · …»); with none it is the note's
    /// again at once. A tenth of a second after the selection last moved, so a handle dragged over a book copies and
    /// counts nothing on the way.
    func countSelection() {
        selectedTask?.cancel()
        guard let n = current, editors.selection(in: n) != nil else { selected = nil; return }
        selectedTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, self.current === n, let r = self.editors.selection(in: n) else { return }
            let piece = n.storage.mutableString.substring(with: r) as NSString
            guard let f = await Facts.of(selection: [piece]), !Task.isCancelled else { return }
            self.selected = f
        }
    }

    private func search() {
        searchTask?.cancel()
        let wanted = Search(query)
        guard !wanted.isEmpty else { found = nil; foundLines = [:]; return }
        let items = library.notes.map { ($0.id, $0.title, $0.textSnapshot) }
        searchTask = Task { [weak self] in
            // Detached, it hears of a cancel only through its handle: each letter's search ran to its end before.
            let work = Task.detached(priority: .userInitiated) { () -> (Set<UUID>, [UUID: String]) in
                let hits = wanted.find(in: items, cancelled: { Task.isCancelled })
                var lines: [UUID: String] = [:]
                for (id, title, text) in items where hits.contains(id) && !Task.isCancelled {
                    if let r = wanted.place(title: title, text: text) { lines[id] = Found.line(at: r, in: text) }
                }
                return (hits, lines)
            }
            let (hits, lines) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.foundLines = lines
            self.found = hits
        }
    }

    /// The list's rows; while a search is typed only those it found, each with the text around its first match.
    var shownRows: [Row] {
        guard let found else { return rows }
        return rows.filter { found.contains($0.id) }.map { row in
            guard let line = foundLines[row.id] else { return row }
            return Row(id: row.id, title: row.title, pinned: row.pinned, modified: row.modified, preview: line)
        }
    }

    /// Delete from the editor's menu: the note goes, the list comes back (Notes on iPhone).
    func deleteOpen() {
        guard let n = current else { return }
        // On the iPad's two columns the neighbour simply takes the note's place (changed(.list)); the list is there.
        if !split { path = [] }
        if library.contains(n) { library.delete([n]) } else { draft = makeDraft() }
    }

    private func makeDraft() -> Note {
        Note(title: library.freeName(), position: (library.notes.map(\.position).max() ?? 0) + 1)
    }

    // MARK: the editor

    /// Shows a note in the editor; the note left behind goes if it is empty (Library.leave). `focus`: ready to type
    /// (false for the iPad list's arrows, which keep the keys in the list).
    func show(_ note: Note, focus: Bool = true) {
        if let o = open, o !== note {
            // An undo or redo that brings another note forward must not drop the note left behind mid-step: dropping
            // it removes its undo steps while the manager is undoing (the stress pass hung in History's undo loop).
            let um = library.history.undoManager
            if um.isUndoing || um.isRedoing {
                DispatchQueue.main.async { [weak self] in self?.library.leave(o) }
            } else {
                library.leave(o)
            }
        }
        editors.focusNext = focus
        open = note
        editors.openAtEnd(note)
        draft = nil
        library.lastOpen = note.id
        pushEditor()
        // A note of ordinary size is counted at once, so its line shows with the note, never blank first.
        facts = note.length < 50_000 ? Facts(note.storage.string) : nil
        count(after: 0)
        // The note column is on screen already: no push brings its host an update when the note stays the same (Return
        // on the note the list was left from did nothing: code review 2026-12-13, M8).
        if split { editors.showCurrent() }
    }

    /// The iPad list's Return (⌘L, then Return): the note beside, the draft too, takes the keys, ready to type.
    func editCurrent() {
        guard current != nil else { return }
        editors.focusNext = true
        editors.showCurrent()
        noteChosen?()
    }

    /// A note was chosen to work in (a row, Return, ⌘1…⌘9, New Note): the iPad's list goes if it lies over the note,
    /// as in Notes (SplitController sets it); the keyboard rose behind it (review M8).
    @ObservationIgnored var noteChosen: (() -> Void)?

    /// A note is in front to act on (Save…, Pin Note): the two columns, or the stack showing the editor; on the stack's
    /// list there is none (code review 2026-12-13, L2).
    var noteInFront: Bool { split || !path.isEmpty }

    // MARK: the editor's push

    /// A note was shown (show) and its editor has not been seen in the navigation stack since.
    @ObservationIgnored private var opening: Date?
    /// The pop that was under way when the note was shown (a Back just before the tap) is still running.
    @ObservationIgnored private var popRunning = false
    @ObservationIgnored private var watchQueued = false
    @ObservationIgnored private var unheardSince: Date?

    /// The editor is pushed at once, also while the list is still sliding in after a Back: SwiftUI then turns the pop
    /// into the push, and the note is up ~0.4 s sooner than after waiting for the pop to end (simulator: keyboard up
    /// 0.77 s after a tap 50 ms after Back, 1.15-1.45 s when waiting).
    ///
    /// SwiftUI does not always keep a path changed during a pop: the pop's own end writes its empty path back over it,
    /// and the note was lost behind the list (testBackThenOpen, testDoneBackOpen, testOpenDuringPop: a tap 50-100 ms
    /// after Back, in most runs on a loaded simulator; the pop takes ~0.5 s, so a finger gets there), after which
    /// UIKit's stack and SwiftUI's path could part ways (three screens for a path of one, the next note opened into a
    /// screen the editor was not in). So the open is watched once a frame until the editor is in the stack: an empty
    /// path written meanwhile is that late pop, not the person's Back (no editor is on screen to go back from), and
    /// the editor is pushed again once the stack is still (testLatePopWrite).
    private func pushEditor() {
        if split {
            if path.isEmpty { path = [.editor] }
            return
        }
        opening = Date()
        unheardSince = nil
        popRunning = false
        if let tc = editors.stackTransition, !editors.editorOnTop {
            popRunning = true
            tc.animate(alongsideTransition: nil) { [weak self] _ in
                self?.popRunning = false
            }
        }
        if path.isEmpty { path = [.editor] }
        watch()
    }

    private func watch() {
        guard !split, let started = opening else { opening = nil; return }
        if editorArrived() { return }
        // A stack still moving is waited for (a pop on a loaded phone can take over a second), within reason.
        let age = Date().timeIntervalSince(started)
        if age > 10 || (age > 2 && !editors.stackMoving) { opening = nil; unheardSince = nil; return }
        if !editors.stackMoving {
            if path.isEmpty {
                // The late pop emptied the path: the editor goes up again.
                unheardSince = nil
                editors.focusNext = true
                path = [.editor]
            } else if !editors.editorOnTop {
                // The path reads «editor» but the stack shows the list: a pop SwiftUI has not reported yet. It comes
                // within a frame or two; should it not, the path is put in step with the stack, and pushed again.
                let since = unheardSince ?? Date()
                unheardSince = since
                if Date().timeIntervalSince(since) > 0.5 { unheardSince = nil; path = [] }
            }
        }
        guard !watchQueued else { return }
        watchQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            self?.watchQueued = false
            self?.watch()
        }
    }

    /// Whether the editor being opened is in UIKit's stack, with the pop from before it over: from then on the push
    /// is UIKit's, and a Back, even one mid-push, is the person's (testBackMidPush). Every late pop write seen came
    /// while UIKit's stack still held only the list. Also asked by the editor's host the moment it joins a screen;
    /// changes no state SwiftUI reads.
    @discardableResult func editorArrived(pathKept: Bool = true) -> Bool {
        guard opening != nil, editors.editorOnTop, !pathKept || !path.isEmpty, !popRunning else { return false }
        opening = nil
        unheardSince = nil
        return true
    }

    /// Back from the editor to the list.
    func leftEditor() {
        // An empty path while a note is being opened: the late pop of a Back from before it (pushEditor).
        // Not when the editor is in the stack: then it is the person's Back (a path emptied before SwiftUI pops).
        if opening != nil, !editorArrived(pathKept: false) { watch(); return }
        refreshRows()   // the edited note's time and first text
        editors.leave()
        // An empty note goes once the list is on screen, so its row is seen leaving, as in Notes; not if the person
        // came straight back to it.
        guard let o = open else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.path.isEmpty || self.open !== o else { return }
            withAnimation { self.library.leave(o) }
        }
    }

    /// A new note, shown with the keyboard up (as Notes does for a new note).
    func compose() {
        selecting = false
        let n = library.newNote()
        show(n)
        noteChosen?()
    }

    /// The draft becomes a note with its first edit (or a rename). Not an undo step: undoing the edit leaves an
    /// empty note, which goes when left.
    func adopt(_ note: Note) {
        guard draft === note, !library.contains(note) else { return }
        draft = nil
        open = note
        library.restore([note])
        library.lastOpen = note.id
    }

    /// `note`: the one whose title was being typed (the open one by default): a tap on another row ends the typing after
    /// the other note is open.
    func rename(_ note: Note? = nil, to name: String) {
        guard let n = note ?? current else { return }
        adopt(n)
        guard library.contains(n) else { return }
        library.rename(n, to: name)
    }

    func endEditing() { editors.endEditing() }

    /// After an undo or redo: the note it touched is shown (from the list too, for a text step) and its range selected.
    private func reveal(_ note: Note, _ range: NSRange?) {
        guard library.contains(note) else { return }
        if path.isEmpty {
            // On the list a whole note coming back is seen as its row; only a text change opens the note.
            guard range != nil else { return }
            show(note)
        } else if open !== note {
            show(note)
        }
        if let range { editors.select(range, in: note) }
    }

    // MARK: the list

    func open(_ id: UUID) {
        guard let n = library.note(id: id) else { return }
        show(n)
        showFound(in: n)
        noteChosen?()
    }

    /// The iPad's list moved its selection with the keyboard's arrows: the note is shown and the focus stays in the
    /// list, as in Notes (a tap opens it ready to type, as everywhere).
    func browse(_ id: UUID) {
        guard let n = library.note(id: id), n !== open else { return }
        show(n, focus: false)
        showFound(in: n)
    }

    /// A note opened from a search opens at the first place that holds the text, not at its end: as on the Mac, which
    /// selects it there. Here the caret stands right after it, so the first word typed or dictated replaces nothing.
    private func showFound(in n: Note) {
        guard let r = Search(query).place(title: n.title, text: n.storage.mutableString) else { return }
        editors.open(n, at: NSMaxRange(r))
    }

    func notes(_ ids: Set<UUID>) -> [Note] { library.notes.filter { ids.contains($0.id) } }

    func delete(_ ids: Set<UUID>) {
        library.delete(notes(ids))
        selection.subtract(ids)
    }

    /// The notes' texts as plain text, in the list's order, one line break between them (as the Mac app and Copia).
    func copy(_ ids: Set<UUID>) {
        let texts = notes(ids).map { $0.storage.string }.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return }
        UIPasteboard.general.string = texts.joined(separator: "\n")
    }

    /// A drop inside one section (offsets in that section's own rows), as the list reports it.
    func move(pinned: Bool, from offsets: IndexSet, to index: Int) {
        let start = pinned ? 0 : library.notes.filter(\.pinned).count
        let list = offsets.map { library.notes[start + $0] }
        library.move(list, toIndex: start + index)
    }

    /// Pins the notes unless all of them are pinned already, then unpins them (one step, the core's words).
    func togglePin(_ ids: Set<UUID>) {
        let list = notes(ids)
        guard !list.isEmpty else { return }
        library.pin(list, !list.allSatisfy(\.pinned))
    }
    func allPinned(_ ids: Set<UUID>) -> Bool { let l = notes(ids); return !l.isEmpty && l.allSatisfy(\.pinned) }

    func setSort(_ s: Library.Sort) { library.sort = s }
    func setAscending(_ a: Bool) { library.ascending = a }

    // Select Notes acts on what the list shows: under a search, the notes it found. The rest stay out of sight, so
    // nothing may happen to them, ticked before the search or not.
    var shownIDs: Set<UUID> { Set(shownRows.map(\.id)) }
    var picked: Set<UUID> { found == nil ? selection : selection.intersection(shownIDs) }
    func selectAll() { selection.formUnion(shownIDs) }
    func deselectAll() { selection.subtract(shownIDs) }

    // MARK: changes from the library

    /// The first 160 characters with line breaks and runs of spaces folded, enough for a row's width on any iPhone.
    static func preview(_ n: Note) -> String {
        let head = n.storage.mutableString.substring(to: min(n.length, 160))
        return head.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func refreshRows() {
        rows = library.notes.map(Model.row)
    }

    private static func row(_ n: Note) -> Row {
        Row(id: n.id, title: n.title, pinned: n.pinned, modified: n.modified, preview: preview(n))
    }

    /// The open note's row follows its text while it is typed in, so the list behind the editor is already right when
    /// it comes back (a back swipe shows it from the gesture's first frame). Until 0.2 the row was read again only
    /// once the list was back, and the list's animation crossfaded the old «No additional text» into the new text
    /// for ~0.2 s. Once a turn of the run loop at most (a paste of a book is one change, typing one per key), and only
    /// when what the row shows changes: the first 160 characters or the minute of its time.
    @ObservationIgnored private var rowPending = false
    private func freshenOpenRow() {
        guard !rowPending else { return }
        rowPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rowPending = false
            guard let n = self.open, let i = self.rows.firstIndex(where: { $0.id == n.id }) else { return }
            let old = self.rows[i], new = Model.row(n)
            guard new.preview != old.preview || NoteDate.text(new.modified) != NoteDate.text(old.modified) else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { self.rows[i] = new }
        }
    }

    private func changed(_ change: Library.Change?) {
        switch change {
        case .title:
            titleVersion += 1
            refreshRows()
        case .settings:
            sort = library.sort
            ascending = library.ascending
            textSize = library.textSize
            editors.applyTextSize()
        case .trouble:
            editors.showTrouble(library.trouble)
        case .text(let n, _, _):
            // Another device's text: its row, unless it is the open one, which follows its storage (freshenOpenRow).
            if n !== open, let i = rows.firstIndex(where: { $0.id == n.id }) { rows[i] = Model.row(n) }
            if found != nil { search() }
        case nil:
            break
        case .list:
            let before = current
            refreshRows()
            selection = selection.intersection(rows.map(\.id))
            if found != nil { search() }
            if let o = open, !library.contains(o) {
                // The open note went (undo of New Note, deleted on another device): its neighbour takes its place, as
                // in Notes; with none left the editor shows a fresh draft.
                if let id = library.lastOpen, let n = library.note(id: id) { open = n } else { open = nil; draft = makeDraft() }
            }
            if let d = draft, d.storage.length == 0, let first = library.notes.first {
                // A note arrived (another device, an undo) while the draft was untouched: it is shown instead.
                let n = library.lastOpen.flatMap(library.note(id:)) ?? first   // all of them at once: Library.loadIfLocked
                draft = nil
                open = n
                library.lastOpen = n.id
            }
            if let c = current, c !== before { tookPlace(c) }
            titleVersion += 1
            editors.dropViews(keeping: Set(library.notes.map(\.id)))
        }
    }

    /// A note took the editor's place by itself (the open one went: deleted, undone, gone on another device; a note
    /// came over the untouched draft): it opens as a note opens, at its end, and the counter and Share follow it, which
    /// kept the gone note's figures until the next edit (code review 2026-12-13, M8).
    private func tookPlace(_ n: Note) {
        if !path.isEmpty { editors.openAtEnd(n) }
        facts = n.length < 50_000 ? Facts(n.storage.string) : nil
        count(after: 0)
    }
}
