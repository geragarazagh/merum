// The editor: one UITextView per note, each built over the note's own NSTextStorage, the most recent ones kept.
//
// Why it is built this way (measured on an iPhone 15 Pro with «War and Peace», 3 M characters, and 10 M; AGENTS.md,
// «Measured (iPhone)»):
// - TextKit 1 with non-contiguous layout, through an explicit NSLayoutManager: TextKit 2 dropped scroll frames to
//   233 ms and keystrokes to 202 ms on 10 M, and spent up to 75 ms a keystroke after a note switch.
// - A view per note, never a storage swapped under one view: after a swap UITextView's `text` and `textStorage` still
//   answer for the old storage while layout and typing use the new one.
// - The view's typesetting language is pinned: UIKit compares the old and new trait with isEqualToString:, so the
//   default nil reads as a change on every trait change and walks the whole text's attributes again.
// - Paste, cut and undo write into the storage directly: UITextInput's replace(_:withText:) took 5.7 s to insert
//   3 M characters, the storage 46 ms.
import SwiftUI
import UIKit

/// Holds the text view of the note on screen, and the dock that keeps the counter bar on screen with the keyboard down.
///
/// The bar is one view, the input accessory of whatever holds the editor's input: the text view while typing (the
/// bar rides on the keyboard), the dock while the keyboard is down (the bar alone at the bottom, as Messages keeps its
/// entry field). The keyboard and its accessory are one piece that UIKit moves together, so the bar follows the
/// keyboard to the frame, the finger's interactive dismissal included, and stops where the keyboard leaves it. The 0.2
/// build had a second bar for the keyboard down in the editor itself: both showed on every dismiss, 56 points apart,
/// and SwiftUI's keyboard avoidance moved the second one in an animation of its own, 22 points short, then a jump.
/// A bar of the editor tied to the keyboard layout guide (tried) trailed the keyboard by up to 30 points mid-animation.
final class EditorContainer: UIView {
    private(set) var shown: NoteTextView?
    let dock: EditorDock

    /// The background over the text where the keyboard and the bar are: the keyboard's glass would show the text
    /// under it, cut by its rounded corners. Tied to the keyboard layout guide, whose top is the bar's top (the bar is
    /// part of the keyboard); behind the bar's own solid strip, so the guide's few points of lag mid-animation stay
    /// hidden.
    private let cover = UIView()
    private lazy var coverTop = cover.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor)
    private lazy var coverHeld = cover.topAnchor.constraint(equalTo: topAnchor)

    /// Through a back swipe the cover keeps its place: UIKit's keyboard guide reports the keyboard leaving as the swipe
    /// begins (the guide's top went to 412 over a 468 keyboard, hiding two lines of text above the bar) and coming back
    /// if the swipe is let go; the keyboard itself only slides sideways with the screen.
    func holdCover(_ hold: Bool) {
        guard line == nil else { return }
        if hold {
            guard coverTop.isActive else { return }
            coverHeld.constant = cover.frame.minY
            coverTop.isActive = false
            coverHeld.isActive = true
        } else {
            guard coverHeld.isActive else { return }
            coverHeld.isActive = false
            coverTop.isActive = true
        }
    }
    /// Behind the navigation bar's buttons, over the text: a line scrolled up there is hidden, never drawn under the
    /// buttons (the system's soft scroll edge effect, which a text view hosted by SwiftUI gets, blurred only the status
    /// bar's 25 points; its hard style drew a divider line even with the text at its top).
    let topShield = TopShield()

    /// The iPad's counter line (CounterLine), at the note's bottom above the keyboard, while the two columns are in
    /// front; nil on the iPhone and in the stack, where the bar rides on the keyboard instead.
    private(set) var line: CounterLine?
    private var lineConstraints: [NSLayoutConstraint] = []
    /// Called after every layout pass: the line moved with the keyboard (`keyboardOverlap`) or the size changed. The iPad's room under the text is measured here, from where the line really stands.
    var laidOut: (() -> Void)?

    func setLine(_ new: CounterLine?) {
        guard new !== line else { return }
        NSLayoutConstraint.deactivate(lineConstraints)
        lineConstraints = []
        line?.removeFromSuperview()
        line = new
        guard let l = new else {
            coverTop.isActive = true
            return
        }
        l.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(l, belowSubview: topShield)
        // On the keyboard's top when a keyboard covers the note's bottom (`keyboardOverlap`), else on the safe area's
        // bottom (no keyboard, a floating one): the higher of the two.
        coverHeld.isActive = false
        coverTop.isActive = false
        let over = l.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -keyboardOverlap)
        over.priority = .init(999)
        lineOverKeyboard = over
        lineConstraints = [
            l.leadingAnchor.constraint(equalTo: leadingAnchor),
            l.trailingAnchor.constraint(equalTo: trailingAnchor),
            over,
            l.bottomAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.bottomAnchor),
            // The background under the line, down over the keyboard's place and the home indicator.
            cover.topAnchor.constraint(equalTo: l.bottomAnchor),
        ]
        NSLayoutConstraint.activate(lineConstraints)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        laidOut?()
    }

    /// How far the keyboard (docked, or a hardware keyboard's shortcut bar) reaches up over the note's bottom, from its
    /// real frame (Editors.keyboard). Not the keyboard layout guide: inside the iPad's split, under SwiftUI's host, the
    /// guide stayed at the safe area's bottom with the keyboard up (measured on the simulator, iOS 27.2, 2026-12-12).
    var keyboardOverlap: CGFloat = 0 { didSet { lineOverKeyboard?.constant = -keyboardOverlap } }
    private var lineOverKeyboard: NSLayoutConstraint?

    init(bar: KeyboardBar) {
        dock = EditorDock(bar: bar)
        super.init(frame: .zero)
        // The screen's margins (system minimum plus safe area) reach the text view, so text lines up with the title.
        preservesSuperviewLayoutMargins = true
        addSubview(dock)
        cover.backgroundColor = .systemBackground
        cover.isUserInteractionEnabled = false
        cover.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cover)
        addSubview(topShield)
        topShield.translatesAutoresizingMaskIntoConstraints = false
        keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            cover.leadingAnchor.constraint(equalTo: leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: trailingAnchor),
            cover.bottomAnchor.constraint(equalTo: bottomAnchor),
            coverTop,
            topShield.topAnchor.constraint(equalTo: topAnchor),
            topShield.leadingAnchor.constraint(equalTo: leadingAnchor),
            topShield.trailingAnchor.constraint(equalTo: trailingAnchor),
            topShield.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Puts the view on screen; the one it replaces stays until the caller has moved the input (`retire`), so the
    /// keyboard passes from one note to the next without going down.
    func show(_ tv: NoteTextView) -> NoteTextView? {
        guard shown !== tv else { return nil }
        let old = shown
        tv.frame = bounds
        tv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        insertSubview(tv, belowSubview: cover)
        shown = tv
        return old
    }
}

/// See EditorContainer.topShield: solid where the navigation bar's buttons are, fading out over the last 18 points
/// above the safe area's top, where the first line rests.
final class TopShield: UIView {
    private let solid = UIView()
    private let fade = Fade(reversed: true)
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        solid.backgroundColor = .systemBackground
        for v in [solid, fade] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            solid.topAnchor.constraint(equalTo: topAnchor),
            solid.leadingAnchor.constraint(equalTo: leadingAnchor),
            solid.trailingAnchor.constraint(equalTo: trailingAnchor),
            fade.topAnchor.constraint(equalTo: solid.bottomAnchor),
            fade.leadingAnchor.constraint(equalTo: leadingAnchor),
            fade.trailingAnchor.constraint(equalTo: trailingAnchor),
            fade.bottomAnchor.constraint(equalTo: bottomAnchor),
            fade.heightAnchor.constraint(equalToConstant: 18),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Holds the input (and so the counter bar, its accessory) while no text does in the editor; its undo is the window's,
/// the one History, so shake and ⌘Z work here as on the list. On the iPad's two columns too, without the bar (the
/// counter line stands in the note there): with the keyboard put away nothing held the input, and ⌘Z and shake found no
/// undo manager (code review 2026-12-13, M8).
final class EditorDock: UIView {
    let bar: KeyboardBar
    /// Off while the editor is not the screen in front (the list, a push or pop in progress).
    var enabled = false
    /// The bar rides on it (the iPhone's stack); not on the two columns.
    var accessory = true

    init(bar: KeyboardBar) {
        self.bar = bar
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { enabled && window != nil }
    override func becomeFirstResponder() -> Bool {
        if accessory {
            bar.under = window?.safeAreaInsets.bottom ?? 0
            bar.fit(to: window)
        }
        return super.becomeFirstResponder()
    }
    override var inputAccessoryView: UIView? { accessory ? bar : nil }
    override var undoManager: UndoManager? { window?.undoManager }
}

@MainActor final class Editors: NSObject, UITextViewDelegate, NSTextStorageDelegate {
    weak var model: Model?
    let library: Library
    let container: EditorContainer
    /// The next note shown takes the keyboard: a note always opens ready to type, at launch and from the list alike
    /// (his decision 2026-11-25: «просто всегда открывать клавиатуру»); a swipe down on the text puts it away.
    var focusNext = false

    /// Views of the notes opened most recently, the newest last. Each keeps its layout, caret and scroll; a big note's
    /// layout costs memory (10 M characters scrolled through: ~240 MB), so only a few stay.
    private var views: [UUID: NoteTextView] = [:]
    private var order: [UUID] = []
    private let keep = 6

