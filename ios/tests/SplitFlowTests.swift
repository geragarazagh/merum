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
}
