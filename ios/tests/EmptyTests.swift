// A note left empty vanishes when the person leaves it (Back, a swipe back, New Note), renamed or not, pinned or not
// (his word 2026-12-02; Library.leave). Drives the app's own window and NavigationStack, as OpenTests does.
import UIKit
import XCTest
@testable import Merum

@MainActor final class EmptyTests: XCTestCase {
    private var made: [Note] = []
    private var model: Model { Merum.shared.model }
    private var lib: Library { Merum.shared.library }

    private func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    private func waitFor(_ s: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if ok() { return true }; wait(0.01) }
        return ok()
    }

    // Synchronous on purpose (OpenTests, setUp: the async forms stall the main queue during the waits).
    override func setUpWithError() throws {
        // Back and the stack: the iPhone and a compact iPad window; the two columns: SplitFlowTests.
        if MainActor.assumeIsolated({ Merum.shared.model.split }) { throw XCTSkip("the iPhone's stack") }
    }

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            let keep = lib.newNote()
            keep.storage.mutableString.setString("Keep this")
            made.append(keep)
            model.show(keep)
            wait(1.2)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            model.path = []
            wait(0.8)
            lib.delete(made.filter { lib.contains($0) })
            made = []
        }
        super.tearDown()
    }

    /// A note with text, opened from the list as a person opens it, then emptied the way `how` says.
    private func openWritten(_ title: String?, pinned: Bool) -> Note {
        let n = lib.newNote()
        made.append(n)
        n.storage.mutableString.setString("Some text to cut")
        if let title { lib.rename(n, to: title) }
        if pinned { lib.pin([n], true) }
        model.path = []
        wait(0.8)
        model.open(n.id)
        XCTAssertTrue(waitFor(2) { model.editors.container.shown?.note === n && model.editors.editorOnTop }, "opened")
        wait(0.3)
        return n
    }

    private func cutAll(_ n: Note) {
        let tv = model.editors.view(for: n)
        tv.selectedRange = NSRange(location: 0, length: n.storage.length)
        model.editors.cut(from: tv)
        XCTAssertEqual(n.storage.length, 0)
        wait(0.1)
    }

    private func backspaceAll(_ n: Note) {
        let tv = model.editors.view(for: n)
        // Bounded: a key that deletes nothing (the view not taking input) must fail the test, not hang it.
        for _ in 0..<(n.storage.length + 5) where n.storage.length > 0 {
            let r = NSRange(location: n.storage.length - 1, length: 1)
            tv.selectedRange = NSRange(location: n.storage.length, length: 0)
            if tv.delegate?.textView?(tv, shouldChangeTextIn: r, replacementText: "") ?? true { tv.deleteBackward() }
        }
        XCTAssertEqual(n.storage.length, 0, "deleted key by key")
        wait(0.1)
    }

    /// Back as the button does it: the navigation controller pops, and SwiftUI hears of it from there.
    private func back() {
        func find(_ vc: UIViewController) -> UINavigationController? {
            if let n = vc as? UINavigationController { return n }
            for c in vc.children { if let n = find(c) { return n } }
            return nil
        }
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first!
        find(window.rootViewController!)!.popViewController(animated: true)
    }

    private func gone(_ n: Note, _ tag: String) {
        XCTAssertTrue(waitFor(2.5) { !lib.contains(n) }, "still there: \(tag)")
    }

    func testCutThenBack() {
        let n = openWritten(nil, pinned: false); cutAll(n); back(); gone(n, "default name, Back")
    }

    func testCutThenBackRenamedPinned() {
        let n = openWritten("Ирнп", pinned: true); cutAll(n); back(); gone(n, "renamed and pinned, Back")
    }

    func testBackspaceThenBack() {
        let n = openWritten("Named", pinned: false); backspaceAll(n); back(); gone(n, "renamed, deleted key by key, Back")
    }

    func testCutThenPathBack() {
        let n = openWritten(nil, pinned: true); cutAll(n); model.path = []; gone(n, "pinned, path emptied")
    }

    /// New Note while an emptied note is open: the emptied one goes.
    func testCutThenCompose() {
        let n = openWritten("Named", pinned: true)
        cutAll(n)
        model.compose()
        if let c = model.current { made.append(c) }
        gone(n, "renamed and pinned, New Note")
    }

    /// The list while an empty note's row leaves and New Note comes right after it (the Mac list drew the new row over a
    /// sliding neighbour then, 2026-12-02): no two rows drawn over each other in any frame.
    func testListRowsNeverOverlap() {
        let other = lib.newNote(); made.append(other); other.storage.mutableString.setString("Other")
        let n = openWritten(nil, pinned: false)
        cutAll(n)
        back()
        func cells() -> [CGRect] {
            func find(_ v: UIView) -> UICollectionView? {
                if let c = v as? UICollectionView, c.window != nil, !c.isHidden { return c }
                for s in v.subviews { if let c = find(s) { return c } }
                return nil
            }
            guard let w = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
                  let cv = find(w) else { return [] }
            return cv.visibleCells.filter { !$0.isHidden && ($0.layer.presentation()?.opacity ?? 1) > 0.05 }
                .map { $0.layer.presentation()?.frame ?? $0.frame }
        }
        var worst: CGFloat = 0, most = 0
        let end = Date().addingTimeInterval(1.6)
        var composed = false
        while Date() < end {
            // New Note the moment the empty note's row starts to leave (leftEditor drops it 0.45 s after Back).
            if !composed, !lib.contains(n) { model.compose(); if let c = model.current { made.append(c) }; composed = true }
            let f = cells()
            most = max(most, f.count)
            for (i, a) in f.enumerated() { for b in f[(i + 1)...] { worst = max(worst, a.intersection(b).height) } }
            wait(1.0 / 60)
        }
        XCTAssertTrue(composed, "the empty note went")
        XCTAssertGreaterThanOrEqual(most, 2, "the list's rows were seen")
        XCTAssertLessThanOrEqual(worst, 1, "rows drawn over each other by \(worst) pt")
    }

    /// ⌘Z after the note went brings it back with its text, name and pin.
    func testUndoBringsBack() {
        let n = openWritten("Ирнп", pinned: true)
        cutAll(n)
        back()
        gone(n, "before undo")
        lib.history.undoManager.undo()
        XCTAssertTrue(waitFor(1) { lib.contains(n) }, "back after ⌘Z")
        XCTAssertEqual(n.storage.string, "Some text to cut")
        XCTAssertEqual(n.title, "Ирнп")
        XCTAssertTrue(n.pinned)
    }
}