    /// The font each storage carries, so a note opened again is not re-attributed.
    private let applied = NSMapTable<NSTextStorage, NSNumber>.weakToStrongObjects()
    /// While the editor itself changes the text or selection: the selection change that follows is not the person's.
    private var editing = false
    /// An edit was reported to the History and its storage change has not arrived yet.
    private var reported = false

    /// The counter and New Note, over the keyboard or at the bottom (EditorContainer places it). A plain view, not a
    /// toolbar: a toolbar folds what does not fit into an overflow «…», which once swallowed New Note (an extra tap).
    /// Here New Note is a fixed 44-point glass button on the right, the size of the bars' own buttons, and the counter
    /// is centred, held clear of it by constraints (KeyboardBar).
    let bar: KeyboardBar

    /// Room under the text for what covers the screen's bottom: the keyboard with the bar, or the bar alone (the safe
    /// area under it is added by UIKit), plus `reserve`. Set inside the keyboard's own animation (Model's keyboard
    /// observer).
    private(set) var keyboardInset: CGFloat = KeyboardBar.height
    /// What covers the screen's bottom without the reserve (the scroll indicator stops there).
    private var coveredInset: CGFloat = KeyboardBar.height

    /// Free room kept under the caret's line, above the bar's fade (his recording 2026-12-10: typed, Returned or pasted
    /// at the end, the caret slid under the fade over the bar and out of sight, «уходит в никуда», and the text could
    /// not be scrolled further). The fade's 24 points, so the caret's line is never under it, and two empty lines of
    /// the note's own font: room that grows with the text size and Dynamic Type, the same on every screen, as Apple
    /// Notes keeps the line typed in clear of its bar. UIKit's own typing scroll and scrollCaretIntoView both keep the
    /// caret above it, since it is part of the inset.
    /// On a small screen at the largest text sizes two lines would take a third of what stays above the keyboard
    /// (iPhone SE, AX3: 63-point lines), so the lines' room is capped at an eighth of the screen's height, never less
    /// than one line.
    var reserve: CGFloat {
        let line = font.lineHeight
        // On the iPad's two columns the note's own height (a Stage Manager window is no screen).
        let screen = split ? container.bounds.height : container.window?.bounds.height ?? 667
        return (Fade.height + min(2 * line, max(line, screen / 8))).rounded(.up)
    }
    func keyboard(frame end: CGRect, duration: Double, curve: UInt) {
        // A back swipe: the keyboard slides away with the screen, and comes back if the swipe is let go; the text keeps
        // its room and place meanwhile. Reported as the keyboard hiding (end at the screen's bottom) and then showing in
        // two steps (357, then 384 points), the room went to the bar's alone, the text scrolled 293 points along with
        // the swipe and stayed there after the swipe was let go (measured on the simulator 2026-11-27).
        keyboardEnd = (end, withBar: !split)
        if split { splitKeyboard(frame: end, duration: duration, curve: curve); return }
        if heldForSwipe { return }
        if let tc = editorTransition, tc.isInteractive {
            heldForSwipe = true
            container.holdCover(true)
            tc.animate(alongsideTransition: nil) { [weak self] _ in
                // The keyboard's own return comes a moment after a cancelled swipe's end.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard let self else { return }
                    self.heldForSwipe = false
                    self.container.holdCover(false)
                }
            }
            return
        }
        // The bar alone at the screen's bottom while the text view keeps the input: the end of a finger's dismissal
        // (UIKit lets the text view go a moment after the keyboard has gone) or a hardware keyboard. It stands above
        // the home indicator then, as in the dock; over the software keyboard it has no room under it.
        if let tv = container.shown, tv.isFirstResponder, end.height > 0 {
            let alone = end.height <= bar.frame.height + 1
            bar.under = alone ? (container.window?.safeAreaInsets.bottom ?? 0) : 0
        }
        bar.settle(duration: duration, curve: curve)
        guard let tv = container.shown ?? views.values.first, let w = container.window else { return }
        let top = container.convert(w.convert(end, from: nil), from: w).minY   // the screen's coordinates into ours
        let covered = max(0, container.bounds.maxY - top)
        let base = max(KeyboardBar.height, covered - tv.safeAreaInsets.bottom)
        if tv.isFirstResponder, end.height > bar.frame.height + 1 { typingInset = base }
        guard base != coveredInset || base + reserve != keyboardInset else { return }
        setInsets(base)
        // After a turn the keyboard's new frame comes last: the caret's line follows it inside the keyboard's own
        // animation (this notification's), not a frame later in layout (a one-line jump in landscape).
        if tv.caretPending { tv.scrollCaretIntoView(animated: false) }
    }

    /// The keyboard has stopped: the room under the text measured from the bar itself, where it stands. A keyboard's
    /// frame in its notification does not always hold the bar riding on it: after a note was opened the last one
    /// reported 328 points with the bar standing 384 points up, and the text's last 56 points lay under the bar (measured
    /// on the simulator 2026-12-10). The caret's line, in view before, is kept in view.
    func keyboardSettled() {
        guard !heldForSwipe, !split, let tv = container.shown, tv.isFirstResponder, bar.window != nil, container.window != nil else { return }
        let top = bar.convert(bar.bounds, to: container).minY + max(0, bar.bounds.height - KeyboardBar.height - bar.under)
        let base = max(KeyboardBar.height, container.bounds.maxY - top - tv.safeAreaInsets.bottom)
        guard abs(base - coveredInset) > 0.5 else { return }
        let caretShown = tv.caretInView
        setInsets(base)
        typingInset = base
        if caretShown { tv.scrollCaretIntoView(animated: true) }
    }

    /// A back swipe is under way (keyboard(frame:)).
    private var heldForSwipe = false
    /// The navigation transition the editor's screen is in, if any.
    private var editorTransition: UIViewControllerTransitionCoordinator? {
        sequence(first: container as UIResponder, next: \.next).compactMap { $0 as? UIViewController }.first?.transitionCoordinator
    }

    /// The room the keyboard and the bar took last time (a first guess before the keyboard has been seen): a note
    /// opening with the keyboard coming up gets it at once, so its end is placed above where the keyboard will stop
    /// and nothing scrolls when it arrives (it scrolled in three jumps, 236, 77 and 44 points, after the push).
    private var typingInset: CGFloat?

    /// Every kept view's room under the text: what covers the bottom plus the reserve; the scroll indicator without it.
    private func setInsets(_ covered: CGFloat) {
        coveredInset = covered
        keyboardInset = covered + reserve
        for v in views.values { Editors.setInset(keyboardInset, indicator: covered, of: v) }
    }

    private static func setInset(_ inset: CGFloat, indicator: CGFloat, of v: UITextView) {
        if v.contentInset.bottom != inset { v.contentInset.bottom = inset }
        if v.verticalScrollIndicatorInsets.bottom != indicator { v.verticalScrollIndicatorInsets.bottom = indicator }
    }

    func showFacts(_ facts: Facts?) { bar.facts = facts; line.facts = facts }
    /// In the counter's place while it stands (Library.trouble): the narrow line has room for one of the two.
    func showTrouble(_ words: String?) { bar.trouble = words; line.trouble = words }

    // MARK: the iPad's two columns

    /// The counter line of the iPad's two columns: a fixed line at the note's bottom, above the keyboard when one is
    /// docked, at the bottom with no keyboard, a floating one or a hardware one. Not the keyboard's accessory as on the
    /// iPhone: on the iPad that bar lies over the keyboard's shortcut bar and leaves with a floating keyboard.
    let line = CounterLine()
    /// The two columns are in front (Model.split).
    private(set) var split = false

    func splitChanged(_ on: Bool) {
        split = on
        // The line's place over the keyboard comes from the keyboard's last frame, whichever form heard it: a keyboard
        // put away while the stack was in front left the line, and the cover under it, at the keyboard's old top once
        // the two columns came back (code review 2026-12-13, M3).
        container.keyboardOverlap = on ? splitOverlap(keyboardWithoutBar) : 0
        container.setLine(on ? line : nil)
        container.dock.accessory = !on
        if container.dock.isFirstResponder { container.dock.reloadInputViews() }
        for v in views.values {
            v.inputAccessoryView = on ? nil : bar
            v.setNeedsLayout()
        }
        if let tv = container.shown, tv.isFirstResponder { tv.reloadInputViews() }
        if on {
            container.setNeedsLayout()
        } else {
            // The stack's bar: its first place until the keyboard's own notification says where it stands.
            setInsets(KeyboardBar.height)
        }
        if container.shown?.isFirstResponder == false { dockIfIdle() }
        // The slot of the form now in front takes the editor, should it have joined the window before the change
        // (EditorHost.Slot.adopt refuses the other form's).
        DispatchQueue.main.async { [weak self] in
            self?.slots.allObjects.first { $0.window != nil && $0.inSplitColumn == on }?.adopt()
        }
    }
    /// The editor's hosts (EditorHost.Slot) that have been on screen, the note column's and the stack's.
    let slots = NSHashTable<EditorHost.Slot>.weakObjects()
    /// The keyboard's last end frame, in the screen's coordinates (nil before one is heard), and whether the stack's bar
    /// rode on it then (heard with the stack in front).
    private var keyboardEnd: (frame: CGRect, withBar: Bool)?
    /// The last keyboard without the stack's bar, which the two columns do not show: the bar alone is no keyboard (as
    /// in `keyboard(frame:)`), and over a keyboard its height comes off the top.
    private var keyboardWithoutBar: CGRect? {
        guard let (e, withBar) = keyboardEnd else { return nil }
        guard withBar else { return e }
        let h = max(bar.frame.height, KeyboardBar.height)
        if e.height <= h + 1 { return CGRect(x: e.minX, y: e.maxY, width: e.width, height: 0) }
        return CGRect(x: e.minX, y: e.minY + h, width: e.width, height: e.height - h)
    }

