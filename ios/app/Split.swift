// The iPad: the Mac's layout in touch form. A UISplitViewController with two columns, the notes list (primary) and
// the note (secondary); in landscape the list stands beside the note, in portrait it is hidden and comes over the note
// by the sidebar button or a swipe from the left edge (Apple Notes' way). In a compact width (a narrow Stage Manager
// window, Slide Over) the split collapses to its compact column, which is the iPhone app itself (RootView, the one
// navigation stack): the iPhone never sees this file (SceneDelegate picks the root by idiom).
//
// One editor serves both forms: Editors.container moves to whichever screen is on show (NoteController's view here,
// EditorHost's slot in the stack), and Model.split tells the model and the editor which form is in front.
import SwiftUI
import UIKit

@MainActor final class SplitController: UISplitViewController, UISplitViewControllerDelegate {
    let model: Model
    private let list: UIHostingController<AnyView>
    private let note: NoteController
    private let stack: UIHostingController<AnyView>

    init(model: Model) {
        self.model = model
        // The list keeps its own navigation stack, so its bars (title, «…», search, the selection's bottom bar) are
        // the iPhone list's own; the split's bar over it stays hidden.
        list = UIHostingController(rootView: AnyView(NavigationStack { ListScreen() }.environment(model)))
        note = NoteController(model: model)
        stack = UIHostingController(rootView: AnyView(RootView().environment(model)))
        super.init(style: .doubleColumn)
        delegate = self
        setViewController(list, for: .primary)
        setViewController(note, for: .secondary)
        setViewController(stack, for: .compact)
        // The list's width is UIKit's standard for the size. iPadOS 26-27 gives no way to drag a split's divider (a drag
        // on it moved nothing, measured on the simulator 2026-12-12), so there is no width to restore by a double tap.
        presentsWithGesture = true
        // A note chosen in the list lying over the note (portrait) takes the list away, as in Notes.
        model.noteChosen = { [weak self] in
            guard let self, self.displayMode == .oneOverSecondary else { return }
            self.hide(.primary)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        list.view.backgroundColor = .clear   // the sidebar's glass shows through (ListScreen.SidebarGlass)
        (viewController(for: .primary)?.navigationController ?? list.navigationController)?.setNavigationBarHidden(true, animated: false)
    }

    /// Landscape (a window wider than tall): the list beside the note; portrait: the note alone, the list over it on
    /// the sidebar button or the edge swipe, as Notes. Set when the size changes (a turn, a Stage Manager resize), so
    /// the person's own hide or show of the list holds until then.
    private func arrange(for size: CGSize) {
        guard size.width > 0 else { return }
        let wide = size.width > size.height
        preferredSplitBehavior = wide ? .tile : .overlay
        preferredDisplayMode = wide ? .oneBesideSecondary : .secondaryOnly
    }
    private var arranged = false

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        if (size.width > size.height) != (view.bounds.width > view.bounds.height) { arrange(for: size) }
    }

    override func viewWillLayoutSubviews() {
        if !arranged, view.bounds.width > 0 { arranged = true; arrange(for: view.bounds.size) }
        super.viewWillLayoutSubviews()
        list.navigationController?.setNavigationBarHidden(true, animated: false)
        model.setSplit(!isCollapsed)
    }

    // MARK: the form in front

    func splitViewController(_ svc: UISplitViewController, topColumnForCollapsingToProposedTopColumn proposed: UISplitViewController.Column) -> UISplitViewController.Column {
        // The split holds the input on two columns whenever no text does (the list's keys); collapsed it can hold
        // nothing, and kept as first responder it stopped the stack's dock from taking the input: a window narrowed to
        // the stack showed the note with no counter and no New Note (dock trace, A16 simulator, 2026-12-13).
        if isFirstResponder { _ = resignFirstResponder() }
        model.setSplit(false)
        return .compact
    }

