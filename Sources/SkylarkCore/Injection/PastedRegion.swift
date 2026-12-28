import ApplicationServices
import Foundation

/// Where a pasted dictation sits in a web or Electron field.
///
/// Those editors report caret offsets that disagree with their own text
/// (paragraph breaks are in the value but not in the offsets), so the region is
/// found by its words, not by position: remember what surrounds it, and later
/// take whatever now sits in between. All text here is whitespace-normalized and
/// lives only in memory for the length of the watch.
public struct PastedRegion: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    let surroundings: Surroundings

    struct Surroundings: Equatable, Sendable {
        let before: String
        let after: String

        /// Locates `text` in `value`. When it occurs more than once, the
        /// occurrence ending nearest `caret` wins. Nil when it isn't there.
        init?(of text: String, in value: String, caret: Int?) {
            let needle = Self.normalized(text)
            let haystack = Self.normalized(value)
            guard !needle.isEmpty else { return nil }
            var matches: [Range<String.Index>] = []
            var from = haystack.startIndex
            while let match = haystack.range(of: needle, range: from..<haystack.endIndex) {
                matches.append(match)
                from = match.upperBound
            }
            let target = caret ?? haystack.utf16.count
            guard let best = matches.min(by: { a, b in
                abs(a.upperBound.utf16Offset(in: haystack) - target) < abs(b.upperBound.utf16Offset(in: haystack) - target)
            }) else { return nil }
            before = String(haystack[..<best.lowerBound])
            after = String(haystack[best.upperBound...])
        }

        /// What now sits between the remembered surroundings, or nil when either
        /// side changed and the region can't be told apart from other text.
        func region(in value: String) -> String? {
            let current = Self.normalized(value)
            guard current.hasPrefix(before), current.hasSuffix(after),
                  current.count >= before.count + after.count
            else { return nil }
            return String(current.dropFirst(before.count).dropLast(after.count))
        }

        /// Whitespace runs become one space; invisible characters web editors
        /// insert are dropped.
        static func normalized(_ s: String) -> String {
            s.filter { !$0.unicodeScalars.allSatisfy { invisible.contains($0) } }
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
        }

        private static let invisible: Set<Unicode.Scalar> = ["\u{200B}", "\u{2060}", "\u{FEFF}"]
    }
}
