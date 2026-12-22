// What the review of 2026-12-22 found on the iPhone and iPad, each case as it went wrong.
import UIKit
import XCTest
@testable import Merum

@MainActor final class ReviewTests: XCTestCase {
    private var model: Model { Merum.shared.model }
    private var lib: Library { Merum.shared.library }
    private func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// The tests run inside the app: on a folder of their own, with no iCloud.
    func testOnNotesOfItsOwn() {
        XCTAssertNotEqual(lib.store?.dir.standardizedFileURL, Store.defaultDirectory.standardizedFileURL)
        XCTAssertNil(lib.sync)
    }

    /// Before a phone's first unlock its files are there and cannot be read: nothing is loaded, nothing written over.
    func testLockedFilesAreLeftAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("locked-\(UUID().uuidString)")
        let first = Library(store: Store(dir: dir))
        let n = first.newNote(); n.storage.mutableString.setString("kept"); first.rename(n, to: "Named"); first.flush()
        let list = dir.appendingPathComponent("notes.json"), was = try Data(contentsOf: list)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: list.path)
        let l = Library(store: Store(dir: dir))
        XCTAssertEqual(l.store?.locked, true)
        XCTAssertTrue(l.notes.isEmpty)
        l.store?.metaChanged(); l.flush()
        XCTAssertFalse(l.loadIfLocked())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: list.path)
        XCTAssertEqual(try Data(contentsOf: list), was)
        XCTAssertTrue(l.loadIfLocked())
        XCTAssertEqual(l.notes.map(\.title), ["Named"]); XCTAssertEqual(l.notes.first?.storage.string, "kept")
        try? FileManager.default.removeItem(at: dir)
    }

    /// A title typed for one note, its editing ended by a tap on another, names the first.
    func testRenameNamesTheNoteItWasTypedFor() {
        let a = lib.newNote(), b = lib.newNote()
        a.storage.mutableString.setString("a"); b.storage.mutableString.setString("b")
        defer { lib.delete([a, b].filter(lib.contains)) }
        let other = b.title
        model.open(a.id); wait(0.3)
        model.open(b.id)
        model.rename(a, to: "Taxes")
        XCTAssertEqual(a.title, "Taxes"); XCTAssertEqual(b.title, other)
    }

    /// Another device's text in a note that is not open shows in its row.
    func testRowFollowsAnotherDevice() {
        let a = lib.newNote(), b = lib.newNote()
        a.storage.mutableString.setString("before"); b.storage.mutableString.setString("open")
        defer { lib.delete([a, b].filter(lib.contains)) }
        model.open(b.id); wait(0.3)
        lib.applyRemote(a, text: "after", modified: nil)
        XCTAssertEqual(model.rows.first { $0.id == a.id }?.preview, "after")
    }

    /// The iPad: ⌘⌫ from the list only for a note the list shows, with the list on screen.
    func testDeleteOnlyWhatTheListShows() throws {
        guard let split = SplitController.current, !split.isCollapsed else { throw XCTSkip("the iPad's two columns only") }
        let a = lib.newNote(), b = lib.newNote()
        a.storage.mutableString.setString("zebra"); b.storage.mutableString.setString("other")
        defer { model.query = ""; lib.delete([a, b].filter(lib.contains)) }
        model.open(b.id); wait(0.3)
        split.showList(); wait(0.5)
        XCTAssertTrue(split.listFocused)
        model.query = "zebra"
        for _ in 0..<60 where model.found == nil { wait(0.05) }
        XCTAssertFalse(split.listFocused, "the open note is not among the found")
        model.browse(a.id); wait(0.2)
        XCTAssertTrue(split.listFocused)
        split.hide(.primary); wait(0.8)
        XCTAssertFalse(split.listFocused, "the list is off the screen")
        split.show(.primary); wait(0.5)
    }
}
