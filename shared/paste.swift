// Whatever is pasted or dropped into a note becomes text («an ode to text»):
// - files (copied in Finder or Files, dragged): their full paths, one per line, never their contents or icons;
// - text: as it is; rich text (RTF, RTFD, HTML, web archives): its plain string, attachments left out;
// - a link that is not a file: its address;
// - a picture with no file behind it (a screenshot straight to the clipboard, a copied image): the text in it, read
//   by Vision on the device in every language Vision has (Recognition); a PDF: its text, else the text read off its
//   pages' pictures;
// - anything else: the first of its forms that reads as text (a type that conforms to public.text, or data that is
//   valid UTF-8), a colour as its hex.
// The order matters where one copy carries several forms: Finder puts a file's name beside its URL (the path wins);
// Numbers and Pages put a picture beside their text (the text wins); a copied web image carries its address (the
// picture's text wins).
import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
import PDFKit
#else
import UIKit
import PDFKit
#endif

enum Paste {
    /// What a pasteboard holds, read at once.
    enum Content: Equatable {
        case text(String)
        /// A picture to read: `Paste.recognize` gives its text (Vision takes from a fraction of a second to a few
        /// seconds, and ~30 s the very first time while it prepares its model).
        case image(CGImage)
        /// A PDF without text of its own: `Scan.text` reads its pages.
        case scan(Scan)
        static func == (a: Content, b: Content) -> Bool {
            switch (a, b) {
            case let (.text(x), .text(y)): x == y
            case let (.image(x), .image(y)): x === y
            case let (.scan(x), .scan(y)): x === y
            default: false
            }
        }
    }

    /// The text of a picture; "" when it has none (the UI then beeps: there is nothing to put in). Calls for the same
    /// picture while it is being read wait for that one reading instead of starting their own (see `lastPicture`).
    static func recognize(_ image: CGImage) async -> String {
        await reads.text(of: image)
    }

    /// One reading per picture at a time. Why: ⌘V held down on a copied picture made one Vision reading per key repeat,
    /// each with its own decoded and upscaled copies, all waiting at Recognition's gate; in a test machine 205 ⌘V of
    /// one 1016 x 493 picture took the app from 190 MB to 2.6 GB and paged the main thread into 3 s stalls (stress
    /// matrix 2026-11-27, macOS 27). The pastes still each get the text, in order.
    private actor Reads {
        private var running: [ObjectIdentifier: (image: CGImage, task: Task<String, Never>)] = [:]
        func text(of image: CGImage) async -> String {
            let id = ObjectIdentifier(image)   // the image is held in `running` while its id is a key: no reuse
            if let r = running[id] { return await r.task.value }
            let task = Task.detached { await Recognition.text(of: image) }
            running[id] = (image, task)
            let text = await task.value
            running[id] = nil
            return text
        }
    }
    private static let reads = Reads()

