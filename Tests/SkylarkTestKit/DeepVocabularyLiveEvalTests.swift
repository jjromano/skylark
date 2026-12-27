import Foundation
import Testing
import SkylarkCore

/// Live deep-vocabulary rescorer eval (P0-1 diagnosis). Drives the REAL
/// Parakeet TDT + CTC-110M models over a WAV on disk with the dictionary that
/// reproduced the corruption, and prints raw vs rescored text so the matcher's
/// behavior is observable outside the app. Debug builds also emit FluidAudio's
/// VocabularyRescorer candidate log.
///
/// Off by default (needs models on disk + a clip). Run with:
///   SKYLARK_LIVE_DEEPVOCAB_EVAL=1 SKYLARK_DEEPVOCAB_CLIP=/path/to/clip.wav \
///     make test TESTFLAGS='--filter liveDeepVocabRescore'
/// Several clips can be comma-separated. `SKYLARK_DEEPVOCAB_VARIANT=ultra` and
/// `SKYLARK_DEEPVOCAB_MODELS_DIR` choose the Parakeet weights.
@Suite("Deep-vocabulary live rescorer eval")
struct DeepVocabularyLiveEvalTests {

    private struct StubDictionary: DictionaryProviding {
        let stored: [DictionaryEntry]
        func entries() async throws -> [DictionaryEntry] { stored }
    }

    @Test("liveDeepVocabRescore: rescore the eval clip against the QA dictionary")
    func liveDeepVocabRescore() async throws {
        guard ProcessInfo.processInfo.environment["SKYLARK_LIVE_DEEPVOCAB_EVAL"] == "1" else {
            return
        }
        let environment = ProcessInfo.processInfo.environment
        let paths = (environment["SKYLARK_DEEPVOCAB_CLIP"] ?? "").split(separator: ",").map(String.init)
        guard !paths.isEmpty else {
            Issue.record("SKYLARK_DEEPVOCAB_CLIP is not set")
            return
        }
        let variant = ParakeetVariant(rawValue: environment["SKYLARK_DEEPVOCAB_VARIANT"] ?? "") ?? .v3
        let modelsDirectory = environment["SKYLARK_DEEPVOCAB_MODELS_DIR"].map { URL(fileURLWithPath: $0) }

        let engine = FluidAudioParakeet(modelsDirectory: modelsDirectory ?? ModelPaths.models, variant: variant)
        try await engine.warmUp()

        // The dictionary state from the live corruption repro (history row 1424).
        let dictionary = StubDictionary(stored: [
            DictionaryEntry(phrase: "CLAUDE.md", misspellings: ["CLOD.md", "Cloud.md"], source: .manual),
            DictionaryEntry(phrase: "Claude", misspellings: ["clod"], source: .manual),
        ])
        let rescorer = FluidAudioDeepVocabularyRescorer(dictionary: dictionary)

        for path in paths {
            guard let clip = WavDecoder.decode(url: URL(fileURLWithPath: path)) else {
                Issue.record("unreadable clip: \(path)")
                continue
            }
            let raw = try await engine.transcribe(clip, hint: .none)
            guard let timings = await engine.lastTokenTimings(), !raw.isEmpty else {
                Issue.record("no transcription/timings from Parakeet")
                continue
            }
            let rescored = await rescorer.rescore(rawText: raw, samples: clip.samples, timings: timings)
            print("EVAL \(variant.rawValue) raw:      \(raw)")
            print("EVAL \(variant.rawValue) rescored: \(rescored ?? "<nil, kept raw>")")
        }
    }
}
