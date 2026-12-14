// The iPad's keys (Split.swift, KeyMenu; AppDelegate's actions). ⌘⌫ deletes the note only while the list has the keys:
// while the text is typed in, the menu's Delete Note finds no target in the responder chain, so UIKit leaves the key to
// the text (⌘⌫ there is the text's own delete to the line's start). XCUITest's delete key never reaches an app whose
// first responder is not a text input, so the dispatch is checked here through the responder chain itself.
import UIKit
import XCTest
@testable import Merum

@MainActor final class KeyTests: XCTestCase {
    private func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    func testTheMacsKeys() {
        let all = KeyMenu.groups().flatMap(\.1)
        func has(_ title: String, _ input: String, _ mods: UIKeyModifierFlags = .command) -> Bool {
            all.contains { $0.title == title && $0.input == input && $0.modifierFlags == mods }
        }
        XCTAssertTrue(has("New Note", "n"))
        XCTAssertTrue(has("Save…", "s"))
        XCTAssertTrue(has("Delete Note", UIKeyCommand.inputDelete))
        XCTAssertTrue(has("Notes List", "l"))
        XCTAssertTrue(has("Zoom In", "+")); XCTAssertTrue(has("Zoom In", "=")); XCTAssertTrue(has("Zoom Out", "-"))
        XCTAssertTrue(has("Actual Size", "0"))
        for i in 1...9 { XCTAssertTrue(all.contains { $0.input == "\(i)" && $0.modifierFlags == .command }) }
        // iPad Notes' key; ⌥⌘F stays the text's Find and Replace, ⌘F ⌘G ⇧⌘G ⌘E the system's find.
        XCTAssertTrue(has("Note List Search…", "f", [.command, .control]))
        let system: Set<String> = ["f \(UIKeyModifierFlags.command.rawValue)", "f \(UIKeyModifierFlags([.command, .alternate]).rawValue)",
                                   "g \(UIKeyModifierFlags.command.rawValue)", "g \(UIKeyModifierFlags([.command, .shift]).rawValue)",
                                   "e \(UIKeyModifierFlags.command.rawValue)"]
        // No two commands answer the same key, and none takes the system's find keys.
        XCTAssertTrue(system.isDisjoint(with: all.map { "\($0.input ?? "") \($0.modifierFlags.rawValue)" }))
        let keys = all.map { "\($0.input ?? "") \($0.modifierFlags.rawValue)" }
        XCTAssertEqual(keys.count, Set(keys).count)
    }