    /// The picture last read off a pasteboard, by the pasteboard's name and change count, so repeated pastes of one
    /// copy decode it once and hand `recognize` the same CGImage (the coalescing above goes by identity). Held 30 s at
    /// most, then let go: a big screenshot is not kept in memory for as long as it stays on the clipboard.
    private final class Memo: @unchecked Sendable {
        private let lock = NSLock()
        private var stamp = ""
        private var image: CGImage?
        func get(_ k: String) -> CGImage? { lock.lock(); defer { lock.unlock() }; return k == stamp ? image : nil }
        func set(_ k: String, _ i: CGImage) {
            lock.lock(); stamp = k; image = i; lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [self] in
                lock.lock(); if stamp == k { stamp = ""; image = nil }; lock.unlock()
            }
        }
    }
    private static let lastPicture = Memo()

    /// `read` through `lastPicture`: only a picture is remembered (text is read again: cheap, and never held).
    private static func remembered(_ key: String, _ read: () -> Content?) -> Content? {
        if let i = lastPicture.get(key) { return .image(i) }
        let c = read()
        if case .image(let i)? = c { lastPicture.set(key, i) }
        return c
    }

    /// Everything in one call: the text, recognising a picture when that is what there is. nil: the pasteboard is
    /// empty or holds nothing that reads as text.
    #if os(macOS)
    static func text(from pasteboard: NSPasteboard) async -> String? {
        guard let c = content(of: pasteboard) else { return nil }
        return await text(of: c)
    }
    #else
    static func text(from pasteboard: UIPasteboard) async -> String? {
        guard let c = content(of: pasteboard) else { return nil }
        return await text(of: c)
    }
    #endif

    #if os(macOS)
    /// The form of the pasteboard's content that becomes text (see the top of this file for the order).
    static func content(of pb: NSPasteboard) -> Content? {
        remembered("\(pb.name.rawValue)#\(pb.changeCount)") { read(pb) }
    }

    private static func read(_ pb: NSPasteboard) -> Content? {
        let types = Set(pb.types ?? [])
        // Files: every item that is a file URL.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return .text(paths(urls))
        }
        if let s = pb.string(forType: .string), !s.isEmpty { return .text(s) }
        for t in [NSPasteboard.PasteboardType.rtfd, .rtf, .html, NSPasteboard.PasteboardType("com.apple.webarchive")] where types.contains(t) {
            if let data = pb.data(forType: t), let s = plain(data, t.rawValue), !blank(s) { return .text(s) }
        }
        if types.contains(.pdf), let data = pb.data(forType: .pdf), let c = pdf(data) { return c }
        if let image = picture(pb) { return .image(image) }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
            return .text(urls.map(\.absoluteString).joined(separator: "\n"))
        }
        if let color = NSColor(from: pb) ?? (pb.readObjects(forClasses: [NSColor.self]) as? [NSColor])?.first { return .text(hex(color.cgColor)) }
        for item in pb.pasteboardItems ?? [] {
            for t in item.types {
                if !isRich(t.rawValue), let s = item.string(forType: t), !s.isEmpty, conformsToText(t.rawValue) { return .text(s) }
            }
            for t in item.types where !isRich(t.rawValue) {
                if let d = item.data(forType: t), let s = utf8(d) { return .text(s) }
            }
        }
        return nil
    }

    private static func picture(_ pb: NSPasteboard) -> CGImage? {
        guard NSImage.canInit(with: pb) else { return nil }
        // Raw bytes first: the picture at its own pixel size, not an icon-sized representation; then any other picture
        // type ImageIO reads, so that it too is decoded within the limits (`picture(_ data:)`).
        let first = [NSPasteboard.PasteboardType.png, .tiff, NSPasteboard.PasteboardType("public.jpeg"), NSPasteboard.PasteboardType("public.heic")]
        let others = (pb.types ?? []).filter { !first.contains($0) && UTType($0.rawValue)?.conforms(to: .image) == true }
        for t in first + others {
            guard let d = pb.data(forType: t) else { continue }
            switch picture(d) {
            case .image(let i): return i
            // Not handed to NSImage either: it would decode the picture whole.
            case .tooBig: return nil
            case .unreadable: continue
            }
        }
        if let image = NSImage(pasteboard: pb) {
            let pixels = image.representations.map { Double(max($0.pixelsWide, 0)) * Double(max($0.pixelsHigh, 0)) }.max() ?? 0
            guard max(pixels, Double(image.size.width * image.size.height)) <= Double(maxDecodedPixels) else { return nil }
            var rect = CGRect(origin: .zero, size: image.size)
            return image.cgImage(forProposedRect: &rect, context: nil, hints: nil).map(fitted)
        }
        return nil
    }
    #else
    static func content(of pb: UIPasteboard) -> Content? {
        remembered("\(pb.name.rawValue)#\(pb.changeCount)") { read(pb) }
    }

    private static func read(_ pb: UIPasteboard) -> Content? {
        // Files: items whose URL is a file.
        if pb.hasURLs, let urls = pb.urls, !urls.isEmpty, urls.allSatisfy(\.isFileURL) { return .text(paths(urls)) }
        // Several text items go in side by side, as UITextView pastes them: no break between them (measured 2026-12-02,
        // iOS 27.2: ["one", "two"] pastes as «onetwo»; until then joined here by line breaks, a break iOS never makes).
        // Rich items (HTML, RTF) come as the plain strings the pasteboard itself makes of them.
        if pb.hasStrings, let s = pb.strings?.joined(), !s.isEmpty { return .text(s) }
        for item in pb.items {
            for (type, value) in item {
                if let d = value as? Data, [UTType.rtfd, .rtf, .html, .webArchive].contains(where: { UTType(type)?.conforms(to: $0) == true }),
                   let s = plain(d, type), !blank(s) { return .text(s) }
            }
        }
        for item in pb.items {
            for (type, value) in item where UTType(type)?.conforms(to: .pdf) == true {
                if let d = value as? Data, let c = pdf(d) { return c }
            }
        }
        // A picture: its bytes first, decoded within the limits (`picture(_ data:)`); an image object with no bytes
        // behind it through UIImage, checked against the same limits. (Until 2026-12-14 UIImage came first and
        // decoded any picture whole: F2.)
        var tooBig = false
        for item in pb.items {
            for (type, value) in item where UTType(type)?.conforms(to: .image) == true {
                guard let d = value as? Data else { continue }
                switch picture(d) {
                case .image(let i): return .image(i)
                case .tooBig: tooBig = true
                case .unreadable: break
                }
            }
        }
        if !tooBig, pb.hasImages, let image = pb.image {
            let w = Double(image.size.width * image.scale), h = Double(image.size.height * image.scale)
            if w * h <= Double(maxDecodedPixels),
               let cg = image.cgImage ?? image.ciImage.flatMap({ CIContext().createCGImage($0, from: $0.extent) }) {
                return .image(fitted(cg))
            }
        }
        if pb.hasURLs, let urls = pb.urls, !urls.isEmpty {
            return .text(urls.map { $0.isFileURL ? $0.path : $0.absoluteString }.joined(separator: "\n"))
        }
        if pb.hasColors, let c = pb.color { return .text(hex(c.cgColor)) }
        for item in pb.items {
            for (type, value) in item where !isRich(type) {
                if let s = value as? String, !s.isEmpty { return .text(s) }
                if let d = value as? Data, conformsToText(type) || utf8(d) != nil, let s = utf8(d) { return .text(s) }
            }
        }
        return nil
    }
    #endif

    // MARK: shared pieces

    /// Full paths, one per line, in the order they were copied.
    static func paths(_ urls: [URL]) -> String {
        urls.map { $0.standardizedFileURL.path }.joined(separator: "\n")
    }

    /// Formats whose text `plain` gives: with none in them, their source code is no text either.
    static func isRich(_ type: String) -> Bool {
        guard let ut = UTType(type) else { return false }
        return [UTType.rtfd, .flatRTFD, .rtf, .html, .webArchive].contains(where: ut.conforms(to:))
    }

    /// Rich text that holds only a picture (Copy Image in Chrome or Safari puts one beside the picture itself): not text,
    /// the picture is read. Taken as text it put in nothing and deleted what was selected.
    static func blank(_ s: String) -> Bool { s.unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains) }

    /// The plain string of rich text; attachments (U+FFFC) leave no mark. HTML and web archives are read by HTMLText,
    /// never by NSAttributedString's HTML import (WebKit, which may fetch what the page names); RTF and RTFD name
    /// nothing remote.
    static func plain(_ data: Data, _ type: String) -> String? {
        let ut = UTType(type)
        if type == "com.apple.webarchive" || ut?.conforms(to: .webArchive) == true { return HTMLText.webArchiveText(data) }
        if type == "public.html" || ut?.conforms(to: .html) == true { return HTMLText.text(data) }
        let docType: NSAttributedString.DocumentType
        if type == "com.apple.flat-rtfd" || ut?.conforms(to: .rtfd) == true || ut?.conforms(to: .flatRTFD) == true { docType = .rtfd }
        else if type == "public.rtf" || ut?.conforms(to: .rtf) == true { docType = .rtf }
        else { return nil }
        guard let a = try? NSAttributedString(data: data, options: [.documentType: docType], documentAttributes: nil) else { return nil }
        return a.string.replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    /// A PDF's own text, or its pages to read as pictures when it has none (a scan).
    static func pdf(_ data: Data) -> Content? {
        guard let doc = PDFDocument(data: data) else { return nil }
        if let s = doc.string, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .text(s) }
        if doc.pageCount > 1 { return .scan(Scan(doc)) }
        return doc.page(at: 0).flatMap(picture).map { .image($0) }
    }

    /// A page of a scan as a picture, about 200 dpi: small print stays readable for Vision.
    private static func picture(_ page: PDFPage) -> CGImage? {
        let box = page.bounds(for: .mediaBox)
        let scale = min(200.0 / 72.0, 6000 / max(box.width, box.height, 1))
        let w = Int(box.width * scale), h = Int(box.height * scale)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    /// A scan of several pages (a PDF with no text of its own), read page after page, one picture in memory at a time.
    /// Until 2026-12-22 only the first page went in, and nothing said that the rest did not.
    final class Scan: @unchecked Sendable {   // the document is used by one reading at a time (`text`)
        private let doc: PDFDocument
        /// A book of scans would hold Vision for an hour: past this many pages the text says where it stopped.
        static let most = 100
        init(_ doc: PDFDocument) { self.doc = doc }
        func text() async -> String {
            var out: [String] = []
            for i in 0..<min(doc.pageCount, Self.most) {
                guard let page = autoreleasepool(invoking: { doc.page(at: i).flatMap(Paste.picture) }) else { continue }
                let t = await Paste.recognize(page)
                if !t.isEmpty { out.append(t) }
            }
            if doc.pageCount > Self.most, !out.isEmpty { out.append("[\(Self.most) of \(doc.pageCount) pages]") }
            return out.joined(separator: "\n")
        }
    }

    /// The text of whatever was pasted, reading what must be read.
    static func text(of c: Content) async -> String {
        switch c {
        case .text(let s): return s
        case .image(let i): return await recognize(i)
        case .scan(let s): return await s.text()
        }
    }

    /// A picture's bytes decoded for reading: nil when they are not a picture ImageIO reads, or one too big to read.
    static func cgImage(_ data: Data) -> CGImage? {
        if case .image(let i) = picture(data) { return i }
        return nil
    }

    /// Pictures declaring more pixels than this are not read at all (nothing goes in, as for a picture with no text).
    /// Why: ImageIO decodes a PNG whole even to make a reduced copy (measured 2026-12-14, macOS 27: a 12 000 x 12 000
    /// RGBA PNG peaked at 0.9 GB for a 6 324 px thumbnail, a 30 000 x 30 000 one-bit PNG of 109 KB at 1 GB), so the cost
    /// of reading is the declared size, ~4 bytes a pixel: 100 M is at most ~0.4 GB for a moment, which an iPhone or iPad
    /// survives beside a big note, and holds every real picture (an iPhone panorama: 63 M).
    static let maxDecodedPixels = 100_000_000

    enum Picture {
        case image(CGImage)
        /// Over `maxDecodedPixels`: not decoded, and not to be handed to another decoder either.
        case tooBig
        case unreadable
    }

    /// The size is read first, from the header: up to `Recognition.maxPixels` the picture is decoded as it is; up to
    /// `maxDecodedPixels` a copy reduced to `Recognition.maxPixels` (the aspect kept); beyond, nothing.
    static func picture(_ data: Data) -> Picture {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w >= 1, h >= 1 else { return .unreadable }
        let pixels = w * h, limit = Double(Recognition.maxPixels)
        if pixels > Double(maxDecodedPixels) { return .tooBig }
        // Decoded now: a lazily decoded image may outlive its data. Without the transform, as the whole picture is
        // decoded: the pixels as stored, whatever orientation the file names.
        let image: CGImage?
        if pixels <= limit {
            image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        } else {
            // The long side; the short one may round up, so it is checked with that (fitted is the last guard).
            var side = (max(w, h) * (limit / pixels).squareRoot()).rounded(.down)
            while side > 1 && side * (min(w, h) * side / max(w, h)).rounded(.up) > limit { side -= 1 }
            image = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                 kCGImageSourceThumbnailMaxPixelSize: side,
                                                                 kCGImageSourceShouldCacheImmediately: true] as CFDictionary).map(fitted)
        }
        return image.map { .image($0) } ?? .unreadable
    }

    /// A picture over `Recognition.maxPixels` drawn down to it (the aspect kept); a smaller one as it is.
    static func fitted(_ image: CGImage) -> CGImage {
        let pixels = Double(image.width) * Double(image.height)
        guard pixels > Double(Recognition.maxPixels) else { return image }
        let s = (Double(Recognition.maxPixels) / pixels).squareRoot()
        let w = max(1, Int((Double(image.width) * s).rounded(.down))), h = max(1, Int((Double(image.height) * s).rounded(.down)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    static func utf8(_ d: Data) -> String? {
        guard !d.isEmpty, let s = String(data: d, encoding: .utf8), !s.contains("\0") else { return nil }
        return s
    }

    static func conformsToText(_ type: String) -> Bool { UTType(type)?.conforms(to: .text) == true }

    /// sRGB, «#RRGGBB» (with alpha «#RRGGBBAA» when not opaque).
    static func hex(_ c: CGColor) -> String {
        let srgb = c.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil) ?? c
        let comps = srgb.components ?? [0, 0, 0, 1]
        let rgb = comps.count >= 3 ? Array(comps.prefix(3)) : [comps[0], comps[0], comps[0]]
        let a = comps.last ?? 1
        func b(_ v: CGFloat) -> String { String(format: "%02X", Int((max(0, min(1, v)) * 255).rounded())) }
        return "#" + rgb.map(b).joined() + (a < 1 ? b(a) : "")
    }
}

/// Where a paste that waits for its text will land: moved by every edit of the note made meanwhile (typing before it
/// pushes it on, typing at its place stays after it, as typed after the paste in time), kept by Library.
@MainActor final class PendingPaste {
    let note: Note
    private(set) var range: NSRange

    init(note: Note, range: NSRange) {
        self.note = note
        self.range = range
    }

    /// An earlier paste landed at this one's place.
    func follow(_ location: Int) { range = NSRange(location: location, length: 0) }

    /// An edit that is done: `edited` is the new text's range, `delta` the change in length.
    func shift(_ edited: NSRange, _ delta: Int) {
        let start = edited.location, oldEnd = edited.location + edited.length - delta
        let end = range.location + range.length
        if start >= end && !(start == range.location && range.length == 0 && oldEnd > start) {
            // After the place, or an insertion right at a caret: untouched.
            return
        }
        if oldEnd <= range.location {
            range.location += delta   // wholly before
        } else {
            // Into the selection the paste was to replace, or over the caret: the paste goes in before the edit and
            // removes nothing.
            range = NSRange(location: min(start, range.location), length: 0)
        }
    }
}
