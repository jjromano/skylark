import Foundation

/// Cloud STT via OpenRouter (ARCHITECTURE §2, §6). Encodes the clip to WAV,
/// base64s it through `OpenRouterClient.transcribe`. `warmUp()` is a no-op —
/// there's no local model residency to manage. Reuses
/// `FluidAudioParakeet.shouldSkip` for the same too-short/silent clip guard
/// every engine applies, so cloud STT never spends a network round-trip (or
/// money) on a clip local engines would've skipped.
public struct OpenRouterCloud: Transcriber {
    public let id: TranscriberID

    private let client: OpenRouterClient
    private let entry: ModelRegistryEntry
    private let language: String?
    private let vocabulary: @Sendable () async -> [String]
    /// Set once the provider has refused a request because of its terms, so
    /// later dictations don't pay for a doomed first attempt.
    private let termsRefused = LockedBox(false)

    /// - Parameter vocabulary: dictionary terms to bias recognition towards,
    ///   read per request so edits and the setting apply to the next dictation.
    public init(
        client: OpenRouterClient,
        entry: ModelRegistryEntry,
        language: String? = "en",
        vocabulary: @escaping @Sendable () async -> [String] = { [] }
    ) {
        self.vocabulary = vocabulary
        self.client = client
        self.entry = entry
        self.language = language
        self.id = .cloud(entry.slug)
    }

    public func warmUp() async throws {
        // No local model to load/keep resident.
    }

    public func prepareConnection() async { await client.preconnect() }

    public func transcribe(_ clip: AudioClip, hint: TranscriptionHint) async throws -> String {
        if FluidAudioParakeet.shouldSkip(clip) { return "" }

        let wav = WavEncoder.encode(samples: clip.samples, sampleRate: clip.sampleRate)
        let terms = CloudVocabulary.isSupported(by: entry.slug) && !termsRefused.value
            ? await vocabulary() : []
        do {
            return try await send(wav, hint: hint, keyterms: terms)
        } catch OpenRouterError.server(status: 400, _) where !terms.isEmpty {
            // The dictionary must never cost the user a dictation: retry
            // without it, and only blame the terms if that succeeds.
            let text = try await send(wav, hint: hint, keyterms: [])
            termsRefused.value = true
            return text
        }
    }

    private func send(_ wav: Data, hint: TranscriptionHint, keyterms: [String]) async throws -> String {
        let response = try await client.transcribe(
            audio: wav,
            format: "wav",
            model: entry.slug,
            language: hint.locale ?? language,
            keyterms: keyterms
        )
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