    func splitViewController(_ svc: UISplitViewController, displayModeForExpandingToProposedDisplayMode proposed: UISplitViewController.DisplayMode) -> UISplitViewController.DisplayMode {
        model.setSplit(true)
        return proposed
    }

    /// Whether the keyboard's focus (Tab, the arrows) is in the list column: then ⌘⌫ deletes the note, as on the Mac
    /// with the list focused; in the text ⌘⌫ stays the text's own «delete to line start». The list's search field is in
    /// the column too, but typed into it ⌘⌫ is the field's own: Delete Note there deleted the open note (code review,
    /// 2026-12-13; KeyTests.testCommandDeleteOnlyFromTheList).
    /// Only with the list on screen, and for a note it shows: hidden, or under a search that did not find the open note,
    /// ⌘⌫ deleted a note nobody was looking at in the list.
    var listFocused: Bool {
        guard !isCollapsed, displayMode != .secondaryOnly else { return false }
        if ringed != nil { return ringedNote != nil }
        return isFirstResponder && model.shownRows.contains { $0.id == model.current?.id }
    }

    /// The keyboard's focus ring in the list, and the note it is on: that note is meant, not the open one.
    private var ringed: UIView? {
        guard let w = view.window, !(w.firstResponder is UITextInput),
              let item = UIFocusSystem.focusSystem(for: w)?.focusedItem as? UIView, !(item is UITextInput),
              let root = list.view, item.isDescendant(of: root) else { return nil }
        return item
    }
    var ringedNote: UUID? {
        var v = ringed
        while let u = v, !(u is UICollectionViewCell) { v = u.superview }
        guard let cell = v as? UICollectionViewCell else { return nil }
        while let u = v, !(u is UICollectionView) { v = u.superview }
        guard let at = (v as? UICollectionView)?.indexPath(for: cell) else { return nil }
        // ListScreen's sections: the pinned ones, if any, then the rest; a heading is not a row's index path there.
        let shown = model.shownRows, pinned = shown.filter(\.pinned)
        let sections = pinned.isEmpty ? [shown] : [pinned, shown.filter { !$0.pinned }]
        guard sections.indices.contains(at.section), sections[at.section].indices.contains(at.item) else { return nil }
        let row = sections[at.section][at.item]
        // Checked against what the cell says, so a layout of iOS's own that counts otherwise deletes nothing.
        guard cell.accessibilityLabel.map({ $0.contains(row.title) }) ?? true else { return nil }
        return row.id
    }

    // MARK: the list's keys

    /// While the list has the keys (⌘L, as the Mac's Notes List), the split itself is first responder: the text has let
    /// the keyboard go, ↑ ↓ move through the notes (shown beside, the keys staying in the list) and ⌘⌫ deletes the
    /// note; a tap on the text or a row hands the input back. The keyboard focus system's own arrows are not relied on:
    /// it moves only once Tab has put a focus ring in the list.
    override var canBecomeFirstResponder: Bool { !isCollapsed }
    override var keyCommands: [UIKeyCommand]? {
        guard isFirstResponder else { return nil }
        return [UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(previousNote)),
                UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(nextNote)),
                UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(editNote))]
    }
    @objc private func previousNote() { step(-1) }
    @objc private func nextNote() { step(1) }
    /// Return: into the note's text, ready to type.
    @objc private func editNote() { model.editCurrent() }
    private func step(_ by: Int) {
        let rows = model.shownRows
        guard !rows.isEmpty else { return }
        let i = rows.firstIndex { $0.id == model.current?.id } ?? (by > 0 ? -1 : rows.count)
        let j = max(0, min(rows.count - 1, i + by))
        if j != i {
            model.browse(rows[j].id)
            // The keys stay with the split, so VoiceOver hears of no new focus.
            UIAccessibility.post(notification: .announcement, argument: rows[j].title)
        }
    }
}

/// The note column: the editor (EditorScreen, the iPhone's, in its split form) under the split's own navigation bar,
/// which carries the system sidebar button; SwiftUI's title and toolbar reach that bar through the hosting controller.
@MainActor final class NoteController: UIHostingController<AnyView> {
    let model: Model
    init(model: Model) {
        self.model = model
        super.init(rootView: AnyView(EditorScreen().environment(model)))
    }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }
}

