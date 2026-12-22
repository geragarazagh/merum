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
// drag of text inside the note (a move) inserts the same way, after UIKit took the text out: one «Drag» step (below,
// «a move inside one note»).
//
// Both idioms (Editors.view(for:)): the iPad since 2026-12-12, the iPhone since the owner's word 2026-12-13. UIKit's
// text drag is on for the iPhone too (iOS 26-27).
import UIKit
import UniformTypeIdentifiers

@MainActor final class NoteDrops: NSObject, UITextPasteDelegate, UITextDropDelegate, UITextDragDelegate {
    weak var editors: Editors? { didSet { observeUndo() } }
    /// The text lifted from a note, while its drag lasts: a drop into the same note is a move (below).
    private var lifted: (view: NoteTextView, range: NSRange)?
    /// A move inside one note under way: the drop's insertion is «Drag», as on the Mac (mac/editor.swift).
    private var moving = false
    /// Incremented on every move start and abort so a stale timer or transform never interferes with a later move.
    private var moveGeneration: UInt64 = 0
    /// Cancellable 5 s fallback timer closing the move's undo group if UIKit never delivers performPaste.
    private var moveTimer: DispatchWorkItem?
    /// True when Undo/Redo interrupted an in-flight same-view move so a late performPaste does not duplicate text.
    private var moveAborted = false
    /// Where the drop landed (recorded in willPerformDrop), used if the user leaves the note while Vision runs.
    private var dropLocation: (view: NoteTextView, offset: Int)?
    /// Pending pastes registered for in-flight drops so Library.leave spares an empty note while Vision runs.
    private var pendingDrops: [PendingPaste] = []
    /// Of those, the ones whose text is there: the drop UIKit is about to insert.
    private var landing: [PendingPaste] = []
    private nonisolated(unsafe) var undoObservers: [NSObjectProtocol] = []

    deinit {
        for o in undoObservers { NotificationCenter.default.removeObserver(o) }
    }

