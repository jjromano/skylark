import Foundation

/// Compact notation for figures already written in digits: "version 3.1" →
/// "v3.1", "100 milliliters" → "100ml", "3 dollars and 56 cents" → "$3.56",
/// "40 percent" → "40%". Runs after `SpokenNumbers` has turned number words into
/// digits, so it also covers recognizers that emit the digits themselves.
///
/// Pure, idempotent, and never changes a digit (cents are zero-padded).
enum FigureNotation {
    /// Spoken unit → abbreviation. Only units whose abbreviation can't be read
    /// as something else; "meters", "liters", and "seconds" stay words.
    static let units: [String: String] = {
        let stems: [(String, String)] = [
            ("milliliter", "ml"), ("millilitre", "ml"), ("milligram", "mg"), ("microgram", "mcg"),
            ("kilogram", "kg"), ("gram", "g"), ("millimeter", "mm"), ("millimetre", "mm"),
            ("centimeter", "cm"), ("centimetre", "cm"), ("kilometer", "km"), ("kilometre", "km"),
            ("millisecond", "ms"), ("kilobyte", "KB"), ("megabyte", "MB"), ("gigabyte", "GB"),
            ("terabyte", "TB"),
        ]
        var map = ["kilohertz": "kHz", "megahertz": "MHz", "gigahertz": "GHz"]
        for (stem, short) in stems {
            map[stem] = short
            map[stem + "s"] = short
        }
        return map
    }()

    static func apply(_ text: String) -> String {
        var s = text
        // "a hundred milliliters" has no digits yet.
        s = replace(hundredUnit, in: s) { g in units[g[2].lowercased()].map { "100" + $0 } }
        guard s.contains(where: { $0.isASCII && $0.isNumber }) else { return s }
        s = replace(version, in: s) { "v" + $0[1] }
        s = replace(unit, in: s) { g in units[g[2].lowercased()].map { g[1] + $0 } }
        s = replace(spacedAbbreviation, in: s) { $0[1] + ($0[2] == "mL" ? "ml" : $0[2]) }
        s = replace(dollarsAndCents, in: s) { g in
            "$" + g[1] + "." + (g[2].count == 1 ? "0" : "") + g[2]
        }
        s = replace(dollars, in: s) { "$" + $0[1] + $0[2] }
        s = replace(percent, in: s) { $0[1] + "%" }
        return s
    }

    /// A figure not glued to a word, a decimal, or a currency sign before it.
    private static let figure = #"(?<![\w.,$€£])(\d[\d,]*(?:\.\d+)?)"#

    private static let unitNames = units.keys.sorted { $0.count > $1.count }.joined(separator: "|")
    private static let hundredUnit = regex(#"(?i)\b(an?) hundred[ -](\#(unitNames))\b"#)
    private static let version = regex(#"(?<![\w-])(?:[Vv]ersion|[Vv]\.?) (\d+(?:\.\d+)+)(?!\w)"#)
    private static let unit = regex(figure + #"(?i:[ -]+(\#(unitNames)))\b"#)
    private static let spacedAbbreviation = regex(figure + #" (m[lL]|mg|mcg|kg|mm|cm|km|ms|[KMGT]B|[kMG]Hz)\b"#)
    private static let dollarsAndCents = regex(
        #"(?i)(?<![\w.,$€£])(?=\$|\d[\d,]* dollar)\$?(\d[\d,]*)(?: dollars?)? and (\d{1,2}) cents?\b"#)
    private static let dollars = regex(figure + #"( (?:thousand|million|billion|trillion))? (?i:dollars?)\b"#)
    private static let percent = regex(figure + #" (?i:percent|per cent)\b"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // Fixed patterns, covered by tests; a typo must fail loudly there.
        try! NSRegularExpression(pattern: pattern)
    }

    /// Replace each match with `make(groups)`; nil leaves that match alone.
    private static func replace(
        _ regex: NSRegularExpression, in text: String, with make: ([String]) -> String?
    ) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for match in matches {
            let groups = (0 ..< match.numberOfRanges).map { i -> String in
                let r = match.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            guard let replacement = make(groups) else { continue }
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            out += replacement
            cursor = match.range.location + match.range.length
        }
        return out + ns.substring(from: cursor)
    }
}
