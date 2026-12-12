// The iPad: what is dragged into a note becomes text by the same rules as a paste (shared/paste.swift), the iPad's
// signature way of moving things between apps:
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
// iPad only (Editors.view(for:)): the iPhone app stays as released until the owner says otherwise.
import UIKit
import UniformTypeIdentifiers

@MainActor final class NoteDrops: NSObject, UITextPasteDelegate {
    weak var editors: Editors?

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
            editors.replace(NSRange(location: start, length: length), with: string, in: tv, kind: .paste)
            let n = (string as NSString).length
            guard let a = tv.position(from: tv.beginningOfDocument, offset: start),
                  let b = tv.position(from: a, offset: n), let r = tv.textRange(from: a, to: b) else { return textRange }
            return r
        }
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
