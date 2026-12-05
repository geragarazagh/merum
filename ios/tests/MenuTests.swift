// The editor's text menu holds only the plain edit commands (Cut, Copy, Paste, Select, Select All); Writing Tools,
// AutoFill, Look Up, Translate, Share and other extras are dropped (his word 2026-12-05).
import UIKit
import XCTest
@testable import Merum

@MainActor final class MenuTests: XCTestCase {
    func testNoteTextViewDisablesWritingTools() {
        let lib = Library()
        let note = Note(title: "Test", position: 1, storage: NSTextStorage(string: "Hello world"))
        lib.restore([note])
        let model = Model(library: lib)
        let tv = model.editors.view(for: note)
        XCTAssertEqual(tv.writingToolsBehavior, .none)
    }

    func testPlainEditKeepsOnlyStandardCommandsAndDropsExtras() {
        let cut = UICommand(title: "Cut", action: #selector(UIResponderStandardEditActions.cut(_:)))
        let copy = UICommand(title: "Copy", action: #selector(UIResponderStandardEditActions.copy(_:)))
        let paste = UICommand(title: "Paste", action: #selector(UIResponderStandardEditActions.paste(_:)))
        let select = UICommand(title: "Select", action: #selector(UIResponderStandardEditActions.select(_:)))
        let selectAll = UICommand(title: "Select All", action: #selector(UIResponderStandardEditActions.selectAll(_:)))
        let pasteMatch = UICommand(title: "Paste and Match Style", action: #selector(UIResponderStandardEditActions.pasteAndMatchStyle(_:)))
        let writingTools = UIAction(title: "Writing Tools") { _ in }
        let autoFillItem = UIAction(title: "Contact") { _ in }
        let autoFill = UIMenu(title: "AutoFill", identifier: .autoFill, children: [autoFillItem])
        let lookup = UIMenu(title: "Look Up", identifier: .lookup, children: [UIAction(title: "Look Up") { _ in }])
        let deferred = UIDeferredMenuElement.uncached { $0([UIAction(title: "Translate") { _ in }]) }
        let standard = UIMenu(title: "", identifier: .standardEdit, options: .displayInline,
                              children: [cut, copy, paste, pasteMatch, select, selectAll])

        let filtered = Editors.plainEdit([standard, writingTools, autoFill, lookup, deferred])
        XCTAssertEqual(filtered.count, 1)
        guard let keptMenu = filtered.first as? UIMenu else { return XCTFail("expected standardEdit menu") }
        XCTAssertEqual(keptMenu.identifier, .standardEdit)
        let actions = keptMenu.children.compactMap { ($0 as? UICommand)?.action }
        XCTAssertEqual(actions, [
            #selector(UIResponderStandardEditActions.cut(_:)),
            #selector(UIResponderStandardEditActions.copy(_:)),
            #selector(UIResponderStandardEditActions.paste(_:)),
            #selector(UIResponderStandardEditActions.select(_:)),
            #selector(UIResponderStandardEditActions.selectAll(_:)),
        ])
    }

    func testDelegateReturnsFilteredMenu() {
        let lib = Library()
        let note = Note(title: "Test", position: 1, storage: NSTextStorage(string: "Hello world"))
        lib.restore([note])
        let model = Model(library: lib)
        let tv = model.editors.view(for: note)
        XCTAssertTrue(model.editors.responds(to: #selector(UITextViewDelegate.textView(_:editMenuForTextInRanges:suggestedActions:))))
        let paste = UICommand(title: "Paste", action: #selector(UIResponderStandardEditActions.paste(_:)))
        let autoFill = UIMenu(title: "AutoFill", identifier: .autoFill, children: [UIAction(title: "Passwords") { _ in }])
        let menu = model.editors.textView(tv, editMenuForTextInRanges: [NSValue(range: NSRange(location: 0, length: 0))],
                                          suggestedActions: [paste, autoFill])
        let actions = menu?.children.compactMap { ($0 as? UICommand)?.action }
        XCTAssertEqual(actions, [#selector(UIResponderStandardEditActions.paste(_:))])
    }
}
