// Select Notes under a search: Select All, Copy All and Delete All take what the list shows, never a note the search
// hides, ticked before it or not.
import UIKit
import XCTest
@testable import Merum

@MainActor final class SelectTests: XCTestCase {
    private var model: Model { Merum.shared.model }
    private var lib: Library { Merum.shared.library }
    private func waitFor(_ s: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if ok() { return true }; RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return ok()
    }
    private func note(_ text: String) -> Note { let n = lib.newNote(); n.storage.mutableString.setString(text); return n }

    func testActionsTakeOnlyWhatTheSearchShows() {
        let a = note("zebra one"), b = note("zebra two"), hidden = note("other text")
        defer {
            model.query = ""; model.selecting = false
            lib.delete([a, b, hidden].filter { lib.contains($0) })
        }
        model.selecting = true
        model.selection = [hidden.id]
        model.query = "zebra"
        XCTAssertTrue(waitFor(3) { model.found == [a.id, b.id] }, "the search found the two")
        XCTAssertEqual(model.shownIDs, [a.id, b.id])
        XCTAssertTrue(model.picked.isEmpty, "a tick the search hides does not count")
        model.selectAll()
        XCTAssertEqual(model.picked, [a.id, b.id])
        model.deselectAll()
        XCTAssertEqual(model.selection, [hidden.id], "the hidden tick is left as it was")
        model.delete(model.shownIDs)
        XCTAssertTrue(lib.contains(hidden) && !lib.contains(a) && !lib.contains(b))
    }
}
