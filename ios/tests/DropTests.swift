// The drops into a note, iPad and iPhone (Drop.swift): each kind of dragged item becomes the text the paste rules give, and the drop lands as
// one «Paste» step through the core. A drag from another app cannot be made in a unit test, so the paste delegate is
// driven as UIKit drives it: a transform per item (with a stand-in UITextPasteItem), the combine, then performPaste.
import QuartzCore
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

    // MARK: regression proofs (H2, H3, M1, M2, L2)

    private final class FakeSession: NSObject, UIDragSession, UIDropSession {
        var items: [UIDragItem] = []
        var allowsMoveOperation: Bool { true }
        var isRestrictedToDraggingApplication: Bool { false }
        var localContext: Any?
        var localDragSession: (any UIDragSession)? { self }
        var progressIndicatorStyle: UIDropSessionProgressIndicatorStyle = .default
        let progress = Progress()
        func location(in view: UIView) -> CGPoint { .zero }
        func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool { false }
        func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool { false }
        func loadObjects(ofClass aClass: any NSItemProviderReading.Type, completion: @escaping ([any NSItemProviderReading]) -> Void) -> Progress {
            completion([])
            return progress
        }
    }

    private final class FakeDragRequest: NSObject, UITextDragRequest {
        let dragRange: UITextRange
        let dragSession: any UIDragSession = FakeSession()
        var suggestedItems: [UIDragItem] { [] }
        var existingItems: [UIDragItem] { [] }
        var isSelected: Bool { true }
        init(range: UITextRange) { dragRange = range }
    }

    private final class FakeDropRequest: NSObject, UITextDropRequest {
        let dropPosition: UITextPosition
        let suggestedProposal: UITextDropProposal
        let isSameView: Bool
        let dropSession: any UIDropSession = FakeSession()
        init(position: UITextPosition, operation: UIDropOperation = .move, sameView: Bool = true) {
            dropPosition = position
            suggestedProposal = UITextDropProposal(operation: operation)
            isSameView = sameView
        }
    }

    private final class ThreadCheckProvider: NSItemProvider, @unchecked Sendable {   // guarded by lock
        private let lock = NSLock()
        private var _sawMain = false
        var sawMain: Bool { lock.lock(); defer { lock.unlock() }; return _sawMain }
        override var registeredTypeIdentifiers: [String] {
            if Thread.isMainThread { lock.lock(); _sawMain = true; lock.unlock() }
            return super.registeredTypeIdentifiers
        }
    }

    private func tick(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// H2 (1): Move 1's 5 s safety timer must be cancelled when Move 1 finishes, or it fires mid-Move 2 and wipes
    /// the note's text undo history / splits Move 2's undo group.
    func testMoveTimerFromFirstMoveDoesNotCorruptSecondMove() throws {
        let lib = Library()
        let n = lib.newNote(); n.storage.mutableString.setString("first second")
        tick(0.1)
        let model = Model(library: lib)
        let tv = model.editors.view(for: n)
        let d = NoteDrops(); d.editors = model.editors

        // Move 1 at t = 0: drag "first" (0..5) to the end.
        let p0 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 0))
        let p5 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 5))
        let r1 = try XCTUnwrap(tv.textRange(from: p0, to: p5))
        _ = d.textDraggableView(tv, itemsForDrag: FakeDragRequest(range: r1))
        let end1 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 12))
        d.textDroppableView(tv, willPerformDrop: FakeDropRequest(position: end1))
        n.storage.replaceCharacters(in: NSRange(location: 0, length: 5), with: "")   // UIKit's unreported source delete
        let ins1Pos = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 7))
        let ins1Range = try XCTUnwrap(tv.textRange(from: ins1Pos, to: ins1Pos))
        _ = d.textPasteConfigurationSupporting(tv, performPasteOf: NSAttributedString(string: " first"), to: ins1Range)
        tick(0.1)
        XCTAssertEqual(n.storage.string, " second first")

        // Wait until just before Move 1's 5 s timer would expire, then start Move 2.
        tick(4.7)
        let s1 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 1))
        let s7 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 7))
        let r2 = try XCTUnwrap(tv.textRange(from: s1, to: s7))
        _ = d.textDraggableView(tv, itemsForDrag: FakeDragRequest(range: r2))
        let pos0 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 0))
        d.textDroppableView(tv, willPerformDrop: FakeDropRequest(position: pos0))
        // Cross t = 5.0 s while Move 2 is still awaiting UIKit's delete + paste.
        tick(0.5)
        n.storage.replaceCharacters(in: NSRange(location: 1, length: 6), with: "")
        let ins2Range = try XCTUnwrap(tv.textRange(from: pos0, to: pos0))
        _ = d.textPasteConfigurationSupporting(tv, performPasteOf: NSAttributedString(string: "second"), to: ins2Range)
        tick(0.1)
        XCTAssertEqual(n.storage.string, "second  first")

        let um = lib.history.undoManager
        XCTAssertEqual(um.undoActionName, "Drag")
        um.undo(); tick(0.05)
        XCTAssertEqual(n.storage.string, " second first", "one undo reverses Move 2 as a single step")
        um.undo(); tick(0.05)
        XCTAssertEqual(n.storage.string, "first second", "Move 1's undo step survived intact")
    }

    /// H2 (2): Pressing ⌘Z after UIKit deleted the dragged range but before performPaste must not duplicate text.
    func testUndoMidMoveDoesNotDuplicateText() throws {
        let lib = Library()
        let n = lib.newNote(); n.storage.mutableString.setString("alpha beta")
        tick(0.1)
        let model = Model(library: lib)
        let tv = model.editors.view(for: n)
        let d = NoteDrops(); d.editors = model.editors

        let p0 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 0))
        let p5 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 5))
        let r = try XCTUnwrap(tv.textRange(from: p0, to: p5))
        _ = d.textDraggableView(tv, itemsForDrag: FakeDragRequest(range: r))
        let end = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 10))
        d.textDroppableView(tv, willPerformDrop: FakeDropRequest(position: end))
        n.storage.replaceCharacters(in: NSRange(location: 0, length: 5), with: "")
        XCTAssertEqual(n.storage.string, " beta")

        // User hits ⌘Z before performPaste arrives: restores "alpha beta".
        lib.history.undoManager.undo()
        tick(0.05)
        XCTAssertEqual(n.storage.string, "alpha beta")

        // Late performPaste from UIKit must be ignored instead of duplicating "alpha".
        let end2 = try XCTUnwrap(tv.position(from: tv.beginningOfDocument, offset: 10))
        let ins = try XCTUnwrap(tv.textRange(from: end2, to: end2))
        _ = d.textPasteConfigurationSupporting(tv, performPasteOf: NSAttributedString(string: "alpha"), to: ins)
        tick(0.05)
        XCTAssertEqual(n.storage.string, "alpha beta", "aborted move must not duplicate text")
    }

    /// H3: Dropping an async item (like a Vision image) into an empty note and switching notes while it runs must
    /// spare the note from Library.leave and deliver the text into it.
    func testAsyncDropIntoEmptyNoteSurvivesSwitchingAway() throws {
        let lib = Library()
        let other = lib.newNote(); other.storage.mutableString.setString("Other note")
        let empty = lib.newNote()
        tick(0.1)
        let model = Model(library: lib)
        model.show(empty)
        model.editors.showCurrent()
        let tvEmpty = try XCTUnwrap(model.editors.container.shown)
        XCTAssertTrue(tvEmpty.note === empty)

        let p = NSItemProvider()
        p.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { done in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                done(Data("recognized text".utf8), nil)
            }
            return nil
        }
        let item = Item(p)
        let drops = try XCTUnwrap(tvEmpty.pasteDelegate as? NoteDrops)
        drops.textPasteConfigurationSupporting(tvEmpty, transform: item)

        // Switch to another note while the drop's async load is still in flight.
        model.show(other)
        model.editors.showCurrent()
        XCTAssertTrue(lib.contains(empty), "empty note must be spared while drop is in flight")

        let deadline = Date().addingTimeInterval(5)
        while item.result == nil, !item.none, Date() < deadline { tick(0.02) }
        XCTAssertTrue(lib.contains(empty), "note remains in library after drop completes")
        XCTAssertEqual(empty.storage.string, "recognized text", "dropped text delivered into spared note")
    }

    /// M1: Rich text > PDF > image > non-file URL, regardless of provider registration order (matching Paste).
    func testRichTextAndImagePrecedenceOverWebURLAndRegistrationOrder() throws {
        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let rich = NSAttributedString(string: "from rtf", attributes: [.font: UIFont.boldSystemFont(ofSize: 20)])
        let rtf = try rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])

        // Provider registers PNG before RTF: RTF must still win over image.
        let p1 = NSItemProvider()
        p1.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in done(png, nil); return nil }
        p1.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { done in done(rtf, nil); return nil }
        XCTAssertEqual(transform(p1).result, "from rtf")

        // Provider registers web URL alongside RTF: rich text must win over URL.
        let url2 = try XCTUnwrap(URL(string: "https://example.com/page"))
        let p2 = NSItemProvider(object: url2 as NSURL)
        p2.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { done in done(rtf, nil); return nil }
        XCTAssertEqual(transform(p2).result, "from rtf")

        // Provider registers web URL alongside an image (Safari image drag): Vision text must win over URL.
        let size = CGSize(width: 900, height: 200)
        let textPng = UIGraphicsImageRenderer(size: size).pngData { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            ("Safari web image" as NSString).draw(at: CGPoint(x: 30, y: 60), withAttributes: [.font: UIFont.systemFont(ofSize: 60), .foregroundColor: UIColor.black])
        }
        if let cg = Paste.cgImage(textPng) {
            var direct = ""
            let done = expectation(description: "Vision")
            Task { direct = await Paste.recognize(cg); done.fulfill() }
            wait(for: [done], timeout: 60)
            if !direct.isEmpty {
                let url3 = try XCTUnwrap(URL(string: "https://example.com/photo.png"))
                let p3 = NSItemProvider(object: url3 as NSURL)
                p3.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in done(textPng, nil); return nil }
                let res = transform(p3).result ?? ""
                XCTAssertTrue(res.lowercased().contains("safari web image"), "got: \(res)")
            }
        }
    }

    /// M2: NoteDrops.text(of:) must decode payloads off the main thread.
    func testDropDecodingRunsOffMainThread() {
        let p = ThreadCheckProvider()
        p.registerDataRepresentation(forTypeIdentifier: UTType.html.identifier, visibility: .all) { done in
            DispatchQueue.global().async { done(Data("<p>off main</p>".utf8), nil) }
            return nil
        }
        let item = transform(p)
        XCTAssertEqual(item.result, "off main")
        XCTAssertFalse(p.sawMain, "NoteDrops.text(of:) must not run synchronously on the main thread")
    }

    /// L2: SaveDone cleans up its temporary export directory even if deallocated without a delegate callback.
    func testSaveDoneCleansTempDirOnDeinit() throws {
        let dir = tmp.appendingPathComponent("save-leak", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dir.appendingPathComponent("Note.txt"))
        do {
            let done = SaveDone(dir: dir)
            _ = done
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "SaveDone deinit must remove temp directory")
    }

    /// M2: a row of the iPad's list dragged out is its note's text, made off the main thread: a 10 M-character note's
    /// UTF-8 must not stop the screen while the drop reads it (the main thread's longest stall measured here).
    func testRowDragEncodesOffTheMainThread() throws {
        let lib = Library()
        let n = Note(title: "Big", position: 1, storage: NSTextStorage(string: String(repeating: "Война и мир. War and Peace. ", count: 360_000)))
        lib.restore([n])
        let p = ListScreen.dragProvider(id: n.id, title: n.title, library: lib)
        var got: Data?
        let t0 = CACurrentMediaTime()
        _ = p.loadDataRepresentation(for: .utf8PlainText) { d, _ in DispatchQueue.main.async { got = d } }
        var last = CACurrentMediaTime(), worst = 0.0
        while got == nil, CACurrentMediaTime() - t0 < 10 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            let now = CACurrentMediaTime(); worst = max(worst, now - last); last = now
        }
        print("MERUMROWDRAG stall \((worst * 1000).rounded()) ms, total \(((CACurrentMediaTime() - t0) * 1000).rounded()) ms, \(n.length) units")
        XCTAssertEqual(got.flatMap { String(data: $0, encoding: .utf8) }, n.storage.string)
        XCTAssertLessThan(worst, 0.015, "the main thread kept going while the text was encoded")
    }
}
