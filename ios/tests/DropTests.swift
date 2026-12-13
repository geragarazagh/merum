// The drops into a note, iPad and iPhone (Drop.swift): each kind of dragged item becomes the text the paste rules give, and the drop lands as
// one «Paste» step through the core. A drag from another app cannot be made in a unit test, so the paste delegate is
// driven as UIKit drives it: a transform per item (with a stand-in UITextPasteItem), the combine, then performPaste.
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Merum

@MainActor final class DropTests: XCTestCase {
    /// UIKit's paste item, as the text view hands it to the delegate.
    final class Item: NSObject, UITextPasteItem {
        let itemProvider: NSItemProvider
        var localObject: Any? { nil }
        var defaultAttributes: [NSAttributedString.Key: Any] { [:] }
        var result: String?
        var none = false
        init(_ p: NSItemProvider) { itemProvider = p }
        func setResult(string: String) { result = string }
        func setResult(attributedString: NSAttributedString) { result = attributedString.string }
        func setResult(attachment: NSTextAttachment) { result = "\u{FFFC}" }
        func setNoResult() { none = true }
        func setDefaultResult() { result = "default" }
    }

    private func transform(_ p: NSItemProvider) -> Item {
        let item = Item(p)
        NoteDrops().textPasteConfigurationSupporting(UITextView(), transform: item)
        let end = Date().addingTimeInterval(20)
        while item.result == nil, !item.none, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return item
    }

    private var tmp: URL!
    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("drops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: tmp) }

    /// A file handed as its URL: its path, never its contents. (A file handed in place by Files takes the in-place
    /// branch, which an in-process provider cannot imitate: NSItemProvider hands a copy to a loader in the same
    /// process. It is checked by a drag from Files on the device.)
    func testFileURLIsItsPath() throws {
        let url = tmp.appendingPathComponent("Shopping list.txt")
        try "milk, bread".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(transform(NSItemProvider(object: url as NSURL)).result, url.standardizedFileURL.path)
    }

    /// Text that comes as data (another app's plain text): the text.
    func testTextAsData() throws {
        let p = NSItemProvider(item: Data("milk, bread".utf8) as NSData, typeIdentifier: UTType.utf8PlainText.identifier)
        XCTAssertEqual(transform(p).result, "milk, bread")
    }

    func testTextAndLinks() {
        XCTAssertEqual(transform(NSItemProvider(object: "Привет, мир" as NSString)).result, "Привет, мир")
        XCTAssertEqual(transform(NSItemProvider(object: URL(string: "https://example.com/a?b=1")! as NSURL)).result, "https://example.com/a?b=1")
    }

    func testRichTextIsPlain() throws {
        let rich = NSAttributedString(string: "bold words", attributes: [.font: UIFont.boldSystemFont(ofSize: 30)])
        let rtf = try rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let p = NSItemProvider(item: rtf as NSData, typeIdentifier: UTType.rtf.identifier)
        XCTAssertEqual(transform(p).result, "bold words")
    }

    /// A picture with no file: the text Vision reads in it.
    func testPictureIsItsText() throws {
        let size = CGSize(width: 900, height: 200)
        let png = UIGraphicsImageRenderer(size: size).pngData { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            ("Merum reads pictures" as NSString).draw(at: CGPoint(x: 30, y: 60), withAttributes: [.font: UIFont.systemFont(ofSize: 60), .foregroundColor: UIColor.black])
        }
        // The drop's routing is checked here, not Vision: where Vision itself reads nothing (the iOS 26.0 simulator:
        // «Failed to create barcode detector», 2026-12-12) there is nothing to compare with.
        var direct = ""
        let image = try XCTUnwrap(Paste.cgImage(png))
        let done = expectation(description: "Vision")
        Task { direct = await Paste.recognize(image); done.fulfill() }
        wait(for: [done], timeout: 60)
        if direct.isEmpty { throw XCTSkip("Vision reads nothing on this simulator") }
        let p = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        let item = transform(p)
        XCTAssertEqual(item.result?.lowercased().contains("merum reads pictures"), true, item.result ?? "nil")
    }

    /// Several items: one per line, as the Mac's paths.
    func testItemsOnePerLine() {
        let d = NoteDrops()
        let s = d.textPasteConfigurationSupporting(UITextView(), combineItemAttributedStrings: [NSAttributedString(string: "/a/one.png"), NSAttributedString(string: "/a/two.png")], for: UITextRange())
        XCTAssertEqual(s.string, "/a/one.png\n/a/two.png")
    }

    /// The drop goes in as one Paste through the core: undone in one step.
    func testDropIsOnePasteStep() throws {
        let model = Merum.shared.model, lib = model.library
        let n = lib.newNote(); n.storage.mutableString.setString("start end")
        defer { lib.delete(lib.notes.filter { $0 === n }) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))   // New Note is a step of its own
        let tv = model.editors.view(for: n)
        let d = NoteDrops(); d.editors = model.editors
        let at = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 6))
        let range = try XCTUnwrap(tv.textRange(from: at, to: at))
        let r = d.textPasteConfigurationSupporting(tv, performPasteOf: NSAttributedString(string: "middle "), to: range)
        XCTAssertEqual(n.storage.string, "start middle end")
        XCTAssertEqual(tv.offset(from: tv.beginningOfDocument, to: r.end), 13)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))   // the step closes on the next turn
        XCTAssertEqual(lib.history.undoManager.undoActionName, "Paste")
        lib.history.undoManager.undo()
        XCTAssertEqual(n.storage.string, "start end")
    }

    /// Every note's text view takes drops as pastes, on the iPhone as on the iPad: the configuration and the delegate
    /// are set, and the text view's drop interaction is installed. Without the delegate a drop would go in through
    /// UITextView's own insertion, past the History (the released iPhone's way, which kept text drops only).
    func testNoteViewTakesDrops() throws {
        let model = Merum.shared.model, lib = model.library
        let n = lib.newNote(); n.storage.mutableString.setString("x")
        defer { lib.delete(lib.notes.filter { $0 === n }) }
        let tv = model.editors.view(for: n)
        XCTAssertTrue(tv.pasteDelegate is NoteDrops)
        XCTAssertEqual(Set(tv.pasteConfiguration?.acceptableTypeIdentifiers ?? []), Set(NoteDrops.configuration.acceptableTypeIdentifiers))
        let drop = try XCTUnwrap(tv.textDropInteraction)
        XCTAssertTrue(tv.interactions.contains { $0 === drop })
        print("drops: idiom \(tv.traitCollection.userInterfaceIdiom.rawValue) drag \(String(describing: tv.textDragInteraction?.isEnabled)) interactions \(tv.interactions.map { String(describing: type(of: $0)) })")
    }
}