    func testCommandDeleteOnlyFromTheList() throws {
        guard let split = SplitController.current, !split.isCollapsed else { throw XCTSkip("the iPad's two columns only") }
        let model = Merum.shared.model, lib = model.library
        let cmd = try XCTUnwrap(KeyMenu.groups().flatMap(\.1).first { $0.action == #selector(AppDelegate.deleteNote(_:)) })
        let action = try XCTUnwrap(cmd.action)
        let a = lib.newNote(); a.storage.mutableString.setString("first line\nsecond line")
        let b = lib.newNote(); b.storage.mutableString.setString("another")
        model.open(a.id)
        for _ in 0..<100 where !(model.editors.container.shown?.isFirstResponder ?? false) { wait(0.05) }
        let tv = try XCTUnwrap(model.editors.container.shown)
        XCTAssertTrue(tv.isFirstResponder, "the note takes the keyboard")
        // Typing: nothing in the chain takes Delete Note, so the key stays the text's.
        XCTAssertNil(tv.target(forAction: action, withSender: cmd))
        // ⌘L: the list has the keys; Delete Note reaches the app and deletes the open note.
        split.showList()
        wait(0.3)
        XCTAssertTrue(split.isFirstResponder)
        XCTAssertNotNil(split.target(forAction: action, withSender: cmd))
        let count = lib.notes.count
        XCTAssertTrue(UIApplication.shared.sendAction(action, to: nil, from: cmd, for: nil))
        wait(0.3)
        XCTAssertEqual(lib.notes.count, count - 1)
        XCTAssertFalse(lib.contains(a))
        // Note List Search (⌃⌘F): typed into the list's search field, ⌘⌫ is the field's own; Delete Note must not
        // take it and delete the open note.
        let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        model.open(b.id); wait(0.3)
        app.searchNotes(nil)
        let w = try XCTUnwrap(split.view.window)
        for _ in 0..<60 where !(w.firstResponder is UITextInput && !(w.firstResponder is NoteTextView)) { wait(0.05) }
        XCTAssertTrue(w.firstResponder is UISearchTextField, "the keys are in the list's search field")
        XCTAssertFalse(split.listFocused)
        XCTAssertFalse(app.canPerformAction(action, withSender: cmd))
        w.endEditing(true)
        lib.delete(lib.notes.filter { $0 === b })
    }

    /// Window › ⌘1…⌘9: the notes' names; a key with no note under it is hidden, as on the Mac.
    func testNoteKeysHideWithoutANote() throws {
        let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        let lib = Merum.shared.model.library
        let keys = KeyMenu.groups().flatMap(\.1).filter { $0.action == #selector(AppDelegate.openNoteAtIndex(_:)) }
        XCTAssertEqual(keys.count, 9)
        for k in keys { app.validate(k) }
        for (i, k) in keys.enumerated() {
            XCTAssertEqual(k.attributes.contains(.hidden), i >= lib.notes.count, "⌘\(i + 1)")
            if i < lib.notes.count { XCTAssertEqual(k.title, lib.notes[i].title) }
        }
    }

    /// View › Sort By and File › Pin Note: the actions reach the model, and validate shows what holds (the checkmark,
    /// only the directions that fit, Pin or Unpin).
    func testSortAndPinFromTheMenu() throws {
        let model = Merum.shared.model, lib = model.library
        let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        let (sort, asc) = (model.sort, model.ascending)
        defer { model.setSort(sort); model.setAscending(asc) }
        let menu = KeyMenu.sortMenu()
        let kinds = try XCTUnwrap((menu.children.first as? UIMenu)?.children as? [UICommand])
        let order = try XCTUnwrap((menu.children.last as? UIMenu)?.children as? [UICommand])
        XCTAssertEqual(kinds.map(\.title), ["Manual", "Date Edited", "Date Created", "Title"])
        app.sortBy(kinds[3]); wait(0.2)
        XCTAssertEqual(model.sort, .title)
        for c in kinds + order { app.validate(c) }
        XCTAssertEqual(kinds.map { $0.state == .on }, [false, false, false, true])
        XCTAssertEqual(order.map { $0.attributes.contains(.hidden) }, [true, true, false, false])
        app.sortOrder(order[3]); wait(0.2)
        XCTAssertFalse(model.ascending)
        app.validate(order[3]); XCTAssertEqual(order[3].state, .on)
        app.sortBy(kinds[0]); wait(0.2)
        for c in order { app.validate(c); XCTAssertTrue(c.attributes.contains(.hidden)) }

        let n = lib.newNote(); n.storage.mutableString.setString("pin me")
        defer { lib.delete(lib.notes.filter { $0 === n }) }
        model.open(n.id); wait(0.3)
        let pin = UICommand(title: "Pin Note", action: #selector(AppDelegate.pinNote(_:)))
        app.pinNote(pin); wait(0.2)
        XCTAssertTrue(n.pinned)
        app.validate(pin); XCTAssertEqual(pin.title, "Unpin Note")
        app.pinNote(pin); wait(0.2)
        XCTAssertFalse(n.pinned)
    }

    /// Save… and Pin Note act on the note in front: on the stack's list (a compact iPad window; the iPhone's keyboard)
    /// there is none, and they are off rather than saving or pinning a note out of sight (code review 2026-12-13, L2).
    func testNoteCommandsNeedTheNoteInFront() throws {
        let model = Merum.shared.model, lib = model.library
        guard !model.split else { throw XCTSkip("the stack only") }
        let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        let n = lib.newNote(); n.storage.mutableString.setString("in front")
        defer { lib.delete(lib.notes.filter { $0 === n }) }
        model.open(n.id); wait(1.5)
        XCTAssertTrue(app.canPerformAction(#selector(AppDelegate.saveNote(_:)), withSender: nil))
        XCTAssertTrue(app.canPerformAction(#selector(AppDelegate.pinNote(_:)), withSender: nil))
        model.path = []; wait(1.5)
        XCTAssertFalse(app.canPerformAction(#selector(AppDelegate.saveNote(_:)), withSender: nil), "Save… on the list")
        XCTAssertFalse(app.canPerformAction(#selector(AppDelegate.pinNote(_:)), withSender: nil), "Pin Note on the list")
        model.open(n.id); wait(1.5)
    }
}
