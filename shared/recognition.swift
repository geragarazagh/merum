// Text in a picture, by Apple's Vision on the device: the recognition of the OCR app (same author, MIT), moved here
// whole because it is what makes a pasted screenshot read as well as there. Why each part is as it is:
// - The legacy VNRecognizeTextRequest path stalls on macOS 27; the Swift RecognizeTextRequest exists from macOS 15
//   (iOS 18). So: the Swift API where it exists, the legacy one on macOS 13 and 14.
// - No list of languages anywhere: Vision's automatic detection picks the language line by line, and the languages
//   come from Vision at run time, so what Apple adds works without a new build. An older macOS simply has fewer.
// - Detection takes one language per line, so a word in another script inside a Latin or Cyrillic line comes out as
//   confident nonsense; Vision's other script models point at such words and detection on the word alone decides.
// - Vision shrinks big pictures before it looks and loses small lines: pictures over 2000 x 1300 px are also read in
//   tiles at full size.
// - Vision blocks its thread; many requests at once used up Swift's thread pool and hung for good on 4-core Macs, so
//   never more than two at a time (Gate).
// - .accurate only (.fast has no Cyrillic); language correction on (off, Russian turns into noise); 1.5x upscaling
//   gave the fewest errors.
// - A barcode's payload is the text only when the picture holds no text.
// Vision keeps its compiled model in the app's Caches folder (com.apple.e5rt.e5bundlecache): Vision's own, made at the
// first recognition, not written by this code.
import CoreImage
import Foundation
import Vision

enum Recognition {
    /// A line as Vision read it, whichever API did. Boxes are normalized, origin at the bottom left.
    struct Line: @unchecked Sendable {   // boxOf reads an immutable Vision observation
        var text: String
        var box: CGRect
        var boxOf: (Range<String.Index>) -> CGRect?
    }

    static func alnum(_ lines: [Line]) -> Int {
        lines.map(\.text).joined().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
    }

    static let ciContext = CIContext()

    /// The most pixels a picture is read at, and the most an upscaled copy may have: 40 M (160 MB as RGBA). Why: a
    /// picture is decoded whole and Vision gets it and copies of it (the 1.5x upscale, tiles), so an unbounded picture
    /// (a PNG of a few KB may declare 30 000 x 30 000 px: 3.6 GB decoded) killed the app on an iPhone or iPad
    /// (security pass 2026-12-14, F2). 40 M keeps every real screenshot whole (a 6K display: 20 M) and an iPhone's 48 MP
    /// photo nearly so (read at 40 M, 9 % smaller each way, where text is still large), while the picture and its
    /// largest copy stay within ~320 MB on a phone. Paste decodes a bigger one reduced to this (Paste.picture).
    static let maxPixels = 40_000_000

    /// `scale` up, but never past `maxPixels` (a picture already at the limit is read as it is).
    static func upscaled(_ image: CGImage, _ scale: CGFloat) -> CGImage {
        let w = Double(image.width), h = Double(image.height)
        var scale = min(Double(scale), (Double(maxPixels) / max(w * h, 1)).squareRoot())
        // The result's extent is rounded out to whole pixels: that size must keep within the limit too.
        while scale > 1 && (w * scale).rounded(.up) * (h * scale).rounded(.up) > Double(maxPixels) { scale *= 0.9999 }
        guard scale > 1 else { return image }
        let f = CIFilter(name: "CILanczosScaleTransform")!
        f.setValue(CIImage(cgImage: image), forKey: kCIInputImageKey)
        f.setValue(scale, forKey: kCIInputScaleKey)
        let out = f.outputImage!
        return ciContext.createCGImage(out, from: out.extent.integral) ?? image
    }

    /// The legacy API gets one queue of its own, for the reason below. A request that never comes back would hold it, and with
    /// it every request after, until the app is started again: after two minutes (the first one compiles Vision's model, half a
    /// minute on a slow Mac) its caller gets an error, the next one a new queue, and only the stuck thread stays behind.
    final class VisionQueue: @unchecked Sendable {   // everything below is read and written under `lock`
        static let shared = VisionQueue()
        private let lock = NSLock()
        private let limit: Double
        private var queue = DispatchQueue(label: "vision")
        private var waiting: [(id: Int, run: () -> Void, fail: (Error) -> Void)] = []
        private var current: Int?
        private var last = 0
        init(limit: Double = 120) { self.limit = limit }

