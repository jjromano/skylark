import Foundation

/// One selectable model (PRD §7). Persisted by `RegistryStore`; consumed by the
/// quick-switcher and the OpenRouter clients.
public struct ModelRegistryEntry: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case stt
        case cleanup
    }

    /// OpenRouter slug, e.g. "meta-llama/llama-3.1-8b-instruct".
    public let slug: String
    public let label: String
    /// Provider to pin via `provider.order` (soft pin, fallbacks allowed).
    public let providerPin: String?
    public let kind: Kind
    public let sort: Int

    public var id: String { slug }

    public init(slug: String, label: String, providerPin: String?, kind: Kind, sort: Int) {
        self.slug = slug
        self.label = label
        self.providerPin = providerPin
        self.kind = kind
        self.sort = sort
    }

    /// Seed registry (every slug verified live on OpenRouter 2026-12-27).
    /// Order = UI order.
    public static let seed: [ModelRegistryEntry] = [
        // Cleanup (Tier 2) — gpt-oss-20b is the default (best evaluated
        // quality-at-speed; Groq-pinned, endpoint confirmed live 2026-07-31).
        .init(slug: "openai/gpt-oss-20b", label: "GPT-OSS 20B (Groq)", providerPin: "groq", kind: .cleanup, sort: 0),
        // Retired from the seed (syncSeed removes them from installs; a saved
        // selection keeps working): llama-3.3-70b 2026-07-22, llama-3.1-8b
        // 2026-12-27. Groq stopped serving the 8B in August, leaving it slower
        // and weaker than gpt-oss-20b.
        .init(slug: "openai/gpt-oss-120b", label: "GPT-OSS 120B (Groq)", providerPin: "groq", kind: .cleanup, sort: 1),
        // Added 2026-12-27 as options, not yet compared with the two above
        // (Scripts/compare-cleanup.sh). Unpinned: several providers serve each.
        .init(slug: "openai/gpt-6-luna", label: "GPT-6 Luna", providerPin: nil, kind: .cleanup, sort: 2),
        .init(slug: "anthropic/claude-haiku-5.5", label: "Claude Haiku 5.5", providerPin: nil, kind: .cleanup, sort: 3),
        // Cloud STT. NOTE: `providerPin` is inert for every row here —
        // OpenRouter does NOT apply per-request routing controls (`order`,
        // `only`, `allow_fallbacks`, `sort`) on /api/v1/audio/transcriptions,
        // and the response does not say which provider served the request.
        //
        // whisper-large-v3-turbo in particular is no longer Groq-only: OpenRouter
        // load-balances it across Groq and DeepInfra by price, which are far
        // apart on speed. That is why cloud STT latency varies by seconds with no
        // relation to clip length, and why the old "Groq Fast Whisper" label was
        // a promise the transport cannot keep. Pinning a fast provider requires
        // calling that provider directly, not through OpenRouter.
        //
        // Corollary: a SINGLE-provider slug is the only way to get predictable
        // cloud latency here. Every row below except whisper-large-v3-turbo has
        // exactly one OpenRouter provider (verified 2026-12-27), so its speed is
        // whatever that provider does — no silent reroute mid-week.
        //
        // Order is best-for-dictation first: MAI-Transcribe 2.5 is Microsoft's
        // successor to 2 at the same $0.10/hr and also takes dictionary terms
        // (see `CloudVocabulary`). MAI 2 stays listed as the way back while 2.5
        // is new to us. Whisper turbo follows as the option people know by name.
        //
        // PRICE WATCH: Microsoft published $0.10/hr as an introductory rate
        // "through the end of the year" and has not said what it becomes in
        // January 2027. Re-check before then — if it rises far enough this row
        // should stop being the one a new user lands on first.
        .init(slug: "microsoft/mai-transcribe-2.5", label: "MAI Transcribe 2.5", providerPin: nil, kind: .stt, sort: 0),
        .init(slug: "microsoft/mai-transcribe-2", label: "MAI Transcribe 2", providerPin: nil, kind: .stt, sort: 1),
        .init(slug: "openai/whisper-large-v3-turbo", label: "Whisper large-v3-turbo", providerPin: nil, kind: .stt, sort: 2),
        // OpenAI's own current default (released 2026-07-28). It replaced
        // gpt-4o-transcribe, retired from the seed in 0.23.1 along with
        // mai-transcribe-1.5 (superseded by mai-transcribe-2). syncSeed removes
        // both rows from installs; both slugs stay live on OpenRouter, so a
        // saved selection keeps transcribing, it just no longer shows a checkmark.
        .init(slug: "openai/gpt-transcribe", label: "GPT Transcribe", providerPin: nil, kind: .stt, sort: 3),
        .init(slug: "cohere/transcribe-2", label: "Cohere Transcribe 2", providerPin: nil, kind: .stt, sort: 4),
        .init(slug: "deepgram/nova-3", label: "Deepgram Nova-3", providerPin: nil, kind: .stt, sort: 5),
        .init(slug: "mistralai/voxtral-mini-transcribe-3-1", label: "Voxtral Mini Transcribe 3.1", providerPin: nil, kind: .stt, sort: 6),
        .init(slug: "openai/gpt-4o-mini-transcribe", label: "GPT-4o Mini Transcribe", providerPin: nil, kind: .stt, sort: 7),
    ]

    /// Labels a seed slug shipped in a PAST seed, keyed by slug, other than its
    /// current `seed` label. Sourced from `git log -p` on this file.
    ///
    /// `RegistryStore.syncSeed()` uses this to adopt (mark `seeded`) a row that
    /// predates the `seeded` column (added later, `DEFAULT 0`): such a row is
    /// otherwise indistinguishable from a genuine user-created row and never
    /// gets refreshed, so a real install can be stuck showing "Groq Fast
    /// Whisper" for `openai/whisper-large-v3-turbo` forever even though 0.19.0
    /// renamed it (see the seed comment above — that slug is no longer
    /// Groq-only, so the old label promised speed the transport can't keep).
    public static let legacyLabels: [String: [String]] = [
        "openai/whisper-large-v3-turbo": ["Groq Fast Whisper"],
    ]
}
