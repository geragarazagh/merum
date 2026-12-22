// The search over all notes, one rule for the Mac's list, the iPhone's and iPad's, and merum-cli: a note is found when its
// name and text together hold every word typed, in any order, any case and accents. When no note does, the same keys are
// read as the other keyboard would have typed them («ghbdtn» finds «привет», «ьукгь» finds «merum»).
import Foundation

struct Search: Sendable {
    /// One reading of what was typed: its words, the longest first (the rarest as a rule, so a note without it is done
    /// with after one pass over its text), and the words as they stood, for a text that holds them just so.
    struct Reading: Sendable, Equatable {
        let words: [String]
        let phrase: String
    }
    /// As typed, then as another keyboard would have typed it. Empty: nothing was typed.
    let readings: [Reading]

    init(_ query: String) {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let asTyped = words.joined(separator: " ")
        guard !words.isEmpty else { readings = []; return }
        readings = ([asTyped] + Search.otherKeyboard(asTyped)).map { p in
            var seen = Set<String>()
            let w = p.split(separator: " ").map(String.init).filter { seen.insert($0).inserted }
            return Reading(words: w.sorted { $0.count > $1.count }, phrase: p)
        }
    }
    var isEmpty: Bool { readings.isEmpty }

    private static let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// The notes found, by id. Each reading is tried on all of them before the next one, so another keyboard's words never
    /// stand among what was found as typed. `cancelled` is asked before every note.
    func find<ID: Hashable>(in notes: [(ID, String, NSString)], cancelled: () -> Bool = { false }) -> Set<ID> {
        for r in readings {
            var found = Set<ID>()
            for (id, title, text) in notes {
                if cancelled() { return found }
                if Search.holds(r, title as NSString, text) { found.insert(id) }
            }
            if !found.isEmpty { return found }
        }
        return []
    }

    private static func holds(_ r: Reading, _ title: NSString, _ text: NSString) -> Bool {
        r.words.allSatisfy { title.range(of: $0, options: options).location != NSNotFound
            || text.range(of: $0, options: options).location != NSNotFound }
    }

    /// The reading a found note was found by.
    private func reading(_ title: String, _ text: NSString) -> Reading? {
        readings.first { Search.holds($0, title as NSString, text) }
    }

    /// Where a found note opens: the words just as typed if they stand so, else the first place of the longest word the text
    /// holds; nil when only the name holds them.
    func place(title: String, text: NSString) -> NSRange? {
        guard let r = reading(title, text) else { return nil }
        for s in [r.phrase] + r.words {
            let at = text.range(of: s, options: Search.options)
            if at.location != NSNotFound { return at }
        }
        return nil
    }

    /// Every place in a found note's text, in order: of the words just as typed if they stand so anywhere, else of any of
    /// the words. Each word's next place is looked up once, so a word the text lacks costs one pass, not one per place.
    func places(title: String, text: NSString) -> Places {
        guard let r = reading(title, text) else { return Places(text: text, words: []) }
        let exact = text.range(of: r.phrase, options: Search.options).location != NSNotFound
        return Places(text: text, words: exact ? [r.phrase] : r.words)
    }

    struct Places: Sequence, IteratorProtocol {
        private let text: NSString
        private var coming: [(word: String, at: NSRange)]
        fileprivate init(text: NSString, words: [String]) {
            self.text = text
            coming = words.map { ($0, text.range(of: $0, options: Search.options)) }
            coming.removeAll { $0.at.location == NSNotFound }
        }
        mutating func next() -> NSRange? {
            guard let r = coming.map(\.at).min(by: { ($0.location, -$0.length) < ($1.location, -$1.length) }) else { return nil }
            let from = NSMaxRange(r)
            for i in coming.indices where coming[i].at.location < from {
                coming[i].at = text.range(of: coming[i].word, options: Search.options,
                                        range: NSRange(location: from, length: text.length - from))
            }
            coming.removeAll { $0.at.location == NSNotFound }
            return r
        }
    }

    // MARK: the other keyboard

    private static let latin = Array("qwertyuiop[]asdfghjkl;'zxcvbnm,.")
    /// The same keys in Russian and in Ukrainian, which differ in three letters.
    private static let cyrillic = [Array("йцукенгшщзхъфывапролджэячсмитьбю"), Array("йцукенгшщзхїфівапролджєячсмитьбю")]

    /// What the same keys type on the other keyboard: Latin letters in Russian and Ukrainian, Cyrillic ones in English.
    /// Nothing for a text with letters of both, or of neither.
    static func otherKeyboard(_ s: String) -> [String] {
        let s = s.lowercased()
        let letters = s.filter(\.isLetter)
        guard !letters.isEmpty else { return [] }
        var out: [String] = []
        func add(_ from: [Character], _ to: [Character]) {
            guard letters.allSatisfy(from.contains) else { return }
            let t = String(s.map { c in from.firstIndex(of: c).map { to[$0] } ?? c })
            if t != s, !out.contains(t) { out.append(t) }
        }
        for c in cyrillic { add(latin, c) }
        for c in cyrillic { add(c, latin) }
        return out
    }
}