    /// How far a keyboard of this frame reaches over the note's bottom on the two columns: a keyboard that does not
    /// reach the screen's bottom edge (floating) or is gone covers nothing; the note's frame and the keyboard's are
    /// compared on the screen, so a Stage Manager window that ends above the keyboard is not moved.
    private func splitOverlap(_ end: CGRect?) -> CGFloat {
        guard let end, let w = container.window, let screen = w.windowScene?.screen else { return 0 }
        let kb = w.convert(end, from: screen.coordinateSpace)   // the end frame is in the screen's coordinates
        let docked = end.height > 0 && end.maxY >= screen.bounds.height - 1
        let mine = container.convert(container.bounds, to: w)
        return docked ? max(0, mine.maxY - kb.minY) : 0
    }

    /// The keyboard moved, on the iPad's two columns: the line goes to its top inside the keyboard's own animation
    /// (splitOverlap).
    private func splitKeyboard(frame end: CGRect, duration: Double, curve: UInt) {
        guard container.window != nil else { return }
        let overlap = splitOverlap(end)
        guard abs(overlap - container.keyboardOverlap) > 0.5 else { return }
        UIView.animate(withDuration: duration, delay: 0, options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState]) {
            self.container.keyboardOverlap = overlap
            self.container.layoutIfNeeded()
        }
    }

    /// The room under the text on the iPad's two columns: what the line and everything under it cover, measured from
    /// where the line stands after layout (the real keyboard's frame, through the keyboard layout guide), plus the
    /// reserve. Runs inside the keyboard's own animation, so the text moves with it. The caret's line, in view before,
    /// stays in view (a rotation with the keyboard up: NoteTextView.restoreAnchor keeps it too).
    private func splitInsets() {
        guard split, let tv = container.shown, line.superview === container, container.bounds.height > 0 else { return }
        let top = line.frame.minY
        let base = max(0, container.bounds.maxY - top - tv.safeAreaInsets.bottom)
        guard abs(base - coveredInset) > 0.5 || abs(base + reserve - keyboardInset) > 0.5 else { return }
        let caretShown = tv.isFirstResponder && tv.caretInView
        setInsets(base)
        if tv.caretPending || tv.endPending { tv.setNeedsLayout() }
        else if caretShown { tv.scrollCaretIntoView(animated: false) }
    }

