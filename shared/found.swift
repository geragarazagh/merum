// What a search shows of a note it found: where the text first stands in it, and a row's worth of the text around that
// place. One copy for both apps; nothing here measures a whole line, so a note of ten million characters in one line
// costs no more than a short one.
import Foundation

enum Found {
    /// The first place that holds the text, by the search's one rule: any case, any accents.
    static func first(_ query: String, in text: NSString) -> NSRange? {
        let r = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
        return r.location == NSNotFound ? nil : r
    }

    /// At most so many characters stand before the found text: a row is narrow, and it is the match that must show.
    static let lead = 14
    /// So many are read from the match on: more than the widest row draws.
    static let tail = 200

    /// A row's text for a found place: its line from the start when the match stands near it, else «…» and the word or
    /// two before the match; then the text goes on, line breaks and runs of spaces as one, as the row's usual beginning.
    static func line(at found: NSRange, in text: NSString) -> String {
        let from = max(0, found.location - lead)
        var start = from, cut = from > 0
        let before = NSRange(location: from, length: found.location - from)
        let lineBreak = text.rangeOfCharacter(from: .newlines, options: .backwards, range: before)
        if lineBreak.location != NSNotFound {
            start = NSMaxRange(lineBreak); cut = false
        } else if from > 0 {
            if let u = Unicode.Scalar(text.character(at: from - 1)), CharacterSet.newlines.contains(u) {
                cut = false   // the line begins just here
            } else {
                // Whole words only; inside one long word (a link) the characters before the match, never half of one.
                let space = text.rangeOfCharacter(from: .whitespaces, options: [], range: before)
                start = space.location != NSNotFound ? NSMaxRange(space)
                    : text.rangeOfComposedCharacterSequence(at: from).location
            }
        }
        let end = min(text.length, NSMaxRange(found) + tail)
        let piece = text.substring(with: text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start)))
        return (cut ? "…" : "") + piece.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
