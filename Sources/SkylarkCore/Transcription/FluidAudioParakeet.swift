import Foundation
import FluidAudio
import os

/// Which Parakeet weights to run. Both share one architecture, tokenizer and
/// decode path, so everything downstream (timings, vocabulary) is unaffected.
public enum ParakeetVariant: String, Sendable, CaseIterable {
    case v3
    /// Moondream's post-training of v3. CC BY 4.0.
    case ultra

    var modelVersion: AsrModelVersion {
        switch self {
        case .v3: .v3
        case .ultra: .ultra
        }
    }

    public var label: String {
        switch self {
        case .v3: "Parakeet TDT v3"
        case .ultra: "Parakeet Ultra"
        }
    }

    /// Repo folder. FluidAudio's `folderName` strips the repo's `-coreml` suffix
    /// and resolves against the PARENT of the base we pass, so the repo lands
    /// beside `Models`, not inside it.
    public func directory(modelsDirectory: URL = ModelPaths.models) -> URL {
        let name = switch self {
        case .v3: "parakeet-tdt-0.6b-v3"
        case .ultra: "parakeet-ultra"
        }
        return modelsDirectory.deletingLastPathComponent()
            .appendingPathComponent(name, isDirectory: true)
    }

    /// Every file the engine needs is on disk (not an interrupted download).
    public func isInstalled(modelsDirectory: URL = ModelPaths.models) -> Bool {
        AsrModels.modelsExist(
            at: modelsDirectory, version: modelVersion)
    }

    /// The weights to run: Ultra, unless only v3 is on disk. An existing user
    /// updating Skylark offline must keep a working engine, so v3 stays in use
    /// until Ultra has been downloaded.
    public static func preferred(modelsDirectory: URL = ModelPaths.models) -> ParakeetVariant {
        preferred { $0.isInstalled(modelsDirectory: modelsDirectory) }
    }

    static func preferred(isInstalled: (ParakeetVariant) -> Bool) -> ParakeetVariant {
        !isInstalled(.ultra) && isInstalled(.v3) ? .v3 : .ultra
    }
}