    init(model: Model) {
        self.model = model
        library = model.library
        bar = KeyboardBar(compose: {})
        container = EditorContainer(bar: bar)
        super.init()
        keyboardInset = coveredInset + reserve
        library.composing = { [weak self] n in self?.views[n.id].map { $0.isFirstResponder && $0.markedTextRange != nil } == true }
        // Another device's edit under the keyboard: told as every edit of our own is, or autocorrection and dictation go
        // on from the text as it was.
        library.aroundRemote = { [weak self] n, edit in
            guard let tv = self?.views[n.id], tv.isFirstResponder else { return edit() }
            tv.inputDelegate?.selectionWillChange(tv)
            tv.inputDelegate?.textWillChange(tv)
            edit()
            tv.inputDelegate?.textDidChange(tv)
            tv.inputDelegate?.selectionDidChange(tv)
        }
        container.laidOut = { [weak self] in self?.splitInsets() }
        // Another field let the input go (Find in Note's field closed, a rename): the dock takes it back once the turn
        // is over and nothing else has.
        NotificationCenter.default.addObserver(forName: UITextField.textDidEndEditingNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.dockIfIdle() } }
        }
        // Builds up to 0.2 kept each note's caret here; a note now always opens at its end.
        UserDefaults.standard.removeObject(forKey: "caret")
        bar.compose = { [weak self] in self?.model?.compose() }
        NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.deviceTurned() }
        }
    }

    /// The phone was turned: the screen will follow. Heard before the interface starts to turn (the root controller's
    /// viewWillTransition was not called for this window), so the text view takes its picture of the page as it is.
    private func deviceTurned() {
        guard let tv = container.shown, let scene = container.window?.windowScene else { return }
        let target: UIInterfaceOrientation
        switch UIDevice.current.orientation {
        case .portrait: target = .portrait
        case .landscapeLeft: target = .landscapeRight   // the device's left is the interface's right
        case .landscapeRight: target = .landscapeLeft
        default: return
        }
        guard target != scene.effectiveGeometry.interfaceOrientation,
              scene.windows.first?.rootViewController?.supportedInterfaceOrientations.contains(UIInterfaceOrientationMask(rawValue: 1 << UInt(target.rawValue))) ?? true
        else { return }
        tv.prepareForTurn()
    }

    // MARK: fonts

    /// Dynamic Type's body size at the synced percentage, in San Francisco.
    var font: UIFont {
        let base = UIFont.preferredFont(forTextStyle: .body).pointSize
        return UIFont.systemFont(ofSize: (base * CGFloat(library.textSize) / 100).rounded())
    }
    var attributes: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: UIColor.label] }

    private func attribute(_ st: NSTextStorage) {
        let f = font
        guard applied.object(forKey: st)?.doubleValue != Double(f.pointSize) else { return }
        applied.setObject(NSNumber(value: Double(f.pointSize)), forKey: st)
        guard st.length > 0 else { return }
        st.beginEditing()
        st.setAttributes([.font: f, .foregroundColor: UIColor.label], range: NSRange(location: 0, length: st.length))
        Direction.fix(st, around: NSRange(location: 0, length: st.length))
        st.endEditing()
    }

    /// Text size or Dynamic Type changed: the views kept get the new font now, the others when they are opened.
    func applyTextSize() {
        let a = attributes
        for v in views.values {
            attribute(v.textStorage)
            v.typingAttributes = a
        }
        // The reserve is lines of the note's font.
        setInsets(coveredInset)
    }

    // MARK: views

    func view(for note: Note) -> NoteTextView {
        if let v = views[note.id], v.note === note {
            order.removeAll { $0 == note.id }
            order.append(note.id)
            return v
        }
        let st = note.storage
        st.delegate = self
        attribute(st)
        let tc = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = true
        let lm = NSLayoutManager()
        lm.allowsNonContiguousLayout = true
        lm.addTextContainer(tc)
        st.addLayoutManager(lm)
        let tv = NoteTextView(frame: container.bounds, textContainer: tc)
        tv.note = note
        tv.editors = self
        tv.delegate = self
        tv.undoProxy.history = library.history.undoManager
        tv.undoProxy.textView = tv
        tv.typingAttributes = attributes
        tv.inputAccessoryView = split ? nil : bar
        tv.pasteConfiguration = NoteDrops.configuration   // a drop as a paste (Drop.swift)
        tv.pasteDelegate = drops
        tv.textDropDelegate = drops
        tv.textDragDelegate = drops
        tv.contentInset.bottom = keyboardInset
        tv.verticalScrollIndicatorInsets.bottom = coveredInset
        views[note.id] = tv
        order.append(note.id)
        evict()
        return tv
    }

    private func evict() {
        while order.count > keep {
            let id = order.removeFirst()
            if let v = views.removeValue(forKey: id), v !== container.shown { drop(v) }
        }
    }

    private func drop(_ v: NoteTextView) {
        v.removeFromSuperview()
        v.textStorage.removeLayoutManager(v.layoutManager)
    }

    /// Notes that left the library lose their views (a deleted note's view would hold its layout for nothing).
    func dropViews(keeping ids: Set<UUID>) {
        for (id, v) in views where !ids.contains(id) && v.note !== model?.current {
            views[id] = nil
            order.removeAll { $0 == id }
            drop(v)
        }
    }

    /// Puts the current note's view on screen.
    func showCurrent() {
        guard let n = model?.current else { return }
        let tv = view(for: n)
        // While the input passes from the note left to this one, the dock stays out of it.
        otherInput = true
        let old = container.show(tv)
        container.dock.enabled = true
        if focusNext {
            focusNext = false
            focusTarget = tv
            focusTries = 0
            tryFocus()
        }
        if let old {
            if old.isFirstResponder { _ = old.resignFirstResponder() }
            old.removeFromSuperview()
        }
        otherInput = false
        dockIfIdle()
    }

    /// The view that takes the keyboard once its screen has settled, and how many frames it has waited for that.
    private weak var focusTarget: NoteTextView?
    private var focusTries = 0

    /// The keyboard for a note just shown, the moment its screen is in its final place: at the end of a push, so it
    /// rises from the bottom as in Notes (his recording: push, then the keyboard up; taken during the push UIKit carried
    /// it in sideways with the view), at once when nothing moves (launch, an arrival, a switch with the keyboard up: the
    /// new note takes the input before the old view goes, so the keyboard stays up between them).
    ///
    /// Asked again each frame until it holds (at most ~2 s), not once: a row tapped within ~0.5 s of Back met SwiftUI
    /// putting the new screen's view in the window before its controller joined the navigation stack, then moving it
    /// there; the input taken in that first place was lost with the move and the note opened with no keyboard (his
    /// recording, «Third Note», ~4 s with no caret; OpenTests: every open within ~0.5 s of Back, and a transition's
    /// completion arriving with the view out of the window).
    private func tryFocus(afterTransition: Bool = false) {
        guard let tv = focusTarget else { return }
        guard tv === container.shown, model?.path.isEmpty == false, !tv.isFirstResponder else { focusTarget = nil; return }
        let vc = sequence(first: tv as UIResponder, next: \.next).compactMap { $0 as? UIViewController }.first
        if tv.window != nil, vc?.isSettled ?? true {
            if !afterTransition, let tc = vc?.transitionCoordinator {
                tc.animate(alongsideTransition: nil) { [weak self] _ in self?.tryFocus(afterTransition: true) }
                return
            }
            if tv.becomeFirstResponder() {
                focusTarget = nil
                return
            }
        }
        focusTries += 1
        guard focusTries < 120 else { focusTarget = nil; return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in self?.tryFocus() }
    }

    /// The app's one navigation stack, found from the window: the editor's own screen may already be out of it.
    private var nav: UINavigationController? {
        func find(_ vc: UIViewController?) -> UINavigationController? {
            guard let vc else { return nil }
            if let n = vc as? UINavigationController { return n }
            for c in vc.children { if let n = find(c) { return n } }
            return nil
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return find((container.window ?? scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first)?.rootViewController)
    }

    /// The stack's push or pop under way (a back swipe held half-way too).
    var stackTransition: UIViewControllerTransitionCoordinator? { nav?.transitionCoordinator }
    var stackMoving: Bool { stackTransition != nil }

    /// The editor is the stack's top screen (or on its way there).
    var editorOnTop: Bool {
        (nav?.viewControllers.count ?? 0) > 1   // the stack is the list and, above it, the editor
    }

    /// The editor left the screen: the bar goes with it.
    func leave() {
        container.dock.enabled = false
        container.shown?.resignFirstResponder()
        if container.dock.isFirstResponder { container.dock.resignFirstResponder() }
    }

    // MARK: the caret

    /// The caret of a note being opened (launch, the list, New Note): always at the end of its
    /// text, scrolled into view, the keyboard coming up, so typing goes on where the text ends (his decision
    /// 2026-11-26). Until then each note's caret was stored on this device and put back, so some notes opened at
    /// their start and others at their end, the same way each time.
    func openAtEnd(_ note: Note) {
        let tv = view(for: note)
        editing = true
        tv.selectedRange = NSRange(location: note.storage.length, length: 0)
        editing = false
        if !tv.isFirstResponder, !split {
            setInsets(typingInset ?? (container.window?.bounds.height ?? 852) * 0.42)
        }
        tv.endPending = true
        tv.setNeedsLayout()
    }

    /// A note opened from the list's search: the caret at a place in the text, its line kept in view through the push and
    /// the keyboard, as openAtEnd keeps the end, until the person scrolls, moves the caret or types.
    func open(_ note: Note, at place: Int) {
        let tv = view(for: note)
        editing = true
        tv.selectedRange = NSRange(location: min(place, note.storage.length), length: 0)
        editing = false
        tv.endPending = false
        tv.caretPending = true
        tv.setNeedsLayout()
    }

    /// What is selected in a note, nil when nothing is (Model.countSelection).
    func selection(in note: Note) -> NSRange? {
        guard let r = views[note.id]?.selectedRange, r.length > 0, NSMaxRange(r) <= note.storage.length else { return nil }
        return r
    }

    func endEditing() { container.shown?.resignFirstResponder() }

    /// The Undo button and its Redo: through the shown view's manager, so the keyboard hears of the change.
    func undo() { (container.shown?.undoManager ?? library.history.undoManager).undo() }
    func redo() { (container.shown?.undoManager ?? library.history.undoManager).redo() }

    func findInNote() {
        guard let tv = container.shown else { return }
        tv.letFindScroll()
        otherInput = true
        tv.findInteraction?.presentFindNavigator(showingReplace: false)
        otherInput = false
    }

    /// The system share sheet with the note's text as it is now (plain text), grown out of the Share button as in
    /// Notes. Its source item is the navigation bar's own Share item (SwiftUI's toolbar buttons are bar button items
    /// there); a search of the window by label had found another view on a device and the sheet rose from the bottom.
    func share() {
        guard let tv = container.shown, let window = tv.window, let vc = window.rootViewController else { return }
        let text = tv.textStorage.mutableString.copy() as! String
        let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let pop = sheet.popoverPresentationController, let item = Editors.shareItem(from: tv) { pop.sourceItem = item }
        // The keyboard goes down under the sheet and comes back when it closes, as in Notes (his frames 2026-11-25):
        // the text keeps first responder throughout.
        var top = sequence(first: tv as UIResponder, next: \.next).compactMap { $0 as? UIViewController }.first ?? vc
        while let p = top.presentedViewController { top = p }
        top.present(sheet, animated: true)
    }

    /// ⌘S on the iPad, the Mac's Save…: the open note as «<name>.txt», UTF-8, wherever the system's Files picker puts
    /// it (the Mac's Ask Each Time; a folder chosen once would need a bookmark kept for good, and the picker opens on
    /// the place it was last used anyway). The copy handed to the picker is a temporary file, removed once the picker
    /// is done with it, so the app keeps nothing (dev/rules.md section 3).
    func save() {
        guard saving == nil, !savingPending else { return }
        guard let tv = container.shown, let note = tv.note, let window = tv.window, let vc = window.rootViewController else { return }
        let snap = note.textSnapshot
        let name = Note.fileName(note.title) + ".txt"
        savingPending = true
        Task { @MainActor [weak self] in
            let written: (dir: URL, url: URL)? = await Task.detached(priority: .userInitiated) {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(Editors.saveFolder + UUID().uuidString, isDirectory: true)
                let url = dir.appendingPathComponent(name)
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try Store.utf8(snap).write(to: url, options: .atomic)
                    return (dir, url)
                } catch {
                    try? FileManager.default.removeItem(at: dir)
                    return nil
                }
            }.value
            guard let self else {
                if let written { try? FileManager.default.removeItem(at: written.dir) }
                return
            }
            self.savingPending = false
            guard let written else { return }
            var top = vc
            while let p = top.presentedViewController { top = p }
            guard !(top is UIDocumentPickerViewController), top.view.window != nil else {
                try? FileManager.default.removeItem(at: written.dir)
                return
            }
            let picker = UIDocumentPickerViewController(forExporting: [written.url], asCopy: true)
            let done = SaveDone(dir: written.dir) { [weak self] in self?.saving = nil }
            self.saving = done
            picker.delegate = done
            top.present(picker, animated: true)
        }
    }
    private var saving: SaveDone?
    private var savingPending = false
    /// The drops into a note (Drop.swift); the text views hold their paste delegate weakly.
    private lazy var drops: NoteDrops = { let d = NoteDrops(); d.editors = self; return d }()

    /// The temporary folders of Save… begin with this (Merum.removeLeftFiles).
    nonisolated static let saveFolder = "merum-save-"

    private static func shareItem(from view: UIView) -> UIBarButtonItem? {
        let vcs = sequence(first: view as UIResponder, next: \.next).compactMap { $0 as? UIViewController }
        for vc in vcs {
            for nav in [vc.navigationController, vc as? UINavigationController].compactMap({ $0 }) {
                for owner in [nav.topViewController, vc].compactMap({ $0 }) {
                    let ni = owner.navigationItem
                    let items = (ni.rightBarButtonItems ?? []) + ni.trailingItemGroups.flatMap(\.barButtonItems)
                    if let hit = items.first(where: { isShare($0) }) { return hit }
                }
            }
        }
        return nil
    }

    private static func isShare(_ item: UIBarButtonItem) -> Bool {
        item.title == "Share" || item.accessibilityLabel == "Share"
            || item.image?.accessibilityIdentifier == "square.and.arrow.up"
    }

    func select(_ range: NSRange, in note: Note) {
        let tv = view(for: note)
        guard NSMaxRange(range) <= note.storage.length else { return }
        // Undo selects what it brought back, as the Mac does, up to a size: with the keyboard up iOS word-counts any
        // selection it leaves (measured: redo of a 10 M paste 1.3 s, all of it that count), so a bigger restored text
        // gets the caret at its end instead.
        let range = range.length > 100_000 ? NSRange(location: NSMaxRange(range), length: 0) : range
        editing = true
        tv.selectedRange = range
        editing = false
        // After the view is in the window and laid out (a note just switched to).
        DispatchQueue.main.async { tv.scrollRangeToVisible(range) }
    }

    // MARK: edits, reported to the History

    func note(of tv: UITextView) -> Note? {
        guard let t = tv as? NoteTextView, let n = t.note else { return nil }
        model?.adopt(n)
        return n
    }

    func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        (tv as? NoteTextView)?.endPending = false
        guard let n = note(of: tv) else { return true }
        library.history.willReplace(in: n, range: range, with: text, as: .typing)
        reported = true
        holdSelection()
        return true
    }

    /// The edit menu holds only the plain edit commands: Cut, Copy, Paste, Select, Select All (his word 2026-12-05).
    /// Writing Tools, AutoFill, Look Up, Translate, Search Web, Share, Format and the rest are dropped.
    func textView(_ tv: UITextView, editMenuForTextInRanges ranges: [NSValue], suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: Self.plainEdit(suggestedActions))
    }

    private static let plainActions: Set<Selector> = [
        #selector(UIResponderStandardEditActions.cut(_:)), #selector(UIResponderStandardEditActions.copy(_:)),
        #selector(UIResponderStandardEditActions.paste(_:)), #selector(UIResponderStandardEditActions.select(_:)),
        #selector(UIResponderStandardEditActions.selectAll(_:)), #selector(UIResponderStandardEditActions.delete(_:))]

    static func plainEdit(_ elements: [UIMenuElement]) -> [UIMenuElement] {
        elements.flatMap { e -> [UIMenuElement] in
            if let c = e as? UICommand { return plainActions.contains(c.action) ? [c] : [] }
            if let m = e as? UIMenu {
                if m.identifier == .replace { return [m] }
                let kept = plainEdit(m.children)
                return kept.isEmpty ? [] : [m.replacingChildren(kept)]
            }
            return []   // UIActions: Writing Tools, Translate, Share and the like
        }
    }

    /// The selection change an edit makes by itself does not end the typing run; the person's own move does.
    private func holdSelection() {
        editing = true
        DispatchQueue.main.async { [weak self] in self?.editing = false }
    }

    /// The keyboard went down (Done, a swipe, the finger's drag): the dock takes the input in the same turn, so UIKit
    /// moves the keyboard away and leaves the bar, one change, instead of taking both away and bringing the bar back.
    func textViewDidEndEditing(_ tv: UITextView) {
        dockIfIdle()
    }

    /// Whether the dock should take the input from the text view leaving it: the editor in front, and no other input
    /// on its way in (Find in Note's field).
    var dockTakesOver: Bool {
        let d = container.dock
        return d.enabled && d.window != nil && !d.isFirstResponder && !otherInput
    }
    /// Set while something else takes the input from the text view on purpose.
    var otherInput = false

    /// The dock holds the input whenever the editor is in front and nothing else does.
    func dockIfIdle() {
        let d = container.dock
        guard d.enabled, !otherInput, d.window != nil, !d.isFirstResponder, !(d.window?.firstResponderIsSomething ?? true) else { return }
        d.becomeFirstResponder()
    }

    func scrollViewWillBeginDragging(_ sv: UIScrollView) {
        (sv as? NoteTextView)?.endPending = false
        (sv as? NoteTextView)?.caretPending = false
        (sv as? NoteTextView)?.following = false
    }

    func textViewDidChangeSelection(_ tv: UITextView) {
        model?.countSelection()
        guard !editing, tv.markedTextRange == nil else { return }
        (tv as? NoteTextView)?.endPending = false
        (tv as? NoteTextView)?.caretPending = false
        library.history.breakTyping()
    }

    /// Paste, cut and the text of a picture: straight into the storage, one History step.
    func replace(_ range: NSRange, with string: String, in tv: NoteTextView, kind: History.Kind) {
        tv.endPending = false
        guard let n = note(of: tv), NSMaxRange(range) <= n.storage.length else { return }
        let length = (string as NSString).length
        guard range.length > 0 || length > 0 else { return }
        library.history.willReplace(in: n, range: range, with: string, as: kind)
        reported = true
        holdSelection()
        let st = n.storage
        tv.inputDelegate?.selectionWillChange(tv)
        tv.inputDelegate?.textWillChange(tv)
        st.beginEditing()
        st.replaceCharacters(in: range, with: string)
        if length > 0 { st.setAttributes(attributes, range: NSRange(location: range.location, length: length)) }
        st.endEditing()
        tv.selectedRange = NSRange(location: range.location + length, length: 0)
        tv.inputDelegate?.textDidChange(tv)
        tv.inputDelegate?.selectionDidChange(tv)
        // Placed as UIKit's typing places it (the caret's line just above the reserve), so the Return that follows does
        // not move the text again: scrollRangeToVisible stopped 85 points higher on a non-contiguous layout, and the next
        // Return pulled the text back down in one frame (his recording: 76 down, then 29 up).
        tv.followCaret()
    }

    /// A move inside one note (Drop.swift): UIKit is about to delete the lifted text without telling the delegate. The
    /// deletion is reported now, in an explicit undo group that the insertion joins (didMove closes it); the edit that
    /// comes is checked to be exactly this one, else the note's text steps go as for any unreported edit.
    func willMoveOut(_ range: NSRange, in tv: NoteTextView) -> Bool {
        guard let n = note(of: tv), range.length > 0, NSMaxRange(range) <= n.storage.length else { return false }
        library.history.undoManager.beginUndoGrouping()
        library.history.willReplace(in: n, range: range, with: "", as: .named("Drag"))
        movingOut = (n, range)
        return true
    }

    func didMove() {
        if let m = movingOut {   // the deletion never came: the step registered for it does not fit the text
            movingOut = nil
            library.history.dropText(of: m.note)
        }
        library.history.undoManager.endUndoGrouping()
    }
    /// Undo/Redo ran mid-move and already closed/undid the move's group: drop our local tracking without touching History.
    func abortMove() { movingOut = nil }
    /// Delivers a drop's PendingPaste directly into its note when the user switched away while Vision/loading ran.
    func finishPendingDrop(_ p: PendingPaste, with text: String) {
        reported = true
        library.finishPaste(p, with: text)
        reported = false
    }
    private var movingOut: (note: Note, range: NSRange)?

    // Every character change passes here. Text the core writes (undo, another device) takes the note's attributes, and
    // the paragraphs it touches their direction (shared/direction.swift: a paragraph that begins in Hebrew or Arabic sits
    // at the right edge, as on the Mac; a deletion too can turn one, its first letter gone or two paragraphs joined);
    // an edit nobody reported (a path of UIKit's that skips the delegate) would leave the History's ranges wrong, so
    // that note's text steps are dropped instead: the text is always right, undo of that run is lost.
    nonisolated func textStorage(_ st: NSTextStorage, willProcessEditing mask: NSTextStorage.EditActions,
                                 range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            if range.length > 0, (st.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont) != font {
                st.setAttributes(attributes, range: range)
            }
            library.willSettle(st)
            Direction.fix(st, around: range)
            if let m = movingOut, m.note.storage === st {
                movingOut = nil
                if range.length == 0, range.location == m.range.location, delta == -m.range.length { return }
            }
            if reported { reported = false; return }
            guard library.applying == nil, let n = views.values.first(where: { $0.textStorage === st })?.note,
                  library.contains(n) else { return }
            library.history.dropText(of: n)
        }
    }

    // MARK: paste, copy, cut

    /// Everything pasted becomes text through the core: files as their paths, rich text as its plain string, a
    /// picture with no file as the text Vision reads in it (on another thread; it lands where the caret was).
    func paste(into tv: NoteTextView) {
        guard let content = Paste.content(of: UIPasteboard.general) else { nothingToPaste(); return }
        switch content {
        case .text(let s):
            replace(tv.selectedRange, with: s, in: tv, kind: .paste)
        case .image(let image):
            // A picture is read by Vision (~0.4 s, a minute the first time); the core keeps the paste's place while
            // the person goes on typing or switches notes, and puts the text in as one «Paste». Adopt a draft first so
            // pasting into an empty library is saved, synced and undoable (as on the Mac, mac/editor.swift).
            guard let note = note(of: tv) else { return }
            let p = library.beginPaste(in: note, replacing: tv.selectedRange)
            Task { @MainActor [weak self] in
                let text = await Paste.recognize(image)
                guard let self else { return }
                self.reported = true   // the core reports this edit to the History itself
                let landed = self.library.finishPaste(p, with: text)
                self.reported = false
                if text.isEmpty { self.nothingToPaste() }
                // The text comes by itself, seconds later: said to who cannot see it land.
                else if landed != nil, self.container.shown?.note === p.note {
                    UIAccessibility.post(notification: .announcement, argument: String(text.prefix(200)))
                }
            }
        }
    }

    /// A picture with no text, or nothing that reads as text: the Mac beeps, here the phone's own «no».
    private func nothingToPaste() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }

    /// Plain text only: a styled copy of a huge selection costs seconds and carries a font nobody asked for.
    func copy(from tv: NoteTextView) {
        let r = tv.selectedRange
        guard r.length > 0 else { return }
        UIPasteboard.general.string = tv.textStorage.mutableString.substring(with: r)
    }

    func cut(from tv: NoteTextView) {
        let r = tv.selectedRange
        guard r.length > 0 else { return }
        copy(from: tv)
        replace(r, with: "", in: tv, kind: .cut)
    }

    /// ⌘+ ⌘− ⌘0 with a keyboard: the synced text size, one step.
    func stepTextSize(_ by: Int) {
        let sizes = Library.textSizes
        let i = sizes.firstIndex(of: library.textSize) ?? sizes.firstIndex(of: 100)!
        library.textSize = by == 0 ? 100 : sizes[max(0, min(sizes.count - 1, i + by))]
    }
}

