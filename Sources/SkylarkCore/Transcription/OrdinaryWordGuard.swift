import Foundation

/// One replacement the acoustic rescorer wants to make. `wordRange` indexes the
/// whitespace-separated words of the un-rescored transcript.
public struct VocabularyReplacement: Sendable, Equatable {
    public let original: String
    public let replacement: String
    public let wordRange: Range<Int>?

    public init(original: String, replacement: String, wordRange: Range<Int>?) {
        self.original = original
        self.replacement = replacement
        self.wordRange = wordRange
    }
}

/// Stops the acoustic rescorer from overwriting an ordinary English word with a
/// dictionary term that merely sounds like it: with "Claude" in the dictionary,
/// "the cloud backup" became "the Claude backup".
///
/// A recognizer that heard a rare term wrong usually writes a non-word or a
/// split phrase ("claw.md", "cooper netties"), so those still go through. A
/// single real word is left alone unless the user listed it as a misspelling of
/// the term, or the term only changes its capitals.
public enum OrdinaryWordGuard {

    public static func allows(
        _ replacement: VocabularyReplacement, terms: [VocabularyTerm], isOrdinary: (String) -> Bool
    ) -> Bool {
        let original = core(of: replacement.original)
        guard !original.contains(where: \.isWhitespace) else { return true }
        let target = replacement.replacement.lowercased()
        if original == target { return true }
        let aliases = terms.first { $0.text.lowercased() == target }?.aliases ?? []
        if aliases.contains(where: { $0.lowercased() == original }) { return true }
        return !isOrdinary(original)
    }

    /// `rawText` with only the allowed replacements applied, or nil when none
    /// survive or the ranges don't line up with the text (keep the raw text).
    public static func apply(
        _ replacements: [VocabularyReplacement], to rawText: String,
        terms: [VocabularyTerm], isOrdinary: (String) -> Bool
    ) -> String? {
        let allowed = replacements.filter { allows($0, terms: terms, isOrdinary: isOrdinary) }
        guard !allowed.isEmpty else { return nil }

        var words = rawText.split(whereSeparator: \.isWhitespace).map(String.init)
        // Right to left, so earlier ranges stay valid as the word count changes.
        var upperLimit = words.count
        for item in allowed.sorted(by: { ($0.wordRange?.lowerBound ?? 0) > ($1.wordRange?.lowerBound ?? 0) }) {
            guard let range = item.wordRange, !range.isEmpty,
                  range.lowerBound >= 0, range.upperBound <= upperLimit,
                  core(of: words[range].joined(separator: " ")) == core(of: item.original)
            else { return nil }
            let leading = words[range.lowerBound].prefix { !$0.isLetter && !$0.isNumber }
            let trailing = String(words[range.upperBound - 1].reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
            let suffix = item.replacement.hasSuffix(trailing) ? "" : trailing
            words.replaceSubrange(range, with: [leading + item.replacement + suffix])
            upperLimit = range.lowerBound
        }
        return words.joined(separator: " ")
    }

    /// Lowercased, without the punctuation around it.
    private static func core(of text: String) -> String {
        text.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}
