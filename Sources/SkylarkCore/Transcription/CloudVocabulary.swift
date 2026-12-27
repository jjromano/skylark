import Foundation

/// The dictionary terms a cloud speech request may carry as recognition hints
/// (OpenRouter's `keyterms`).
///
/// Unlike cloud cleanup (`DictionaryRelevance`), nothing has been transcribed
/// yet when this request goes out, so the terms cannot be narrowed to the ones
/// that were spoken. That is why sending them is its own setting. Only the
/// correct spellings travel, never the listed misspellings.
public enum CloudVocabulary {
    /// OpenRouter accepts 1,000, but Microsoft documents 200 keywords for
    /// MAI-Transcribe 2, and a longer list biases recognition towards words
    /// that were not said.
    public static let maxTerms = 200
    /// OpenRouter's limit per term; one longer term would fail the request.
    public static let maxTermLength = 100

    /// Models whose OpenRouter listing accepts `keyterms` (`GET
    /// /api/v1/audio/transcriptions/models`, checked 2026-12-27). Any other
    /// model rejects the whole request, so terms are sent only to these.
    static let supportedModels: Set<String> = [
        "microsoft/mai-transcribe-2.5",
        "microsoft/mai-transcribe-2",
        "openai/gpt-transcribe",
        "openai/gpt-4o-mini-transcribe",
        "deepgram/nova-3",
        "mistralai/voxtral-mini-transcribe-3-1",
        "mistralai/voxtral-mini-transcribe",
        "elevenlabs/scribe-v3",
    ]

    public static func isSupported(by slug: String) -> Bool { supportedModels.contains(slug) }

    /// Words the user typed in come before learned ones, so the cap drops the
    /// least deliberate entries first.
    public static func terms(from entries: [DictionaryEntry]) -> [String] {
        let ordered = entries.filter { $0.source == .manual } + entries.filter { $0.source != .manual }
        var seen = Set<String>()
        var result: [String] = []
        for entry in ordered {
            let term = entry.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= maxTermLength,
                  seen.insert(term.lowercased()).inserted else { continue }
            result.append(term)
            if result.count == maxTerms { break }
        }
        return result
    }
}