/// A note's text view. Plain text, no detectors; its undo goes to the one History and it registers nothing itself.
final class NoteTextView: UITextView {
    var note: Note?
    weak var editors: Editors?
    let undoProxy = ForwardingUndoManager()

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        dataDetectorTypes = []
        allowsEditingTextAttributes = false
        writingToolsBehavior = .none   // his word 2026-12-05: no Writing Tools in a plain-text notepad (editMenu in Editors)
        traitOverrides.typesettingLanguage = Locale.Language(identifier: "en")
        backgroundColor = .systemBackground
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
        isFindInteractionEnabled = true
        accessibilityLabel = "Note"
        preservesSuperviewLayoutMargins = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var undoManager: UndoManager? { undoProxy }

    override func becomeFirstResponder() -> Bool {
        (inputAccessoryView as? KeyboardBar)?.under = 0
        (inputAccessoryView as? KeyboardBar)?.fit(to: window)
        return super.becomeFirstResponder()
    }

    private var handingOver = false
    /// Going off the keyboard hands the input straight to the dock: one change of inputs, which UIKit animates as the
    /// keyboard leaving and the bar staying. A plain resign and then the dock taking over were two changes: the bar went
    /// down with the keyboard nearly off the screen and came back up (measured: 80 points past its rest).
    override func resignFirstResponder() -> Bool {
        if !handingOver, isFirstResponder, let ed = editors, ed.dockTakesOver {
            handingOver = true
            defer { handingOver = false }
            return ed.container.dock.becomeFirstResponder() || super.resignFirstResponder()
        }
        return super.resignFirstResponder()
    }

