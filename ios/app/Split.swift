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
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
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
        model.setSplit(false)
        return .compact
    }

    func splitViewController(_ svc: UISplitViewController, displayModeForExpandingToProposedDisplayMode proposed: UISplitViewController.DisplayMode) -> UISplitViewController.DisplayMode {
        model.setSplit(true)
        return proposed
    }

    /// Whether the keyboard's focus (Tab, the arrows) is in the list column: then ⌘⌫ deletes the note, as on the Mac
    /// with the list focused; in the text ⌘⌫ stays the text's own «delete to line start».
    var listFocused: Bool {
        if isFirstResponder { return true }
        guard !isCollapsed, let w = view.window, let item = UIFocusSystem.focusSystem(for: w)?.focusedItem as? UIView,
              let root = list.view else { return false }
        return item.isDescendant(of: root)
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
    @objc private func editNote() { if let n = model.current { model.open(n.id) } }
    private func step(_ by: Int) {
        let rows = model.shownRows
        guard !rows.isEmpty else { return }
        let i = rows.firstIndex { $0.id == model.current?.id } ?? (by > 0 ? -1 : rows.count)
        let j = max(0, min(rows.count - 1, i + by))
        if j != i { model.browse(rows[j].id) }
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
    static func build(_ builder: UIMenuBuilder) {
        guard builder.system == .main, UIDevice.current.userInterfaceIdiom == .pad else { return }
        func key(_ title: String, _ action: Selector, _ input: String, _ mods: UIKeyModifierFlags = .command,
                 _ plist: Any? = nil, hidden: Bool = false) -> UIKeyCommand {
            let c = UIKeyCommand(title: title, action: action, input: input, modifierFlags: mods, propertyList: plist)
            if hidden { c.attributes = .hidden }
            return c
        }
        // File: New Note (⌘N), as the Mac's File menu.
        builder.insertChild(UIMenu(options: .displayInline, children: [
            key("New Note", #selector(AppDelegate.newNote(_:)), "n"),
        ]), atStartOfMenu: .file)
        // Edit: Delete Note (⌘⌫ with the list focused), beside the system's Undo, Redo and Find.
        builder.insertSibling(UIMenu(options: .displayInline, children: [
            key("Delete Note", #selector(AppDelegate.deleteNote(_:)), UIKeyCommand.inputDelete),
        ]), afterMenu: .standardEdit)
        // View: the text size in the Mac's words and steps, and the list.
        builder.insertChild(UIMenu(options: .displayInline, children: [
            key("Zoom In", #selector(AppDelegate.zoomIn(_:)), "+"),
            key("Zoom In", #selector(AppDelegate.zoomIn(_:)), "=", .command, "=", hidden: true),   // a command needs its own propertyList
            key("Zoom Out", #selector(AppDelegate.zoomOut(_:)), "-"),
            key("Actual Size", #selector(AppDelegate.actualSize(_:)), "0"),
        ]), atEndOfMenu: .view)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            key("Notes List", #selector(AppDelegate.notesList(_:)), "l"),
        ]), atStartOfMenu: .view)
        // Window: ⌘1…⌘9, the first nine notes, named after them (AppDelegate.validate).
        builder.insertChild(UIMenu(options: .displayInline, children: (0..<9).map { (i: Int) -> UIMenuElement in
            key("Note \(i + 1)", #selector(AppDelegate.openNoteAtIndex(_:)), "\(i + 1)", .command, i)
        }), atEndOfMenu: .window)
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