// MARK: the keyboard

/// Every Mac key as a command with the Mac's title (menu.swift): they show in iPadOS's menu bar and in the overlay
/// that holding ⌘ brings up. Only on the iPad: an iPhone with a keyboard keeps what it had (the text's ⌘+ ⌘− ⌘0).
enum KeyMenu {
    /// Where a group of commands goes in the main menu.
    enum Place { case fileStart, afterStandardEdit, findStart, viewStart, viewEnd, windowEnd }

    /// The commands, by place (a function of their own so a test can read them: KeyTests).
    static func groups() -> [(Place, [UIKeyCommand])] {
        func key(_ title: String, _ action: Selector, _ input: String, _ mods: UIKeyModifierFlags = .command,
                 _ plist: Any? = nil, hidden: Bool = false) -> UIKeyCommand {
            let c = UIKeyCommand(title: title, action: action, input: input, modifierFlags: mods, propertyList: plist)
            if hidden { c.attributes = .hidden }
            return c
        }
        return [
            // File: New Note (⌘N) and Save… (⌘S), as the Mac's File menu.
            (.fileStart, [key("New Note", #selector(AppDelegate.newNote(_:)), "n"),
                          key("Save…", #selector(AppDelegate.saveNote(_:)), "s")]),
            // Edit: Delete Note (⌘⌫ while the list has the keys), beside the system's Undo, Redo and Find.
            (.afterStandardEdit, [key("Delete Note", #selector(AppDelegate.deleteNote(_:)), UIKeyCommand.inputDelete)]),
            // Edit › Find: Note List Search with the iPad Notes' key, ⌃⌘F. Not the Mac's ⌥⌘F: on the iPad that is the text's
            // own Find and Replace, which the text view keeps ahead of the menu bar (measured: with the note typed in,
            // ⌥⌘F opened Find and Replace and the menu's command never ran; simulator, iPadOS 27.2, 2026-12-13).
            (.findStart, [key("Note List Search…", #selector(AppDelegate.searchNotes(_:)), "f", [.command, .control])]),
            // View: the list, then the text size in the Mac's words and steps.
            (.viewStart, [key("Notes List", #selector(AppDelegate.notesList(_:)), "l")]),
            (.viewEnd, [
                key("Zoom In", #selector(AppDelegate.zoomIn(_:)), "+"),
                // ⌘= is ⌘+ without ⇧ on most layouts; a command needs its own propertyList.
                key("Zoom In", #selector(AppDelegate.zoomIn(_:)), "=", .command, "=", hidden: true),
                key("Zoom Out", #selector(AppDelegate.zoomOut(_:)), "-"),
                key("Actual Size", #selector(AppDelegate.actualSize(_:)), "0"),
            ]),
            // Window: ⌘1…⌘9, the first nine notes, named after them (AppDelegate.validate).
            (.windowEnd, (0..<9).map { (i: Int) in key("Note \(i + 1)", #selector(AppDelegate.openNoteAtIndex(_:)), "\(i + 1)", .command, i) }),
        ]
    }

    /// Sort By: Manual, Date Edited, Date Created, Title, then the pair of directions that fits (none for Manual).
    static func sortMenu() -> UIMenu {
        let kinds = [("Manual", Library.Sort.manual), ("Date Edited", .edited), ("Date Created", .created), ("Title", .title)]
        let order: [(String, Bool)] = [("Newest First", false), ("Oldest First", true), ("Ascending", true), ("Descending", false)]
        return UIMenu(title: "Sort By", children: [
            UIMenu(options: .displayInline, children: kinds.map { UICommand(title: $0.0, action: #selector(AppDelegate.sortBy(_:)), propertyList: $0.1.rawValue) }),
            UIMenu(options: .displayInline, children: order.enumerated().map { i, o in
                // The property list names the kind (dates first, titles last) and the direction.
                UICommand(title: o.0, action: #selector(AppDelegate.sortOrder(_:)), propertyList: [i < 2 ? "date" : "title", o.1 ? "1" : "0"])
            }),
        ])
    }

    static func build(_ builder: UIMenuBuilder) {
        guard builder.system == .main, UIDevice.current.userInterfaceIdiom == .pad else { return }
        // Plain text: no Format menu (Bold, Italic, Underline, fonts, alignment, writing direction; the direction is
        // each paragraph's own, shared/direction.swift). Its Bigger ⌘+ and Smaller ⌘− also took the keys of View's
        // Zoom In and Zoom Out, and UIKit dropped the whole Zoom group for the clash without a word (menu.txt,
        // simulator 2026-12-12). No Customize Toolbar… (the bars are one fixed set, dev/rules.md section 3), no Paste
        // and Match Style (every paste is plain already; NoteTextView refuses it).
        builder.remove(menu: .format)
        builder.remove(menu: .toolbar)
        if let edit = builder.menu(for: .standardEdit) {
            builder.replaceChildren(ofMenu: .standardEdit) { _ in
                edit.children.filter { ($0 as? UICommand)?.action != #selector(UIResponderStandardEditActions.pasteAndMatchStyle(_:)) }
            }
        }
        // File › Pin Note (no key, as the Mac's and Notes'), its title following the note (AppDelegate.validate).
        builder.insertChild(UIMenu(options: .displayInline, children: [
            UICommand(title: "Pin Note", action: #selector(AppDelegate.pinNote(_:)))]), atStartOfMenu: .file)
        // View › Sort By, the Mac's: the order, then the direction its kind takes (AppDelegate.validate).
        builder.insertChild(sortMenu(), atStartOfMenu: .view)
        for (place, commands) in groups() {
            let m = UIMenu(options: .displayInline, children: commands)
            switch place {
            case .fileStart: builder.insertChild(m, atStartOfMenu: .file)
            case .afterStandardEdit: builder.insertSibling(m, afterMenu: .standardEdit)
            case .findStart: builder.insertChild(m, atStartOfMenu: .find)
            case .viewStart: builder.insertChild(m, atStartOfMenu: .view)
            case .viewEnd: builder.insertChild(m, atEndOfMenu: .view)
            case .windowEnd: builder.insertChild(m, atEndOfMenu: .window)
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        // The whole menu bar as built, for a check of titles, groups and keys (tmp/menu.txt).
        if let root = builder.menu(for: .root) {
            var out: [String] = []
            func walk(_ e: UIMenuElement, _ depth: Int) {
                let pad = String(repeating: "  ", count: depth)
                if let m = e as? UIMenu { out.append(pad + "[\(m.title)] \(m.identifier.rawValue)\(m.options.contains(.displayInline) ? " inline" : "")"); m.children.forEach { walk($0, depth + 1) } }
                else if let k = e as? UIKeyCommand { out.append(pad + "\(k.title) ⌘\(k.input ?? "") mods \(k.modifierFlags.rawValue)\(k.attributes.contains(.hidden) ? " hidden" : "")") }
                else if let c = e as? UICommand { out.append(pad + "\(c.title) (no key)") }
                else if let a = e as? UIAction { out.append(pad + "\(a.title) (action)") }
                else { out.append(pad + "\(type(of: e))") }
            }
            walk(root, 0)
            try? out.joined(separator: "\n").write(toFile: NSTemporaryDirectory() + "menu.txt", atomically: true, encoding: .utf8)
        }
        #endif
    }
}

extension SplitController {
    /// ⌘L: the list in front (over the note in portrait) with the keyboard's focus in it.
    func showList() {
        show(.primary)
        view.window?.endEditing(true)
        becomeFirstResponder()
    }
}

extension SplitController {
    /// The split of the app's one window, if the iPad shows it.
    static var current: SplitController? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first?.rootViewController as? SplitController }.first
    }
}