    // Text lines up with the navigation title: the system's minimum margin for the width class (16 pt compact,
    // 20 pt regular, as UIKit's systemMinimumLayoutMargins on iPhone) plus the safe area, less the line padding.
    // Computed here: SwiftUI's host views between the screen and this view do not pass layout margins down.
    override func layoutSubviews() {
        let margin: CGFloat = traitCollection.horizontalSizeClass == .regular ? 20 : 16
        let pad = textContainer.lineFragmentPadding
        // The iPad too: the column's full width with these margins, as Notes (the owner's choice 2026-12-12 over a
        // text column capped at the readable width: «это тебе не книга, это заметки»).
        let left = safeAreaInsets.left + margin, right = safeAreaInsets.right + margin
        let inset = UIEdgeInsets(top: 8, left: left - pad, bottom: 8, right: right - pad)
        if textContainerInset != inset { textContainerInset = inset }
        super.layoutSubviews()
        if endPending, window != nil, bounds.height > 0 { scrollToEnd() }
        else if caretPending, window != nil, bounds.height > 0 {
            scrollCaretIntoView(animated: false)
            layoutVisible()
        }
    }

    // MARK: a width change (rotation, iPhone Duo's pose)

    /// What is on screen before the width changes, put back after the rewrap: the caret's line if it was in view, else
    /// the line at the top. Without it a rotation showed an empty page for the whole turn (the old scroll offset over
    /// text rewrapped shorter, or not laid out there yet) and then the text jumped a line into place.
    private enum Anchor { case caret, top(character: Int, offset: CGFloat) }
    private var anchor: Anchor?

    override var frame: CGRect {
        willSet { if newValue.width != frame.width { takeAnchor() } }
        didSet { if frame.width != oldValue.width { restoreAnchor() } }
    }
    override var bounds: CGRect {
        willSet { if newValue.width != bounds.width { takeAnchor() } }
        didSet { if bounds.width != oldValue.width { restoreAnchor() } }
    }

    /// Called before a turn moves anything (Editors.deviceTurned): the picture and the anchor are taken from the screen
    /// as it is. Safe areas and insets change before the text view's width does, and a picture taken at the width
    /// change was already 40 points low. The width change itself takes them too where no turn was heard of (iPhone
    /// Duo's pose).
    func prepareForTurn() { takeAnchor() }

