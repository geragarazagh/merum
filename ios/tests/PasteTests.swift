// Line breaks as in Apple's own apps (the owner's rule, 2026-12-02): what a paste puts into a note is what a standard
// UITextView keeps from the same pasteboard, a copy carries the text's own characters (no break at a soft wrap), and
// Return types exactly "\n". The reference is a plain UITextView of the system's in the same window, smart insert off
// (smart insert adds spaces around a pasted word; it is not about breaks). Runs on the simulator: the general pasteboard
// there is the simulator's own (no Simulator.app, no sync to the Mac's).
import UIKit
import XCTest
import UniformTypeIdentifiers
@testable import Merum

@MainActor final class PasteTests: XCTestCase {
    private func window() -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        return scene.windows.first { $0.isKeyWindow } ?? scene.windows.first!
    }

    private func tick(_ s: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// A library in memory with one empty note in the app's text view, first responder.
    private func setUp() -> (Model, Note, NoteTextView) {
        let lib = Library()
        let note = Note(title: "Test", position: 1, storage: NSTextStorage(string: ""))
        lib.restore([note])
        let model = Model(library: lib)
        model.show(note)
        let tv = model.editors.view(for: note)
        tv.frame = window().bounds
        window().addSubview(tv)
        XCTAssertTrue(tv.becomeFirstResponder())
        return (model, note, tv)
    }

    /// What the system's own text view makes of the general pasteboard: UIKit's paste, which loads the items and
    /// inserts them asynchronously.
    private func systemPaste() -> String {
        let tv = UITextView(frame: window().bounds)
        tv.smartInsertDeleteType = .no
        window().addSubview(tv)
        defer { tv.resignFirstResponder(); tv.removeFromSuperview() }
        _ = tv.becomeFirstResponder()
        tv.paste(nil)
        let end = Date().addingTimeInterval(3)
        while tv.text.isEmpty && Date() < end { tick() }
        tick(0.2)
        return tv.text
    }

    /// Merum's paste through the app's own path (NoteTextView.paste → Editors.paste → the core's Paste) into an empty
    /// note, against the system's text view.
    private func assertSameAsSystem(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let (_, note, tv) = setUp()
        defer { tv.resignFirstResponder(); tv.removeFromSuperview() }
        tv.paste(nil)
        tick()
        let expected = systemPaste()
        XCTAssertFalse(expected.isEmpty, "\(what): the system pasted nothing", file: file, line: line)
        XCTAssertEqual(note.storage.string, expected, what, file: file, line: line)
    }

    func testEveryBreakIsKeptAsTheSystemKeepsIt() {
        let pb = UIPasteboard.general
        for b in ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{0B}", "\u{0C}"] {
            pb.string = "a\(b)b"
            assertSameAsSystem("break U+\(b.unicodeScalars.map { String($0.value, radix: 16) })")
        }
    }

    func testSeveralItemsGoSideBySideAsUITextViewPastesThem() {
        let pb = UIPasteboard.general
        pb.strings = ["one", "two"]
        XCTAssertEqual(Paste.content(of: pb), .text("onetwo"), "no break invented between items")
        assertSameAsSystem("two items")
        pb.strings = ["a\n", "b", "c "]
        assertSameAsSystem("three items, one ending in a break")
        pb.items = [[UTType.utf8PlainText.identifier: "x"], [UTType.html.identifier: Data("<p>y</p>".utf8)]]
        assertSameAsSystem("a text item and an HTML item")
    }

    func testRichAndAppSourcesKeepTheSystemsBreaks() {
        let pb = UIPasteboard.general
        let html = "<p>First para, a long line a browser wraps softly.</p><p>Second<br>after br</p><div>d1</div><div>d2</div><ul><li>i1</li><li>i2</li></ul>"
        // Safari: the page's own plain text beside its HTML.
        pb.items = [[UTType.html.identifier: Data(html.utf8),
                     UTType.utf8PlainText.identifier: "First para, a long line a browser wraps softly.\n\nSecond\nafter br\n\nd1\nd2\ni1\ni2"]]
        assertSameAsSystem("Safari: HTML + plain")
        // HTML alone: the pasteboard's own conversion (the same for Merum and the text view).
        pb.items = [[UTType.html.identifier: Data(html.utf8)]]
        assertSameAsSystem("HTML only")
        // Notes, Pages, TextEdit: RTF with paragraphs, a line separator and CR LF, alone and with its plain text.
        let att = NSAttributedString(string: "Para one\nPara two\u{2028}soft\r\nCRLF\u{2029}PS")
        let rtf = try! att.data(from: NSRange(location: 0, length: att.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pb.items = [[UTType.rtf.identifier: rtf]]
        assertSameAsSystem("RTF only")
        pb.items = [[UTType.rtf.identifier: rtf, UTType.utf8PlainText.identifier: att.string]]
        assertSameAsSystem("RTF + plain")
        // Telegram: plain text beside its own type.
        pb.items = [[UTType.utf8PlainText.identifier: "line1\nline2\n\nline4", "application/x-td-field-text": Data("line1\nline2\n\nline4".utf8)]]
        assertSameAsSystem("Telegram")
    }

    func testCopyCarriesNoBreakAtASoftWrapAndReturnTypesLF() {
        let (model, note, tv) = setUp()
        defer { tv.resignFirstResponder(); tv.removeFromSuperview() }
        let para = String(repeating: "A soft wrapped paragraph that runs over many lines on a phone. ", count: 14)   // wraps on an iPad too
        model.editors.replace(tv.selectedRange, with: para, in: tv, kind: .paste)
        // Return as the keyboard types it: the delegate is asked, then insertText.
        if tv.delegate?.textView?(tv, shouldChangeTextIn: tv.selectedRange, replacementText: "\n") ?? true { tv.insertText("\n") }
        tick()
        XCTAssertEqual(note.storage.string, para + "\n", "Return is exactly LF")
        tv.layoutIfNeeded()
        var lines = 0
        tv.layoutManager.enumerateLineFragments(forGlyphRange: tv.layoutManager.glyphRange(for: tv.textContainer)) { _, _, _, _, _ in lines += 1 }
        XCTAssertGreaterThan(lines, 3, "the paragraph wraps")
        tv.selectedRange = NSRange(location: 0, length: note.length)
        tv.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, para + "\n", "one line per paragraph, as typed")
        // The system's own copy of the same text, for comparison.
        let sys = UITextView(frame: window().bounds)
        window().addSubview(sys)
        defer { sys.removeFromSuperview() }
        sys.text = para + "\n"
        sys.selectedRange = NSRange(location: 0, length: (sys.text as NSString).length)
        sys.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, para + "\n")
    }

    /// H4: Pasting a picture into an empty library (draft) must adopt the draft so it is saved, synced and undoable.
    func testImagePasteIntoEmptyLibraryAdoptsDraft() throws {
        let lib = Library()
        XCTAssertTrue(lib.notes.isEmpty)
        let model = Model(library: lib)
        let draft = try XCTUnwrap(model.draft)
        XCTAssertNil(model.open)
        let tv = model.editors.view(for: draft)

        let img = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 120)).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 120))
            ("Draft paste" as NSString).draw(at: CGPoint(x: 20, y: 30), withAttributes: [.font: UIFont.systemFont(ofSize: 40), .foregroundColor: UIColor.black])
        }
        UIPasteboard.general.image = img
        model.editors.paste(into: tv)
        tick(0.1)
        XCTAssertTrue(lib.contains(draft), "pasting an image into an empty library must adopt the draft into Library")
        XCTAssertTrue(model.open === draft, "adopted draft becomes model.open")
        XCTAssertNil(model.draft)
    }
}