/// Local Parakeet TDT (int8) engine via FluidAudio. Batch path only for the
/// Phase 1 MVP: the whole clip is fed to `AsrManager.transcribe` on release
/// (~140× real-time on ANE, comfortably inside the 300 ms bar). Models stay
/// resident in the actor until `shutdown()`; `reset()` clears decoder state
/// between utterances but keeps the models warm.
public actor FluidAudioParakeet: Transcriber {
    public nonisolated let id: TranscriberID = .parakeet

    /// Clips shorter than this (or effectively silent) are skipped without ever
    /// touching the model — returns an empty string, never throws. Set to cover
    /// FluidAudio's own 0.3 s floor so a borderline clip can't surface an error.
    public static let minClipDuration: TimeInterval = 0.3
    /// Peak-amplitude floor below which a clip is treated as silence.
    static let silenceFloor: Float = 1e-4

    private let modelsDirectory: URL
    /// Nil picks `ParakeetVariant.preferred` each time the models load.
    private let fixedVariant: ParakeetVariant?
    private let progress: @Sendable (ModelPreparationState) -> Void

    /// Silence floor for the skip guard, tunable so whisper mode can accept
    /// quieter speech (phase-4 spec §5). Defaults to the standard floor.
    private var silenceFloor: Float = FluidAudioParakeet.silenceFloor

    private var manager: AsrManager?
    private var decoderState: TdtDecoderState?
    private var preparing: Task<Void, Error>?

    /// Token timings from the MOST RECENT `transcribe`, surfaced to the
    /// orchestrator via `lastTokenTimings()` for the deep-vocabulary rescorer
    /// (its only consumer). Overwritten every utterance and consumed on read, so
    /// a stale set can't outlive its clip. Never logged (alignment only, no text
    /// beyond sub-word tokens the rescorer needs).
    private var lastTimings: [TranscriptTiming]?

    public private(set) var isReady = false

    /// - Parameters:
    ///   - modelsDirectory: where to download/load the Parakeet repo. Defaults to
    ///     the shared Skylark models directory.
    ///   - variant: which weights to load; nil uses the best one available.
    ///   - progress: preparation-state callback (menu-bar / HUD). Defaults to a
    ///     no-op for headless use (bench, tests).
    public init(
        modelsDirectory: URL = ModelPaths.models,
        variant: ParakeetVariant? = nil,
        progress: @escaping @Sendable (ModelPreparationState) -> Void = { _ in }
    ) {
        self.modelsDirectory = modelsDirectory
        self.fixedVariant = variant
        self.progress = progress
    }

    private let logger = Logger(subsystem: "com.jjromano.skylark", category: "asr")

    // MARK: - Lifecycle

    /// Ensure the model is downloaded and loaded. Idempotent and safe to call at
    /// launch; concurrent calls share one preparation task.
    public func warmUp() async throws {
        if isReady { return }
        if let preparing {
            try await preparing.value
            return
        }
        let task = Task { try await self.prepare() }
        preparing = task
        do {
            try await task.value
            preparing = nil
        } catch {
            preparing = nil
            progress(.failed(message: error.localizedDescription))
            throw error
        }
    }

    private func prepare() async throws {
        progress(.checking)
        ModelPaths.ensureModelsDirectory()

        let variant = fixedVariant ?? .preferred(modelsDirectory: modelsDirectory)
        if variant.isInstalled(modelsDirectory: modelsDirectory) {
            progress(.loading)
        }

        // Map FluidAudio download phases onto our preparation states. Called on
        // an unspecified queue, so keep it allocation-light and content-free.
        let report = progress
        let loaded = try await AsrModels.downloadAndLoad(
            to: modelsDirectory,
            version: variant.modelVersion,
            encoderPrecision: .int8,
            progressHandler: { p in
                switch p.phase {
                case .listing:
                    report(.checking)
                case .downloading:
                    report(.downloading(progress: p.fractionCompleted))
                case .compiling:
                    report(.loading)
                }
            }
        )

        progress(.loading)
        let mgr = AsrManager(config: .default)
        try await mgr.loadModels(loaded)

        self.manager = mgr
        self.decoderState = try TdtDecoderState()
        self.isReady = true
        progress(.ready)
        logger.info("Parakeet ready")
    }

    /// Download Ultra while v3 keeps transcribing, switch to it once it has
    /// loaded, then delete v3. A failure at any point leaves v3 in use.
    public func upgradeToUltra(progress: @escaping @Sendable (Double) -> Void) async throws {
        let loaded = try await AsrModels.downloadAndLoad(
            to: modelsDirectory,
            version: .ultra,
            progressHandler: { p in
                if case .downloading = p.phase { progress(p.fractionCompleted) }
            }
        )
        let upgraded = AsrManager(config: .default)
        try await upgraded.loadModels(loaded)

        // A load already under way may have picked v3; let it finish first.
        try? await preparing?.value
        // Not resident means another engine is selected: the files are enough.
        if isReady { manager = upgraded }
        try? ModelPaths.removeFromDisk(at: ParakeetVariant.v3.directory(modelsDirectory: modelsDirectory))
        logger.info("Parakeet upgraded to Ultra")
    }

    /// Apply the whisper-mode tuning (currently just the silence floor for the
    /// skip guard). Takes effect on the next `transcribe`.
    public func setSilenceFloor(_ floor: Float) {
        silenceFloor = floor
    }

    /// Release the models (only on quit / engine switch, never mid-session).
    public func shutdown() async {
        await manager?.cleanup()
        manager = nil
        decoderState = nil
        isReady = false
    }

    // MARK: - Transcription

    public func transcribe(_ clip: AudioClip, hint: TranscriptionHint) async throws -> String {
        // Guard first — a too-short or silent clip returns "" without loading or
        // touching the model (privacy + latency: never throw for that).
        lastTimings = nil
        if ClipGuard.shouldSkip(clip, minDuration: Self.minClipDuration, silenceFloor: silenceFloor) { return "" }

        guard let manager, decoderState != nil else {
            throw ParakeetError.notReady
        }

        var state = decoderState!
        let result = try await manager.transcribe(clip.samples, decoderState: &state, language: nil)
        decoderState = state
        // Stash this utterance's token alignment for the optional deep-vocabulary
        // rescorer (read once by the orchestrator, off the paste path). TDT always
        // produces these; the map is a cheap value copy, no model round-trip.
        lastTimings = result.tokenTimings?.map {
            TranscriptTiming(
                token: $0.token, tokenID: $0.tokenId,
                startTime: $0.startTime, endTime: $0.endTime, confidence: $0.confidence
            )
        }
        // Clear decoder state between utterances; keep the models warm.
        await manager.reset()
        decoderState = try TdtDecoderState()

        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Token timings from the most recent `transcribe`. Consumed on read so a
    /// later utterance (or a non-rescoring caller) never sees a stale alignment.
    /// Explicitly `async` to match the `Transcriber` requirement exactly — a
    /// sync actor method would leave a second async overload (the protocol default)
    /// visible at concrete call sites and silently win, yielding nil.
    public func lastTokenTimings() async -> [TranscriptTiming]? {
        defer { lastTimings = nil }
        return lastTimings
    }

    // MARK: - Clip guard (pure, unit-tested)

    /// Whether a clip is too short or too quiet to bother transcribing (default
    /// silence floor). Delegates to the shared `ClipGuard`.
    public static func shouldSkip(_ clip: AudioClip) -> Bool {
        ClipGuard.shouldSkip(clip, minDuration: minClipDuration, silenceFloor: silenceFloor)
    }
}

public enum ParakeetError: Error, Sendable {
    /// `transcribe` was called before `warmUp()` completed.
    case notReady
}
