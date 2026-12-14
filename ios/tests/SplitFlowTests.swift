// The iPad's two columns: what EmptyTests and OpenTests check for the iPhone's stack, done the iPad's way (a row of
// the list instead of Back): a note left empty goes when another is opened, a note opened from the list is ready to
// type with the caret at the end, the keyboard's arrows in the list show a note without taking the focus from it.
import UIKit
import XCTest
@testable import Merum

@MainActor final class SplitFlowTests: XCTestCase {
    private var made: [Note] = []
    private var model: Model { Merum.shared.model }
    private var lib: Library { Merum.shared.library }
    private func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    private func waitFor(_ s: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if ok() { return true }; wait(0.01) }
        return ok()
    }
    private var tv: NoteTextView? { model.editors.container.shown }

    override func setUpWithError() throws {
        guard let split = SplitController.current, !split.isCollapsed, model.split else { throw XCTSkip("the iPad's two columns only") }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            lib.delete(made.filter { lib.contains($0) })
            made = []
            wait(0.5)
        }
        super.tearDown()
    }

    private func note(_ text: String) -> Note {
        let n = lib.newNote(); n.storage.mutableString.setString(text); made.append(n); return n
    }

    func testOpenFromListIsReadyAtTheEnd() {
        let a = note("First line\nsecond line"), b = note(String(repeating: "a line of text\n", count: 400))
        model.open(a.id)
        XCTAssertTrue(waitFor(2) { tv?.note === a && tv?.isFirstResponder == true }, "a ready to type")
        model.open(b.id)
        XCTAssertTrue(waitFor(2) { tv?.note === b && tv?.isFirstResponder == true }, "b ready to type")
        XCTAssertEqual(tv?.selectedRange, NSRange(location: b.length, length: 0), "the caret at the end")
    }

    func testEmptiedNoteGoesWhenAnotherOpens() {
        let keep = note("Keep this"), gone = note("Some text to cut")
        lib.rename(gone, to: "Renamed"); lib.pin([gone], true)
        model.open(gone.id)
        XCTAssertTrue(waitFor(2) { tv?.note === gone }, "opened")
        let t = model.editors.view(for: gone)
        t.selectedRange = NSRange(location: 0, length: gone.length)
        model.editors.cut(from: t)
        XCTAssertEqual(gone.length, 0)
        model.open(keep.id)
        XCTAssertTrue(waitFor(2) { !lib.contains(gone) }, "the emptied note went, renamed and pinned")
        XCTAssertTrue(lib.contains(keep))
    }

    func testNewNoteLeftEmptyGoes() {
        let keep = note("Keep this")
        model.open(keep.id)
        let count = lib.notes.count
        model.compose()
        let fresh = model.current
        XCTAssertTrue(fresh !== keep)
        XCTAssertTrue(waitFor(2) { tv?.note === fresh && tv?.isFirstResponder == true }, "New Note ready to type")
        model.open(keep.id)
        XCTAssertTrue(waitFor(2) { lib.notes.count == count }, "the untouched new note went")
        if let fresh { XCTAssertFalse(lib.contains(fresh)) }
    }

    func testArrowsInTheListKeepTheFocus() throws {
        let split = try XCTUnwrap(SplitController.current)
        let a = note("one"), b = note("two")
        model.open(a.id)
        XCTAssertTrue(waitFor(2) { tv?.isFirstResponder == true })
        split.showList()
        XCTAssertTrue(waitFor(1) { split.isFirstResponder }, "⌘L: the list has the keys")
        model.browse(b.id)
        wait(0.5)
        XCTAssertTrue(tv?.note === b, "the note beside is the one browsed to")
        XCTAssertTrue(split.isFirstResponder, "the keys stay in the list")
        XCTAssertFalse(tv?.isFirstResponder ?? true)
    }

    /// ⌘L, then Return: the note beside is typed in, whether it is the one the list was left from or one the arrows
    /// moved to (code review 2026-12-13, M8: Return showed the same note again and the keys stayed in the list).
    func testReturnFromTheListTypesInTheNote() throws {
        let split = try XCTUnwrap(SplitController.current)
        let a = note("one"), b = note("two")
        model.open(a.id)
        XCTAssertTrue(waitFor(2) { tv?.note === a && tv?.isFirstResponder == true })
        split.showList()
        XCTAssertTrue(waitFor(1) { split.isFirstResponder }, "⌘L: the list has the keys")
        let ret = try XCTUnwrap(split.keyCommands?.first { $0.input == "\r" }?.action)
        XCTAssertTrue(UIApplication.shared.sendAction(ret, to: split, from: nil, for: nil))
        XCTAssertTrue(waitFor(2) { tv?.note === a && tv?.isFirstResponder == true }, "Return: the same note, ready to type")
        split.showList()
        XCTAssertTrue(waitFor(1) { split.isFirstResponder })
        model.browse(b.id)
        XCTAssertTrue(waitFor(1) { tv?.note === b })
        XCTAssertTrue(UIApplication.shared.sendAction(ret, to: split, from: nil, for: nil))
        XCTAssertTrue(waitFor(2) { tv?.note === b && tv?.isFirstResponder == true }, "Return: the note browsed to, ready to type")
    }

    /// No notes at all: ⌘L, then Return, types in the draft (review M8: Return looked the draft up among the notes and
    /// found nothing).
    func testReturnFromTheListTypesInTheDraft() throws {
        let split = try XCTUnwrap(SplitController.current)
        let saved = lib.notes
        lib.delete(saved)
        defer { lib.delete(lib.notes); lib.restore(saved); wait(0.5) }
        let draft = try XCTUnwrap(model.draft)
        XCTAssertTrue(waitFor(2) { tv?.note === draft })
        split.showList()
        XCTAssertTrue(waitFor(1) { split.isFirstResponder }, "⌘L: the list has the keys")
        let ret = try XCTUnwrap(split.keyCommands?.first { $0.input == "\r" }?.action)
        XCTAssertTrue(UIApplication.shared.sendAction(ret, to: split, from: nil, for: nil))
        XCTAssertTrue(waitFor(2) { tv?.note === draft && tv?.isFirstResponder == true }, "Return: the draft, ready to type")
    }

    /// The keyboard put away on the two columns: something still holds the input, with the History as its undo manager,
    /// so ⌘Z and shake undo (UIKit asks the first responder; review M8). Not the split itself: that is the list's keys.
    func testKeyboardDownKeepsAnUndoHolder() throws {
        let a = note("some text")
        model.open(a.id)
        XCTAssertTrue(waitFor(2) { tv?.note === a && tv?.isFirstResponder == true })
        let w = try XCTUnwrap(tv?.window)
        _ = tv?.resignFirstResponder()
        // iPadOS moves its keyboard focus off the text a moment later; until then a lookup still lands on the text.
        XCTAssertTrue(waitFor(1) { w.firstResponder != nil && !(w.firstResponder is NoteTextView) }, "something holds the input")
        let holder = w.firstResponder
        XCTAssertTrue(holder?.undoManager === w.undoManager, "its undo is the History's (held by \(holder.map { "\(type(of: $0))" } ?? "nothing"))")
        XCTAssertFalse(w.firstResponder is SplitController, "not the list's keys")
    }

    /// Portrait: the list over the note. A note chosen in it takes the list away, as in Notes, so the keyboard does not
    /// rise behind it (review M8).
    func testANoteChosenInTheOverlayTakesTheListAway() throws {
        let split = try XCTUnwrap(SplitController.current)
        let a = note("one"), b = note("two")
        model.open(a.id)
        let (behavior, mode) = (split.preferredSplitBehavior, split.preferredDisplayMode)
        defer { split.preferredSplitBehavior = behavior; split.preferredDisplayMode = mode; wait(0.5) }
        // As SplitController.arrange sets portrait, then the sidebar button.
        split.preferredSplitBehavior = .overlay
        split.preferredDisplayMode = .secondaryOnly
        XCTAssertTrue(waitFor(2) { split.displayMode == .secondaryOnly })
        split.show(.primary)
        XCTAssertTrue(waitFor(2) { split.displayMode == .oneOverSecondary }, "the list over the note")
        model.open(b.id)
        XCTAssertTrue(waitFor(2) { split.displayMode == .secondaryOnly }, "the list went")
        XCTAssertTrue(waitFor(2) { tv?.note === b && tv?.isFirstResponder == true })
    }

    /// A stack's editor host that joins the window while the two columns are in front (RootView pushing its editor as
    /// the window widens) must not take the one editor from the note column (review M4).
    func testAStackSlotLeavesTheNoteColumnItsEditor() throws {
        let split = try XCTUnwrap(SplitController.current)
        let a = note("one")
        model.open(a.id)
        XCTAssertTrue(waitFor(2) { tv?.note === a })
        let c = model.editors.container
        let home = try XCTUnwrap(c.superview)
        let slot = EditorHost.Slot()
        slot.editors = model.editors
        let w = try XCTUnwrap(split.view.window)
        w.addSubview(slot)
        defer { slot.removeFromSuperview() }
        XCTAssertTrue(c.superview === home, "the note column keeps its editor")
    }
}
