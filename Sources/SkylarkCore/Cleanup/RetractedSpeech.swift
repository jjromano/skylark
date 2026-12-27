import Foundation

/// What a transcript still says once the speaker's stutters and explicit
/// corrections are removed. `CleanupHygiene` rejects a cleanup that lost a
/// negation, an amount, or a clause; these readings excuse the loss only when
/// the speaker visibly took those words back.
///
/// Deliberately narrow, because a wrong excuse can invert a meaning:
///   - only explicit retraction cues count ("scratch that", "I mean"), never
///     "actually" or "sorry", which are usually ordinary words;
///   - removed words must sit immediately before the cue;
///   - when they carry a negation or a number, they must be a whole restarted
///     clause ("we should not, I mean we should ship"), not a phrase inside one;
///   - nothing the cleanup kept may come from the removed words.
enum RetractedSpeech {
    private struct Token: Equatable {
        let text: String
        let startsClause: Bool
        static func == (a: Token, b: Token) -> Bool { a.text == b.text }
    }

    private static let cues: [[String]] = [
        ["scratch", "that"], ["i", "mean"], ["i", "meant"], ["no", "wait"], ["wait", "no"],
        ["never", "mind"], ["make", "that"],
    ]
    private static let longestRetraction = 24
    private static let longestStutter = 6

    /// Alternative raw texts to judge `cleaned` against. Empty for the common
    /// transcript with neither a stutter nor a cue.
    static func readings(of raw: String, cleaned: String) -> [String] {
        let original = tokenize(raw)
        let steady = collapsingStutters(original)
        var out: [[Token]] = steady.count < original.count ? [steady] : []
        let kept = counts(tokenize(cleaned))
        let spoken = counts(steady)
        var frontier = [steady]
        for _ in 0 ..< 2 { // two corrections in one utterance is plenty
            frontier = frontier.flatMap { withoutRetraction($0) }
                .filter { fits(kept, spoken: spoken, reading: counts($0)) }
            out += frontier
            if frontier.count > 64 { break }
        }
        return out.map { $0.map(\.text).joined(separator: " ") }
    }

    /// Every way to delete one retracted span plus its cue.
    private static func withoutRetraction(_ tokens: [Token]) -> [[Token]] {
        var out: [[Token]] = []
        for i in tokens.indices {
            for cue in cues where i > 0 && i + cue.count < tokens.count {
                guard zip(tokens[i...], cue).allSatisfy({ $0.text == $1 }) else { continue }
                let resume = i + cue.count
                for start in max(0, i - longestRetraction) ..< i {
                    let isClause = tokens[start].startsClause || tokens[start] == tokens[resume]
                    guard isClause || !tokens[start ..< i].contains(where: { isLoadBearing($0.text) }) else { continue }
                    out.append(Array(tokens[..<start] + tokens[resume...]))
                }
            }
        }
        return out
    }

    /// The cleanup may not keep a word the reading says was taken back. Words
    /// the model introduced itself are the other guards' business.
    private static func fits(_ kept: [String: Int], spoken: [String: Int], reading: [String: Int]) -> Bool {
        kept.allSatisfy { word, count in min(count, spoken[word] ?? 0) <= reading[word] ?? 0 }
    }

    private static func isLoadBearing(_ word: String) -> Bool {
        ["not", "never", "cannot"].contains(word) || word.hasSuffix("n't")
            || word.contains(where: \.isNumber)
            || !SpokenNumbers.licensedNumberStrings(in: word).isEmpty
    }

    /// Drop the first copy of any immediately repeated phrase of up to six words.
    private static func collapsingStutters(_ tokens: [Token]) -> [Token] {
        var out: [Token] = []
        for token in tokens {
            out.append(token)
            for n in stride(from: min(longestStutter, out.count / 2), through: 1, by: -1)
            where out.suffix(n).elementsEqual(out.dropLast(n).suffix(n)) {
                out.removeLast(n)
                break
            }
        }
        return out
    }

    private static func counts(_ tokens: [Token]) -> [String: Int] {
        tokens.reduce(into: [:]) { $0[$1.text, default: 0] += 1 }
    }

    /// Lowercased words, keeping apostrophes and figures whole ("don't", "3.1").
    private static func tokenize(_ text: String) -> [Token] {
        let normalized = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        var out: [Token] = []
        var startsClause = true
        for piece in normalized.split(whereSeparator: \.isWhitespace) {
            let word = piece.trimmingCharacters(in: .punctuationCharacters)
            if !word.isEmpty {
                out.append(Token(text: word, startsClause: startsClause))
                startsClause = false
            }
            if let last = piece.last, ",.;:?!".contains(last) { startsClause = true }
        }
        return out
    }
}