        func run<T>(_ work: @escaping () throws -> T) async throws -> T {
            try await withCheckedThrowingContinuation { c in
                lock.lock()
                last += 1
                let id = last
                waiting.append((id, { let r = Result { try work() }; if self.ended(id) { c.resume(with: r) } }, { c.resume(throwing: $0) }))
                lock.unlock()
                next()
            }
        }

        private func next() {
            lock.lock(); defer { lock.unlock() }
            guard current == nil, !waiting.isEmpty else { return }
            let job = waiting.removeFirst()
            current = job.id
            queue.async(execute: job.run)
            let (id, fail) = (job.id, job.fail)   // not the job: its `run` holds the picture, for the two minutes
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
                guard self.ended(id, stuck: true) else { return }
                fail(NSError(domain: "Vision", code: 1, userInfo: [NSLocalizedDescriptionKey: "Vision did not answer"]))
            }
        }

        /// True for whoever comes first, the request's answer or its time limit; the next request then starts.
        private func ended(_ id: Int, stuck: Bool = false) -> Bool {
            lock.lock()
            let first = current == id
            if first {
                current = nil
                if stuck { queue = DispatchQueue(label: "vision") }
            }
            lock.unlock()
            if first { next() }
            return first
        }
    }

    static func onVisionQueue<T>(_ work: @escaping () throws -> T) async throws -> T { try await VisionQueue.shared.run(work) }

    /// Vision blocks the thread it runs on. Enough requests at once use up Swift's thread pool, which is as
    /// wide as the Mac has cores, and then all of them hang for good: measured on 4 cores on macOS 13 and
    /// 15, never seen on 12. So never more than two at a time, on any Mac.
    actor Gate {
        // A stalled request keeps its slot, so a new one enters after waiting 15 s however full it looks.
        private var free = 2
        // Requests let in past the two by expire(): they took no slot, so their leave() gives none back. Without this
        // count every such entry added a slot for good (free rose to 3, 4, ... once they left) and the limit was lost.
        private var over = 0
        private var waiting: [(id: Int, go: CheckedContinuation<Void, Never>)] = []
        private var last = 0
        func enter() async {
            if free > 0 { free -= 1; return }
            last += 1
            let id = last
            await withCheckedContinuation { c in
                waiting.append((id, c))
                Task { try? await Task.sleep(nanoseconds: 15_000_000_000); self.expire(id) }
            }
        }
        func leave() {
            if over > 0 { over -= 1; return }
            if waiting.isEmpty { free += 1 } else { waiting.removeFirst().go.resume() }
        }
        /// The waiter whose own 15 s are over, if it still waits (one already in let the next one past the two).
        private func expire(_ id: Int) {
            guard let i = waiting.firstIndex(where: { $0.id == id }) else { return }
            over += 1
            waiting.remove(at: i).go.resume()
        }
    }
    static let gate = Gate()

    struct VisionStalled: Error {}

    /// Seconds a request may take. Long while models compile at launch (30 s and more each), short after.
    /// Vision has stalled for good once in about 3 000 requests here, with nothing running: without a
    /// limit the app then ignores its hot key until restarted. A stalled request is abandoned.
    nonisolated(unsafe) static var visionLimit: UInt64 = 120

    /// `language` nil: Vision detects it, line by line. Otherwise that language's model reads everything.
    static func read(_ image: CGImage, language: String? = nil) async throws -> [Line] {
        let limit = visionLimit
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<[Line], Error>) in
            let once = Once()
            Task.detached {
                do { let lines = try await readNow(image, language: language); if once.first() { c.resume(returning: lines) } }
                catch { if once.first() { c.resume(throwing: error) } }
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: limit * 1_000_000_000)
                if once.first() { c.resume(throwing: VisionStalled()) }
            }
        }
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; defer { done = true }; return !done }
    }

    static func readNow(_ image: CGImage, language: String?) async throws -> [Line] {
        if #available(macOS 15, iOS 18, *) {
            await gate.enter()
            defer { Task { await gate.leave() } }
            var r = RecognizeTextRequest()
            r.recognitionLevel = .accurate
            r.usesLanguageCorrection = true
            r.minimumTextHeightFraction = 0
            r.automaticallyDetectsLanguage = language == nil
            if let language { r.recognitionLanguages = [Locale.Language(identifier: language)] }
            return try await r.perform(on: image).compactMap { o in
                guard let t = o.topCandidates(1).first else { return nil }
                return Line(text: t.string, box: o.boundingBox.cgRect, boxOf: { t.boundingBox(for: $0)?.boundingBox.cgRect })
            }
        }
        return try await onVisionQueue {
            let r = VNRecognizeTextRequest()
            r.recognitionLevel = .accurate
            r.usesLanguageCorrection = true
            r.minimumTextHeight = 0
            r.automaticallyDetectsLanguage = language == nil
            if let language { r.recognitionLanguages = [language] }
            try VNImageRequestHandler(cgImage: image).perform([r])
            return (r.results ?? []).compactMap { o in
                guard let t = o.topCandidates(1).first else { return nil }
                return Line(text: t.string, box: o.boundingBox, boxOf: { (try? t.boundingBox(for: $0))?.boundingBox })
            }
        }
    }

    static func visionLanguages() -> [String] {
        if #available(macOS 15, iOS 18, *) {
            var r = RecognizeTextRequest()
            r.recognitionLevel = .accurate
            return r.supportedRecognitionLanguages.map(\.maximalIdentifier)
        }
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        return ((try? r.supportedRecognitionLanguages()) ?? []).map { Locale.Language(identifier: $0).maximalIdentifier }
    }

    /// One language per model outside the Latin + Cyrillic one, which detection reads anyway. Models go
    /// by script, so a script Apple adds gets its pass by itself. Chinese, Cantonese and Japanese share one.
    static let otherModels: [String] = {
        var seen: Set<String> = ["Latn", "Cyrl"]
        return visionLanguages().filter { id in
            let parts = id.split(separator: "-").map(String.init)
            guard parts.count > 1 else { return false }
            return seen.insert(["Hans", "Hant", "Jpan", "Hani"].contains(parts[1]) ? "Han" : parts[1]).inserted
        }
    }()

    /// Letters from outside the Latin, Greek and Cyrillic blocks (the Latin + Cyrillic model's own).
    static func isForeign(_ c: Character) -> Bool {
        c.isLetter && !c.unicodeScalars.allSatisfy { $0.value < 0x530 || (0x1E00...0x1FFF).contains($0.value) }
    }

    /// Runs of foreign letters in a line, with the brackets around them; spaces inside a run stay in it.
    static func foreignRuns(_ text: String) -> [Range<String.Index>] {
        let open = "([{«（「", close = ")]}»）」"
        var runs: [Range<String.Index>] = []
        var start: String.Index?, end = text.startIndex
        func flush() {
            guard var s = start else { return }
            if s > text.startIndex, open.contains(text[text.index(before: s)]) { s = text.index(before: s) }
            if end < text.endIndex, close.contains(text[end]) { end = text.index(after: end) }
            runs.append(s..<end); start = nil
        }
        for i in text.indices {
            if isForeign(text[i]) {
                if start == nil { start = i }
                end = text.index(after: i)
            } else if !text[i].isWhitespace {
                flush()
            }
        }
        flush()
        return runs
    }

    /// Does a reading fill the box it came from? Characters of every script Vision has are at least a
    /// third of the line's height wide. A few letters over a long stretch are noise: detection does
    /// see kana in a crop of plain English now and then, and this is what stops it (600 pictures).
    static func fits(_ word: String, _ box: CGRect, in image: CGImage) -> Bool {
        let width = box.width * CGFloat(image.width), height = box.height * CGFloat(image.height)
        return CGFloat(word.filter { !$0.isWhitespace }.count) * height * 1.5 >= width
    }

    static func crop(_ image: CGImage, _ box: CGRect) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        // Room above and below for detection; little sideways, or neighbours' letters get in.
        let padY = box.height * h * 0.35, padX = box.height * h * 0.12
        let r = CGRect(x: box.minX * w - padX, y: (1 - box.maxY) * h - padY, width: box.width * w + padX * 2, height: box.height * h + padY * 2)
        guard let piece = image.cropping(to: r.integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))) else { return nil }
        // Two small characters alone are too few pixels for detection to be sure of the script.
        return piece.height < 120 ? upscaled(piece, 120 / CGFloat(piece.height)) : piece
    }

    /// Puts words of another script back into lines Vision read as Latin or Cyrillic throughout.
    /// The other models see such words in a Latin line, and every model reads Latin, so two independent
    /// reads must agree: the model's and detection's on the word alone. No model but the main one reads
    /// Cyrillic, so in a Cyrillic line the suspects are its words without Cyrillic letters, and
    /// detection on the word alone decides by itself.
    static func restoreForeign(_ lines: [Line], in image: CGImage) async throws -> [String] {
        // All at once for speed, then in Vision's order so the same picture always gives the same text.
        // A model that fails here costs only its own second look; the capture stands.
        let reads = await withTaskGroup(of: (Int, [Line]).self) { group in
            for (i, model) in otherModels.enumerated() { group.addTask { (i, (try? await read(image, language: model)) ?? []) } }
            return await group.reduce(into: [(Int, [Line])]()) { $0.append($1) }.sorted { $0.0 < $1.0 }.map(\.1)
        }
        var fixes: [Int: [Fix]] = [:]
        for found in reads.flatMap({ $0 }) {
            for run in foreignRuns(found.text) {
                guard let box = found.boxOf(run), box.width > 0, box.height > 0,
                      let n = lines.indices.first(where: {
                          !lines[$0].text.contains(where: isForeign)
                              && lines[$0].box.intersection(box).height > box.height / 2 }),
                      // A model that doesn't know the script sees pieces of the word: the widest reading stays.
                      fixes[n, default: []].allSatisfy({ !$0.box.intersects(box) || $0.box.width < box.width }) else { continue }
                let word = String(found.text[run]).replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
                guard fits(word, box, in: image), let piece = crop(image, box), let alone = try? await read(piece).first?.text,
                      word.filter({ $0.isLetter && alone.contains($0) }).count * 2 >= word.filter(\.isLetter).count else { continue }
                fixes[n, default: []].removeAll { $0.box.intersects(box) }
                fixes[n, default: []].append(Fix(box: box, word: word, seen: Set(found.text.split(separator: " ").map(String.init))))
            }
        }
        let alones = await withTaskGroup(of: (Int, CGRect, String?).self) { group in
            for (n, line) in lines.enumerated() where line.text.contains(where: isCyr) && !line.text.contains(where: isForeign) {
                for box in suspects(line) where fixes[n, default: []].allSatisfy({ !$0.box.intersects(box) }) {
                    group.addTask { (n, box, (try? await crop(image, box).asyncMap { try await read($0).first?.text }) ?? nil) }
                }
            }
            return await group.reduce(into: [(Int, CGRect, String?)]()) { $0.append($1) }.sorted { ($0.0, $0.1.minX) < ($1.0, $1.1.minX) }
        }
        for case let (n, box, alone?) in alones where alone.contains(where: isForeign) && !alone.contains(where: { $0.isLetter && !isForeign($0) }) && fits(alone, box, in: image) {
            // Alone it has no second model to agree with, so it must read the same at another size.
            guard let piece = crop(image, box), let again = try? await read(upscaled(piece, 1.5)).first?.text,
                  alone.filter({ $0.isLetter && again.contains($0) }).count * 2 >= alone.filter(\.isLetter).count else { continue }
            fixes[n, default: []].append(Fix(box: box, word: alone.trimmingCharacters(in: CharacterSet.letters.union(CharacterSet(charactersIn: "()[]{}«»")).inverted), seen: []))
        }
        var texts = lines.map(\.text)
        for (n, f) in fixes { texts[n] = withWords(f, in: lines[n], aspect: CGFloat(image.width) / CGFloat(image.height)) }
        return texts
    }

    /// Boxes of the stretches of a Cyrillic line whose words have no Cyrillic letters.
    static func suspects(_ line: Line) -> [CGRect] {
        var out: [CGRect] = []
        var open = false
        for w in words(of: line) {
            if w.text.contains(where: isCyr) { open = false; continue }
            guard let b = w.box else { continue }
            if open, let last = out.popLast() { out.append(last.union(b)) } else { out.append(b) }
            open = true
        }
        return out
    }

    static func words(of line: Line) -> [(text: String, box: CGRect?)] {
        var out: [(text: String, box: CGRect?)] = []
        var i = line.text.startIndex
        while i < line.text.endIndex {
            guard !line.text[i].isWhitespace else { i = line.text.index(after: i); continue }
            let from = i
            while i < line.text.endIndex, !line.text[i].isWhitespace { i = line.text.index(after: i) }
            out.append((String(line.text[from..<i]), line.boxOf(from..<i)))
        }
        return out
    }


    struct Fix { var box: CGRect; var word: String; var seen: Set<String> }

    /// A word under the box was a misreading of what the box holds and gives way, unless the other
    /// model read that same word too: then it is real and the box was only too wide. Punctuation
    /// after the misread word is real as well.
    static func withWords(_ fixes: [Fix], in line: Line, aspect: CGFloat) -> String {
        let all = words(of: line)
        var list = all.map { (text: $0.text, midX: $0.box?.midX ?? -1) }
        for f in fixes.sorted(by: { $0.box.minX > $1.box.minX }) {
            let under = list.indices.filter { f.box.minX...f.box.maxX ~= list[$0].midX && !f.seen.contains(list[$0].text) }
            // With nothing under it, a word Vision dropped needs a gap of at least a character's width between
            // two words: the other models also see things in plain spaces and past line ends (Thai in Russian).
            if under.isEmpty {
                guard let left = all.compactMap(\.box).filter({ $0.midX < f.box.midX }).map(\.maxX).max(),
                      let right = all.compactMap(\.box).filter({ $0.midX > f.box.midX }).map(\.minX).min(),
                      (right - left) * aspect > line.box.height * 1.3 else { continue }
            }
            let at = under.first ?? list.firstIndex { $0.midX > f.box.midX } ?? list.count
            var word = f.word
            if let last = under.last, let c = list[last].text.last, ",.:;!?".contains(c), word.last != c { word.append(c) }
            for u in under.reversed() { list.remove(at: u) }
            list.insert((word, f.box.midX), at: at)
        }
        return list.map(\.text).joined(separator: " ")
    }

    // MARK: big pictures

    /// Vision shrinks a big picture before it looks: small text on a full screen loses lines and first
    /// letters ("щё вчера", measured). Tiles are read at full size; a tile's line that the whole
    /// picture missed is added, one it cut short loses to the longer reading. Vision's order stays.
    static func withTiles(_ lines: [Line], of image: CGImage) async throws -> [Line] {
        let w = image.width, h = image.height, tileW = 2000, tileH = 1300
        guard w > tileW || h > tileH else { return lines }
        var tiles: [CGRect] = []
        for y in stride(from: 0, to: max(h - tileH / 4, 1), by: tileH * 3 / 4) {
            for x in stride(from: 0, to: max(w - tileW / 4, 1), by: tileW * 3 / 4) {
                tiles.append(CGRect(x: x, y: y, width: min(tileW, w - x), height: min(tileH, h - y)))
            }
        }
        // Two tiles at a time, as many as the gate lets Vision read: each tile's upscaled copy (3000 x 1950 px, 23 MB)
        // is made when its turn comes. All at once, a picture at maxPixels (30 tiles) held ~700 MB of copies waiting
        // at the gate (F2). The result is the same: the tiles are put back in order.
        let found = try await withThrowingTaskGroup(of: (Int, [Line]).self) { group in
            var next = tiles.enumerated().makeIterator()
            func add() {
                guard let (i, t) = next.next() else { return }
                group.addTask {
                    guard let c = image.cropping(to: t) else { return (i, []) }
                    let map = { (b: CGRect) in CGRect(x: (t.minX + b.minX * t.width) / CGFloat(w), y: 1 - (t.minY + (1 - b.minY) * t.height) / CGFloat(h),
                                                      width: b.width * t.width / CGFloat(w), height: b.height * t.height / CGFloat(h)) }
                    let inTile = (try? await read(upscaled(c, 1.5))) ?? []
                    return (i, inTile.map { l in Line(text: l.text, box: map(l.box), boxOf: { l.boxOf($0).map(map) }) })
                }
            }
            add(); add()
            var done: [(Int, [Line])] = []
            while let r = try await group.next() { done.append(r); add() }
            return done.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
        func same(_ a: CGRect, _ b: CGRect) -> Bool {
            let i = a.intersection(b)
            return !i.isNull && i.width * i.height > 0.5 * min(a.width * a.height, b.width * b.height)
        }
        var out = lines
        for l in found.sorted(by: { $0.text.count > $1.text.count }) {
            if let n = out.firstIndex(where: { same($0.box, l.box) }) {
                if l.text.count > out[n].text.count { out[n] = l }
            } else {
                // A new line goes under the nearest line above it in its column.
                let above = out.lastIndex { $0.box.midY > l.box.midY && $0.box.minX < l.box.maxX && l.box.minX < $0.box.maxX }
                let at = above.map { $0 + 1 } ?? out.firstIndex { $0.box.midY < l.box.midY } ?? out.count
                out.insert(l, at: at)
            }
        }
        return out
    }

    /// Vision can fail once while it compiles a model ("Unable to compile network", macOS 15); once more is enough.
    static func readRetrying(_ image: CGImage) async throws -> [Line] {
        do { return try await read(image) } catch { return try await read(image) }
    }

    static func recognizeBest(_ image: CGImage) async throws -> [String] {
        let big = upscaled(image, 1.5)
        async let bigLines = readRetrying(big)
        async let plainLines = readRetrying(image)
        let (a, b) = try await (bigLines, plainLines)
        if b.count > a.count && Double(alnum(b)) > Double(alnum(a)) * 1.15 { return b.map(\.text) }
        return try await restoreForeign(try await withTiles(a, of: image), in: big)
    }

    static func barcodes(_ image: CGImage) async -> [String] {
        var payloads: [String] = []
        if #available(macOS 15, iOS 18, *) {
            await gate.enter()
            defer { Task { await gate.leave() } }
            let r = DetectBarcodesRequest()
            payloads = ((try? await r.perform(on: image)) ?? []).compactMap { $0.payloadString }
        } else {
            payloads = (try? await onVisionQueue {
                let r = VNDetectBarcodesRequest()
                try VNImageRequestHandler(cgImage: image).perform([r])
                return (r.results ?? []).compactMap { $0.payloadStringValue }
            }) ?? []
        }
        var seen = Set<String>()
        return payloads.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: cleanup of Vision's typical slips

    static let latinToCyr: [Character: Character] = ["a": "а", "e": "е", "o": "о", "p": "р", "c": "с", "y": "у", "x": "х", "i": "і",
        "A": "А", "B": "В", "E": "Е", "K": "К", "M": "М", "H": "Н", "O": "О", "P": "Р", "C": "С", "T": "Т", "X": "Х", "I": "І"]
    static let cyrToLatin: [Character: Character] = Dictionary(latinToCyr.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })

    static func isCyr(_ c: Character) -> Bool { c.unicodeScalars.allSatisfy { (0x400...0x4FF).contains($0.value) } }
    static func isLat(_ c: Character) -> Bool { c.isLetter && c.unicodeScalars.allSatisfy { $0.value < 0x250 } }

    // A word mixing Latin and Cyrillic letters is an OCR slip: bring lookalikes to the word's main script.
    static func fixWord(_ w: Substring) -> String {
        let cyr = w.filter(isCyr).count, lat = w.filter(isLat).count
        guard cyr > 0, lat > 0 else { return String(w) }
        let map = cyr >= lat ? latinToCyr : cyrToLatin
        let fixed = String(w.map { map[$0] ?? $0 })
        return (fixed.filter(isCyr).count == 0 || fixed.filter(isLat).count == 0) ? fixed : String(w)
    }

    // A one-letter Latin word before a Cyrillic one is a Cyrillic preposition ("request y гілці"). Lowercase
    // only: "Vitamin C для" keeps its Latin C.
    static func fixLoneLetters(_ line: String) -> String {
        var words = line.components(separatedBy: " ")
        for i in words.indices.dropLast() where words[i].count == 1 && words[i + 1].first.map(isCyr) == true {
            if let c = words[i].first, c.isLowercase, let cyr = latinToCyr[c] { words[i] = String(cyr) }
        }
        return words.joined(separator: " ")
    }

    static func clean(_ line: String) -> String {
        var out = ""
        var start = line.startIndex
        for i in line.indices where !line[i].isLetter {
            out += fixWord(line[start..<i]); out.append(line[i]); start = line.index(after: i)
        }
        out += fixWord(line[start...])
        out = fixLoneLetters(out)
        if out.contains(where: isCyr) { out = out.replacingOccurrences(of: "Nº", with: "№").replacingOccurrences(of: "N°", with: "№") }
        return out.trimmingCharacters(in: .whitespaces)
    }

    // Text the person can see wins: a barcode's payload is copied only when the area holds no text, so a faint QR code
    // inside a selected passage can't swap what they meant to copy (Pixlift's security pass 2026-11-14: a QR at 2 %
    // contrast decodes, and its payload used to replace the text).
    static func textFor(_ image: CGImage) async throws -> String {
        async let codes = barcodes(image)
        let text = try await recognizeBest(image).map(clean).joined(separator: "\n")
        let qr = await codes
        if qr.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return qr.joined(separator: "\n")
    }

    /// The text of a picture: lines in Vision's order, cleaned of its typical Latin/Cyrillic slips; a barcode's
    /// payload when there is no text; "" when there is neither. Tried twice (Vision can fail once while it compiles
    /// its model).
    static func text(of image: CGImage) async -> String {
        if let t = try? await textFor(image) { return t }
        return (try? await textFor(image)) ?? ""
    }
}

fileprivate extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        if let v = self { return try await f(v) }
        return nil
    }
}
