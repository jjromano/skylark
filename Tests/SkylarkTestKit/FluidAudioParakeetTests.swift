import Foundation
import Testing
import Darwin
@testable import SkylarkCore

@Suite("FluidAudioParakeet clip guards")
struct FluidAudioParakeetTests {
    private func clip(_ samples: [Float], duration: Double) -> AudioClip {
        AudioClip(samples: samples, sampleRate: 16_000, duration: duration)
    }

    @Test("Empty clip is skipped")
    func emptySkipped() {
        #expect(FluidAudioParakeet.shouldSkip(.empty))
    }

    @Test("Too-short clip is skipped")
    func shortSkipped() {
        // 0.1 s of loud tone — below the 0.3 s floor.
        let samples = Array(repeating: Float(0.5), count: 1_600)
        #expect(FluidAudioParakeet.shouldSkip(clip(samples, duration: 0.1)))
    }

    @Test("Silent clip is skipped even when long enough")
    func silentSkipped() {
        // 1 s of near-zero samples.
        let samples = Array(repeating: Float(1e-6), count: 16_000)
        #expect(FluidAudioParakeet.shouldSkip(clip(samples, duration: 1.0)))
    }

    @Test("Long, audible clip is not skipped")
    func audibleNotSkipped() {
        let samples = (0..<16_000).map { Float(sin(Double($0) * 0.1)) * 0.4 }
        #expect(!FluidAudioParakeet.shouldSkip(clip(samples, duration: 1.0)))
    }

    @Test("transcribe returns empty for a guarded clip without loading a model")
    func guardedTranscribeReturnsEmpty() async throws {
        // No warmUp() called → if the guard didn't short-circuit, this would
        // throw notReady. A short clip must return "" instead.
        let engine = FluidAudioParakeet()
        let short = clip(Array(repeating: Float(0.5), count: 1_000), duration: 0.06)
        let text = try await engine.transcribe(short, hint: .none)
        #expect(text.isEmpty)
    }

    @Test("Ultra is preferred, but an existing v3 keeps working until Ultra is downloaded")
    func preferredVariant() {
        #expect(ParakeetVariant.preferred { _ in false } == .ultra)
        #expect(ParakeetVariant.preferred { $0 == .v3 } == .v3)
        #expect(ParakeetVariant.preferred { $0 == .ultra } == .ultra)
        #expect(ParakeetVariant.preferred { _ in true } == .ultra)
    }

    /// LIVE, downloads ~610 MB. Point `SKYLARK_ULTRA_UPGRADE_DIR` at a scratch
    /// folder holding only a copy of `parakeet-tdt-0.6b-v3`, and
    /// `SKYLARK_DEEPVOCAB_CLIP` at a spoken WAV.
    @Test("LIVE v3 keeps transcribing during the Ultra download, then is replaced",
          .enabled(if: ProcessInfo.processInfo.environment["SKYLARK_ULTRA_UPGRADE_DIR"] != nil))
    func liveUpgrade() async throws {
        let env = ProcessInfo.processInfo.environment
        let models = URL(fileURLWithPath: try #require(env["SKYLARK_ULTRA_UPGRADE_DIR"]))
            .appendingPathComponent("Models", isDirectory: true)
        let path = try #require(env["SKYLARK_DEEPVOCAB_CLIP"]?.split(separator: ",").first)
        let spoken = try #require(WavDecoder.decode(url: URL(fileURLWithPath: String(path))))
        #expect(ParakeetVariant.preferred(modelsDirectory: models) == .v3)

        let engine = FluidAudioParakeet(modelsDirectory: models)
        try await engine.warmUp()
        let upgrade = Task { try await engine.upgradeToUltra { _ in } }
        try await Task.sleep(for: .seconds(1))
        let during = try await engine.transcribe(spoken, hint: .none)
        let stillV3 = ParakeetVariant.preferred(modelsDirectory: models) == .v3
        try await upgrade.value
        let after = try await engine.transcribe(spoken, hint: .none)
        print("UPGRADE during (v3 in use: \(stillV3)): \(during)")
        print("UPGRADE after: \(after)")
        #expect(!during.isEmpty && !after.isEmpty)
        #expect(ParakeetVariant.preferred(modelsDirectory: models) == .ultra)
        #expect(!ParakeetVariant.v3.isInstalled(modelsDirectory: models))
    }
}
