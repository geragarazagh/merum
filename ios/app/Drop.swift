// The iPad and the iPhone: what is dragged into a note becomes text by the same rules as a paste (shared/paste.swift),
// the iPad's signature way of moving things between apps (on the iPhone: lift with one finger, switch apps with another):
// - a file from Files (or any app that hands the file itself, in place): its full path;
// - text, rich text: its plain string; a link that is not a file: its address;
// - a picture with no file behind it (from Photos, Safari): the text Vision reads in it;
// - anything else: the first of its forms that reads as text.
// Several items go in one per line, as the Mac's paths do. The drop lands as one «Paste» step of the History, through
// Editors.replace, never through UITextView's own insertion (which would register typing and carry attributes).
//
// Why the paste delegate: a UITextView's drop is a paste of the dropped items through its UIPasteConfiguration and
// UITextPasteDelegate; the delegate turns each item into text (transform) and inserts the whole (performPaste). A
// drag of text inside the note (a move) goes the same way: UIKit takes the text out, this puts it in.
//
// Both idioms (Editors.view(for:)): the iPad since 2026-12-12, the iPhone since the owner's word 2026-12-13. UIKit's
// text drag is on for the iPhone too (iOS 26-27), so a move inside a note is the same there; before this, it went in
// through UITextView's own insertion, past the History (no «Paste» to undo).
import UIKit
import UniformTypeIdentifiers

@MainActor final class NoteDrops: NSObject, UITextPasteDelegate, UITextDropDelegate, UITextDragDelegate {
    weak var editors: Editors?
    /// The text lifted from a note, while its drag lasts: a drop into the same note is a move (below).
    private var lifted: (view: NoteTextView, range: NSRange)?
    /// A move inside one note under way: the drop's insertion is «Drag», as on the Mac (mac/editor.swift).
    private var moving = false