    private func observeUndo() {
        for o in undoObservers { NotificationCenter.default.removeObserver(o) }
        undoObservers = []
        guard let um = editors?.library.history.undoManager else { return }
        let nc = NotificationCenter.default
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            undoObservers.append(nc.addObserver(forName: name, object: um, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.undoDidRun() }
            })
        }
    }

    /// Undo or Redo ran while a same-view drag-move was between source deletion and performPaste: abort the move so
    /// the pending insertion does not duplicate the restored text.
    private func undoDidRun() {
        guard moving else { return }
        moveTimer?.cancel()
        moveTimer = nil
        moving = false
        moveAborted = true
        moveGeneration &+= 1
        editors?.abortMove()
    }

    /// Every kind of item may come in: the delegate decides what text it gives.
    static let configuration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.item.identifier, UTType.content.identifier, UTType.data.identifier])

    nonisolated func textPasteConfigurationSupporting(_ supporting: UITextPasteConfigurationSupporting, transform item: UITextPasteItem) {
        let provider = item.itemProvider
        MainActor.assumeIsolated {
            let tv = supporting as? NoteTextView
            let moveGen: UInt64? = moving ? moveGeneration : nil
            let pending: PendingPaste?
            if moveGen == nil, let tv, let editors, let note = editors.note(of: tv) {
                let loc = (dropLocation?.view === tv ? dropLocation?.offset : nil) ?? tv.selectedRange.location
                let clamped = min(max(0, loc), note.length)
                let p = editors.library.beginPaste(in: note, replacing: NSRange(location: clamped, length: 0))
                pendingDrops.append(p)
                pending = p
            } else {
                pending = nil
            }
            let wasShown = tv != nil && editors?.container.shown === tv
            let wasInWindow = tv?.window != nil
            let wasCurrent = tv?.note != nil && editors?.model?.current === tv?.note
            Task { @MainActor [weak self] in
                let text = await Self.text(of: provider)
                guard let self else {
                    if let pending, let editors = tv?.editors { editors.library.cancelPaste(pending) }
                    if moveGen == nil, let text { item.setResult(string: text) } else { item.setNoResult() }
                    return
                }
                if let moveGen, !(self.moving && self.moveGeneration == moveGen) {
                    item.setNoResult()
                    return
                }
                guard let text, !text.isEmpty else {
                    if let pending {
                        self.pendingDrops.removeAll { $0 === pending }
                        self.editors?.library.cancelPaste(pending)
                    }
                    if let text { item.setResult(string: text) } else { item.setNoResult() }
                    return
                }
                if let pending, let tv, let editors = self.editors {
                    let leftNote = (wasShown && editors.container.shown !== tv)
                        || (wasInWindow && tv.window == nil)
                        || (wasCurrent && editors.model?.current !== pending.note)
                    if leftNote {
                        // The user switched notes or returned to the list while Vision/loading ran: deliver into the
                        // spared note directly through Library.finishPaste so the text is never lost if UIKit skips performPaste.
                        self.pendingDrops.removeAll { $0 === pending }
                        editors.finishPendingDrop(pending, with: text)
                        item.setNoResult()
                        return
                    }
                    self.landing.append(pending)
                }
                item.setResult(string: text)
            }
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
            if moveAborted {
                moveAborted = false
                return textRange
            }
            guard let tv = supporting as? NoteTextView, let editors else { return textRange }
            let string = attributedString.string
            // A picture's text comes seconds later: the waiting paste followed what was typed meanwhile, UIKit's range need not.
            var range = NSRange(location: tv.offset(from: tv.beginningOfDocument, to: textRange.start),
                                length: tv.offset(from: textRange.start, to: textRange.end))
            if !moving, let note = tv.note, let p = landing.first(where: { $0.note === note }) { range = p.range }
            let start = range.location
            editors.replace(range, with: string, in: tv, kind: moving ? .named("Drag") : .paste)
            finishMove()
            if let note = tv.note {
                // Only this drop's: another may still be reading its picture.
                let consumed = landing.filter { $0.note === note }
                landing.removeAll { $0.note === note }
                pendingDrops.removeAll { p in consumed.contains { $0 === p } }
                for p in consumed { editors.library.cancelPaste(p) }
            }
            dropLocation = nil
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
            moveAborted = false
            if let tv = view as? NoteTextView {
                dropLocation = (tv, tv.offset(from: tv.beginningOfDocument, to: drop.dropPosition))
            }
            if moving { finishMove() }
            guard drop.isSameView, drop.suggestedProposal.operation == .move, let l = lifted, l.view === view, let editors else { return }
            moving = editors.willMoveOut(l.range, in: l.view)
            // The insertion comes once the item's text has loaded (after the drag session ended: measured); should it
            // never come, the group may not stay open. Cancelled when finishMove runs so it cannot fire on a later move.
            if moving {
                moveGeneration &+= 1
                let gen = moveGeneration
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.moveGeneration == gen else { return }
                        self.finishMove()
                    }
                }
                moveTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
            }
        }
    }

    /// The move's group closes after its insertion (or after 5 s without one).
    private func finishMove() {
        moveTimer?.cancel()
        moveTimer = nil
        guard moving else { return }
        moving = false
        editors?.didMove()
    }

    // MARK: what an item gives

    /// The text of one dropped item, by the paste's order of forms, decoded off the main thread; nil when nothing reads as text.
    nonisolated static func text(of p: NSItemProvider) async -> String? {
        await Task.detached(priority: .userInitiated) {
            // A file in place: its path.
            if let type = p.registeredTypeIdentifiers(fileOptions: [.openInPlace]).first, let url = await inPlaceURL(p, type) {
                return url.standardizedFileURL.path
            }
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier), let url = await object(p, NSURL.self) as URL?, url.isFileURL {
                return url.standardizedFileURL.path
            }
            // Read any URL upfront so we can recognize when NSString is merely the URL's own text representation
            // (on iOS, NSURL's item provider also vends plain text equal to url.absoluteString, which otherwise
            // short-circuits Safari web-image drops before Vision runs).
            let url: URL? = p.canLoadObject(ofClass: NSURL.self) ? (await object(p, NSURL.self) as URL?) : nil
            if let url, url.isFileURL { return url.standardizedFileURL.path }
            // Text (rich text as its plain string, as UIKit makes it); a drag of the note's own text is this too.
            if p.canLoadObject(ofClass: NSString.self), let s = await object(p, NSString.self) as String?,
               s != url?.absoluteString {
                return s
            }
            // Separate passes matching shared/paste.swift: rich text > PDF > image > non-file URL > UTF-8 data,
            // so a web image from Safari (image + URL) runs Vision and sender UTI order cannot reverse precedence.
            let types = p.registeredTypeIdentifiers
            for type in types {
                guard let ut = UTType(type), [UTType.rtfd, .rtf, .html, .webArchive].contains(where: ut.conforms(to:)) else { continue }
                if let d = await data(p, type), let s = Paste.plain(d, type), !Paste.blank(s) { return s }
            }
            for type in types {
                guard let ut = UTType(type), ut.conforms(to: .pdf) else { continue }
                if let d = await data(p, type), let c = Paste.pdf(d) { return await resolve(c) }
            }
            for type in types {
                guard let ut = UTType(type), ut.conforms(to: .image) else { continue }
                if let d = await data(p, type), let i = Paste.cgImage(d) { return await Paste.recognize(i) }
            }
            // A link that is not a file.
            if let url { return url.absoluteString }
            for type in types {
                if let d = await data(p, type), let s = Paste.utf8(d) { return s }
            }
            return nil
        }.value
    }

    private nonisolated static func resolve(_ c: Paste.Content) async -> String {
        switch c {
        case .text(let s): return s
        case .image(let i): return await Paste.recognize(i)
        }
    }

    private nonisolated static func inPlaceURL(_ p: NSItemProvider, _ type: String) async -> URL? {
        await withCheckedContinuation { (k: CheckedContinuation<URL?, Never>) in
            _ = p.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, inPlace, _ in
                // A copy made for the drop is deleted by the system after the call: its path would point nowhere.
                k.resume(returning: inPlace ? url : nil)
            }
        }
    }

    private nonisolated static func object<T: NSItemProviderReading>(_ p: NSItemProvider, _ type: T.Type) async -> T? {
        await withCheckedContinuation { (k: CheckedContinuation<T?, Never>) in
            _ = p.loadObject(ofClass: type) { v, _ in k.resume(returning: v as? T) }
        }
    }

    private nonisolated static func data(_ p: NSItemProvider, _ type: String) async -> Data? {
        await withCheckedContinuation { (k: CheckedContinuation<Data?, Never>) in
            _ = p.loadDataRepresentation(forTypeIdentifier: type) { d, _ in k.resume(returning: d) }
        }
    }
}
