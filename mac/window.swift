// The one window: the notes list in a sidebar and the open note beside it, a toolbar with the sidebar button and New
// Note (Apple Notes' compose button), the open note's name as the window's title. Its size and place are the person's,
// kept for good. The red button and ⌘W hide it as the hot key does (App.hide); the app keeps running for the key.
import AppKit

extension NSToolbarItem.Identifier {
    static let newNote = NSToolbarItem.Identifier("newNote")
    static let search = NSToolbarItem.Identifier("search")
    static let listOptions = NSToolbarItem.Identifier("listOptions")
}

@MainActor final class MainWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation,
                                   NSSearchFieldDelegate {
    let library: Library
    let list: NotesListController
    let editor: EditorController
    let split = NSSplitViewController()
    private let sidebar: NSSplitViewItem
    weak var app: App?
    private var known: Set<UUID> = []
    /// The rename field and the find bar's field keep their own undo: the History's manager holds note steps only.
    private let fieldUndo = UndoManager()
    private var searchItem: NSSearchToolbarItem?

    /// The sidebar can be dragged «чуть-чуть», never all the way (his recording 2026-11-25, Reminders as the model):
    /// at its narrowest every default name up to the 98th is whole, the widest of them (Seventy-Seventh Note) in the bold
    /// of a selected row, plus the source list's 18 pt on each side (measured on macOS 27): 182 pt. At its widest
    /// 360 pt, where Reminders' sidebar stopped in the same recording; a longer name is cut with «…».
    static let sidebarMin: CGFloat = {
        let bold = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .bold)
        let widest = (1...98).map { (Ordinal.noteName($0) as NSString).size(withAttributes: [.font: bold]).width }.max() ?? 0
        return (widest + 2 * 18).rounded(.up)
    }()
    static let sidebarMax: CGFloat = 360
    /// The smallest window is worked out from what it shows, not from numbers measured on one Mac (dev/rules.md, section
    /// 3): every toolbar item in the bar, never in the » overflow, the search as a field with its «Search» (AppKit folds
    /// it to a magnifier when the bar is short of room), the counts line whole, five notes in the list. The toolbar's
    /// needs are AppKit's own layout, measured on a copy of the bar in a window that is never shown (Sizer), so they stay
    /// right with another macOS, another text size or another set of buttons; measured again when the person changes
    /// the buttons. One minimum with the sidebar shown or hidden, as Apple Notes (its window never changes size when
    /// its sidebar comes or goes): the sidebar at its narrowest beside the narrowest whole editor. Before 2026-11-27
    /// the minimum was a number measured on macOS 27 (542 pt) that a width with the bar overflowing raised on the spot
    /// by setting the frame from windowDidResize: on his 16" the search folded to its icon below ~645 pt, a window
    /// manager's animation caught it in mid-move (a Center that went small, then grew to 808 pt), and in the monkey test
    /// the frame it set called windowDidResize again until the stack ran out.
    private(set) var editorMin: CGFloat = 360
    private var minHeight: CGFloat = 332
    var minimumSize: NSSize { NSSize(width: Self.sidebarMin + editorMin, height: minHeight) }
    private lazy var sizer = Sizer(main: self)
    /// The first window, «как открывается текст»: TextEdit's new-window measure, his TextEdit set to 98 characters by
    /// 32 lines, in this app's font (13 pt San Francisco: 6.64 pt a character, the mean of English and Russian text;
    /// 16 pt lines): text 651 x 512 pt, with the text's insets, the toolbar and the counts line an editor of 685 x 606,
    /// and the sidebar at a third of its range (182 + (360 - 182) / 3 = 241): 926 x 606 pt. The measure of the text,
    /// not of the screen, as TextEdit's: the same window on a 13" Air (about 63 % of its width) as on a big iMac. A
    /// screen too small for it gets the most of its visible area, never less than the minimum (firstFrame).
    static let defaultSize = NSSize(width: 926, height: 606)
    static let sidebarDefault: CGFloat = 241

    init(library: Library) {
        self.library = library
        list = NotesListController(library: library)
        editor = EditorController(library: library)
        sidebar = NSSplitViewItem(sidebarWithViewController: list)
        let w = MerumWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        super.init(window: w)

        sidebar.minimumThickness = Self.sidebarMin
        sidebar.maximumThickness = Self.sidebarMax
        sidebar.canCollapse = true
        // Showing the sidebar takes its room from the note, as in Notes, Finder and Mail: the window keeps its frame (the
        // default grew the window to the right when the note was at its narrowest). The minimum leaves room for it.
        sidebar.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        let main = NSSplitViewItem(viewController: editor)
        main.minimumThickness = editorMin
        split.addSplitViewItem(sidebar)
        split.addSplitViewItem(main)
        split.splitView.autosaveName = "Merum Sidebar"

        w.contentViewController = split
        w.delegate = self
        w.isReleasedWhenClosed = false
        // Nothing in Saved Application State: the window comes back by the app's own settings, not by restoration.
        w.isRestorable = false
        w.tabbingMode = .disallowed
        w.titleVisibility = .visible
        // Over every window of the Space it is called to, full-screen apps included, without leaving that Space. No
        // .fullScreenNone beside .fullScreenAuxiliary: with both, macOS keeps the window out of another app's full-screen
        // Space and slides to a desktop to show it (his recording 2026-12-11; measured in mac-27, full-screen TextEdit:
        // with it the Space switched, without it the window comes over TextEdit and the Space stays). The window still
        // never goes full screen itself: an auxiliary window's green button is Zoom (AX: AXZoomButton), as before.
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let tb = NSToolbar(identifier: "Merum")
        tb.delegate = self
        tb.displayMode = .iconOnly
        // One fixed bar (dev/rules.md section 3, his word 2026-12-10): no Customize Toolbar…, no Icon and Text / Text
        // Only on a right click. Before macOS 15 AppKit offers the display modes only with customisation on; from 15 it
        // offers them unless they are turned off as well. Nothing is autosaved, so nothing a person set can change it.
        tb.allowsUserCustomization = false
        if #available(macOS 15.0, *) { tb.allowsDisplayModeCustomization = false }
        tb.autosavesConfiguration = false
        // The configuration builds 0.1-0.5 autosaved (their customisable bar): gone, so it brings back nothing and
        // leaves nothing behind.
        UserDefaults.standard.removeObject(forKey: "NSToolbar Configuration Merum")
        w.toolbar = tb
        w.toolbarStyle = .unified
        applyMinimum()
        // The person's size and place, for good, as AppKit keeps them (with the system's tiling state, so a window left
        // in a tiled half comes back in it, and leaving the tile still gives back the size from before it); the first
        // time, the default size centred.
        if !w.setFrameUsingName("Merum Window") {
            w.setFrame(Self.firstFrame(on: w.screen ?? NSScreen.main, minimum: w.minSize), display: false)
            split.splitView.setPosition(Self.sidebarDefault, ofDividerAt: 0)
        }
        fitOnScreen()
        w.setFrameAutosaveName("Merum Window")

        list.onOpen = { [weak self] n in self?.open(n, focus: false) }
        list.onFocusEditor = { [weak self] in self?.focusEditor() }
        editor.onEdited = { [weak self] n in self?.edited(n) }
        editor.onNoteCreated = { [weak self] n in
            guard let self else { return }
            self.list.openID = n.id
            self.list.reload()
            self.updateTitle()
        }
        library.history.reveal = { [weak self] note, range in
            guard let self else { return }
            if self.library.lastOpen != note.id || self.editor.current?.note !== note { self.open(note, focus: false) }
            if let range { self.editor.select(range) }
        }
        NotificationCenter.default.addObserver(forName: Library.didChange, object: library, queue: nil) { [weak self] n in
            let change = n.userInfo?[Library.changeKey] as? Library.Change
            MainActor.assumeIsolated { self?.changed(change) }
        }
        known = Set(library.notes.map(\.id))
        editor.observeStorages()
        let first = library.lastOpen.flatMap(library.note(id:))
        list.openID = first?.id
        _ = list.view
        list.reload()
        editor.show(first, focus: true)
        restoreCaret()
        updateTitle()
        applyLevel()
    }
    required init?(coder: NSCoder) { fatalError() }

    var current: Note? { editor.current?.note }

    // MARK: library changes

    private func changed(_ change: Library.Change?) {
        switch change {
        case .list?, nil:
            let ids = Set(library.notes.map(\.id))
            editor.forget(known.subtracting(ids))
            known = ids
            editor.observeStorages()
            var open = library.lastOpen.flatMap(library.note(id:))
            if open == nil, let first = library.notes.first, !editor.isAdopting {
                // Notes came back with none open (⌘Z of deleting them all): the first is shown.
                library.lastOpen = first.id
                open = first
            }
            if editor.current?.note !== open || list.openID != open?.id {
                let focused = window?.firstResponder === editor.textView
                list.openID = open?.id
                editor.show(open, focus: focused)
            }
            list.reload()
            list.libraryChanged()
            updateTitle()
            app?.menus.refreshNotes()
        case .title(let n)?:
            list.reloadTitle(of: n)
            if n === current { updateTitle() }
            app?.menus.refreshNotes()
        case .settings?:
            editor.textSizeChanged()
        case .trouble?:
            editor.showCounts()
        case .text(let n, _, _)?:
            list.reloadTitle(of: n)
            list.libraryChanged()
        }
    }

    func updateTitle() {
        let t = current.map { Self.shown($0.title) } ?? "Merum"
        if window?.title != t { window?.title = t }
    }

    /// A name as the window's title, a list row and the Window menu show it: whole up to 300 characters, else its
    /// first 300 and «…». A name is whatever was pasted into the rename field, and the title bar (SwiftUI on macOS 26)
    /// and the rows measure the whole string at every layout pass: an 85,000-character name held the main thread
    /// 0.5-5 s on each one (the monkey test, 2026-11-26). No row or title bar is wide enough for more than about 300.
    static func shown(_ name: String) -> String {
        name.utf8.count <= 1200 || name.count <= 300 ? name : String(name.prefix(300)) + "…"
    }

    // MARK: opening notes

    /// Shows a note; the one left, if it was left empty, goes (Library.leave).
    func open(_ note: Note, focus: Bool) {
        // A row that waits for a rename to end can be of a note deleted meanwhile: what was typed into it would be nowhere.
        guard library.contains(note) else { return }
        let old = current
        library.lastOpen = note.id
        list.openID = note.id
        editor.show(note, focus: focus)
        list.selectOpen()
        updateTitle()
        if let t = editor.textView { list.revealMatch(in: t) }
        if let old, old !== note { library.leave(old) }
    }

    func focusEditor() {
        guard let t = editor.textView else { return }
        // The match shown while the keys were in the list: selected still, the next key would replace it.
        if let r = list.revealed, r == t.selectedRange() { t.setSelectedRange(NSRange(location: NSMaxRange(r), length: 0)) }
        list.revealed = nil
        window?.makeFirstResponder(t)
    }

    /// The caret of the note open at the last quit, put back at launch.
    private func restoreCaret() {
        let d = UserDefaults.standard
        guard let n = current, d.string(forKey: "caretNote") == n.id.uuidString else { return }
        let r = NSRange(location: d.integer(forKey: "caretLocation"), length: d.integer(forKey: "caretLength"))
        if NSMaxRange(r) <= n.storage.length { editor.select(r) }
    }

    func saveCaret() {
        let d = UserDefaults.standard
        guard let n = current, let r = editor.caret else { d.removeObject(forKey: "caretNote"); return }
        d.set(n.id.uuidString, forKey: "caretNote")
        d.set(r.location, forKey: "caretLocation")
        d.set(r.length, forKey: "caretLength")
    }

    /// The notes list shows (View > Hide Sidebar, ⌃⌘S); merum-cli sidebar.
    var sidebarShown: Bool {
        get { !sidebar.isCollapsed }
        set { if sidebar.isCollapsed == newValue { sidebar.animator().isCollapsed = !newValue } }
    }

    // MARK: Keep on Top

    static var keepOnTop: Bool {
        get { UserDefaults.standard.object(forKey: "keepOnTop") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepOnTop") }
    }

    /// Kept on top: the window floats over every other app's windows, all the time it is shown. (Until 2026-11-25 it
    /// floated only while another app was in front and dropped to the normal level while Merum was: each switch of
    /// level moved the window out of the window server's order and back, and he saw it blink, «исчезает на секунду».)
    func applyLevel() {
        window?.level = Self.keepOnTop ? .floating : .normal
        // The settings stand over the note: with it up, and no longer over every app once it is not kept there.
        app?.settings?.panel.level = Self.keepOnTop ? .floating : .normal
    }

    @objc func toggleKeepOnTop(_ sender: Any?) {
        Self.keepOnTop.toggle()
        applyLevel()
        app?.settings?.refresh()
    }

    // MARK: commands

    @objc func newNote(_ sender: Any?) {
        if let old = current, old.length == 0, !library.pastes.contains(where: { $0.note === old }) {
            // The note open is already a new, empty one: it stays the one written in when it is the only note and
            // carries a default name; else (a named one too) it goes and the new one takes the next free name, last in
            // the manual order.
            if library.notes.count == 1, !old.renamed { focusEditor(); return }
            library.leave(old)
        }
        clearSearch()   // the new note would not be in the list
        let n = library.newNote()
        open(n, focus: true)
    }

    /// ⌘N, then the text pasted (App.newNoteContainingSelection): one ⌘Z takes both back.
    func newNote(containing text: String) {
        newNote(nil)
        guard let t = editor.textView else { return }
        editor.replace(t.selectedRange(), with: text, in: t, kind: .paste)
    }

    @objc func saveNote(_ sender: Any?) {
        guard let n = current, let w = window else { return }
        Saver.save(n, from: w)
    }

    @objc func showNotesList(_ sender: Any?) {
        if sidebar.isCollapsed { sidebar.animator().isCollapsed = false }
        window?.makeFirstResponder(list.table)
        if list.table.selectedRowIndexes.isEmpty { list.selectOpen() }
    }

    @objc func openNoteAtIndex(_ sender: NSMenuItem) {
        let i = sender.tag
        guard i < library.notes.count else { return }
        open(library.notes[i], focus: true)
    }

    @objc func renameNote(_ sender: Any?) {
        guard let n = current else { return }
        if sidebar.isCollapsed { sidebar.isCollapsed = false }
        list.beginRename(n)
    }

    @objc func zoomIn(_ sender: Any?) { stepTextSize(+1) }
    @objc func zoomOut(_ sender: Any?) { stepTextSize(-1) }
    @objc func actualSize(_ sender: Any?) { library.textSize = 100 }

    private func stepTextSize(_ d: Int) {
        let steps = Library.textSizes
        guard let i = steps.firstIndex(of: library.textSize) else { library.textSize = 100; return }
        library.textSize = steps[max(0, min(steps.count - 1, i + d))]
    }

    @objc func sortBy(_ sender: NSMenuItem) {
        guard let s = Library.Sort(rawValue: sender.representedObject as? String ?? "") else { return }
        library.sort = s
    }

    @objc func sortOrder(_ sender: NSMenuItem) {
        // Tag 1: newest first, Descending. Tag 0: oldest first, Ascending.
        library.ascending = sender.tag == 0
    }

    /// Find from the list or anywhere else in the window: the open note's find bar.
    @objc func performFindPanelAction(_ sender: Any?) {
        guard let t = editor.textView else { return }
        window?.makeFirstResponder(t)
        t.performFindPanelAction(sender)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(pinNotes(_:)):
            item.title = pinTitle
            return !pinTargets.isEmpty
        case #selector(saveNote(_:)), #selector(renameNote(_:)), #selector(deleteOpenNote(_:)):
            return current != nil
        case #selector(openNoteAtIndex(_:)):
            item.state = item.tag < library.notes.count && library.notes[item.tag] === current ? .on : .off
            return item.tag < library.notes.count
        case #selector(zoomIn(_:)): return library.textSize < Library.textSizes.last!
        case #selector(zoomOut(_:)): return library.textSize > Library.textSizes.first!
        case #selector(actualSize(_:)): return library.textSize != 100
        case #selector(sortBy(_:)):
            item.state = library.sort.rawValue == item.representedObject as? String ? .on : .off
            return true
        case #selector(sortOrder(_:)):
            let s = library.sort
            item.isHidden = s == .manual || (s == .title) != (item.representedObject as? String == "title")
            item.state = (item.tag == 0) == library.ascending ? .on : .off
            return s != .manual
        case #selector(toggleKeepOnTop(_:)):
            item.state = Self.keepOnTop ? .on : .off
            return true
        case #selector(showNotesList(_:)):
            return true
        case #selector(performFindPanelAction(_:)):
            return editor.textView?.validateMenuItem(item) ?? false
        default:
            return true
        }
    }

    // MARK: window

    func windowDidResize(_ notification: Notification) { fitSidebar() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        app?.hide()
        return false
    }

    /// The minimum measured (Sizer) and applied: to the note's split item, so that the sidebar gives up room before the
    /// note does, and to the window, the same with the sidebar shown or hidden.
    /// Never more than the screen's visible area: a system that lays the bar out wider than any screen leaves a button in
    /// the » overflow rather than a window that cannot be made smaller or seen whole.
    func applyMinimum() {
        guard let w = window else { return }
        defer { fitSidebar() }
        let need = sizer.measure()
        let v = (w.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: Sizer.widest, height: Sizer.widest)
        editorMin = max(200, min(need.editor, (v.width - Self.sidebarMin).rounded(.down)))
        perSidebar = need.perSidebar
        minHeight = max(100, min(need.height, v.height.rounded(.down)))
        // The note's share less the divider: the measure took the window's width beside the sidebar, the divider in it.
        split.splitViewItems.last?.minimumThickness = editorMin - split.splitView.dividerThickness
        w.minSize = minimumSize
        // A window smaller than the minimum (an old saved frame, a larger text size) grows to it, kept on its screen.
        if w.frame.width < w.minSize.width - 0.5 || w.frame.height < w.minSize.height - 0.5 { fitOnScreen() }
    }

    /// Another display, another visible area: the minimum is cut to it again (the measure itself is kept).
    func windowDidChangeScreen(_ notification: Notification) { applyMinimum() }

    /// The sidebar never wider than the window leaves beside the narrowest whole note. AppKit opens a hidden sidebar
    /// (⌃⌘S, the toolbar's button, or the peek when the pointer rests at the window's edge on macOS 26) at the width it
    /// had, and where the window no longer had room for that width beside the note it grew the window instead: by the
    /// width of the sidebar (his recording 2026-11-27), and during the peek, from inside AppKit's own layout, into a
    /// crash (-[NSSplitView _cancelProactivePeek] on a null pointer, the monkey test 2026-11-27). Kept within the room
    /// on every change of the window's size, the sidebar comes back as wide as it fits, the window never moves.
    /// The whole note beside a wider sidebar needs a little more (Sizer.Need.perSidebar): the widest sidebar that leaves
    /// it, to the point.
    func fitSidebar() {
        guard let w = window else { return }
        let width = w.contentLayoutRect.width
        func fits(_ side: CGFloat) -> Bool { side + editorMin + (perSidebar * (side - Self.sidebarMin)).rounded(.up) <= width }
        var most = min(Self.sidebarMax, ((width - editorMin + perSidebar * Self.sidebarMin) / (1 + perSidebar)).rounded(.down))
        while most > Self.sidebarMin && !fits(most) { most -= 1 }
        most = max(Self.sidebarMin, most)
        if sidebar.maximumThickness != most { sidebar.maximumThickness = most }
    }
    private var perSidebar: CGFloat = 0

    /// The frame kept within what it must be: never under the minimum, never off its screen. An autosaved frame from a
    /// larger screen or another display arrangement is brought into the visible area here, before the window shows.
    func fitOnScreen() {
        guard let w = window, let screen = w.screen ?? NSScreen.main else { return }
        // A frame inside the screen is left as it is: the window manager's tiles reach a few points past the usable area
        // (into the Dock's margin: 805 pt high where 799 are usable on a 1440 x 900 screen, macOS 26).
        if screen.frame.contains(w.frame) && w.frame.width >= w.minSize.width - 0.5 && w.frame.height >= w.minSize.height - 0.5 { return }
        let v = screen.visibleFrame
        var f = w.frame
        f.size.width = min(max(f.width, w.minSize.width), max(v.width, w.minSize.width))
        f.size.height = min(max(f.height, w.minSize.height), max(v.height, w.minSize.height))
        f.origin.x = min(max(f.minX, v.minX), max(v.maxX - f.width, v.minX))
        f.origin.y = min(max(f.minY, v.minY), max(v.maxY - f.height, v.minY))
        if f != w.frame { w.setFrame(f, display: w.isVisible) }
    }

    /// The first window: the default size, cut to the screen's visible area less a margin on each side where the screen is
    /// smaller than it (never below the minimum), centred as NSWindow.center() places it: a third of the way down.
    static func firstFrame(on screen: NSScreen?, minimum: NSSize) -> NSRect {
        let v = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: defaultSize.width, height: defaultSize.height)
        // The margin a tiled window keeps from the screen's edges on macOS 26, so the first window never touches them.
        let margin: CGFloat = 8
        let w = max(minimum.width, min(defaultSize.width, v.width - 2 * margin))
        let h = max(minimum.height, min(defaultSize.height, v.height - 2 * margin))
        let x = (v.midX - w / 2).rounded()
        let y = (v.minY + (v.height - h) * 2 / 3).rounded()
        return NSRect(x: x, y: y, width: w, height: h)
    }

    /// The rename field, the search field and the find bar's field all edit in this one (FieldEditor: why).
    private let fieldEditor: FieldEditor = { FieldEditor.guardAppKitFields(); return FieldEditor.make() }()
    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? { fieldEditor }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        if let t = window.firstResponder as? NSTextView, t.isFieldEditor { return fieldUndo }
        return library.history.undoManager
    }

    // MARK: toolbar
    // One fixed set, his own bar of 2026-11-27 and his decisions of 2026-12-10 and 12-11 (dev/rules.md section 3, the
    // card): the sidebar button over the list, then the note's name (the window's title), New Note, the «…» (Sort By:
    // Merum has no menu bar, app.swift, so the sort needs a button) and Search over the note. Share, Pin, Rename and
    // Delete live in the list's right-click menu; Save… and the rest in the unseen menus (their keys).

    /// Nothing over the list but the sidebar button, the tracking separator right after it. Any other item there (the
    /// «…» with or without a flexible space before it, measured 2026-12-11 in mac-27) makes AppKit lay the bar out on
    /// every display cycle near the window's minimum (53-60 passes a second, 88 % of a core idle, the search folded to its
    /// magnifier at every sidebar width; first seen 2026-11-27, his «шевелится»). Over the note it is clean: 0 passes,
    /// the search whole at every sidebar width, the minimum 601 pt instead of 563.
    static let barItems: [NSToolbarItem.Identifier] = [.toggleSidebar, .sidebarTrackingSeparator, .newNote, .listOptions, .search]

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.barItems }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.barItems }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .newNote:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "New Note"; item.paletteLabel = "New Note"; item.toolTip = "New Note"
            item.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New Note")
            item.isBordered = true
            item.target = self
            item.action = #selector(newNote(_:))
            return item
        case .listOptions:
            // As Apple Notes 27's «…»: a pull-down of how the list shows. Merum's list has one such choice, so the sort is
            // the menu itself, under a «Sort By» heading, one click instead of a submenu's two.
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Sort By"; item.paletteLabel = "Sort By"; item.toolTip = "Sort By"
            item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Sort By")
            item.showsIndicator = false
            item.isBordered = true
            item.menu = Menus.sortMenu(heading: true)
            return item
        case .search:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.label = "Search"; item.paletteLabel = "Search"
            item.searchField.placeholderString = "Search"
            item.searchField.sendsSearchStringImmediately = true
            item.searchField.target = self
            item.searchField.action = #selector(searchChanged(_:))
            item.searchField.delegate = self
            // Only the window's own bar is the search: the measuring copy (Sizer, flag false) is not.
            if flag { searchItem = item }
            return item
        default:
            return nil
        }
    }

    /// The open note's row follows its typing (date edited, the beginning of the text) a moment after a pause.
    private var rowRefresh: DispatchWorkItem?
    private var editedRows: Set<UUID> = []
    private func edited(_ n: Note) {
        rowRefresh?.cancel()
        editedRows.insert(n.id)
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                for id in self.editedRows { if let n = self.library.note(id: id) { self.list.reloadTitle(of: n) } }
                self.editedRows = []
            }
        }
        rowRefresh = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    /// What Pin Note acts on: the notes selected in the list while it has the keys (one or several), else the note open.
    private var pinTargets: [Note] {
        if window?.firstResponder === list.table, !list.selectedNotes.isEmpty { return list.selectedNotes }
        return current.map { [$0] } ?? []
    }
    var pinTitle: String { list.pinTitle(pinTargets) }

    /// File > Pin Note / Unpin Note(s) and the list's right-click menu: one undo step (the core's).
    @objc func pinNotes(_ sender: Any?) { list.pin(pinTargets) }

    /// The note open, deleted as Delete does in the list (merum-cli and the trials).
    @objc func deleteOpenNote(_ sender: Any?) {
        guard let n = current else { return }
        library.delete([n])
    }

    /// File > Share: the notes selected in the list while it has the keys, else the note open, as one text (Copia's join).
    var shareItems: [Any] {
        let picked = window?.firstResponder === list.table && !list.selectedNotes.isEmpty ? list.selectedNotes : current.map { [$0] } ?? []
        let texts = picked.map { $0.storage.string }.filter { !$0.isEmpty }
        return texts.isEmpty ? [] : [texts.joined(separator: "\n")]
    }

    @objc func searchChanged(_ field: NSSearchField) { list.search(field.stringValue) }

    private func clearSearch() {
        guard !list.query.isEmpty else { return }
        searchItem?.searchField.stringValue = ""
        list.search("")
    }

    /// The search field's keys: Return opens the note found, the caret after the match; ↓ goes into the list.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard control === searchItem?.searchField, !list.query.isEmpty, !textView.hasMarkedText() else { return false }
        switch sel {
        case #selector(NSResponder.insertNewline(_:)):
            list.afterSearch { [weak self] in
                guard let self, let n = self.list.firstFound else { NSSound.beep(); return }
                self.open(n, focus: true)
            }
            return true
        case #selector(NSResponder.moveDown(_:)):
            list.afterSearch { [weak self] in if self?.list.firstFound != nil { self?.list.enterFromSearch() } }
            return true
        default: return false
        }
    }

    #if TRIALS
    /// Whether the search ⌥⌘F begins is the one in the window's bar.
    var searchIsInBar: Bool { searchItem.map { $0.searchField.window === window && window?.toolbar?.items.contains($0) == true } ?? false }
    #endif

    /// Edit > Find > Note List Search… (⌥⌘F, as Apple Notes): the search field, the sidebar shown for its results.
    @objc func searchNotes(_ sender: Any?) {
        if sidebar.isCollapsed { sidebar.animator().isCollapsed = false }
        searchItem?.beginSearchInteraction()
    }
}