    /// Every kind of item may come in: the delegate decides what text it gives.
    static let configuration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.item.identifier, UTType.content.identifier, UTType.data.identifier])

    nonisolated func textPasteConfigurationSupporting(_ supporting: UITextPasteConfigurationSupporting, transform item: UITextPasteItem) {
        let provider = item.itemProvider
        Task { @MainActor in
            let text = await Self.text(of: provider)
            if let text { item.setResult(string: text) } else { item.setNoResult() }
        }
    }

    /// The items one per line (iOS's own join puts them side by side).
    nonisolated func textPasteConfigurationSupporting(_ supporting: UITextPasteConfigurationSupporting,
                                                      combineItemAttributedStrings itemStrings: [NSAttributedString],
                                                      for textRange: UITextRange) -> NSAttributedString {
        NSAttributedString(string: itemStrings.map(\.string).filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    /// Into the note as one «Paste» through the core.
    nonisolated func textPasteConfigurationSupporting(_ supporting: UITextPasteConfigurationSupporting,
                                                      performPasteOf attributedString: NSAttributedString,
                                                      to textRange: UITextRange) -> UITextRange {
        MainActor.assumeIsolated {
            guard let tv = supporting as? NoteTextView, let editors else { return textRange }
            let start = tv.offset(from: tv.beginningOfDocument, to: textRange.start)
            let length = tv.offset(from: textRange.start, to: textRange.end)
            let string = attributedString.string
            editors.replace(NSRange(location: start, length: length), with: string, in: tv, kind: moving ? .named("Drag") : .paste)
            finishMove()
            let n = (string as NSString).length
            guard let a = tv.position(from: tv.beginningOfDocument, offset: start),
                  let b = tv.position(from: a, offset: n), let r = tv.textRange(from: a, to: b) else { return textRange }
            return r
        }
    }

    // MARK: a move inside one note
    //
    // UIKit's default for a drag within one text view is its «fast same-view operation»: the text moved in the storage as
    // one edit that skips both this delegate and textView(_:shouldChangeTextIn:), so the History never heard of it and
    // dropped the note's steps: no undo of the move or of anything before it in that note (measured on the SE simulator
    // 2026-12-13: one unreported edit {4, 80}, no performPaste; the released iPhone and the iPad since 2026-12-12 alike).
    // Without the fast path UIKit deletes the source itself, still unreported, then inserts through performPaste. So the
    // source's deletion is reported just before the drop (Editors.willMoveOut checks that the edit which comes is that
    // one), and the two edits are one explicit undo group, «Drag»: one ⌘Z puts the text back where it was.

    nonisolated func textDraggableView(_ view: UIView & UITextDraggable, itemsForDrag dragRequest: UITextDragRequest) -> [UIDragItem] {
        MainActor.assumeIsolated {
            if let tv = view as? NoteTextView {
                let r = dragRequest.dragRange
                lifted = (tv, NSRange(location: tv.offset(from: tv.beginningOfDocument, to: r.start), length: tv.offset(from: r.start, to: r.end)))
            }
            return dragRequest.suggestedItems
        }
    }

    nonisolated func textDraggableView(_ view: UIView & UITextDraggable, dragSessionDidEnd session: UIDragSession, with operation: UIDropOperation) {
        MainActor.assumeIsolated { lifted = nil }
    }

    nonisolated func textDroppableView(_ view: UIView & UITextDroppable, proposalForDrop drop: UITextDropRequest) -> UITextDropProposal {
        let p = drop.suggestedProposal
        p.useFastSameViewOperations = false
        return p
    }

    nonisolated func textDroppableView(_ view: UIView & UITextDroppable, willPerformDrop drop: UITextDropRequest) {
        MainActor.assumeIsolated {
            guard drop.isSameView, drop.suggestedProposal.operation == .move, let l = lifted, l.view === view, let editors else { return }
            moving = editors.willMoveOut(l.range, in: l.view)
            // The insertion comes once the item's text has loaded (after the drag session ended: measured); should it
            // never come, the group may not stay open.
            if moving { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finishMove() } }
        }
    }

    /// The move's group closes after its insertion (or after 5 s without one).
    private func finishMove() {
        guard moving else { return }
        moving = false
        editors?.didMove()
    }

    // MARK: what an item gives

    /// The text of one dropped item, by the paste's order of forms; nil when nothing reads as text.
    static func text(of p: NSItemProvider) async -> String? {
        // A file in place: its path.
        if let type = p.registeredTypeIdentifiers(fileOptions: [.openInPlace]).first, let url = await inPlaceURL(p, type) {
            return url.standardizedFileURL.path
        }
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier), let url = await object(p, NSURL.self) as URL?, url.isFileURL {
            return url.standardizedFileURL.path
        }
        // Text (rich text as its plain string, as UIKit makes it); a drag of the note's own text is this too.
        if p.canLoadObject(ofClass: NSString.self), let s = await object(p, NSString.self) { return s as String }
        // A link that is not a file.
        if p.canLoadObject(ofClass: NSURL.self), let u = await object(p, NSURL.self) as URL? {
            return u.isFileURL ? u.path : u.absoluteString
        }
        // Rich text, a PDF, a picture: from the data.
        for type in p.registeredTypeIdentifiers {
            guard let ut = UTType(type) else { continue }
            if [UTType.rtfd, .rtf, .html, .webArchive].contains(where: ut.conforms(to:)), let d = await data(p, type), let s = Paste.plain(d, type) { return s }
            if ut.conforms(to: .pdf), let d = await data(p, type), let c = Paste.pdf(d) { return await resolve(c) }
            if ut.conforms(to: .image), let d = await data(p, type), let i = Paste.cgImage(d) { return await Paste.recognize(i) }
        }
        for type in p.registeredTypeIdentifiers {
            if let d = await data(p, type), let s = Paste.utf8(d) { return s }
        }
        return nil
    }

    private static func resolve(_ c: Paste.Content) async -> String {
        switch c {
        case .text(let s): return s
        case .image(let i): return await Paste.recognize(i)
        }
    }

    private static func inPlaceURL(_ p: NSItemProvider, _ type: String) async -> URL? {
        await withCheckedContinuation { (k: CheckedContinuation<URL?, Never>) in
            _ = p.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, inPlace, _ in
                // A copy made for the drop is deleted by the system after the call: its path would point nowhere.
                k.resume(returning: inPlace ? url : nil)
            }
        }
    }

    private static func object<T: NSItemProviderReading>(_ p: NSItemProvider, _ type: T.Type) async -> T? {
        await withCheckedContinuation { (k: CheckedContinuation<T?, Never>) in
            _ = p.loadObject(ofClass: type) { v, _ in k.resume(returning: v as? T) }
        }
    }

    private static func data(_ p: NSItemProvider, _ type: String) async -> Data? {
        await withCheckedContinuation { (k: CheckedContinuation<Data?, Never>) in
            _ = p.loadDataRepresentation(forTypeIdentifier: type) { d, _ in k.resume(returning: d) }
        }
    }
}