    private var turnCovered = false
    private func takeAnchor() {
        guard anchor == nil, window != nil, bounds.width > 0, bounds.height > 0, textStorage.length > 0 else { return }
        if !turnCovered {
            turnCovered = true
            coverTurn()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.turnCovered = false
                self?.anchor = nil   // a flip between the two landscapes changes no width: its place is no later turn's
            }
        }
        guard !endPending else { return }
        let lm = layoutManager
        let a = adjustedContentInset
        let visibleTop = contentOffset.y + a.top - textContainerInset.top
        let visibleBottom = contentOffset.y + bounds.height - a.bottom - textContainerInset.top
        let caret = caretLine()
        if caret.maxY > visibleTop, caret.minY < visibleBottom, isFirstResponder { anchor = .caret; return }
        let g = lm.glyphIndex(for: CGPoint(x: 0, y: max(0, visibleTop)), in: textContainer)
        let line = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        anchor = .top(character: lm.characterIndexForGlyph(at: g), offset: visibleTop - line.minY)
    }

    private func restoreAnchor() {
        guard let a = anchor else { return }
        anchor = nil
        // The container takes the new width now, not at the next layout, so the anchor's line is found in the rewrap.
        if textContainer.size.width != bounds.width { textContainer.size.width = bounds.width }
        switch a {
        case .caret:
            // Kept in view from now until the person scrolls, moves the caret or types (caretPending), as a note opened
            // at its end is: the keyboard's new frame comes after the turn (placed over the old orientation's keyboard,
            // the text jumped 7 lines when it arrived), and on the iPad the note column passes through other widths
            // first (810, 480, then 750 points on an iPad 9 turned to landscape), so the lines above the caret are an
            // estimate that grows as they are laid out. Held for a second only, the caret ended 300-980 points under
            // the bottom (Turns, iPad 9, 2026-12-12 night).
            caretPending = true
            scrollCaretIntoView(animated: false)
        case .top(let c, let offset):
            let lm = layoutManager
            let g = lm.glyphIndexForCharacter(at: min(c, max(0, textStorage.length - 1)))
            let line = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
            let ins = adjustedContentInset
            let maxY = max(-ins.top, contentSize.height + ins.bottom - bounds.height)
            let y = min(maxY, max(-ins.top, line.minY + offset + textContainerInset.top - ins.top))
            if abs(y - contentOffset.y) > 0.5 { contentOffset.y = y }
        }
        layoutVisible()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// The text in view laid out now, so the next frame draws it (a rewrap left it for later: empty frames).
    private func layoutVisible() {
        let visible = CGRect(x: 0, y: contentOffset.y - textContainerInset.top, width: bounds.width, height: bounds.height)
        layoutManager.ensureLayout(forBoundingRect: visible, in: textContainer)
    }

    /// The text as it was, laid over the view while the turn runs and faded out with it: UIKit drops the text view's
    /// drawn text the moment its width changes and draws the rewrapped text only late in the turn, so the page was
    /// empty for ~0.2 s (the counter bar and the keyboard turned, the text did not).
    private func coverTurn() {
        // A bitmap made now: a snapshot view renders its source when the frame is drawn, by which time the source had
        // moved (40 points low) or lost its text.
        guard let sup = superview, let w = window, sup.bounds.width > 0, sup.bounds.height > 0 else { return }
        let r = frame
        let inWindow = sup.convert(r, to: w)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = true
        // The screen as drawn (drawHierarchy); the container's layer rendered by hand came out 60 points low.
        let image = UIGraphicsImageRenderer(size: r.size, format: format).image { _ in
            w.drawHierarchy(in: CGRect(origin: CGPoint(x: -inWindow.minX, y: -inWindow.minY), size: w.bounds.size), afterScreenUpdates: false)
        }
        let snap = UIImageView(image: image)
        snap.frame = r
        snap.isUserInteractionEnabled = false
        sup.insertSubview(snap, aboveSubview: self)
        UIView.animate(withDuration: 0.3, delay: 0.05, options: [.curveEaseOut]) { snap.alpha = 0 } completion: { _ in
            snap.removeFromSuperview()
        }
    }

    /// Whether the caret's line is on screen above what covers the text's bottom.
    var caretInView: Bool {
        let line = caretLine()
        let y = line.maxY + textContainerInset.top
        return y > contentOffset.y + adjustedContentInset.top && line.minY + textContainerInset.top < contentOffset.y + bounds.height
    }

    /// The caret's line in the container's coordinates.
    private func caretLine() -> CGRect {
        let lm = layoutManager
        let at = selectedRange.location + selectedRange.length, length = textStorage.length
        if at >= length, !lm.extraLineFragmentRect.isEmpty { return lm.extraLineFragmentRect }
        return lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: min(at, max(0, length - 1))), effectiveRange: nil)
    }

    /// A note just opened keeps its end in view (Editors.openAtEnd) through the push, the safe area arriving and the
    /// keyboard, until the person scrolls, moves the caret or types.
    var endPending = false
    /// The caret's line kept in view after a turn (restoreAnchor) or in a note opened from a search (Editors.open), until the person scrolls, moves the caret or types.
    var caretPending = false
    /// The layout refines its estimate of the lines not yet laid out: what is kept in view is put back.
    override var contentSize: CGSize {
        didSet { if (endPending || caretPending) && contentSize != oldValue { setNeedsLayout() } }
    }
    override func adjustedContentInsetDidChange() {
        super.adjustedContentInsetDidChange()
        if endPending || caretPending { setNeedsLayout() }
    }

    /// The end of the text just above the keyboard (or the bar), without animation.
    private func scrollToEnd() {
        selectedRange = NSRange(location: textStorage.length, length: 0)
        scrollCaretIntoView(animated: false)
    }

    /// The caret's line into view by UIKit's own rule for typing: its bottom (plus the text's bottom inset) at the
    /// bottom of what is visible, or its top at the top; nothing moves when it is visible. The line comes from the
    /// layout itself: on a non-contiguous layout scrollRangeToVisible stopped short of it. A move of up to two screens
    /// is animated; a longer one (a book pasted) is made at once, so the layout of everything between is not drawn.
    func scrollCaretIntoView(animated: Bool) {
        let lm = layoutManager
        let at = selectedRange.location + selectedRange.length
        let length = textStorage.length
        lm.ensureLayout(forCharacterRange: NSRange(location: max(0, min(at, length) - 1), length: min(1, length)))
        var line: CGRect
        if at >= length, !lm.extraLineFragmentRect.isEmpty || lm.numberOfGlyphs == 0 {
            line = lm.extraLineFragmentRect
        } else {
            let glyph = lm.glyphIndexForCharacter(at: min(at, max(0, length - 1)))
            line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        let top = line.minY + textContainerInset.top
        let bottom = line.maxY + textContainerInset.top + textContainerInset.bottom
        let a = adjustedContentInset
        var y = contentOffset.y
        if bottom > y + bounds.height - a.bottom { y = bottom + a.bottom - bounds.height }
        else if top - textContainerInset.top < y + a.top { y = top - textContainerInset.top - a.top }
        y = max(-a.top, y)
        guard abs(y - contentOffset.y) > 0.5 else { return }
        setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: animated && abs(y - contentOffset.y) < 2 * bounds.height)
    }

    /// The caret's line into view after an edit the editor makes itself (a paste, a cut, the text of a picture), and
    /// kept there while the layout settles: on a non-contiguous layout the line's place is an estimate until the text
    /// before it is laid out, and a paste of 2,800 characters at the end stopped 291 points short, the caret under the
    /// bar (measured on the simulator 2026-12-10). Looked at again after the move's animation and every 50 ms after, until
    /// the caret's line is in view and nothing moves (at most ~2 s); a drag by the person ends it
    /// (scrollViewWillBeginDragging).
    func followCaret() {
        scrollCaretIntoView(animated: true)
        following = true
        func again(_ n: Int, after: Double) {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                guard let self, self.following, n > 0 else { return }
                let before = self.contentOffset.y
                self.scrollCaretIntoView(animated: false)
                // Done once the caret's line is in view and nothing moved. Not on «nothing moved» alone: with no
                // keyboard on screen (a hardware keyboard, the iPhone's with the keyboard down) UITextView put the old
                // offset back right after a move while the text below was still being laid out, so a pass that changed
                // nothing ended the follow with the caret 600-1,100 points under the bar (2026-12-12, -merumCaret).
                if abs(self.contentOffset.y - before) > 0.5 || !self.caretLineShown { again(n - 1, after: 0.05) } else { self.following = false }
            }
        }
        again(40, after: 0.35)   // at most ~2 s more
    }
    var following = false

    /// The caret's whole line is above what covers the text's bottom and below its top inset.
    private var caretLineShown: Bool {
        let line = caretLine()
        let a = adjustedContentInset
        let top = line.minY + textContainerInset.top, bottom = line.maxY + textContainerInset.top
        return top >= contentOffset.y + a.top - 0.5 && bottom <= contentOffset.y + bounds.height - a.bottom + 0.5
    }

    /// Find scrolls to its matches: nothing kept in view (a note's end after opening, the caret after a turn) pulls the
    /// text back from them.
    func letFindScroll() { endPending = false; caretPending = false }
    override func find(_ sender: Any?) { letFindScroll(); super.find(sender) }
    override func findAndReplace(_ sender: Any?) { letFindScroll(); super.findAndReplace(sender) }

    override func paste(_ sender: Any?) { MainActor.assumeIsolated { editors?.paste(into: self) } }
    override func copy(_ sender: Any?) { MainActor.assumeIsolated { editors?.copy(from: self) } }
    override func cut(_ sender: Any?) { MainActor.assumeIsolated { editors?.cut(from: self) } }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // Anything on the pasteboard becomes text, so Paste is offered for pictures and files too. Counting the items
        // does not read them, so iOS asks no permission here.
        if action == #selector(paste(_:)) { return isEditable && UIPasteboard.general.numberOfItems > 0 }
        if action == #selector(pasteAndMatchStyle(_:)) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    /// The iPhone with a keyboard: the text's own ⌘+ ⌘− ⌘0. The iPad has them in its menu bar with the Mac's titles
    /// (KeyMenu); here as well they would show twice in the ⌘-hold overlay.
    override var keyCommands: [UIKeyCommand]? {
        if traitCollection.userInterfaceIdiom == .pad { return nil }
        return [UIKeyCommand(title: "Bigger", action: #selector(bigger), input: "+", modifierFlags: .command),
         UIKeyCommand(title: "Bigger", action: #selector(bigger), input: "=", modifierFlags: .command, attributes: .hidden),
         UIKeyCommand(title: "Smaller", action: #selector(smaller), input: "-", modifierFlags: .command),
         UIKeyCommand(title: "Actual Size", action: #selector(actualSize), input: "0", modifierFlags: .command)]
    }
    @objc private func bigger() { MainActor.assumeIsolated { editors?.stepTextSize(1) } }
    @objc private func smaller() { MainActor.assumeIsolated { editors?.stepTextSize(-1) } }
    @objc private func actualSize() { MainActor.assumeIsolated { editors?.stepTextSize(0) } }
}

/// Removes the temporary copy ⌘S handed to the Files picker, whether it was saved, cancelled or deallocated early.
final class SaveDone: NSObject, UIDocumentPickerDelegate {
    let dir: URL
    private var onDone: (() -> Void)?
    init(dir: URL, onDone: (() -> Void)? = nil) { self.dir = dir; self.onDone = onDone }
    deinit { try? FileManager.default.removeItem(at: dir) }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { clean() }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { clean() }
    private func clean() {
        try? FileManager.default.removeItem(at: dir)
        let cb = onDone; onDone = nil; cb?()
    }
}

/// What the text views and the window hand out as their undo manager. UIKit's own registrations (UITextView typing,
/// a text field in an alert) land here and are dropped; undo, redo and the questions the shake alert and the menus
/// ask go to the History's manager. The text view's keyboard is told around an undo, as UIKit does for its own.
final class ForwardingUndoManager: UndoManager {
    weak var history: UndoManager?
    weak var textView: UITextView?
    /// Registrations that came and were dropped (the test reads it).
    private(set) var dropped = 0

    override init() {
        super.init()
        groupsByEvent = false
        super.disableUndoRegistration()
    }

    override func registerUndo(withTarget target: Any, selector: Selector, object anObject: Any?) { dropped += 1 }
    override func prepare(withInvocationTarget target: Any) -> Any { dropped += 1; return super.prepare(withInvocationTarget: target) }
    override var isUndoRegistrationEnabled: Bool { false }
    override func enableUndoRegistration() {}
    override func disableUndoRegistration() {}
    override func beginUndoGrouping() {}
    override func endUndoGrouping() {}
    override var groupingLevel: Int { 0 }
    override func removeAllActions() {}
    override func removeAllActions(withTarget target: Any) {}
    override func setActionName(_ actionName: String) {}

    override func undo() { around { history?.undo() } }
    override func redo() { around { history?.redo() } }
    override func undoNestedGroup() { undo() }
    override var canUndo: Bool { history?.canUndo ?? false }
    override var canRedo: Bool { history?.canRedo ?? false }
    override var isUndoing: Bool { history?.isUndoing ?? false }
    override var isRedoing: Bool { history?.isRedoing ?? false }
    override var undoActionName: String { history?.undoActionName ?? "" }
    override var redoActionName: String { history?.redoActionName ?? "" }
    override var undoMenuItemTitle: String { history?.undoMenuItemTitle ?? super.undoMenuItemTitle }
    override var redoMenuItemTitle: String { history?.redoMenuItemTitle ?? super.redoMenuItemTitle }
    override func undoMenuTitle(forUndoActionName name: String) -> String {
        history?.undoMenuTitle(forUndoActionName: name) ?? super.undoMenuTitle(forUndoActionName: name)
    }
    override func redoMenuTitle(forUndoActionName name: String) -> String {
        history?.redoMenuTitle(forUndoActionName: name) ?? super.redoMenuTitle(forUndoActionName: name)
    }

    private func around(_ body: () -> Void) {
        let tv = textView
        tv?.inputDelegate?.selectionWillChange(tv)
        tv?.inputDelegate?.textWillChange(tv)
        body()
        tv?.inputDelegate?.textDidChange(tv)
        tv?.inputDelegate?.selectionDidChange(tv)
    }
}


/// The counter over the keyboard and New Note. Whatever the count, width or text size, New Note keeps its place and
/// size and the counter never reaches it.
final class KeyboardBar: UIInputView {
    private let label = UILabel()
    private let button = UIButton(configuration: .glass())
    private let fade = Fade()
    private let solid = UIView()
    var facts: Facts? { didSet { if facts != oldValue { update() } } }
    var trouble: String? { didSet { if trouble != oldValue { update() } } }
    private static let side: CGFloat = 16, gap: CGFloat = 8, size: CGFloat = 44
    static let height: CGFloat = 56
    var compose: () -> Void
    /// The bar's height as UIKit's input host reads it (a constraint: the host ignores a changed frame).
    private lazy var tall = heightAnchor.constraint(equalToConstant: KeyboardBar.height)
    private lazy var rowBottom = row.bottomAnchor.constraint(equalTo: bottomAnchor)
    private let row = UILayoutGuide()

    init(compose: @escaping () -> Void) {
        self.compose = compose
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: KeyboardBar.height), inputViewStyle: .default)
        // Sized by its height constraint (`tall`), which the input host follows only for a self-sizing input view.
        allowsSelfSizing = true
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .clear
        // The bar's text stops growing at the largest standard size, as the system bars' labels do.
        maximumContentSizeCategory = .extraExtraExtraLarge
        var c = UIButton.Configuration.glass()
        // A fixed size, as the bars' own buttons keep theirs at every text size; the bars' own weight (regular): the
        // medium glyph drew heavier than Back, Share and «…» over it (his recording 2026-12-10, «непропорционально»).
        let symbol = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        c.image = UIImage(systemName: "square.and.pencil", withConfiguration: symbol)
        c.preferredSymbolConfigurationForImage = symbol
        c.cornerStyle = .capsule
        button.configuration = c
        button.addAction(UIAction { [weak self] _ in self?.compose() }, for: .primaryActionTriggered)
        button.accessibilityLabel = "New Note"
        // The counter and New Note stop growing with the text size, as the system bars do, and show large while held.
        button.showsLargeContentViewer = true
        button.largeContentTitle = "New Note"
        button.largeContentImage = UIImage(systemName: "square.and.pencil")
        button.scalesLargeContentImage = true
        label.showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
        button.maximumContentSizeCategory = .large   // the glyph keeps the bars' buttons' size at every text size
        label.font = KeyboardBar.font(for: traitCollection)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.lineBreakMode = .byClipping
        label.adjustsFontSizeToFitWidth = true   // the last resort, after the shorter forms
        label.minimumScaleFactor = 0.5
        // Behind the row, solid down to the bar's bottom (the home indicator's strip too) with a 24-point fade above it,
        // so the text scrolling under the counter never shows through it. Part of the bar: it moves with it, frame by
        // frame (in the 0.2 build it was SwiftUI's, laid out by the keyboard's safe area, and vanished mid-drag).
        fade.isUserInteractionEnabled = false
        solid.isUserInteractionEnabled = false
        solid.backgroundColor = .systemBackground
        for v in [fade, solid, label, button] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let (side, gap, size) = (KeyboardBar.side, KeyboardBar.gap, KeyboardBar.size)
        // Inside the safe area: on iPhone Duo's outer display the system bars stand at the right edge (84 points).
        let safe = safeAreaLayoutGuide
        addLayoutGuide(row)
        NSLayoutConstraint.activate([
            tall,
            rowBottom,
            solid.topAnchor.constraint(equalTo: row.topAnchor),
            solid.bottomAnchor.constraint(equalTo: bottomAnchor),
            solid.leadingAnchor.constraint(equalTo: leadingAnchor),
            solid.trailingAnchor.constraint(equalTo: trailingAnchor),
            fade.bottomAnchor.constraint(equalTo: row.topAnchor),
            fade.heightAnchor.constraint(equalToConstant: Fade.height),
            fade.leadingAnchor.constraint(equalTo: leadingAnchor),
            fade.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.heightAnchor.constraint(equalToConstant: KeyboardBar.height),
            button.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -side),
            button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: size),
            button.heightAnchor.constraint(equalToConstant: size),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: side),
            label.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -gap),
            // Symmetric room on the left, so a centred counter never runs under New Note's mirror image.
            label.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: side + size + gap)
                .withPriority(.defaultHigh),
            // Centred while it can be; never at the price of overlapping New Note.
            label.centerXAnchor.constraint(equalTo: safe.centerXAnchor).withPriority(.defaultHigh),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Room under the row: the home indicator's safe area while the bar stands alone at the screen's bottom (the dock),
    /// none over the keyboard. Set before the input changes hands, so UIKit sizes the bar once for each place. UIKit
    /// gives the bar its new height at the start of the move, around the bar's bottom (the keyboard's top), so the row
    /// first keeps its place (`lift` as it was) and then moves along with the keyboard (`settle`).
    var under: CGFloat = 0 {
        didSet {
            guard under != oldValue else { return }
            UIView.performWithoutAnimation {
                tall.constant = KeyboardBar.height + under
                lift = oldValue
                layoutIfNeeded()
            }
        }
    }
    /// The window's width and the counter laid out for it before UIKit first shows the bar: at launch the bar came up
    /// 320 points wide and the counter's text grew letter by letter inside the keyboard's animation.
    func fit(to window: UIWindow?) {
        guard let w = window?.bounds.width, w > 0, abs(bounds.width - w) > 0.5 else { return }
        UIView.performWithoutAnimation {
            frame.size.width = w
            setNeedsLayout()
            layoutIfNeeded()
            update()
            layoutIfNeeded()
        }
    }

    /// How far the row stands above the bar's bottom.
    private var lift: CGFloat = 0 { didSet { rowBottom.constant = -lift } }
    /// With the keyboard's animation (its duration and curve, from its notification): the row goes to its place in
    /// the new height, along with the bar's move. The notification of a dock taking over comes outside any animation.
    func settle(duration: Double, curve: UInt) {
        guard lift != under else { return }
        // Going down to the dock, UIKit starts moving the bar on the next turn of the run loop, after this notification:
        // the row's own move starts with it (started here, it ran a frame ahead and the row rose 2 to 11 points first).
        if under > lift {
            DispatchQueue.main.async { [weak self] in self?.animateLift(duration: duration, curve: curve) }
        } else {
            animateLift(duration: duration, curve: curve)
        }
    }
    private func animateLift(duration: Double, curve: UInt) {
        guard lift != under else { return }
        lift = under
        UIView.animate(withDuration: duration, delay: 0, options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState]) {
            self.layoutIfNeeded()
        }
    }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: KeyboardBar.height + under) }
    override func layoutSubviews() { super.layoutSubviews(); update() }
    override func traitCollectionDidChange(_ previous: UITraitCollection?) { super.traitCollectionDidChange(previous); update() }
    override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); update() }

    private func update() {
        let room = safeAreaLayoutGuide.layoutFrame.width - 2 * (KeyboardBar.side + KeyboardBar.size + KeyboardBar.gap)
        let font = KeyboardBar.font(for: traitCollection)
        if label.font != font { label.font = font }
        let text = trouble ?? KeyboardBar.fit(facts, width: room, font: font)
        if label.text != text { label.text = text }
        label.accessibilityLabel = trouble ?? facts.map { $0.lines.joined(separator: ", ") }
    }

    /// The counter's font: caption at the person's text size, capped at the largest standard one.
    static func font(for traits: UITraitCollection) -> UIFont {
        let p = traits.preferredContentSizeCategory
        let size: UIContentSizeCategory = p.isAccessibilityCategory ? .extraExtraExtraLarge : p
        return .preferredFont(forTextStyle: .caption1, compatibleWith: UITraitCollection(preferredContentSizeCategory: size))
    }

    // MARK: the forms, longest first

    /// One wording in every note, short enough for the narrowest bar: «3,230 chars · 660 words · ≈ 810 tokens».
    /// Only the numbers shorten when even that does not fit («3M chars · 464K words · ≈ 999K tokens»). Until 0.2 the
    /// words themselves changed with the width the numbers left («30 Characters…» in one note, «… chars…» in the next).
    static func full(_ f: Facts) -> String { line(f) { $0.formatted(.number) } }
    static func compact(_ f: Facts) -> String { line(f) { $0.formatted(.number.notation(.compactName)) } }
    private static func line(_ f: Facts, _ number: (Int) -> String) -> String {
        func n(_ v: Int, _ one: String, _ many: String) -> String { "\(number(v)) \(v == 1 ? one : many)" }
        return f.prefix + [n(f.characters, "char", "chars"), n(f.words, "word", "words"), "≈\u{00A0}" + n(f.tokens, "token", "tokens")]
            .joined(separator: " · ")
    }
    /// The longest form that fits the width at the font's own size; the shorter one when none does (the label then
    /// shrinks its font a little).
    static func fit(_ f: Facts?, width: CGFloat, font: UIFont) -> String {
        guard let f else { return " " }
        let forms = [full(f), compact(f)]
        return forms.first { ($0 as NSString).size(withAttributes: [.font: font]).width <= width } ?? forms.last!
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: UILayoutPriority) -> NSLayoutConstraint { priority = p; return self }
}