/// The main window. AppKit trims a window that reaches past the screen's usable area each time it is ordered in, and a
/// tiled half does reach past it (the window manager's tile is a few points taller than the visible frame): on every
/// hot-key show the window came up those points short and the window manager put it back ~0.35 s later, measured frame
/// by frame on macOS 26.6 (805 → 799 → 805 pt). A frame that lies within the screen is left alone; one that leaves the
/// screen is still brought back as AppKit does it.
final class MerumWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if let s = screen ?? self.screen, s.frame.contains(frameRect) { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }
}

/// The window's field editor (rename, search, the find bar): AppKit's own, except that a paste or a drop puts in the
/// pasteboard's plain string as typed text. AppKit's paste turns the bidi embedding and override characters of a plain
/// string (U+202A-U+202E) into nested NSWritingDirection attributes; on macOS 26, a run nested 12 deep right after a
/// shallower one makes CoreFoundation's bidi pass trap («Size of noLongerSeeControlChars has exceeded allowed control
/// character limit») and the app dies, in TextKit 1 and 2 alike, TextEdit too. Fourteen characters are enough:
/// U+202E, nine U+202D, U+20DD, two U+202D, «;» (found by the monkey test on 26.6.2, 2026-11-26; measured in a test
/// machine: the same text typed or inserted as a string lays out fine). Inserted as a string, every character stays as
/// it was pasted, the controls included; only the attributes AppKit would have made are not made.
final class FieldEditor: NSTextView {
    static func make() -> FieldEditor {
        // TextKit 1, as the notes' views are (editor.swift).
        let f = FieldEditor(usingTextLayoutManager: false)
        f.isFieldEditor = true
        if #available(macOS 15.0, *) { f.writingToolsBehavior = .none }
        return f
    }

