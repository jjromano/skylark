import Foundation
import os

/// The session state machine: `idle → recording → transcribing → injecting →
/// idle` (+ `cancelled`). Owns the only pipeline-state writes, wiring
/// AudioCapture → Transcriber → TextInjector and publishing `HUDState`
/// snapshots for the UI. A failed optional stage never blocks the paste.
public actor DictationOrchestrator {
    public enum Phase: Sendable, Equatable {
        case idle
        case recording
        case transcribing
        case injecting
    }

    /// Which kind of session is active. Dictation transcribes → cleans → inserts;
    /// command speaks an instruction → LLM rewrite/generate → replace/insert.
    /// Capture + STT are shared exactly (same warm engines); only the post-
    /// transcription path differs. Command mode never touches the dictation
    /// Fn-up→paste path (latency invariant §6).
    public enum SessionKind: Sendable, Equatable {
        case dictation
        case command
    }

    private let capture: any AudioCapturing
    /// Swappable at runtime (`setTranscriber`) so the menu-bar Speech Engine
    /// quick-switch can move between local and cloud without rebuilding the
    /// orchestrator. The ready-gate (`transcriberReady`) is independent.
    private var transcriber: any Transcriber
    private let injector: any TextInjecting
    private let endpointer: (any SpeechEndpointer)?
    private let hint: TranscriptionHint

    /// Voice Command Mode runner (optional). nil = command mode not wired
    /// (headless/tests without it); a `.startCommand` then surfaces a note and
    /// does nothing destructive.
    private let commandRunner: (any CommandRunning)?

    /// Kind of the active/last session (set at start; consumed at finish and by
    /// level forwarding so the command pill renders distinctly).
    private var sessionKind: SessionKind = .dictation

    /// Detached history sinks (phase-3 spec §7). Both off the paste path; nil in
    /// tests/headless callers that don't record. `historyRecord` also carries
    /// the just-captured clip so the sink can retain audio when opted in
    /// (phase-5a spec §2); the sink itself decides whether to keep it.
    private let historyRecord: (@Sendable (HistoryRecord, AudioClip) -> Void)?
    private let historyUpdate: (@Sendable (HistoryRecord) -> Void)?

    // Cleanup wiring (Phase 2). Defaults keep behaviour raw-only + instant so the
    // 3-arg init and existing call sites are unaffected.
    /// Swappable (`setLocalCleaner`) so the Settings "Local cleanup engine"
    /// picker can move between Apple Foundation Models and a Qwen GGUF without
    /// rebuilding the orchestrator, mirroring `setTranscriber` above.
    private var cleaners: CleanerRegistry
    private let modeProvider: any ModeProviding
    private let dictionary: any DictionaryProviding
    private let frontmostBundleID: @Sendable () -> String?
    /// Captured-target focus guard (WS3). nil = not wired (tests/headless) and
    /// injection proceeds exactly as before, with no extra reads.
    private let focusGuard: CapturedTargetGuard?
    /// The app — and, when it exposes one, the WINDOW — that was frontmost at
    /// record start (fn-down): what the user dictated INTO. The guard compares
    /// it against the live focus before every write.
    private var capturedTarget: CapturedTarget?
    /// Monotonic capture id, so a late window read from a previous recording
    /// can't write its identity into a newer session (same pattern as
    /// `fieldContextSession`).
    private var capturedTargetSession = 0
    private var capturedTargetTask: Task<Void, Never>?
    /// Current snippets (loaded per session in `buildSetup`, off the paste
    /// path). Nil = snippets feature not wired (tests/headless).
    private let snippetProvider: (@Sendable () async -> [SnippetRecord])?
    /// Explicit dictation target for the NEXT session, set by the deep-link
    /// route (`setPendingTarget`). Consumed — and cleared — by the next
    /// `startRecording`, so it can never leak into a later hotkey session.
    private var pendingTargetBundleID: String?

    /// Temporary global cleanup override from the menu bar (nil = auto/use mode).
    private var tierOverride: CleanupTier?
    /// Watches the paste-path timeout rate so a cleanup budget that is chronically
    /// too short recommends a fix instead of silently costing the user its full
    /// cap on every other dictation.
    private var cleanupWatchdog = CleanupTimeoutWatchdog()
    /// How long the PASTE path waited on cleanup for the utterance in flight.
    /// Reset per dictation; read once by `recordLatency`. Zero on the detached
    /// AX path, where cleanup happens after the text is already on screen.
    private var pasteCleanupElapsed: Duration = .zero
    /// Why the selected cleanup engine didn't produce this utterance's text on
    /// the paste path; nil when it did. Fixed labels only.
    private var pasteCleanupFailure: String?
    private var silencePeakThreshold: Float = SilenceDetector.peakThreshold
    /// Whether Whisper Mode post-capture clip normalization runs. Pushed by
    /// `applyWhisperTuning` alongside the silence floor, so it mirrors the same
    /// whisper-on/off state the rest of the tuning uses. Off = clips untouched.
    private var whisperNormalizationEnabled = false
    /// Global cleanup intensity (Settings → General, Cleanup section).
    private var cleanupIntensity: CleanupIntensity = .standard
    /// Spoken "press enter" command opt-in (Settings → General). When on, a
    /// terminal "press enter"/"press return" is stripped from the transcript
    /// and a Return keystroke is synthesized after the text lands.
    private var pressEnterEnabled = false

    /// Translation mode (Settings → General; OFF by default). BCP-47 target
    /// language, or nil = off. Flows into `CleanupContext.translateTo` at session
    /// setup so the cleanup prompt translates the cleaned text. Requires a cleanup
    /// model: when the resolved tier is raw, dictation proceeds untranslated and a
    /// one-time note (below) is surfaced.
    private var translateTo: String?
    /// Guards the "Translation needs a cleanup model" note to once per app run, so
    /// a raw-tier user with translation left on isn't nagged every dictation.
    private var translationNeedsCleanupNoteShown = false

    /// Fired when an utterance settles into an AX-verified field (raw stands, or
    /// cleanup replaced it): `(token, finalText)` where `finalText` is what now
    /// sits on screen. The app layer starts the bounded correction watcher off
    /// this signal (opt-in auto-learn). nil = feature not wired. Never called for
    /// paste-fallback insertions (no AX signal to re-read).
    private var correctionSettled: (@Sendable (InsertionToken, String) -> Void)?

    /// Reads the on-screen text around the caret at recording start for
    /// context-aware cleanup (opt-in). nil = feature not wired (tests/headless).
    private let fieldContextReader: (any FieldContextReading)?
    /// Opt-in toggle (Settings → General). When on and a reader is wired, the AX
    /// read is kicked off at recording start.
    private var contextAwareCleanupEnabled = false
    /// Start local cleanup alongside a slow cloud one (Settings, default on; the
    /// app layer pushes the stored value).
    private var parallelLocalCleanupEnabled = false
    /// Field context captured during the CURRENT recording, or nil when the read
    /// hasn't finished, wasn't enabled, or found nothing. Read — never awaited —
    /// at cleanup time so the AX read never delays Fn-up→paste.
    private var capturedFieldContext: FieldContext?
    /// Monotonic recording id: a late read from a previous recording can't write
    /// its context into a newer session.
    private var fieldContextSession = 0
    private var fieldContextTask: Task<Void, Never>?
    /// Set once the continuation-casing name tagger has been warmed.
    private var continuationCasingWarmed = false
    /// Optional deep-vocabulary rescorer (PRD §8, default on). When set,
    /// Parakeet utterances get a second on-device acoustic pass against the
    /// dictionary in the DETACHED post-insert flow (never on fn-up→paste), whose
    /// result feeds the cleanup stage. nil = feature off (nothing loaded, no work
    /// on any path). Failure of the stage always falls through to un-rescored text.
    private var rescorer: (any DeepVocabularyRescoring)?

    /// Resolved once per session at fn-down, consumed at paste time.
    private var sessionSetup: SessionSetup?
    private var setupTask: Task<SessionSetup, Never>?

    /// Cap on the cleanup+replace path (AX targets); raw already stands.
    private let replaceTimeout: Duration
    /// Cap on wait-for-clean before pasting (paste targets, deliberate wait).
    /// Configurable from Settings (raise it, or `nil` to disable and wait with no
    /// cap). Also the budget after which a slow CLOUD cleanup degrades to the
    /// local engine instead of keeping raw text.
    private var cleanupTimeout: Duration?
    /// Fixed hard cap for the LOCAL fallback that runs after a cloud timeout, so a
    /// wedged on-device model can't hang the paste even when the user disabled the
    /// main cleanup timeout.
    private let localFallbackTimeout: Duration = .seconds(6)
    /// Hard ceiling on a cleanup the user is WAITING on with nothing on screen
    /// (P1-10): paste targets, and the "press enter" path that must know the
    /// final text before it can synthesize Return.
    ///
    /// The hard bound on the WHOLE pre-paste cleanup stage, primary cleaner and
    /// local fallback together.
    ///
    /// The selected cleanup timeout is the whole pre-paste budget, primary and
    /// fallback together; a fallback only runs when the primary failed fast
    /// enough to leave some of it. This ceiling only bounds "Off", so a wedged
    /// model can never hold the first paste indefinitely. Qwen3 4B takes 624–785 ms on a
    /// supported work laptop, so the former 600 ms ceiling made the downloaded
    /// model fail every paste-only dictation despite a visible 5 s selection.
    /// Injected only so tests need not wait it out.
    private let prePasteBound: Duration

    /// Below this much of `prePasteBound` left, the local fallback is not even
    /// started: it cannot finish, and the user would pay the remainder for
    /// nothing.
    private static let minimumFallbackRemainder: Duration = .milliseconds(100)

    public private(set) var phase: Phase = .idle

    /// Whether the transcriber is ready to decode. Defaults true (engines with
    /// nothing to prepare, e.g. the stub, are ready immediately); the app flips
    /// it false while a model downloads/loads and true again on completion.
    /// Dictation attempted while false is discarded with a status note (no hang).
    private var transcriberReady = true

    /// Whether the finalize path VAD-trims the quiet head/tail of a clip (WS2).
    /// Default ON — the scan is measured at ≈3.5 ms for a 5 s clip and only runs on
    /// clips ≥ 2 s with a resident model (see `vadTrim`). No Settings control;
    /// `VadClipTrimmer.enabledKey` is a diagnostics kill switch.
    private var vadTrimEnabled = VadClipTrimmer.persistedEnabled()

    /// True while the active session is hands-free (double-tap-lock): VAD, not a
    /// key release, ends it.
    private var isHandsFree = false
    private var vadTask: Task<Void, Never>?

    /// Interruption reported for the CURRENT session from outside the clip: the
    /// hotkey tap stalled (`.captureInterrupted`), or capture couldn't restart
    /// after a configuration change. Merged with the clip's own signals in
    /// `resolveFinalization` — the single finalize decision — and cleared at every
    /// start/cancel. nil = nothing seen this session.
    private var sessionInterruption: CaptureInterruption?
    private var interruptionsTask: Task<Void, Never>?
    /// Shown whenever any interruption signal fired, for both push-to-talk and
    /// hands-free: the user must know the text may be missing its tail.
    private static let interruptedNote = "Mic interrupted — text may be incomplete"
    /// Shown when Accessibility died mid-utterance: the clip is still transcribed
    /// and recorded, but injection has no way to reach the target app, so the user
    /// is told where the text went.
    static let permissionLostNote = "Accessibility permission lost — dictation stopped. Transcript is in History."
    /// Shown when capture hit its hard 2-minute cap. A designed limit, not a
    /// fault, so it never borrows the mic-interrupted wording (P1-2b).
    static let capReachedNote = "Reached the 2-minute recording limit — transcribed what fit"
    /// Shown when the audio engine refused to start (device in use, no input
    /// device, hardware wedge). Names the remedy: without it the press simply
    /// does nothing (P1-8).
    static let captureFailedNote = "Microphone capture failed — check your input device"

    // MARK: Cancellation (P1-3)

    /// A cancel that arrived while the session was PROCESSING (transcribing /
    /// cleaning / injecting), not recording. Honored at every await boundary and
    /// immediately before every write, until the write is irreversible.
    ///
    /// Before this, `cancelRecording` guarded on `phase == .recording`, so Esc —
    /// or `skylark://record/cancel` — during the ~180 ms local / 350–680 ms cloud
    /// processing window was dropped silently: no teardown, no log, no UI. The
    /// text landed anyway.
    private var cancelRequested = false
    /// True once THIS session has written text into the user's document. From
    /// that instant a cancel can no longer undo anything, so it is reported as
    /// too late instead of quietly tearing down a session whose text is on
    /// screen. Reset at every start.
    private var writeCommitted = false
    /// When the most recent write landed, across sessions. A deep-link cancel
    /// (`open skylark://record/cancel` costs ~300 ms to arrive) routinely lands
    /// after a ~180 ms local dictation has already finished and reset `phase`
    /// to `.idle`; without this the request hit a silent `return` and the user
    /// got no answer at all. Deliberately NOT cleared at session start — the
    /// window is purely time-based, and a new session beginning does not make
    /// the previous one's cancel any less late.
    private var lastWriteCommittedAt: ContinuousClock.Instant?
    /// How long after a write a cancel is still treated as "you just missed it".
    /// Beyond it a stray cancel is inert: a note about text inserted a minute
    /// ago would only confuse.
    private let lateCancelWindow: Duration
    /// Cancel arrived after the text had already landed — say so rather than
    /// leave the user believing the dictation was dropped.
    static let cancelTooLateNote = "Too late to cancel — text already inserted"
    /// A new session was requested while the previous one was still processing
    /// (U5). The press is refused, not queued.
    static let stillProcessingNote = "Still finishing the last dictation — try again in a moment"

    private let hudContinuation: AsyncStream<HUDState>.Continuation
    /// HUD snapshots for the UI to observe.
    public nonisolated let hudStates: AsyncStream<HUDState>

    private let noteContinuation: AsyncStream<String>.Continuation
    /// Transient status notes for the menu bar (e.g. "Speech model still preparing…").
    public nonisolated let statusNotes: AsyncStream<String>

    private let refusedStartContinuation: AsyncStream<Void>.Continuation
    /// Fires when a `.startRecording` was refused because a session was still
    /// processing. The hotkey layer uses it to release a hands-free lock that
    /// formed around the refused start (HotkeyMonitor.noteStartRefused).
    public nonisolated let refusedStarts: AsyncStream<Void>

    private let handsFreeEndedContinuation: AsyncStream<Void>.Continuation
    /// Fires when a hands-free session ends pipeline-side (VAD endpoint, the
    /// 120 s cap, cancel) rather than by a trigger tap. The hotkey layer's
    /// double-tap lock knows nothing about those, so it must be released here
    /// or the next press is eaten as a phantom stop.
    public nonisolated let handsFreeEnded: AsyncStream<Void>

    private let latencyContinuation: AsyncStream<DictationLatency>.Continuation
    /// Per-dictation latency summaries for the menu bar.
    public nonisolated let latencies: AsyncStream<DictationLatency>
    /// Rolling window of the last 20 summaries (advisory; ARCHITECTURE §8).
    public private(set) var recentLatencies: [DictationLatency] = []

    private var levelsTask: Task<Void, Never>?

    private let signposter = OSSignposter(subsystem: "com.jjromano.skylark", category: "pipeline")
    private let logger = Logger(subsystem: "com.jjromano.skylark", category: "pipeline")

    public init(
        capture: any AudioCapturing,
        transcriber: any Transcriber,
        injector: any TextInjecting,
        endpointer: (any SpeechEndpointer)? = nil,
        hint: TranscriptionHint = .none,
        cleaners: CleanerRegistry = CleanerRegistry(),
        modeProvider: any ModeProviding = InMemoryModeProvider(),
        dictionary: any DictionaryProviding = InMemoryDictionaryProvider(),
        frontmostBundleID: @escaping @Sendable () -> String? = { nil },
        focusGuard: CapturedTargetGuard? = nil,
        snippets: (@Sendable () async -> [SnippetRecord])? = nil,
        fieldContextReader: (any FieldContextReading)? = nil,
        commandRunner: (any CommandRunning)? = nil,
        historyRecord: (@Sendable (HistoryRecord, AudioClip) -> Void)? = nil,
        historyUpdate: (@Sendable (HistoryRecord) -> Void)? = nil,
        replaceTimeout: Duration = .seconds(5),
        waitForCleanTimeout: Duration = .seconds(2),
        prePasteBound: Duration = .seconds(10),
        lateCancelWindow: Duration = .seconds(2)
    ) {
        self.capture = capture
        self.transcriber = transcriber
        self.injector = injector
        self.endpointer = endpointer
        self.hint = hint
        self.commandRunner = commandRunner
        self.cleaners = cleaners
        self.modeProvider = modeProvider
        self.dictionary = dictionary
        self.frontmostBundleID = frontmostBundleID
        self.focusGuard = focusGuard
        self.snippetProvider = snippets
        self.fieldContextReader = fieldContextReader
        self.historyRecord = historyRecord
        self.historyUpdate = historyUpdate
        self.replaceTimeout = replaceTimeout
        self.cleanupTimeout = waitForCleanTimeout
        self.prePasteBound = prePasteBound
        self.lateCancelWindow = lateCancelWindow
        let (stream, continuation) = AsyncStream<HUDState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        hudStates = stream
        hudContinuation = continuation
        let (notes, noteCont) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(4))
        statusNotes = notes
        noteContinuation = noteCont
        let (lat, latCont) = AsyncStream<DictationLatency>.makeStream(bufferingPolicy: .bufferingNewest(4))
        latencies = lat
        latencyContinuation = latCont
        let (refused, refusedCont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        refusedStarts = refused
        refusedStartContinuation = refusedCont
        let (hfEnded, hfEndedCont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        handsFreeEnded = hfEnded
        handsFreeEndedContinuation = hfEndedCont
        continuation.yield(.idle)
    }

    /// Name the app the NEXT session dictates into, instead of reading the
    /// frontmost app at start (P1-4).
    ///
    /// `open skylark://record/start` activates Skylark before macOS delivers the
    /// URL, so by the time the route runs, the frontmost app IS Skylark: the
    /// session captured Skylark as its target and the transcript was pasted into
    /// Skylark's own window, where the user never sees it. The deep-link route
    /// resolves the real target first and hands it over here. The value applies
    /// to exactly one session and is cleared whether that session starts or not;
    /// `nil` is a no-op (fall back to the frontmost read).
    ///
    /// The regular hotkey path never calls this — its fn-down read is already
    /// correct, and stays untouched.
    public func setPendingTarget(bundleID: String?) {
        pendingTargetBundleID = bundleID
    }

    /// The app calls this when model preparation completes (or fails).
    public func setTranscriberReady(_ ready: Bool) {
        transcriberReady = ready
    }

    /// Swap the active transcriber (menu-bar Speech Engine quick-switch). Takes
    /// effect on the next dictation; the ready-gate is managed separately.
    public func setTranscriber(_ transcriber: any Transcriber) {
        self.transcriber = transcriber
    }

    /// Swap the local-tier cleaner (Settings "Local cleanup engine" picker —
    /// Apple Foundation Models vs. a Qwen GGUF). Takes effect on the next
    /// dictation; callers also provide Apple as the fallback for Qwen.
    public func setLocalCleaner(
        _ cleaner: any Cleaner, fallback: (any Cleaner)? = nil
    ) {
        cleaners = cleaners.withLocal(cleaner, fallback: fallback)
    }

    /// Temporary global cleanup override from the menu bar. `nil` = Auto (use the
    /// resolved mode's tier); a value forces that tier for every dictation.
    public func setTierOverride(_ tier: CleanupTier?) {
        tierOverride = tier
        // A different tier is a different engine with a different speed; the
        // old timeout history describes a setup that no longer exists.
        cleanupWatchdog.reset()
    }

    /// Cleanup timeout (Settings → General). A value caps how long a paste waits
    /// for cleanup before falling back (to local, then raw); `nil` disables the
    /// cap so the paste waits for cleanup however long it takes. Takes effect on
    /// the next dictation.
    public func setCleanupTimeout(_ timeout: Duration?) {
        cleanupTimeout = timeout
        // Re-arm: the user just acted on the recommendation (or made it worse),
        // and either way the next window should be judged on its own.
        cleanupWatchdog.reset()
    }

    /// Set the global cleanup intensity (Settings → General, Cleanup
    /// section). Takes effect on the next dictation's `buildSetup`.
    public func setCleanupIntensity(_ intensity: CleanupIntensity) {
        cleanupIntensity = intensity
    }

    /// Toggle the spoken "press enter" command (Settings → General).
    public func setPressEnterEnabled(_ enabled: Bool) {
        pressEnterEnabled = enabled
    }

    /// Whisper-mode-aware silence floor for the push-to-talk no-speech guard;
    /// pushed by `applyWhisperTuning` alongside the engines' clip-skip floors.
    public func setSilencePeakThreshold(_ threshold: Float) {
        silencePeakThreshold = threshold
    }

    /// Enable/disable the finalize-path VAD trim (WS2). Exists for tests and the
    /// diagnostics kill switch; there is no Settings control (see `vadTrimEnabled`).
    public func setVadTrimEnabled(_ enabled: Bool) {
        vadTrimEnabled = enabled
    }

    /// Toggle Whisper Mode post-capture clip normalization. Pushed by
    /// `applyWhisperTuning` (whisper on ⇒ true). Applies to the next dictation.
    public func setWhisperNormalizationEnabled(_ enabled: Bool) {
        whisperNormalizationEnabled = enabled
    }

    /// Toggle local cleanup alongside a slow cloud one. Applies to the next
    /// dictation.
    public func setParallelLocalCleanupEnabled(_ enabled: Bool) {
        parallelLocalCleanupEnabled = enabled
    }

    /// Toggle context-aware cleanup (Settings → General). Applies to the next
    /// recording; no effect without a wired `fieldContextReader`.
    public func setContextAwareCleanupEnabled(_ enabled: Bool) {
        contextAwareCleanupEnabled = enabled
        if enabled, !continuationCasingWarmed {
            // Load the name tagger when the setting turns on (app launch), long
            // before any paste can need it: its first use costs ~80 ms.
            continuationCasingWarmed = true
            Task.detached(priority: .utility) { ContinuationCasing.warmUp() }
        }
    }


    /// Set (or clear) the translation target (Settings → General). `nil` = off.
    /// Resets the one-time raw-tier note so toggling translation back on can warn
    /// again if there's still no cleanup model.
    public func setTranslateTo(_ code: String?) {
        translateTo = code
        translationNeedsCleanupNoteShown = false
    }

    /// Wire (or clear) the deep-vocabulary rescorer (Settings → Dictionary).
    /// nil disables the stage entirely; the app layer also unloads the model.
    public func setRescorer(_ rescorer: (any DeepVocabularyRescoring)?) {
        self.rescorer = rescorer
    }

    /// Wire (or clear) the AX-settle signal that drives correction auto-learn.
    /// Set once by the app layer after launch; nil in tests/headless callers.
    public func setCorrectionSettled(_ handler: (@Sendable (InsertionToken, String) -> Void)?) {
        correctionSettled = handler
    }

    /// Notify the app layer that an AX insertion settled, so it can start the
    /// bounded correction watcher. Paste tokens carry no AX re-read signal and
    /// are ignored. Cheap and non-blocking (the handler just schedules work).
    private func fireCorrectionSettled(_ token: InsertionToken, finalText: String) {
        guard let correctionSettled, case .ax = token.method else { return }
        correctionSettled(token, finalText)
    }

    /// Consume hotkey events until the stream ends.
    public func run(events: AsyncStream<HotkeyEvent>) async {
        for await event in events {
            await handle(event)
        }
    }

    /// Handle a single hotkey event. Public for unit tests.
    public func handle(_ event: HotkeyEvent) async {
        switch event {
        case .startRecording:
            startRecording(kind: .dictation)
        case .stopRecording:
            await finishRecording()
        case .cancel, .discard:
            cancelRecording()
        case .engageHandsFree:
            engageHandsFree()
        case .startCommand:
            startRecording(kind: .command)
        case .stopCommand:
            await finishCommand()
        case .captureInterrupted:
            await handleCaptureInterruption(CaptureInterruption(reason: .triggerTapStalled))
        case .permissionLost:
            await handleCaptureInterruption(CaptureInterruption(reason: .permissionLost))
        }
    }

    // MARK: - Transitions

    private func startRecording(kind: SessionKind) {
        // Consume any deep-link target first, whatever happens next: a refused
        // start must never leave a stale target behind for the next hotkey
        // session (which captures the frontmost app itself).
        let deepLinkTarget = pendingTargetBundleID
        pendingTargetBundleID = nil
        guard phase == .idle else {
            // U5: a press while the PREVIOUS utterance is still processing used
            // to be swallowed in silence — no capture started, and the release
            // that followed was dropped too, so the whole second utterance
            // vanished with no feedback. Refuse cleanly and say so; nothing is
            // queued (starting capture mid-processing would snapshot the wrong
            // target and the user has no way to know which utterance is live).
            // Deliberately does NOT publish: the HUD must keep showing the
            // in-flight session's Processing state.
            logger.notice("start ignored — previous dictation still processing")
            noteContinuation.yield(Self.stillProcessingNote)
            refusedStartContinuation.yield(())
            return
        }
        // Command mode needs a runner; refuse early (nothing destructive) rather
        // than record an instruction we can't act on.
        if kind == .command, commandRunner == nil {
            logger.notice("command mode attempted but no runner wired; ignored")
            noteContinuation.yield("Command mode isn't available")
            publish(.idle)
            return
        }
        guard transcriberReady else {
            logger.notice("dictation attempted before model ready; discarded")
            noteContinuation.yield("Speech model still preparing…")
            publish(.idle)
            return
        }
        do {
            try capture.start()
        } catch {
            logger.error("capture.start failed: \(error.localizedDescription, privacy: .public)")
            // Capture cleans its own tap up on the throw path, so nothing leaks
            // here — but the press must not fail silently.
            noteContinuation.yield(Self.captureFailedNote)
            publish(.idle)
            return
        }
        phase = .recording
        sessionKind = kind
        isHandsFree = false
        sessionInterruption = nil
        cancelRequested = false
        writeCommitted = false
        startInterruptionForwarding()
        // Capture the target app AT dictation start (fn-down) and resolve the
        // mode + dictionary off the paste path while the user speaks. A
        // deep-link start supplies the target explicitly: `open skylark://…`
        // has already made Skylark frontmost by the time the URL is delivered,
        // so reading frontmost here would capture Skylark itself (P1-4).
        let bundleID = deepLinkTarget ?? frontmostBundleID()
        capturedTarget = CapturedTarget(bundleID: bundleID)
        captureTargetWindow(bundleID: bundleID)
        sessionSetup = nil
        setupTask?.cancel()
        setupTask = Task { [modeProvider, dictionary, snippetProvider, cleanupIntensity, translateTo] in
            await Self.buildSetup(bundleID: bundleID, modeProvider: modeProvider, dictionary: dictionary, snippets: snippetProvider, intensity: cleanupIntensity, translateTo: translateTo)
        }
        // Open the cloud connections now, while the user speaks, so an idle spell
        // doesn't add a handshake to the wait at Fn-up. Detached and unawaited.
        Task { [transcriber, setupTask, weak self] in
            await transcriber.prepareConnection()
            if let setup = await setupTask?.value { await self?.prepareCleanupConnection(setup) }
        }
        // Context-aware cleanup (opt-in): read the on-screen text around the caret
        // now, while the user speaks — detached, off the audio/paste path. The
        // result is consumed at cleanup time ONLY if it has arrived; it must never
        // delay Fn-up→paste, so it is never awaited on the pipeline path.
        fieldContextSession &+= 1
        capturedFieldContext = nil
        fieldContextTask?.cancel()
        fieldContextTask = nil
        if contextAwareCleanupEnabled, let fieldContextReader {
            let session = fieldContextSession
            fieldContextTask = Task { [weak self] in
                let context = await fieldContextReader.readFieldContext(
                    bundleID: bundleID,
                    precedingLimit: FieldContext.precedingLimit,
                    followingLimit: FieldContext.followingLimit
                )
                await self?.storeFieldContext(context, session: session)
            }
        }
        publish(listeningState(level: 0))
        startLevelForwarding()
    }

    private func prepareCleanupConnection(_ setup: SessionSetup) async {
        let tier = tierOverride ?? setup.mode.cleanupTier
        guard case .cloud = tier else { return }
        await cleaners.cleaner(for: tier).prepareConnection()
    }

    /// Store the AX-read field context for the current recording. Rejected when a
    /// newer recording started meanwhile (stale read), so context never bleeds
    /// across sessions.
    private func storeFieldContext(_ context: FieldContext?, session: Int) {
        guard session == fieldContextSession else { return }
        capturedFieldContext = context
    }

    /// The listening HUD state for the active session kind (command mode renders
    /// a distinct pill).
    private func listeningState(level: Float) -> HUDState {
        sessionKind == .command
            ? .commandListening(level: level)
            : .listening(
                level: level,
                // One relaxed atomic read; nil until the capture buffer is
                // within its warning window of the hard cap.
                capSecondsRemaining: capture.capCountdown()
            )
    }

    /// Arm VAD endpointing for a hands-free (double-tap-lock) session. If VAD is
    /// unavailable the session still works via a second double-tap stop.
    private func engageHandsFree() {
        guard phase == .recording, !isHandsFree else { return }
        isHandsFree = true
        guard let endpointer else { return }
        capture.setFramesWanted(true)
        vadTask?.cancel()
        vadTask = Task { [weak self, capture, endpointer] in
            guard await endpointer.available() else { return }
            await endpointer.beginSession()
            for await frame in capture.frames {
                if Task.isCancelled { break }
                if await endpointer.feed(frame) {
                    // Unstructured on purpose: finishRecording runs stopHandsFree,
                    // which cancels THIS task — an awaited call here would poison
                    // the rest of the finalize with that cancellation (the cloud
                    // transcribe's URLSession throws CancellationError and the
                    // whole endpointed session is dropped). A fresh Task does not
                    // inherit this task's cancellation.
                    Task { [weak self] in await self?.handle(.stopRecording) }
                    break
                }
            }
        }
    }

    private func finishRecording() async {
        guard phase == .recording else { return }
        // Snapshot before stopHandsFree() resets it — the silence check below
        // only applies to push-to-talk clips (hands-free is VAD-endpointed,
        // speech by construction).
        let wasHandsFree = isHandsFree
        stopHandsFree()
        // The stop may have come from VAD/the cap rather than a trigger tap, in
        // which case the hotkey layer still holds its double-tap lock — tell it
        // the session is over (idempotent when a tap already released it).
        if wasHandsFree { handsFreeEndedContinuation.yield(()) }

        // Fn-up → text-inserted is THE latency metric.
        let t0 = ContinuousClock.now
        // Fresh per utterance: the detached AX path never calls `cleanForPaste`,
        // so a stale value would bill this dictation for the previous one's wait.
        pasteCleanupElapsed = .zero
        pasteCleanupFailure = nil
        let interval = signposter.beginInterval("fnup_to_inserted")
        defer { signposter.endInterval("fnup_to_inserted", interval) }

        var clip = capture.stop()
        let afterCapture = ContinuousClock.now
        phase = .transcribing
        publish(.processing)

        // THE finalize decision (WS1): every interruption signal converges here
        // and every trim of the captured audio happens here, for both push-to-talk
        // and hands-free.
        let finalization = await resolveFinalization(clip)
        clip = finalization.clip
        // Cancellation checkpoint (P1-3). The VAD scan above can take a few ms
        // and an Esc during it must not be dropped.
        if honorCancelIfRequested() { return }

        guard !clip.isEmpty else {
            phase = .idle
            publish(.idle)
            if finalization.interrupted { noteContinuation.yield(Self.interruptedNote(for: finalization)) }
            return
        }

        // Resolve the session setup now (usually already prepared during
        // recording) rather than at cleanup time below: the mode it carries
        // gates the two whisper-mode decisions right below (R3 per-mode
        // override), both of which must run before transcription.
        let setup = await resolvedSetup()
        if honorCancelIfRequested() { return }
        // R3: a mode's Whisper Mode override, if any, wins over the global
        // toggle for this session. `whisperNormalizationEnabled` mirrors the
        // global toggle's current value (pushed by `applyWhisperTuning`
        // alongside it) — this is the ONE place that override is resolved;
        // both consumers below just read the result.
        let effectiveWhisperOn = setup.mode.whisperModeOverride.effective(globalOn: whisperNormalizationEnabled)

        // Push-to-talk only: a mic that heard nothing must never reach the
        // transcriber (never mind paste whatever it hallucinates from
        // silence). Cheap O(n) pass over samples already in memory, off the
        // audio thread (this actor). Quiet-but-real speech and too-short
        // clips both fall through to transcription (false-negative bias).
        let effectiveSilenceThreshold = setup.mode.whisperModeOverride == .followGlobal
            ? silencePeakThreshold
            : (effectiveWhisperOn ? SilenceDetector.whisperPeakThreshold : SilenceDetector.peakThreshold)
        if !wasHandsFree, SilenceDetector.isSilent(clip, threshold: effectiveSilenceThreshold) {
            // Logged as well as shown: with the pill style Hidden the note is
            // invisible, and the log is then the only evidence of the discard.
            logger.notice("no speech: clip below the silence floor; discarded")
            phase = .idle
            publish(.idle)
            // An interruption explains the silence better than "nothing heard".
            noteContinuation.yield(
                finalization.interrupted ? Self.interruptedNote(for: finalization) : "No speech detected"
            )
            return
        }

        // Something took the mic mid-utterance: the text we're about to insert may
        // be missing its tail, so say so (never block the insert on it).
        if finalization.interrupted {
            noteContinuation.yield(Self.interruptedNote(for: finalization))
        }

        // Whisper Mode only: normalize the finalized clip's peak up toward a
        // healthy target before transcription. Deliberately AFTER the silence
        // guard above (which judges the RAW tap-gained clip with the whisper
        // threshold, so a boosted whisper can't wrongly clear it) and AFTER any
        // VAD endpointing decision (hands-free VAD already saw the tap-gained
        // signal; this only rescales what the transcriber hears, never re-runs
        // endpointing). Off the audio thread (this actor); no-op when off.
        if effectiveWhisperOn {
            clip = normalizeWhisperClip(clip)
        }

        let text: String
        do {
            text = try await transcriber.transcribe(clip, hint: hint)
        } catch {
            logger.error("transcription failed: \(error.localizedDescription, privacy: .public)")
            phase = .idle
            publish(.idle)
            return
        }
        // The decode is the longest await in the window a cancel has to land in
        // (local ≈180 ms, cloud STT 350–680 ms): the single most important
        // checkpoint of the fix.
        if honorCancelIfRequested() { return }
        // Deep-vocabulary side channel: grab THIS utterance's TDT token timings
        // right after decode (before a later dictation can overwrite the engine's
        // stash), to feed the detached rescorer. Gated so a disabled feature — or
        // any non-Parakeet engine — adds nothing to the paste path. The rescore
        // itself runs later, detached (never on fn-up→paste).
        let rescoreTimings: [TranscriptTiming]?
        if rescorer != nil, transcriber.id == .parakeet {
            rescoreTimings = await transcriber.lastTokenTimings()
        } else {
            rescoreTimings = nil
        }

        let afterTranscribe = ContinuousClock.now

        // Empty transcript → no injection at all (nothing to paste).
        guard !text.isEmpty else {
            phase = .idle
            publish(.idle)
            return
        }

        // Push-to-talk only: a hold with no speech in it can still clear the
        // silence gate above (a key click or room noise tops its peak floor),
        // and the recognizer then invents a word out of the noise. "Yeah." was
        // pasted on 2 of 2 silent holds in the 2026-09-08 human pass. The VAD
        // cannot simply veto the clip, because it misses real whispered speech
        // that the recognizer gets right; so it only overrules a transcript
        // that is nothing but a lone filler word.
        if !wasHandsFree, await isSilenceHallucination(text, clip: clip) {
            logger.notice("no speech: VAD found none and the transcript was a lone filler word; discarded")
            phase = .idle
            publish(.idle)
            noteContinuation.yield(
                finalization.interrupted ? Self.interruptedNote(for: finalization) : "No speech detected"
            )
            return
        }

        // `setup` was already resolved above (before the whisper-mode
        // decisions); `resolvedSetup()` caches it, so this is just re-reading
        // the cache — no second real resolution.
        // Merge the (off-path) field-context read into the cleanup context. nil
        // when the toggle is off or the read hadn't finished by now — cleanup then
        // behaves exactly as before. Read here, never awaited: absence just means
        // no context for this dictation, never a delayed paste.
        let cleanupContext = setup.context.withFieldContext(capturedFieldContext)
        // Dictionary correction is part of the raw text — always applied, even
        // Tier 0 (PRD §8). Off-path regex compile happened in setup; this is the
        // ≤5 ms apply.
        let corrected = setup.corrector.apply(text)
        let effectiveTier = tierOverride ?? setup.mode.cleanupTier

        // Translation needs a cleanup model to run. When it's on but the resolved
        // tier is raw (no cleanup stage), dictation proceeds UNtranslated — never
        // blocked — and we surface a one-time note. The context still carries
        // `translateTo`, but `RawPassthrough` ignores it, so the text is untouched.
        if translateTo != nil, effectiveTier == .raw, !translationNeedsCleanupNoteShown {
            translationNeedsCleanupNoteShown = true
            noteContinuation.yield("Translation needs a cleanup model.")
        }

        // Spoken "press enter": strip the terminal command before injection and
        // remember to synthesize Return after the final text lands. `rawText`
        // stays a `let` — the detached AX-replace Task below captures it, and a
        // `var` capture would make that closure non-Sendable.
        let stripped = pressEnterEnabled ? PressEnterCommand.strip(corrected) : (text: corrected, pressEnter: false)
        let rawText = stripped.text
        let pressEnter = stripped.pressEnter

        // Context-aware continuation: dictating into the middle of a sentence
        // must not paste a sentence-start capital. Applied to every write of
        // dictated text below (raw, cleaned, or a cleanup that changed nothing),
        // because the prompt's lowercase rule alone never reaches the raw tier,
        // the short-transcript bypass, or a model that returns the text as-is.
        // No field context (toggle off, unreadable field, read still pending)
        // leaves the text untouched. Sub-millisecond; see `ContinuationCasing`.
        let fieldContextForFit = cleanupContext.fieldContext
        let protectedTerms = cleanupContext.dictionaryTerms
        let fitToField: @Sendable (String) -> String = { text in
            ContinuationCasing.apply(text, context: fieldContextForFit, protectedTerms: protectedTerms)
        }
        let insertRawText = fitToField(rawText)

        // Pause-punctuation repair (v0.16.0): the recogniser inserts a period
        // wherever the speaker paused to think, so the transcript reaching
        // cleanup is already shredded into false sentences. Rejoin them BEFORE
        // any cleaner sees the text — which also stops `LocalCleaner`'s chunker
        // from cutting a long dictation at one of those false boundaries.
        // Deterministic and sub-millisecond, so it sits on the paste path.
        // Tier 0 stays byte-verbatim: it is a raw passthrough by contract.
        let cleanupInput = (effectiveTier == .raw || rawText.isEmpty)
            ? rawText
            : SentenceBoundaryRepair.repair(rawText)

        // Snippet expansion: a whole-utterance trigger inserts its saved text
        // verbatim — no cleanup stage (the replacement is already final).
        let snippetReplacement = SnippetMatcher.match(text: rawText, snippets: setup.snippets)

        // P1-6: the pair of contexts this utterance's cleanup may use. A CLOUD
        // request carries only the dictionary terms this transcript plausibly
        // contains; a local one (including the post-timeout fallback) keeps the
        // full list, because nothing leaves the machine there.
        let contexts = cleanupContexts(cleanupContext, entries: setup.entries, tier: effectiveTier, transcript: cleanupInput)

        phase = .injecting

        // Stamp the dictation now so a late clean-text update correlates back to
        // this exact history row (HistoryHub keys by timestamp).
        let historyTimestamp = Date()
        // Clean text known synchronously (paste wait-for-clean path only); the AX
        // path learns it later and updates the record then.
        var syncCleanText: String?
        // Which cleanup engine produced the final text ("raw"/"local"/slug/
        // "snippet"); nil on the AX path until the detached replace lands.
        var syncCleanupEngine: String?
        // If a synchronous insertion landed in an AX-verified field, remember it
        // so the correction watcher can start after the latency measurement (off
        // the paste path). The async AX-cleanup path fires its own settle signal
        // from `runCleanupAndReplace`. Snippets (verbatim expansions) aren't
        // watched — a user edit there isn't a dictation correction.
        var settledToken: InsertionToken?
        var settledFinalText: String?
        // Diagnostics summary (content-free): how the text landed and which
        // cleanup engine actually ran. "detached" = the AX in-place path where
        // cleanup runs after the paste-measurement (its own log line lands when
        // it resolves); "none" = nothing inserted (bare "press enter").
        var injectMethod = "none"
        var cleanupEngineRan = "none"

        // Captured-target focus guard (WS3): don't type into the wrong app — or
        // the wrong window of the right app. Evaluated here so a lost target
        // skips the cleanup stage entirely, and RE-evaluated immediately before
        // every write below (`guardedInsert`) and before the Return: cleanup can
        // take seconds, and a verdict taken before it says nothing about where a
        // keystroke is about to land.
        let initialVerdict = await focusVerdict()
        var focusLost = initialVerdict.lost

        /// Book the diagnostics for a write the guard refused. Synchronous — the
        /// refusal itself is decided by `guardedInsert` (an actor method), so
        /// nothing crosses an isolation boundary here.
        func recordRefusal(_ verdict: FocusVerdict) {
            focusLost = true
            injectMethod = "aborted-focus"
            noteContinuation.yield(verdict.note)
        }

        if focusLost {
            // Abort every write (text AND the "press enter" Return — a stray
            // Return in the wrong app can send a message). The transcript is not
            // lost: the history row below is still emitted, exactly like the
            // replace-failure path keeps its text and reports the degrade.
            injectMethod = "aborted-focus"
            cleanupEngineRan = "skipped"
            noteContinuation.yield(initialVerdict.note)
        } else if let snippetReplacement {
            syncCleanText = snippetReplacement
            syncCleanupEngine = "snippet"
            cleanupEngineRan = "snippet"
            let write = await guardedInsert(snippetReplacement)
            if write.cancelled { return abortCancelledSession(stage: "injecting") }
            if let refusal = write.refusal {
                recordRefusal(refusal)
            } else if let token = write.token {
                injectMethod = Self.methodString(token)
            }
        } else if rawText.isEmpty {
            // The whole utterance was the "press enter" command — nothing to
            // insert; the Return below is the entire action.
        } else if effectiveTier == .raw {
            // Tier 0: raw stands, no cleanup stage.
            syncCleanupEngine = "raw"
            cleanupEngineRan = "raw"
            let write = await guardedInsert(insertRawText)
            if write.cancelled { return abortCancelledSession(stage: "injecting") }
            if let refusal = write.refusal {
                recordRefusal(refusal)
            } else if let token = write.token {
                settledToken = token
                settledFinalText = token.text
                injectMethod = Self.methodString(token)
            }
        } else if pressEnter {
            // Return must land after the FINAL text: the detached AX replace
            // would race the keystroke (a chat message would send, then get
            // edited), so wait for clean here even on AX targets.
            let cleaner = cleaners.cleaner(for: effectiveTier)
            let outcome = await cleanForPaste(cleaner, tier: effectiveTier, text: cleanupInput, contexts: contexts)
            if let outcome {
                syncCleanupEngine = outcome.engine
                let fitted = fitToField(outcome.text)
                if fitted != rawText { syncCleanText = fitted }
            }
            cleanupEngineRan = outcome?.engine ?? "raw"
            let final = outcome.map { fitToField($0.text) } ?? insertRawText
            // Cleanup just ran (up to the pre-paste ceiling) — the guard and the
            // cancellation check are both re-run inside `guardedInsert`.
            let write = await guardedInsert(final)
            if write.cancelled { return abortCancelledSession(stage: "injecting") }
            if let refusal = write.refusal {
                recordRefusal(refusal)
            } else if let token = write.token {
                settledToken = token
                settledFinalText = token.text
                injectMethod = Self.methodString(token)
            }
        } else {
            let direct = await guardedInsert(insertRawText, direct: true)
            if direct.cancelled { return abortCancelledSession(stage: "injecting") }
            if let refusal = direct.refusal {
                // The guard refused the write (focus moved between the verdict
                // above and this instant) — nothing was typed, and there is no
                // fallback path to try: a paste would land in the same wrong place.
                recordRefusal(refusal)
            } else if let token = direct.token {
                // The AX write landed VERIFIED — raw is on screen (latency bar);
                // replace with cleaned text after cleanup, detached from the HUD
                // state. Routing on the actual insert (not a capability probe)
                // matters: Chrome claims writable AX selection but silently drops
                // writes, which previously pasted raw here and lost the cleanup.
                let cleaner = cleaners.cleaner(for: effectiveTier)
                let detachedContexts = contexts
                // Only the detached AX path rescores: it already replaces in place, so
                // the deep-vocabulary pass and the cleanup share one final replacement
                // (never a second one, never any paste-path cost). rescoreTimings is
                // nil unless the feature is on and this was a Parakeet utterance.
                let rescoreSamples = rescoreTimings != nil ? clip.samples : []
                let tier = effectiveTier
                injectMethod = Self.methodString(token)
                cleanupEngineRan = "detached"
                let detachedCleanupInput = cleanupInput
                Task { [weak self] in
                    await self?.runCleanupAndReplace(
                        token: token, rawText: rawText, insertedRawText: insertRawText,
                        cleanupText: detachedCleanupInput, fitToField: fitToField,
                        cleaner: cleaner, tier: tier,
                        contexts: detachedContexts, historyTimestamp: historyTimestamp,
                        rescoreSamples: rescoreSamples, rescoreTimings: rescoreTimings
                    )
                }
            } else {
                // No verified in-place target (a paste would be needed): wait-for-
                // clean before inserting (deliberate PRD deviation; select-back is
                // unsafe here). Race the cleaner against a 2 s clock; on timeout/
                // failure inject raw — and say so.
                let cleaner = cleaners.cleaner(for: effectiveTier)
                let outcome = await cleanForPaste(cleaner, tier: effectiveTier, text: cleanupInput, contexts: contexts)
                if let outcome {
                    syncCleanupEngine = outcome.engine
                    let fitted = fitToField(outcome.text)
                    if fitted != rawText { syncCleanText = fitted }
                }
                cleanupEngineRan = outcome?.engine ?? "raw"
                let final = outcome.map { fitToField($0.text) } ?? insertRawText
                let write = await guardedInsert(final)
                if write.cancelled { return abortCancelledSession(stage: "injecting") }
                if let refusal = write.refusal {
                    recordRefusal(refusal)
                } else if let token = write.token {
                    settledToken = token
                    settledFinalText = token.text
                    injectMethod = Self.methodString(token)
                }
            }
        }

        // The Return is the most destructive write of all (it sends the message)
        // and the furthest in time from the first verdict, so it gets its own
        // fresh check rather than riding on the one the text write used.
        if pressEnter, !focusLost {
            // A pasted transcript is only "posted" until the target reads the
            // pasteboard; Return into a target that ignored the paste submits
            // an empty field. confirmedLanding is bounded by the restore
            // ceiling, so this waits at most ~500 ms and usually tens of ms.
            // (A bare "press enter" utterance has no token — Return is the
            // whole action and fires on the focus verdict alone.)
            let landing = await settledToken?.confirmedLanding()
            if landing == .posted || landing == .notPosted {
                noteContinuation.yield("Paste may not have landed — Return not sent")
            } else {
                let returnVerdict = await focusVerdict()
                if returnVerdict.lost {
                    noteContinuation.yield("Focus moved — Return not sent")
                } else {
                    await injector.pressReturn()
                }
            }
        }

        let afterInject = ContinuousClock.now
        let summary = recordLatency(
            captureClose: t0.duration(to: afterCapture),
            transcribe: afterCapture.duration(to: afterTranscribe),
            cleanup: pasteCleanupElapsed,
            inject: afterTranscribe.duration(to: afterInject),
            total: t0.duration(to: afterInject)
        )

        // Content-free per-dictation summary for diagnostics export: which
        // engine/tier ran, how the text landed, and total latency. Never any
        // transcript text — only ids, counts, and the resolved routing.
        logger.notice("""
            dictation summary — stt: \(Self.engineString(self.transcriber.lastRunID), privacy: .public), \
            clip-ms: \(Int((clip.duration * 1000).rounded()), privacy: .public), \
            tier: \(Self.tierString(effectiveTier), privacy: .public), \
            cleanup-ran: \(cleanupEngineRan, privacy: .public), \
            inject: \(injectMethod, privacy: .public), \
            latency-ms: \(summary.totalMs, format: .fixed(precision: 1), privacy: .public), \
            stt-ms: \(summary.transcribeMs, format: .fixed(precision: 1), privacy: .public), \
            cleanup-ms: \(summary.cleanupMs, format: .fixed(precision: 1), privacy: .public), \
            inject-ms: \(summary.injectMs, format: .fixed(precision: 1), privacy: .public)
            """)

        // A bare "press enter" (no remaining text, no snippet) inserts nothing —
        // don't record an empty history row for it.
        if snippetReplacement != nil || !rawText.isEmpty {
            emitHistory(
                timestamp: historyTimestamp,
                rawText: rawText,
                cleanText: syncCleanText,
                cleanupEngine: syncCleanupEngine,
                cleanupFailure: pasteCleanupFailure,
                modeID: setup.mode.id,
                durationSec: clip.duration,
                latencyMs: summary.totalMs,
                stages: summary,
                clip: clip
            )
        }

        // Off the latency path now: let the app layer start the correction
        // watcher for a synchronous AX-verified insertion. No-op unless the
        // feature is wired and the insertion landed via AX.
        if let settledToken, let settledFinalText {
            fireCorrectionSettled(settledToken, finalText: settledFinalText)
        }

        phase = .idle
        publish(.idle)
    }

    // MARK: - Interruption model (WS1)

    /// Long-lived consumer of `capture.interruptions` (same shape as the levels
    /// consumer: an `AsyncStream` is single-consumer, so re-iterating it per
    /// dictation would starve the 2nd+ session).
    private func startInterruptionForwarding() {
        guard interruptionsTask == nil else { return }
        interruptionsTask = Task { [capture, weak self] in
            for await interruption in capture.interruptions {
                if Task.isCancelled { break }
                await self?.handleCaptureInterruption(interruption)
            }
        }
    }

    /// Record an interruption for the current session and, when it means capture
    /// can't continue (`finalizesUtterance`), finish the utterance at THIS
    /// boundary — the whole point of WS1: never let a stolen mic pad the clip
    /// with silence the transcriber will then drop. Nothing is discarded; the
    /// samples captured so far go through the normal pipeline, plus a note.
    private func handleCaptureInterruption(_ interruption: CaptureInterruption) async {
        guard phase == .recording else { return }
        if sessionInterruption == nil { sessionInterruption = interruption }
        logger.notice("""
            capture interrupted (\(interruption.reason.rawValue, privacy: .public)) \
            \(interruption.reason.finalizesUtterance ? "— finalizing at the boundary" : "— recording continues", privacy: .public)
            """)
        guard interruption.reason.finalizesUtterance else { return }
        let permissionLost = interruption.reason == .permissionLost
        switch sessionKind {
        case .dictation: await finishRecording()
        case .command: await finishCommand()
        }
        // Last note wins in the menu bar, so this goes AFTER the finalize: without
        // Accessibility the insertion can't reach the target app, and the generic
        // "text may be incomplete" note would leave the user hunting for text that
        // was never pasted. Named explicitly so the remedy is obvious.
        if permissionLost {
            noteContinuation.yield(Self.permissionLostNote)
        }
    }

    /// What the finalize step decided about a captured clip.
    private struct Finalization {
        /// The audio that goes to STT (trimmed, if anything was trimmed).
        var clip: AudioClip
        /// Any interruption signal fired → the user gets the incomplete-text note.
        var interrupted: Bool
        /// Dead tail removed before STT.
        var trimmed: TimeInterval
        /// The session ended because capture hit its hard cap. Interrupted, yes,
        /// but by a designed limit — so it gets its own notice (P1-2b).
        var capReached = false
    }

    /// The note for an interrupted finalize. The 2-minute cap is a limit, not a
    /// mic fault, so it must never surface as "Mic interrupted".
    private static func interruptedNote(for finalization: Finalization) -> String {
        finalization.capReached ? capReachedNote : interruptedNote
    }

    /// The ONE place a finalized clip is decided. Five independent signals
    /// converge here:
    ///
    /// 1. `sessionInterruption` — hotkey tap stalled mid-hold, or capture failed
    ///    to restart (both already finalized the session; this is the record).
    /// 2. `clip.interruption` — `AVAudioEngineConfigurationChange` during capture
    ///    (restart preserved the recording, so the marker is all that's left).
    /// 3. `clip.tapStalled` — wall-clock ≫ sample duration: the tap stopped
    ///    delivering with NO silent tail to detect (samples just stop).
    /// 4. `TrailingSilenceAnalyzer` (WS1) — "energy early, long dead tail": the
    ///    speech-then-silence clip an interruption leaves behind. Trims the DEAD
    ///    tail, and is the only signal that also raises the interruption note.
    /// 5. `VadClipTrimmer` over a Silero scan (WS2) — trims the QUIET head and
    ///    tail a human leaves around an utterance. See `vadTrim`.
    ///
    /// Signals 1–4 are a pure decision + one O(n) prefix copy: no I/O, no locks,
    /// nothing that can block the fn-up→paste path. On a clean clip the analyzer
    /// finds nothing to trim and they return the input unchanged.
    ///
    /// Signal 5 is the one step here that isn't pure, so it is gated and bounded
    /// (short clips and a non-resident model skip it outright, before any await)
    /// and it may only ever shrink pauses, never veto an utterance.
    private func resolveFinalization(_ clip: AudioClip) async -> Finalization {
        var interrupted = false
        var reasons: [String] = []

        if let session = sessionInterruption {
            interrupted = true
            reasons.append(session.reason.rawValue)
        }
        if let marker = clip.interruption, marker.reason != sessionInterruption?.reason {
            interrupted = true
            reasons.append(marker.reason.rawValue)
        }
        // The cap is its own reason, never "stalledTap": at the cap the sample
        // count is pinned by design, which the stalled-tap ratio would otherwise
        // read as a dying microphone (P1-2c). `AudioClip.tapStalled` already
        // stands down for a capped clip; this names what actually happened.
        let capReached = clip.capReached || sessionInterruption?.reason == .capReached
        if capReached {
            interrupted = true
            if sessionInterruption?.reason != .capReached { reasons.append("capReached") }
        }
        if clip.tapStalled {
            interrupted = true
            reasons.append("stalledTap")
        }

        var working = clip
        var trimmed: TimeInterval = 0
        if let trace = clip.rms {
            let verdict = TrailingSilenceAnalyzer.analyze(trace, configuration: trailingSilenceConfiguration)
            if verdict.suspectsInterruption {
                interrupted = true
                reasons.append("deadTail")
            }
            if let keep = verdict.keepSamples, keep < working.samples.count {
                let before = working.duration
                working = working.trimmed(toSampleCount: keep)
                trimmed = max(0, before - working.duration)
            }
        }

        // WS2: VAD trim of the quiet head/tail, composed on top of the dead-tail
        // trim above (which already handled the digital-silence case, so the VAD
        // never sees a stolen mic's zeros).
        let vad = await vadTrim(working)
        if vad.trimmed > 0 {
            working = vad.clip
            trimmed += vad.trimmed
            reasons.append("vad")
        }

        // Content-free: reasons, durations and trimmed length only.
        if interrupted || trimmed > 0 {
            logger.notice("""
                capture finalize — interrupted: \(interrupted, privacy: .public) \
                [\(reasons.joined(separator: ","), privacy: .public)], \
                trimmed-ms: \(Int((trimmed * 1000).rounded()), privacy: .public), \
                kept-ms: \(Int((working.duration * 1000).rounded()), privacy: .public), \
                wall-ms: \(Int(((clip.wallDuration ?? 0) * 1000).rounded()), privacy: .public)
                """)
        }
        return Finalization(
            clip: working, interrupted: interrupted, trimmed: trimmed, capReached: capReached
        )
    }

    /// VAD trim of a finalized clip (WS2), for both push-to-talk and hands-free.
    ///
    /// Why this is safe on the fn-up→paste path:
    /// - **Bounded work.** Silero runs on 4096-sample (256 ms) chunks, so the scan
    ///   is ~4 CoreML inferences per second of audio and scales linearly. Measured
    ///   on the M3 Air (`VadClipTrimTests.liveScanLatency`): **3.5 ms for a 5 s
    ///   clip, 8.3 ms for 11.4 s** (≈0.73 ms per second of audio). The same 11.4 s
    ///   real-speech clip lost 1.60 s of head and 1.72 s of tail — 29 % less audio
    ///   for STT to decode. It pays for itself by an order of magnitude; that
    ///   measurement is why the default is ON.
    /// - **Never a cold load.** `available()` reports whether the model is already
    ///   resident and never loads one. Not resident (VAD download pending, load
    ///   failed, no endpointer wired) ⇒ skip, don't wait.
    /// - **Short clips skip entirely**, before any await: under 2 s there is
    ///   nothing worth cutting, and that's the latency-sensitive quick utterance.
    /// - **A failure is a no-op** — `scanSpeechRegions` returns nil, and nil means
    ///   "leave the clip as captured".
    ///
    /// Returns the (possibly identical) clip plus how much was removed.
    private func vadTrim(_ clip: AudioClip) async -> (clip: AudioClip, trimmed: TimeInterval) {
        let configuration = vadTrimConfiguration
        guard vadTrimEnabled,
              let endpointer,
              VadClipTrimmer.isWorthScanning(
                  durationSeconds: clip.duration, configuration: configuration
              ),
              await endpointer.available()
        else { return (clip, 0) }

        let started = ContinuousClock.now
        let state = signposter.beginInterval("vad_trim")
        let regions = await endpointer.scanSpeechRegions(clip.samples)
        signposter.endInterval("vad_trim", state)
        guard let regions else { return (clip, 0) }

        let verdict = VadClipTrimmer.decide(
            regions: regions,
            sampleCount: clip.samples.count,
            sampleRate: clip.sampleRate,
            configuration: configuration,
            // Enables the audible guard: a quiet word the VAD scored as silence
            // is still kept (audit U7). Scans only the head/tail about to be cut,
            // and stops at the first real gap.
            samples: clip.samples
        )
        let scanMs = started.duration(to: .now).milliseconds
        // Content-free: how long the scan took and how much air it removed. Logged
        // for every scan (not just trims) so the paste-path cost stays auditable in
        // the diagnostics export.
        logger.info("""
            vad trim — scan-ms: \(scanMs, format: .fixed(precision: 1), privacy: .public), \
            regions: \(regions.count, privacy: .public), \
            head-ms: \(Int((verdict.headTrimmed * 1000).rounded()), privacy: .public), \
            tail-ms: \(Int((verdict.tailTrimmed * 1000).rounded()), privacy: .public)
            """)

        guard let keep = verdict.keepRange else { return (clip, 0) }
        let trimmedClip = clip.trimmed(toSampleRange: keep)
        return (trimmedClip, max(0, clip.duration - trimmedClip.duration))
    }

    /// VAD-trim configuration for the active mode, with both pads floored at the
    /// current VAD speech padding — the same floor the dead-tail trim uses, so the
    /// two never disagree about how much air to keep.
    private var vadTrimConfiguration: VadClipTrimmer.Configuration {
        VadClipTrimmer.Configuration.default.withPaddingFloor(
            WhisperModeTuning.forWhisperMode(whisperNormalizationEnabled).vadSpeechPadding
        )
    }

    /// Dead-tail configuration for the active mode. The keep-padding floor is the
    /// current VAD speech padding, so a trim never keeps less tail than the VAD
    /// path would (`whisperNormalizationEnabled` mirrors whisper mode — both are
    /// pushed together by `applyWhisperTuning`).
    private var trailingSilenceConfiguration: TrailingSilenceAnalyzer.Configuration {
        TrailingSilenceAnalyzer.Configuration.default.withPaddingFloor(
            WhisperModeTuning.forWhisperMode(whisperNormalizationEnabled).vadSpeechPadding
        )
    }

    // MARK: - Voice Command Mode

    /// Command-mode finish path. Reuses capture + STT exactly (same warm
    /// engines), then makes ONE LLM call (per the active cleanup tier) over the
    /// spoken instruction and the AX selection: replace the selection, or insert
    /// at the cursor when nothing is selected. Deliberately slower than dictation
    /// (an LLM round-trip) but entirely OFF the dictation Fn-up→paste path
    /// (latency invariant §6). A failed LLM call, an empty result, or a raw tier
    /// leaves the user's selection untouched and surfaces a failure note.
    private func finishCommand() async {
        guard phase == .recording, sessionKind == .command else { return }
        stopHandsFree()

        // Same single finalize decision as dictation (a stolen mic truncates a
        // spoken command just as badly), then the command pipeline proceeds.
        let finalization = await resolveFinalization(capture.stop())
        let clip = finalization.clip
        if finalization.interrupted { noteContinuation.yield(Self.interruptedNote(for: finalization)) }
        phase = .transcribing
        publish(.processing)

        guard let commandRunner else {
            finishCommandIdle(note: "Command mode isn't available")
            return
        }
        guard !clip.isEmpty else {
            phase = .idle
            publish(.idle)
            return
        }

        if honorCancelIfRequested() { return }

        let instruction: String
        do {
            instruction = try await transcriber.transcribe(clip, hint: hint)
        } catch {
            logger.error("command transcription failed: \(error.localizedDescription, privacy: .public)")
            finishCommandIdle(note: "Couldn't hear the command")
            return
        }
        if honorCancelIfRequested() { return }
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // Nothing said — quietly return to idle (nothing destructive).
            phase = .idle
            publish(.idle)
            return
        }

        // Resolve the tier (override or resolved mode). Raw has no LLM to run:
        // refuse and do nothing destructive (no selection read, no insert).
        let setup = await resolvedSetup()
        if honorCancelIfRequested() { return }
        let tier = tierOverride ?? setup.mode.cleanupTier
        if tier == .raw {
            finishCommandIdle(note: "Command mode needs a cleanup model")
            return
        }

        // Same captured-target guard as dictation: a command rewrites the text of
        // the app (and window) the user spoke to, so refuse (nothing destructive)
        // rather than rewrite a selection in whatever grabbed focus meanwhile.
        if await capturedTargetLost() {
            finishCommandIdle(note: "Focus moved to another app — command not applied")
            return
        }

        // Read the selection BEFORE the LLM call so any failure leaves it as-is.
        // nil = no readable selection → generate text at the cursor.
        let selection = await injector.readSelection()
        if honorCancelIfRequested() { return }

        let outcome: CommandOutcome
        do {
            outcome = try await commandRunner.run(
                instruction: instruction, selection: selection?.text, tier: tier
            )
        } catch {
            logger.error("command run failed: \(error.localizedDescription, privacy: .public)")
            finishCommandIdle(note: "Command failed — selection left unchanged")
            return
        }
        // Surface any degrade marker (e.g. cloud outage served on-device) without
        // blocking the write.
        if let degradeNote = outcome.note { noteContinuation.yield(degradeNote) }
        let result = outcome.text

        phase = .injecting
        // The LLM call above can take seconds — the pre-call verdict is stale by
        // now, so re-check before touching the user's document (same rule as the
        // dictation write path).
        if await capturedTargetLost() {
            finishCommandIdle(note: "Focus moved to another app — command not applied")
            return
        }
        // Last chance to honor a cancel: the LLM round trip above is the longest
        // await in a command session, and rewriting a selection is destructive.
        if honorCancelIfRequested() { return }
        if let selection, !selection.text.isEmpty {
            // Rewrite. When the model echoed the selection unchanged (its
            // "instruction unclear" fallback), there's nothing to write.
            guard result != selection.text else {
                phase = .idle
                publish(.idle)
                return
            }
            switch await injector.replaceSelectionOutcome(selection, with: result) {
            case .replaced:
                commitWrite()
            case .anchorStale:
                // The selection moved while the model ran — writing now would
                // paste over whatever is selected TODAY, so nothing was written.
                noteContinuation.yield("Selection changed — command result not applied")
            case .failed:
                noteContinuation.yield("Couldn't replace the selection")
            }
        } else {
            // Generate at the cursor via the shared verified-insert path.
            if await insertRaw(result) != nil { commitWrite() }
        }

        phase = .idle
        publish(.idle)
    }

    /// Return to idle with a status note (command failure/refusal surface). The
    /// selection is never modified before this is called on a failure path.
    private func finishCommandIdle(note: String) {
        noteContinuation.yield(note)
        phase = .idle
        publish(.idle)
    }

    /// Append a completed dictation to history via the detached sink (off the
    /// paste path; no-op when no sink is wired). Never logs transcript content.
    private func emitHistory(
        timestamp: Date,
        rawText: String,
        cleanText: String?,
        cleanupEngine: String?,
        cleanupFailure: String?,
        modeID: String,
        durationSec: TimeInterval,
        latencyMs: Double,
        stages: DictationLatency,
        clip: AudioClip
    ) {
        guard let historyRecord else { return }
        let record = HistoryRecord(
            timestamp: timestamp,
            rawText: rawText,
            cleanText: cleanText,
            modeID: modeID,
            // `lastRunID`, not `id`: a cloud primary that timed out and fell
            // back to local must be recorded as the engine that actually ran.
            engine: Self.engineString(transcriber.lastRunID),
            durationMs: Int((durationSec * 1000).rounded()),
            latencyMs: Int(latencyMs.rounded()),
            audioPath: nil,
            cleanupEngine: cleanupEngine,
            transcribeMs: Int(stages.transcribeMs.rounded()),
            cleanupMs: Int(stages.cleanupMs.rounded()),
            injectMs: Int(stages.injectMs.rounded()),
            cleanupFailure: cleanupFailure,
            sttFallback: transcriber.lastFallbackReason
        )
        historyRecord(record, clip)
    }

    /// Stable engine string for the history row.
    private static func engineString(_ id: TranscriberID) -> String {
        id.historyColumn
    }

    /// Content-free label for how an insertion landed (diagnostics logging).
    private static func methodString(_ token: InsertionToken) -> String {
        switch token.method {
        case .ax: return "ax"
        case .paste: return "paste"
        }
    }

    /// Content-free label for a resolved cleanup tier (diagnostics logging).
    private static func tierString(_ tier: CleanupTier) -> String {
        switch tier {
        case .raw: return "raw"
        case .local: return "local"
        case .cloud(let slug): return "cloud:\(slug)"
        }
    }

    // MARK: - Captured-target focus guard

    /// Why a write was refused at the injection boundary (content-free).
    enum FocusVerdict: Sendable, Equatable {
        /// The captured target still holds focus — write.
        case ok
        /// Focus is in a different APP and couldn't be restored.
        case appMoved
        /// The captured app is frontmost but a different WINDOW of it has focus.
        case windowMoved

        var lost: Bool { self != .ok }

        /// User-facing status note (never any transcript content).
        var note: String {
            switch self {
            case .ok: return ""
            case .appMoved: return "Focus moved to another app — text not pasted, kept in History"
            case .windowMoved: return "Focus moved to another window — text not pasted, kept in History"
            }
        }
    }

    /// The check the injection boundary makes before writing anything: is the
    /// app — and the window — the user dictated INTO still focused? If the app
    /// moved, re-activate it (bounded, ~300 ms) and only inject once it is
    /// verifiably back; if a different window of the same app took focus, refuse
    /// the write (raising a window under the user is worse than not pasting).
    ///
    /// Costs one NSWorkspace frontmost read plus, only when a window identity was
    /// captured, one AX focused-window read bounded by a 200 ms AX messaging
    /// timeout. Nil guard (tests/headless) → never aborts.
    ///
    /// Called immediately before EVERY write and again before the synthesized
    /// Return: cleanup between them can take seconds (cold local model reload, or
    /// no timeout at all), so one verdict can't cover the whole finalize path.
    /// The *detached* cleanup replace needs no guard — `performAXReplace`
    /// re-verifies that the token's element is still focused and no-ops otherwise.
    private func focusVerdict() async -> FocusVerdict {
        guard let focusGuard else { return .ok }
        // Make sure the record-start window read has landed before the first
        // verdict. It started at fn-down and is bounded by a 200 ms AX messaging
        // timeout, so by paste time it has long finished — this await is free in
        // practice and makes the guard deterministic instead of racy for very
        // short utterances. (Actors are reentrant: the read's store hop can run.)
        await capturedTargetTask?.value
        switch await focusGuard.decide(captured: capturedTarget) {
        case .proceed:
            return .ok
        case .reactivated:
            logger.notice("focus guard: captured target re-activated before injection")
            return .ok
        case let .abort(current):
            logger.notice("""
                focus guard: write refused — reason=app-changed \
                frontmost=\(current ?? "nil", privacy: .public) \
                captured=\(self.capturedTarget?.bundleID ?? "nil", privacy: .public)
                """)
            return .appMoved
        case .abortWrongWindow:
            logger.notice("""
                focus guard: write refused — reason=window-changed \
                app=\(self.capturedTarget?.bundleID ?? "nil", privacy: .public)
                """)
            return .windowMoved
        }
    }

    /// Convenience for the paths that only need the boolean (command mode).
    private func capturedTargetLost() async -> Bool {
        await focusVerdict().lost
    }

    /// Resolve the focused WINDOW of the captured app, off the record-start path
    /// (an AX round trip; the HUD must not wait on it). Same detached shape as
    /// the field-context read: if it hasn't landed by paste time, the guard
    /// simply compares bundle IDs, exactly as it did before window identity
    /// existed. No-op without a guard or a captured app.
    private func captureTargetWindow(bundleID: String?) {
        capturedTargetSession &+= 1
        capturedTargetTask?.cancel()
        capturedTargetTask = nil
        guard let focusGuard, let bundleID else { return }
        let session = capturedTargetSession
        capturedTargetTask = Task { [weak self] in
            let target = await focusGuard.captureTarget(bundleID: bundleID)
            await self?.storeCapturedTarget(target, session: session)
        }
    }

    /// Adopt a window identity read for `session`. Dropped when the session moved
    /// on, or when the app changed under the read (the snapshot would describe a
    /// window the user never dictated into).
    private func storeCapturedTarget(_ target: CapturedTarget, session: Int) {
        guard session == capturedTargetSession,
              let current = capturedTarget, current.bundleID == target.bundleID
        else { return }
        capturedTarget = target
    }

    /// Result of a write that went through the focus guard.
    private struct GuardedWrite {
        /// Non-nil when the guard REFUSED the write — nothing was written, and
        /// the caller books `aborted-focus` + the verdict's note.
        var refusal: FocusVerdict?
        /// The insertion token when text landed; nil when the guard refused or
        /// the injector didn't take the write.
        var token: InsertionToken?
        /// The user cancelled before the write — nothing was written and the
        /// caller must abandon the session entirely (P1-3).
        var cancelled = false
    }

    /// Revalidate the captured target, then write. This is the ONLY way the
    /// finalize path inserts text: the guard runs immediately before the write,
    /// never before a cleanup stage that can take seconds.
    ///
    /// It is also the last point at which a cancel can still change the outcome,
    /// so the cancellation check sits here, immediately before the write and
    /// again after the focus verdict's await. Once the injector has taken the
    /// text, `commitWrite` closes the window.
    private func guardedInsert(_ text: String, direct: Bool = false) async -> GuardedWrite {
        if cancelRequested, !writeCommitted { return GuardedWrite(cancelled: true) }
        let verdict = await focusVerdict()
        if cancelRequested, !writeCommitted { return GuardedWrite(cancelled: true) }
        guard !verdict.lost else { return GuardedWrite(refusal: verdict) }
        let token = direct ? await insertDirectRaw(text) : await insertRaw(text)
        if token != nil { commitWrite() }
        return GuardedWrite(token: token)
    }

    /// AX-verified in-place insert attempt (nil = nothing inserted, caller
    /// should wait-for-clean). Failures degrade to nil, never wedge.
    private func insertDirectRaw(_ text: String) async -> InsertionToken? {
        do {
            return try await injector.insertDirect(text)
        } catch {
            logger.error("direct injection failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Insert text, swallowing failures so injection never wedges the state
    /// machine. Returns the token on success.
    @discardableResult
    private func insertRaw(_ text: String) async -> InsertionToken? {
        do {
            return try await injector.insert(text)
        } catch {
            logger.error("injection failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Esc, `skylark://record/cancel`, or a trigger+key chord. Cancel is honored
    /// for the WHOLE session, not just while the mic is open (P1-3):
    ///
    /// - `.recording` — the original path: drop the audio, nothing was decoded.
    /// - `.transcribing` / `.injecting` — the ~180 ms local (350–680 ms cloud)
    ///   processing window. The request is recorded and the finalize path honors
    ///   it at its next checkpoint, tearing the session down with no injection
    ///   and no history row.
    /// - after the text has landed (`writeCommitted`) — nothing to undo: report
    ///   it instead of pretending, and let the session finish normally.
    /// - `.idle` with a write inside `lateCancelWindow` — the session already
    ///   finished; same honest answer rather than a silent drop.
    private func cancelRecording() {
        switch phase {
        case .idle:
            guard let landed = lastWriteCommittedAt,
                  landed.duration(to: ContinuousClock.now) <= lateCancelWindow
            else {
                logger.notice("cancel ignored — nothing in progress")
                return
            }
            logger.notice("cancel arrived after the dictation finished — text already inserted")
            noteContinuation.yield(Self.cancelTooLateNote)
            return
        case .recording:
            cancelDuringRecording()
        case .transcribing, .injecting:
            guard !writeCommitted else {
                logger.notice("cancel ignored — text already inserted")
                noteContinuation.yield(Self.cancelTooLateNote)
                return
            }
            cancelRequested = true
            logger.notice("cancel requested during \(Self.stageString(self.phase), privacy: .public)")
        }
    }

    /// Content-free label for the stage a cancel landed in.
    private static func stageString(_ phase: Phase) -> String {
        switch phase {
        case .idle: return "idle"
        case .recording: return "recording"
        case .transcribing: return "transcribing"
        case .injecting: return "injecting"
        }
    }

    /// Tear down everything a session accumulated, without touching `phase` or
    /// the capture device. Shared by the recording-phase cancel (which also
    /// stops capture) and the processing-phase cancel (where capture is already
    /// closed and the clip is in flight).
    private func teardownSessionState() {
        setupTask?.cancel()
        setupTask = nil
        sessionSetup = nil
        // Drop any in-flight/late field-context read (bump the session so a
        // completing read is ignored) and clear the captured value.
        fieldContextSession &+= 1
        fieldContextTask?.cancel()
        fieldContextTask = nil
        capturedFieldContext = nil
        capturedTargetSession &+= 1
        capturedTargetTask?.cancel()
        capturedTargetTask = nil
        capturedTarget = nil
        sessionInterruption = nil
    }

    /// A cancel that arrived while the mic was still open: nothing was decoded,
    /// so the audio is simply dropped.
    private func cancelDuringRecording() {
        if isHandsFree { handsFreeEndedContinuation.yield(()) }
        stopHandsFree()
        teardownSessionState()
        cancelRequested = false
        _ = capture.stop() // discard audio
        phase = .idle
        publish(.idle)
    }

    /// Honor a cancel that landed mid-processing. Same teardown as a cancel
    /// during recording, minus the capture stop (already closed): no injection,
    /// no history row, no latency sample — the session never happened. Silent,
    /// exactly like the recording-phase cancel; the HUD dropping back to idle is
    /// the feedback.
    private func abortCancelledSession(stage: String) {
        logger.notice("dictation cancelled during \(stage, privacy: .public)")
        teardownSessionState()
        cancelRequested = false
        phase = .idle
        publish(.idle)
    }

    /// Checkpoint for the finalize paths: honor a pending cancel, or carry on.
    /// Called after every await that can span the processing window and
    /// immediately before every write (`guardedInsert`).
    private func honorCancelIfRequested() -> Bool {
        guard cancelRequested, !writeCommitted else { return false }
        abortCancelledSession(stage: Self.stageString(phase))
        return true
    }

    /// The write just landed. Anything a cancel could still have prevented is
    /// now on screen, so a request that raced the write is answered honestly
    /// rather than tearing down a session whose text the user can see.
    private func commitWrite() {
        writeCommitted = true
        lastWriteCommittedAt = ContinuousClock.now
        guard cancelRequested else { return }
        cancelRequested = false
        logger.notice("cancel arrived during the write — text already inserted")
        noteContinuation.yield(Self.cancelTooLateNote)
    }

    // MARK: - Cleanup / mode setup

    /// Everything resolved at dictation start, consumed at paste time.
    struct SessionSetup {
        let mode: DictationMode
        let context: CleanupContext
        let corrector: DictionaryCorrector
        let snippets: [SnippetRecord]
        /// The dictionary as loaded, kept so the cloud-bound term list can be
        /// filtered against the transcript (P1-6). `context.dictionaryTerms`
        /// remains the FULL phrase list — that's what local cleanup gets.
        let entries: [DictionaryEntry]
    }

    /// The cleanup contexts for one utterance.
    ///
    /// `primary` goes to the resolved tier's cleaner; `local` goes to any
    /// on-device fallback. They differ in exactly one field — the dictionary
    /// terms — and only when the primary tier is CLOUD.
    private struct CleanupContexts: Sendable {
        let primary: CleanupContext
        let local: CleanupContext
    }

    /// Build the context pair for this utterance. Local and raw tiers reuse the
    /// same context for both slots (no filtering: nothing leaves the machine).
    /// A cloud tier gets a transcript-filtered dictionary — see
    /// `DictionaryRelevance`; an empty result means no dictionary line at all.
    ///
    /// The filter runs ON the latency path (it gates the cloud request, so it
    /// cannot be deferred) and is deliberately cheap: one tokenization of the
    /// transcript plus length-bucketed fuzzy lookups.
    private func cleanupContexts(
        _ context: CleanupContext, entries: [DictionaryEntry], tier: CleanupTier, transcript: String
    ) -> CleanupContexts {
        guard case .cloud = tier, !entries.isEmpty else {
            return CleanupContexts(primary: context, local: context)
        }
        let relevant = DictionaryRelevance.relevantPhrases(entries: entries, transcript: transcript)
        // Content-free: counts only, never the terms themselves.
        logger.info("""
            cloud dictionary filter — sent: \(relevant.count, privacy: .public) \
            of \(entries.count, privacy: .public)
            """)
        return CleanupContexts(primary: context.withDictionaryTerms(relevant), local: context)
    }

    /// Resolve mode + dictionary + snippets off the paste path (compiles
    /// correction regexes here, not on the latency path). Runs during recording
    /// via `setupTask`.
    private static func buildSetup(
        bundleID: String?,
        modeProvider: any ModeProviding,
        dictionary: any DictionaryProviding,
        snippets snippetProvider: (@Sendable () async -> [SnippetRecord])?,
        intensity: CleanupIntensity,
        translateTo: String?
    ) async -> SessionSetup {
        let modes = (try? await modeProvider.modes()) ?? []
        let mode = ModeResolver.resolve(bundleID: bundleID, modes: modes)
        let entries = (try? await dictionary.entries()) ?? []
        let context = CleanupContext(
            targetAppBundleID: bundleID,
            registerHint: mode.registerHint,
            // Every correct-spelling phrase is protected during recognition.
            dictionaryTerms: entries.map(\.phrase),
            intensity: intensity,
            translateTo: translateTo,
            // The resolved mode's standing instruction (schema v6). Sanitized
            // at the model seam, so an empty one leaves the prompt untouched.
            customInstruction: mode.sanitizedCustomPrompt
        )
        let corrector = DictionaryCorrector(entries: entries)
        let snippets = await snippetProvider?() ?? []
        return SessionSetup(mode: mode, context: context, corrector: corrector, snippets: snippets, entries: entries)
    }

    /// The setup for the active session — the prepared one if ready, else built
    /// inline (very short utterances that finish before `setupTask`).
    private func resolvedSetup() async -> SessionSetup {
        if let sessionSetup { return sessionSetup }
        let setup: SessionSetup
        if let setupTask {
            setup = await setupTask.value
        } else {
            setup = await Self.buildSetup(bundleID: frontmostBundleID(), modeProvider: modeProvider, dictionary: dictionary, snippets: snippetProvider, intensity: cleanupIntensity, translateTo: translateTo)
        }
        sessionSetup = setup
        return setup
    }

    /// Run the cleaner on `cleanupText` (capped at the cleanup timeout) and, on
    /// a changed result, replace the AX-inserted range in place. A slow cloud
    /// degrades to local cleanup; if even that yields nothing, raw stands and a
    /// note says so (no longer a silent keep).
    ///
    /// `rawText` is what is ON SCREEN (and what history records) — the
    /// pre-repair transcript. `cleanupText` is the boundary-repaired text the
    /// cleaner actually sees. The two differ whenever the recogniser invented a
    /// sentence break, and the no-op check below compares against `rawText`
    /// because that is what a replace would be replacing.
    private func runCleanupAndReplace(
        token: InsertionToken,
        rawText: String,
        insertedRawText: String,
        cleanupText: String,
        fitToField: @Sendable (String) -> String,
        cleaner: any Cleaner,
        tier: CleanupTier,
        contexts: CleanupContexts,
        historyTimestamp: Date,
        rescoreSamples: [Float] = [],
        rescoreTimings: [TranscriptTiming]? = nil
    ) async {
        // Deep-vocabulary pass (optional; detached, off the paste path). Rescore
        // the raw text FIRST, then feed the (possibly corrected) text to cleanup.
        // Any failure returns nil → we keep rawText (optional-stage invariant).
        // The rescorer's word timings align to the PRE-repair transcript, so it
        // gets `rawText` and its result is boundary-repaired afterwards;
        // `cleanupText` is that same repair already applied to `rawText`.
        var sourceText = cleanupText
        if let rescorer, let rescoreTimings, !rescoreSamples.isEmpty,
           let rescored = await rescorer.rescore(rawText: rawText, samples: rescoreSamples, timings: rescoreTimings) {
            sourceText = SentenceBoundaryRepair.repair(rescored)
        }

        // Too short to be worth a generation — the deterministic result is both
        // faster and safer than letting a model invent structure around it.
        var outcome = shortTranscriptOutcome(sourceText, context: contexts.primary)
        // The DETACHED path is the one place "Off" still means unbounded, and the
        // one place the user's cleanup timeout applies as written: the raw text
        // is already on screen, so a long cleanup delays nothing the user is
        // waiting for. (Contrast `cleanForPaste`, bounded by `prePasteBound`.)
        var primary: CleanAttempt?
        if outcome == nil {
            let attempt = await cleanAttempt(cleaner, sourceText, context: contexts.primary, cap: cleanupTimeout)
            primary = attempt
            outcome = attempt.outcome
        }
        if outcome == nil {
            // Cloud too slow → degrade to local cleanup (it replaces the on-screen
            // raw in place) instead of leaving raw silently.
            if let rescue = await localFallbackAfterTimeout(sourceText, context: contexts.local, timedOutTier: tier) {
                noteContinuation.yield(rescue.note)
                outcome = rescue.outcome
            }
        }
        let failure = primary?.failureLabel
        guard let outcome else {
            if case .failed(let reason) = primary {
                logger.notice("cleanup degraded: failed (\(reason, privacy: .public))→raw kept (tier \(Self.tierString(tier), privacy: .public))")
                noteContinuation.yield(Self.cleanupFailedNote)
            } else {
                logger.notice("cleanup degraded: timeout→raw kept (tier \(Self.tierString(tier), privacy: .public))")
                noteContinuation.yield("Cleanup didn't finish in time — raw text kept")
            }
            emitHistoryUpdate(timestamp: historyTimestamp, cleanText: nil, cleanupFailure: failure)
            fireCorrectionSettled(token, finalText: token.text)
            return
        }
        let finalText = fitToField(outcome.text)
        guard finalText != insertedRawText else {
            emitHistoryUpdate(
                timestamp: historyTimestamp, cleanText: nil, cleanupEngine: outcome.engine, cleanupFailure: failure
            )
            // Cleanup was a no-op: raw stands on screen — watch that.
            fireCorrectionSettled(token, finalText: token.text)
            return
        }
        do {
            try await injector.replace(token, with: finalText)
            // Replace succeeded — record the clean text against this dictation.
            emitHistoryUpdate(
                timestamp: historyTimestamp, cleanText: finalText, cleanupEngine: outcome.engine, cleanupFailure: failure
            )
            // The cleaned text (with the same leading separator the replace
            // re-applied) is what now sits on screen — watch that.
            fireCorrectionSettled(token, finalText: token.leadingSeparator + finalText)
        } catch {
            logger.notice("cleanup replace skipped: \(error.localizedDescription, privacy: .public)")
            // The cleaned text exists but can't be applied here — say so
            // instead of silently leaving raw (the user picked a cleanup tier).
            noteContinuation.yield("This app doesn't support in-place cleanup — raw text kept")
            emitHistoryUpdate(
                timestamp: historyTimestamp, cleanText: nil, cleanupFailure: "app refused the in-place replacement"
            )
            // Raw still stands on screen — watch that.
            fireCorrectionSettled(token, finalText: token.text)
        }
    }

    /// Emit a clean-text update for a previously-recorded dictation (matched by
    /// timestamp in the sink). Off the paste path; no-op without a sink.
    private func emitHistoryUpdate(
        timestamp: Date, cleanText: String?, cleanupEngine: String? = nil, cleanupFailure: String? = nil
    ) {
        guard let historyUpdate else { return }
        historyUpdate(HistoryRecord(
            timestamp: timestamp,
            rawText: "",
            cleanText: cleanText,
            engine: "",
            durationMs: 0,
            latencyMs: 0,
            cleanupEngine: cleanupEngine,
            cleanupFailure: cleanupFailure
        ))
    }

    /// How one cleanup attempt ended. A timeout and a failure both leave raw
    /// text standing, but they are different facts: only a timeout means the
    /// user's time budget is spent, and only a timeout is worth the "didn't
    /// finish in time" note. (A correct URL rejected by the faithfulness guard
    /// used to be reported as a timeout.)
    enum CleanAttempt: Sendable {
        case cleaned(CleanOutcome)
        case timedOut
        /// Content-free reason, for the log and the history row.
        case failed(String)

        var outcome: CleanOutcome? {
            if case .cleaned(let outcome) = self { return outcome }
            return nil
        }

        /// Fixed label for the history row; nil when the attempt succeeded.
        var failureLabel: String? {
            switch self {
            case .cleaned: return nil
            case .timedOut: return "timed out"
            case .failed(let reason): return reason
            }
        }
    }

    /// Race a cleaner against a timeout; returns the cleaned text, or nil on
    /// timeout or failure (caller keeps raw). Never throws.
    private func cleanWithTimeout(
        _ cleaner: any Cleaner,
        _ text: String,
        context: CleanupContext,
        cap: Duration?
    ) async -> CleanOutcome? {
        await cleanAttempt(cleaner, text, context: context, cap: cap).outcome
    }

    /// `cleanWithTimeout`, keeping how the attempt ended. Never throws.
    private func cleanAttempt(
        _ cleaner: any Cleaner,
        _ text: String,
        context: CleanupContext,
        cap: Duration?
    ) async -> CleanAttempt {
        guard let cap else {
            // Timeout disabled (Settings): wait for the cleaner however long it
            // takes. A failed cleaner still leaves raw standing.
            return await Self.tracked(cleaner, text, context: context)
        }
        // Unstructured tasks feeding one stream, NOT a task group: a group waits
        // for every child, so an engine slow to notice cancellation would hold
        // the paste past the cap. A cancelled caller ends the stream early.
        let (attempts, sink) = AsyncStream<CleanAttempt>.makeStream()
        let work = Task { sink.yield(await Self.tracked(cleaner, text, context: context)) }
        let clock = Task {
            guard (try? await Task.sleep(for: cap)) != nil else { return }
            sink.yield(.timedOut)
        }
        defer {
            work.cancel()
            clock.cancel()
        }
        for await attempt in attempts { return attempt }
        return .timedOut
    }

    private static func tracked(
        _ cleaner: any Cleaner, _ text: String, context: CleanupContext
    ) async -> CleanAttempt {
        do {
            return .cleaned(try await cleaner.cleanTracked(text, context: context))
        } catch is CancellationError {
            return .timedOut
        } catch {
            return .failed(failureReason(error))
        }
    }

    /// Log label for a failed cleanup. Built from the error's case only (the
    /// `unavailable` reasons are fixed strings), never from transcript text.
    static func failureReason(_ error: any Error) -> String {
        switch error {
        case CleanerError.unusableOutput: return "output rejected by the faithfulness guard"
        case CleanerError.rejected(let why): return "rejected by safety check: \(why.rawValue)"
        case CleanerError.unavailable(let reason): return "unavailable: \(reason)"
        default:
            // Domain and code, never the description (which can quote a URL).
            let ns = error as NSError
            return "error: \(type(of: error)) \(ns.domain) \(ns.code)"
        }
    }

    static let cleanupFailedNote = "Cleanup failed. Raw text kept."
    static let localModelLoadingNote = "Local cleanup model is still loading. Used Apple Intelligence this time."

    /// Recognizer output that a silent hold produces out of noise: a lone
    /// backchannel or filler word (Parakeet's "Yeah.", Whisper's "Thank you.").
    static let silenceHallucinations: Set<String> = [
        "yeah", "yea", "mm", "mmm", "hmm", "hm", "mhm", "mm-hmm", "mmhmm", "uh", "um",
        "uh-huh", "ah", "oh", "huh", "you", "thank you", "thanks", "bye",
    ]

    /// True when a push-to-talk transcript is a lone filler word AND the VAD,
    /// scanning the finalized clip now, finds no speech in it at all. The scan
    /// only runs for a filler-word transcript (a few ms of CoreML for a short
    /// clip), so real dictation never pays for it. VAD not resident or the scan
    /// failing means "keep the text", never "discard it".
    private func isSilenceHallucination(_ text: String, clip: AudioClip) async -> Bool {
        let normalized = text.lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        guard Self.silenceHallucinations.contains(normalized),
              let endpointer, await endpointer.available(),
              let regions = await endpointer.scanSpeechRegions(clip.samples)
        else { return false }
        return regions.allSatisfy { $0.endSample <= $0.startSample }
    }

    /// Cleaned text from an on-device engine standing in for the selected one,
    /// and what to tell the user. The caller shows the note, because a rescue
    /// that loses its race to the cloud must not announce itself.
    struct LocalRescue: Sendable {
        let outcome: CleanOutcome
        let note: String
    }

    /// How long a cloud cleanup runs alone before local joins it: a third of the
    /// budget, at most one second. A December 2026 diagnostics export had 33 of 38 cloud
    /// cleanups done inside a second, so most dictations never start local.
    static func cloudHeadStart(budget: Duration) -> Duration { min(.seconds(1), budget / 3) }

    private enum CleanupEvent: Sendable {
        case primary(CleanAttempt)
        case joinLocal
        case local(LocalRescue?)
        case deadline
    }

    /// Run the selected cleaner, and an on-device stand-in once it is needed,
    /// inside ONE `budget`. Local starts when the primary fails, or after
    /// `headStart` if the primary is still running; the first usable text wins.
    /// `knownFailure` skips a primary that can't run (a model not loaded yet).
    private func cleanWithinBudget(
        _ cleaner: any Cleaner, tier: CleanupTier, text: String, contexts: CleanupContexts,
        budget: Duration, headStart: Duration?, knownFailure: CleanAttempt?
    ) async -> (primary: CleanAttempt, rescue: LocalRescue?) {
        let started = ContinuousClock.now
        let (events, sink) = AsyncStream<CleanupEvent>.makeStream()
        var tasks: [Task<Void, Never>] = [Task {
            guard (try? await Task.sleep(for: budget)) != nil else { return }
            sink.yield(.deadline)
        }]
        defer { for task in tasks { task.cancel() } }
        if let knownFailure {
            sink.yield(.primary(knownFailure))
        } else {
            tasks.append(Task { sink.yield(.primary(await Self.tracked(cleaner, text, context: contexts.primary))) })
            if let headStart {
                tasks.append(Task {
                    guard (try? await Task.sleep(for: headStart)) != nil else { return }
                    sink.yield(.joinLocal)
                })
            }
        }

        var primary: CleanAttempt?
        var localStarted = false
        var localFinished = false
        for await event in events {
            switch event {
            case .primary(let attempt):
                if attempt.outcome != nil { return (attempt, nil) }
                primary = attempt
                if localFinished { return (attempt, nil) }
            case .joinLocal:
                break
            case .local(let rescue):
                if let rescue { return (primary ?? .failed("slow, local finished first"), rescue) }
                localFinished = true
                if let primary { return (primary, nil) }
            case .deadline:
                return (primary ?? .timedOut, nil)
            }
            guard !localStarted else { continue }
            localStarted = true
            let remaining = budget - started.duration(to: ContinuousClock.now)
            guard remaining >= Self.minimumFallbackRemainder else {
                if let primary { return (primary, nil) }
                localFinished = true
                continue
            }
            tasks.append(Task {
                sink.yield(.local(await self.localFallbackAfterTimeout(
                    text, context: contexts.local, timedOutTier: tier, cap: remaining,
                    skipColdModels: true, primaryWasCold: knownFailure != nil
                )))
            })
        }
        // The stream only ends early when the caller was cancelled.
        return (primary ?? .timedOut, nil)
    }

    /// After cleanup fails or times out, try the remaining on-device engines
    /// before giving up to raw. If cloud was primary, Qwen gets the first part
    /// of the budget and Apple keeps a reserved final slice. If Qwen was primary,
    /// Apple gets the whole remaining budget. A valid unchanged result is still
    /// success: the fallback ran and decided the transcript needed no edits.
    ///
    /// `cap` defaults to the detached path's generous budget. The paste path
    /// passes what is LEFT of `prePasteBound` instead: nothing is on screen
    /// there, so the fallback may not push the total wait past the bound.
    private func localFallbackAfterTimeout(
        _ text: String, context: CleanupContext, timedOutTier: CleanupTier,
        cap: Duration? = nil, skipColdModels: Bool = false, primaryWasCold: Bool = false
    ) async -> LocalRescue? {
        let budget = cap ?? localFallbackTimeout
        if timedOutTier == .local {
            guard let fallback = cleaners.localFallbackCleaner() else { return nil }
            if skipColdModels, !(await fallback.isReadyNow()) { return nil }
            let attempt = await cleanAttempt(fallback, text, context: context, cap: budget)
            guard let outcome = attempt.outcome else {
                // Without this line only the primary's reason reached the log,
                // so an export could not say why Apple Intelligence failed too.
                if case .failed(let reason) = attempt {
                    logger.notice("cleanup fallback: Apple Intelligence failed (\(reason, privacy: .public))")
                } else {
                    logger.notice("cleanup fallback: Apple Intelligence timed out")
                }
                return nil
            }
            let note: String
            if primaryWasCold {
                logger.notice("cleanup degraded: selected local model still loading→Apple Intelligence")
                note = Self.localModelLoadingNote
            } else {
                logger.notice("cleanup degraded: selected local→Apple Intelligence after failure or timeout")
                note = "Selected local cleanup failed or timed out. Used Apple Intelligence instead."
            }
            return LocalRescue(outcome: outcome, note: note)
        }

        guard let selectedLocal = cleaners.selectedLocalCleaner() else { return nil }
        if let apple = cleaners.localFallbackCleaner() {
            // A downloaded model that is not resident yet would spend its whole
            // slice loading. With nothing on screen, go straight to Apple (the
            // readiness check starts the load for next time).
            let localIsCold = skipColdModels ? !(await selectedLocal.isReadyNow()) : false
            // Never let a wedged downloaded model consume Apple's entire turn.
            // Two seconds is enough for the observed Apple fallback; short test
            // or safety budgets split evenly so both engines still get a chance.
            let appleReserve = min(.seconds(2), budget / 2)
            let qwenBudget = budget - appleReserve
            let started = ContinuousClock.now
            if !localIsCold, qwenBudget >= Self.minimumFallbackRemainder,
               let outcome = await cleanWithTimeout(
                   selectedLocal, text, context: context, cap: qwenBudget
               ) {
                logger.notice("cleanup degraded: cloud→selected local after failure or timeout")
                return LocalRescue(outcome: outcome, note: "Cloud cleanup was slow or failed. Used local cleanup instead.")
            }

            let remaining = budget - started.duration(to: ContinuousClock.now)
            guard remaining >= Self.minimumFallbackRemainder,
                  let outcome = await cleanWithTimeout(
                      apple, text, context: context, cap: remaining
                  )
            else { return nil }
            let note: String
            if localIsCold {
                logger.notice("cleanup degraded: cloud→Apple Intelligence (selected local model still loading)")
                note = "Cloud cleanup failed. Used Apple Intelligence instead."
            } else {
                logger.notice("cleanup degraded: cloud→local model→Apple Intelligence")
                note = "Cloud and selected local cleanup failed. Used Apple Intelligence instead."
            }
            return LocalRescue(outcome: outcome, note: note)
        }

        guard let outcome = await cleanWithTimeout(
            selectedLocal, text, context: context, cap: budget
        ) else { return nil }
        logger.notice("cleanup degraded: cloud→local after failure or timeout (from tier \(Self.tierString(timedOutTier), privacy: .public))")
        return LocalRescue(outcome: outcome, note: "Cloud cleanup was slow or failed. Used local cleanup instead.")
    }

    /// The deterministic stand-in for cleanup on a transcript too short to be
    /// worth a generation (WS7). `nil` means the normal cleanup dispatch runs.
    /// Only ever reached on a non-raw tier — tier 0 returns before any of this.
    /// Translation mode never skips: a one-word "hello" still has to become
    /// "hola", which only the model can do.
    private func shortTranscriptOutcome(_ text: String, context: CleanupContext) -> CleanOutcome? {
        guard context.translateTo == nil, ShortTranscript.isShort(text) else { return nil }
        // Same D12 safety net as the hygiene repair path, though a transcript
        // short enough to skip the model (< 3 words) can't actually contain a
        // "word dot word" address — kept for defense in depth if the threshold
        // ever changes.
        // Figures are formatted here too, or a bare "one hundred milliliters"
        // would be the one place they stay spelled out.
        let figures = SpokenNumbers.format(text)
        return CleanOutcome(text: SpokenAddresses.format(ShortTranscript.format(figures)), engine: ShortTranscript.engineLabel)
    }

    /// The cap for the PRIMARY pre-paste cleaner: the configured timeout when
    /// it is shorter than the bound, and the bound itself otherwise (including
    /// when the setting is "Off"). The bound always wins — see `prePasteBound`.
    func prePasteCap(_ configured: Duration?) -> Duration {
        guard let configured else { return prePasteBound }
        return min(configured, prePasteBound)
    }

    /// Wait-for-clean for a paste target: run `cleaner` under the pre-paste cap,
    /// then degrade to local, then to raw — noting each step. `nil` return means
    /// raw should stand.
    private func cleanForPaste(
        _ cleaner: any Cleaner, tier: CleanupTier, text: String, contexts: CleanupContexts
    ) async -> CleanOutcome? {
        // Every exit below records how long the user waited on cleanup, so
        // `recordLatency` can bill it separately from the paste itself. A
        // burned-through timeout is the expensive case and MUST be visible.
        let cleanupStart = ContinuousClock.now
        defer { pasteCleanupElapsed = cleanupStart.duration(to: ContinuousClock.now) }
        // A one- or two-word utterance skips the model entirely (WS7): the round
        // trip is the slowest part of the shortest dictation, and it is exactly
        // where a small model is most likely to invent structure.
        if let short = shortTranscriptOutcome(text, context: contexts.primary) { return short }
        // ONE budget for the whole blank-screen wait: the selected cleanup
        // timeout (the bound only when it is "Off"). A primary that times out
        // has spent it, so raw lands at once. Local cleanup only ever runs INSIDE
        // it: after a fast failure, or alongside a slow cloud. The 2026-09-08 human pass measured a 5 s
        // timeout plus a fallback stacked on top: 6.4 s and 7.3 s of nothing.
        let budget = prePasteCap(cleanupTimeout)
        // A downloaded model that is not resident yet would spend the budget
        // loading. Skip it, try a ready Apple fallback, or keep raw text when
        // Apple is unavailable. The check starts the load for next time.
        var primaryIsCold = false
        if tier == .local, !(await cleaner.isReadyNow()) {
            primaryIsCold = true
        }
        var headStart: Duration?
        if case .cloud = tier, parallelLocalCleanupEnabled { headStart = Self.cloudHeadStart(budget: budget) }
        let (first, rescue) = await cleanWithinBudget(
            cleaner, tier: tier, text: text, contexts: contexts, budget: budget, headStart: headStart,
            knownFailure: primaryIsCold ? .failed("selected local model not loaded yet") : nil
        )
        pasteCleanupFailure = first.failureLabel
        if let outcome = first.outcome {
            cleanupWatchdog.record(.completed)
            return outcome
        }
        if let rescue {
            // An on-device engine rescued it inside the budget, so the user
            // still got cleaned text. Not a wasted wait.
            cleanupWatchdog.record(.completed)
            noteContinuation.yield(rescue.note)
            return rescue.outcome
        }
        if case .failed(let reason) = first {
            // Not a timeout, so no "raise your timeout" advice either.
            logger.notice("cleanup degraded: failed (\(reason, privacy: .public))→raw kept for paste target (tier \(Self.tierString(tier), privacy: .public))")
            noteContinuation.yield(Self.cleanupFailedNote)
            return nil
        }
        cleanupWatchdog.record(.timedOut)
        logger.notice("cleanup degraded: timeout→raw kept for paste target (tier \(Self.tierString(tier), privacy: .public))")
        noteContinuation.yield("Cleanup didn't finish in time — raw text kept")
        // Once the pattern is established, say what to actually DO about it —
        // the per-dictation note above never explains that a setting is wrong.
        if let advice = cleanupWatchdog.recommendationIfNeeded(bound: budget) {
            logger.notice("cleanup timeout watchdog: recommending a settings change")
            noteContinuation.yield(advice)
        }
        return nil
    }

    // MARK: - Hands-free lifecycle

    private func stopHandsFree() {
        vadTask?.cancel()
        vadTask = nil
        if isHandsFree { capture.setFramesWanted(false) }
        isHandsFree = false
    }

    // MARK: - Whisper Mode normalization

    /// Apply Whisper Mode post-capture peak normalization to `clip`. Returns the
    /// original clip untouched when nothing was boosted (already-loud, clipped,
    /// empty, or too-short), so whisper-off / no-op cases stay byte-identical.
    /// Never logs audio content — only the clipped-sample count and applied gain.
    private func normalizeWhisperClip(_ clip: AudioClip) -> AudioClip {
        let result = WhisperClipNormalizer.normalize(clip.samples)
        if result.leftClipped {
            logger.debug("whisper normalize: clip left as-is (clipped samples=\(result.clippedSampleCount, privacy: .public))")
        } else if result.appliedGain != 1 {
            logger.debug("whisper normalize: boosted ×\(result.appliedGain, format: .fixed(precision: 2), privacy: .public)")
        }
        guard result.appliedGain != 1 else { return clip }
        // `replacingSamples` keeps the capture-integrity metadata (wall duration,
        // interruption marker, and — since the length is unchanged — the RMS
        // trace) that the finalize decision already consumed.
        return clip.replacingSamples(result.samples)
    }

    // MARK: - Latency

    @discardableResult
    private func recordLatency(
        captureClose: Duration, transcribe: Duration, cleanup: Duration, inject: Duration, total: Duration
    ) -> DictationLatency {
        // `inject` is measured transcribe→inserted, which SPANS the paste-path
        // cleanup wait. Bill the cleanup separately and leave the remainder as
        // the true insertion cost; clamp at zero so a clock hiccup can never
        // report a negative stage.
        let injectOnly = max(0, inject.milliseconds - cleanup.milliseconds)
        let summary = DictationLatency(
            captureCloseMs: captureClose.milliseconds,
            transcribeMs: transcribe.milliseconds,
            cleanupMs: cleanup.milliseconds,
            injectMs: injectOnly,
            totalMs: total.milliseconds
        )
        recentLatencies.append(summary)
        if recentLatencies.count > 20 { recentLatencies.removeFirst(recentLatencies.count - 20) }
        logger.info("""
            dictation latency ms — capture-close: \(summary.captureCloseMs, format: .fixed(precision: 1), privacy: .public), \
            transcribe: \(summary.transcribeMs, format: .fixed(precision: 1), privacy: .public), \
            cleanup: \(summary.cleanupMs, format: .fixed(precision: 1), privacy: .public), \
            inject: \(summary.injectMs, format: .fixed(precision: 1), privacy: .public), \
            total: \(summary.totalMs, format: .fixed(precision: 1), privacy: .public)
            """)
        latencyContinuation.yield(summary)
        return summary
    }

    // MARK: - Levels

    /// Start the single, long-lived levels consumer. `capture.levels` is an
    /// `AsyncStream` (single-consumer): re-iterating it per dictation left the
    /// 2nd+ attempts with no waveform (the fresh iterator received nothing).
    /// We consume it once for the app's lifetime and gate forwarding by phase in
    /// `forwardLevel`, so idle levels are simply dropped.
    private func startLevelForwarding() {
        guard levelsTask == nil else { return }
        levelsTask = Task { [capture, weak self] in
            for await level in capture.levels {
                if Task.isCancelled { break }
                await self?.forwardLevel(level)
            }
        }
    }

    private func forwardLevel(_ level: Float) {
        guard phase == .recording else { return }
        publish(listeningState(level: level))
    }

    private func publish(_ state: HUDState) {
        hudContinuation.yield(state)
    }
}

private extension Duration {
    var milliseconds: Double {
        let (s, atto) = components
        return Double(s) * 1000 + Double(atto) / 1e15
    }
}
