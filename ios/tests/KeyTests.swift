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
        // No two commands answer the same key.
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
        lib.delete(lib.notes.filter { $0 === b })
    }
}