    override func menu(for event: NSEvent) -> NSMenu? { EditorController.plainContextMenu(for: self) }

    override func paste(_ sender: Any?) { _ = insertPlain(from: Clipboard.board) }
    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { paste(sender) }

    /// Drops and Services land here too, with the selection already where the text goes.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        insertPlain(from: pboard) || super.readSelection(from: pboard, type: type)
    }

    /// The one text view of the window that is AppKit's own, the find bar's field (NSFindPatternFieldEditor, which the
    /// window's delegate is not asked for), keeps AppKit's paste; the attributes that paste makes are taken off again
    /// before anything lays them out. There the bidi controls of a pasted query are lost (AppKit took them out of the
    /// string); the app lives. Notes never carry those attributes (their paste is the core's).
    static func guardAppKitFields() {
        NotificationCenter.default.addObserver(forName: NSTextStorage.willProcessEditingNotification, object: nil, queue: nil) { n in
            // Every text storage of the process, the system's own too: one edited on another thread is none of ours.
            guard Thread.isMainThread, let s = n.object as? NSTextStorage, s.editedMask.contains(.editedAttributes) || s.editedMask.contains(.editedCharacters),
                  s.editedRange.length > 0, NSMaxRange(s.editedRange) <= s.length else { return }
            MainActor.assumeIsolated {
                guard !s.layoutManagers.contains(where: { $0.firstTextView is NoteTextView }) else { return }
                s.removeAttribute(.writingDirection, range: s.editedRange)
                // Typed text, and the find bar's own paste, get the same limit, right after the edit (characters cannot
                // change here).
                guard s.length > pasteLimit else { return }
                DispatchQueue.main.async {
                    guard let t = NSApp.keyWindow?.firstResponder as? NSTextView, t.isFieldEditor,
                          t.textStorage === s, s.length > pasteLimit else { return }
                    let keep = (capped(s.string) as NSString).length
                    let cut = NSRange(location: keep, length: s.length - keep)
                    if t.shouldChangeText(in: cut, replacementString: "") { s.replaceCharacters(in: cut, with: ""); t.didChangeText() }
                }
            }
        }
    }

    /// A field holds at most this many characters (a name, a query): the rest of a long paste is left out, typing past it
    /// is cut back. On macOS 26 the toolbar and the find bar measure a field's whole string on every layout pass (SwiftUI): 85,000
    /// pasted characters held the main thread 1-3 s again and again in the monkey test.
    static let pasteLimit = 1_000
    static func capped(_ s: String) -> String { s.utf16.count <= pasteLimit ? s : String(s.prefix(pasteLimit)) }

    private func insertPlain(from pboard: NSPasteboard) -> Bool {
        guard isEditable, let s = pboard.string(forType: .string) else { return false }
        insertText(Self.capped(s), replacementRange: selectedRange())
        return true
    }
}