/// The system background fading in from clear, top to bottom (reversed: fading out), in the current appearance.
final class Fade: UIView {
    /// The bar's fade over the text above it (KeyboardBar).
    static let height: CGFloat = 24
    override class var layerClass: AnyClass { CAGradientLayer.self }
    private let reversed: Bool
    init(reversed: Bool = false) {
        self.reversed = reversed
        super.init(frame: .zero)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (v: Fade, _) in v.paint() }
        paint()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func paint() {
        let c = UIColor.systemBackground.resolvedColor(with: traitCollection)
        let colors = [c.withAlphaComponent(0).cgColor, c.cgColor]
        (layer as! CAGradientLayer).colors = reversed ? colors.reversed() : colors
    }
}

private extension UIViewController {
    /// In its final place: reached from the window's root (or a presented controller) through its parents, and, inside
    /// a navigation stack, the top screen or part of it.
    var isSettled: Bool {
        var c: UIViewController = self
        while let p = c.parent { c = p }
        guard c === viewIfLoaded?.window?.rootViewController || c.presentingViewController != nil else { return false }
        guard let nav = navigationController, let top = nav.topViewController else { return true }
        var v: UIViewController? = self
        while let x = v { if x === top { return true }; v = x.parent }
        return false
    }
}

/// The iPad's counter line (Editors.line): the counter centred in a strip of the note's background with the bar's
/// fade above it, so text scrolling under it never shows through. No button: on the iPad New Note is in the top bar.
final class CounterLine: UIView {
    private let label = UILabel()
    private let fade = Fade()
    private let solid = UIView()
    static let height: CGFloat = 44
    private static let side: CGFloat = 20
    var facts: Facts? { didSet { if facts != oldValue { update() } } }
    var trouble: String? { didSet { if trouble != oldValue { update() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        maximumContentSizeCategory = .extraExtraExtraLarge   // as the bars' labels stop growing
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.lineBreakMode = .byClipping
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.5
        solid.backgroundColor = .systemBackground
        for v in [fade, solid, label] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let safe = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: CounterLine.height),
            solid.topAnchor.constraint(equalTo: topAnchor),
            solid.bottomAnchor.constraint(equalTo: bottomAnchor),
            solid.leadingAnchor.constraint(equalTo: leadingAnchor),
            solid.trailingAnchor.constraint(equalTo: trailingAnchor),
            fade.bottomAnchor.constraint(equalTo: topAnchor),
            fade.heightAnchor.constraint(equalToConstant: Fade.height),
            fade.leadingAnchor.constraint(equalTo: leadingAnchor),
            fade.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: CounterLine.side),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() { super.layoutSubviews(); update() }
    override func traitCollectionDidChange(_ previous: UITraitCollection?) { super.traitCollectionDidChange(previous); update() }

    private func update() {
        let font = KeyboardBar.font(for: traitCollection)
        if label.font != font { label.font = font }
        let text = trouble ?? KeyboardBar.fit(facts, width: safeAreaLayoutGuide.layoutFrame.width - 2 * CounterLine.side, font: font)
        if label.text != text { label.text = text }
        label.accessibilityLabel = trouble ?? facts.map { $0.lines.joined(separator: ", ") }
    }
}
