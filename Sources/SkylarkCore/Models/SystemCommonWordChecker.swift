import Foundation

/// "Is this a common English word?" test for the correction auto-learner.
/// Backed by the system word list at `/usr/share/dict/words` (present on macOS),
/// loaded once, lazily, off the hot path and cached. Case-insensitive; a
/// multi-word phrase counts as common only when *every* whitespace-separated
/// token is common (so "real time" is common, but "Skylark" — a bird, and also
/// in the list — is judged by the caller's proper-noun path).
///
/// Chosen over `NSSpellChecker` deliberately: the checker is invoked from the
/// `CorrectionWatcher` actor (off the main thread), and `NSSpellChecker` is
/// AppKit/main-actor state; the word list keeps the check Sendable, deterministic
/// and testable with no main-actor entanglement. If the list is somehow absent
/// the checker reports "not common", leaning on the filter's other gates
/// (proper-noun respelling, already-known, per-utterance cap) to stay safe.
public final class SystemCommonWordChecker: @unchecked Sendable {
    private let path: String
    private let lock = NSLock()
    private var loaded = false
    /// Lowercased entry → whether the list itself writes it in lowercase, i.e.
    /// it is a word rather than a name ("Jon").
    private var words: [String: Bool] = [:]

    public init(path: String = "/usr/share/dict/words") {
        self.path = path
    }

    public func isCommonWord(_ word: String) -> Bool {
        let tokens = word.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased() }
        guard !tokens.isEmpty else { return false }
        let set = wordSet()
        guard !set.isEmpty else { return false }
        return tokens.allSatisfy { set[$0] != nil }
    }

    /// Whether `word` is an everyday English word rather than a name. Unlike
    /// `isCommonWord` this skips entries the list capitalises and accepts
    /// regular inflections, which the list mostly leaves out ("clouds").
    public func isOrdinaryWord(_ word: String) -> Bool {
        let word = word.lowercased()
        loadIfNeeded()
        // Immutable once loaded.
        if words[word] == true { return true }
        for (ending, stems) in [("ies", ["y"]), ("es", ["", "e"]), ("s", [""]), ("ed", ["", "e"]), ("ing", ["", "e"])]
        where word.hasSuffix(ending) && word.count >= ending.count + 3 {
            let base = word.dropLast(ending.count)
            if stems.contains(where: { words[base + $0] == true }) { return true }
        }
        return false
    }

    private func wordSet() -> [String: Bool] {
        loadIfNeeded()
        return words
    }

    private func loadIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard !loaded else { return }
        loaded = true
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        for line in content.split(whereSeparator: \.isNewline) {
            let lowered = line.lowercased()
            if lowered == line { words[lowered] = true } else if words[lowered] == nil { words[lowered] = false }
        }
    }
}
