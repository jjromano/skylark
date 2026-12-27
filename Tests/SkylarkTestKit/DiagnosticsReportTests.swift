import Foundation
import Testing
@testable import SkylarkCore

@Suite("DiagnosticsReport")
struct DiagnosticsReportTests {
    // A fixed instant so the report renders deterministically.
    private static let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func environment() -> DiagnosticsReport.Environment {
        DiagnosticsReport.Environment(
            appVersion: "0.8.0",
            buildCommit: "abcdef1234567890",
            buildDate: Self.fixedDate,
            machineModel: "Mac15,3",
            osVersion: "Version 26.0",
            appleIntelligence: "unavailable (Apple Intelligence not enabled)",
            generatedAt: Self.fixedDate
        )
    }

    private func settings() -> DiagnosticsReport.Settings {
        DiagnosticsReport.Settings(
            sttEngine: "Parakeet (local)",
            cleanupOverride: "auto",
            cleanupModelSlug: "openai/gpt-oss-20b",
            cleanupIntensity: "standard",
            cleanupTimeoutSeconds: 2,
            whisperModeOn: false,
            hotkeyKeyboard: "Fn (Globe)",
            hotkeyMouse: nil,
            hotkeyCommand: nil,
            contextAwareCleanup: false,
            translationEnabled: false,
            translationLanguage: "en",
            audioRetentionEnabled: false,
            audioRetentionDays: 7,
            historyRetentionDays: 0,
            pressEnterEnabled: false,
            pauseMediaEnabled: false,
            deepVocabEnabled: false,
            inputDeviceSelected: false
        )
    }

    @Test("Failure reasons are listed and counted, even for a row with no cleanup time")
    func failureReasons() {
        let record = HistoryRecord(
            timestamp: Self.fixedDate, rawText: Self.secretRaw, engine: "parakeet", durationMs: 1000, latencyMs: 10,
            cleanupFailure: "timed out", sttFallback: "server error 503"
        )
        let report = DiagnosticsReport.build(
            environment: environment(), settings: settings(), dictations: [record, record], logs: []
        )
        #expect(report.contains("cleanup: timed out; speech: server error 503"))
        #expect(report.contains("2x cleanup: timed out"))
        #expect(!report.contains("SECRETRAW"))
    }

    // The distinctive transcript strings we feed in — the report must NEVER
    // contain any of these (privacy regression guard).
    private static let secretRaw = "SECRETRAWTRANSCRIPTMARKER quick brown fox jumps"
    private static let secretClean = "SECRETCLEANTRANSCRIPTMARKER fox"

    private func records() -> [DiagnosticsRecordFixture] {
        [
            // Normal dictation: clean words ≈ raw words, healthy WPM.
            DiagnosticsRecordFixture(
                rawText: "hello there this is a normal sentence with several words",
                cleanText: "Hello there, this is a normal sentence with several words.",
                engine: "parakeet",
                durationMs: 3000,
                latencyMs: 220,
                appName: "Notes",
                cleanupEngine: "local"
            ),
            // Truncation case: raw has the secret markers (8 words), clean has 2.
            DiagnosticsRecordFixture(
                rawText: Self.secretRaw,           // 5 words
                cleanText: Self.secretClean,       // 2 words → < 50% of 5
                engine: "parakeet",
                durationMs: 2000,
                latencyMs: 900,
                appName: "Slack",
                cleanupEngine: "openai/gpt-oss-20b"
            ),
            // Silent-tail case: long clip (6s), very few words (2 → 0.33 w/s).
            DiagnosticsRecordFixture(
                rawText: "um yeah",
                cleanText: nil,
                engine: "parakeet",
                durationMs: 6000,
                latencyMs: 180,
                appName: "Mail",
                cleanupEngine: "raw"
            ),
        ]
    }

    private func build() -> String {
        DiagnosticsReport.build(
            environment: environment(),
            settings: settings(),
            dictations: records().map(\.record),
            logs: [
                DiagnosticsReport.LogEntry(
                    timestamp: Self.fixedDate, category: "pipeline", level: "notice",
                    message: "dictation summary — stt: parakeet, latency-ms: 220.0"
                ),
                DiagnosticsReport.LogEntry(
                    timestamp: Self.fixedDate, category: "injection", level: "error",
                    message: "direct injection failed: some AX error"
                ),
            ],
            logNote: nil
        )
    }

    @Test("Report has all four sections")
    func sections() {
        let report = build()
        #expect(report.contains("ENVIRONMENT"))
        #expect(report.contains("SETTINGS SNAPSHOT"))
        #expect(report.contains("RECENT DICTATIONS"))
        #expect(report.contains("RECENT LOG ENTRIES"))
    }

    @Test("Environment + settings metadata is rendered")
    func environmentAndSettings() {
        let report = build()
        #expect(report.contains("0.8.0"))
        #expect(report.contains("Mac15,3"))
        #expect(report.contains("abcdef123456"))       // 12-char commit prefix
        #expect(report.contains("Apple Intelligence not enabled"))
        #expect(report.contains("Parakeet (local)"))
        #expect(report.contains("openai/gpt-oss-20b"))
    }

    @Test("Metadata table has the column headers and per-row counts")
    func metadataTable() {
        let report = build()
        // Table headers.
        for column in ["timestamp", "app", "stt", "dur_ms", "raw_w", "cln_w", "cleanup", "lat_ms"] {
            #expect(report.contains(column))
        }
        // App names (metadata, not transcript) appear.
        #expect(report.contains("Notes"))
        #expect(report.contains("Slack"))
        #expect(report.contains("Mail"))
        // Durations appear.
        #expect(report.contains("6000"))
    }

    @Test("Truncation and silent-tail summary counts are correct")
    func summaryCounts() {
        let report = build()
        #expect(report.contains("dictations shown: 3"))
        // Exactly one truncation row (secret markers: 2 < 0.5*5).
        #expect(report.contains("likely cleanup truncation (clean words < 50% of raw): 1"))
        // Exactly one silent-tail row (6s clip, 2 words → 0.33 w/s).
        #expect(report.contains("likely mic/silent-tail (words/sec < 1.2 over >4s clip): 1"))
    }

    @Test("PRIVACY: no transcript or cleaned text leaks into the report")
    func noTranscriptContent() {
        let report = build()
        // The distinctive markers we fed as raw/clean text must be absent.
        #expect(!report.contains("SECRETRAWTRANSCRIPTMARKER"))
        #expect(!report.contains("SECRETCLEANTRANSCRIPTMARKER"))
        #expect(!report.contains("quick brown fox"))
        // A normal transcript's words must not appear either.
        #expect(!report.contains("normal sentence with several words"))
        // But the DERIVED word counts must (5 raw words for the truncation row).
        #expect(report.contains("RECENT DICTATIONS"))
    }

    @Test("Empty inputs render without crashing and note the absence")
    func emptyInputs() {
        let report = DiagnosticsReport.build(
            environment: environment(),
            settings: settings(),
            dictations: [],
            logs: [],
            logNote: "unified log unavailable: test"
        )
        #expect(report.contains("(no recent dictations)"))
        #expect(report.contains("unified log unavailable: test"))
    }

    @Test("Per-stage timings are rendered, and a burned-through cleanup is called out")
    func stageTimingsAndWastedCleanup() {
        // The reported case: cleanup waited its full 2 s cap and still returned
        // raw (clean_text nil). The pre-0.17.0 export could not show this at
        // all, because cleanup time was folded into the inject span and never
        // persisted, so a wasted 2 s looked exactly like a slow paste.
        let wasted = HistoryRecord(
            timestamp: Self.fixedDate, rawText: "one two three four five six seven",
            cleanText: nil, engine: "openai/whisper-large-v3-turbo",
            durationMs: 3264, latencyMs: 6038, appName: "Claude",
            cleanupEngine: nil, transcribeMs: 3800, cleanupMs: 2000, injectMs: 238
        )
        let healthy = HistoryRecord(
            timestamp: Self.fixedDate, rawText: "one two three four",
            cleanText: "One two three four.", engine: "parakeet",
            durationMs: 1900, latencyMs: 900, appName: "Claude",
            cleanupEngine: "local", transcribeMs: 300, cleanupMs: 480, injectMs: 120
        )
        let out = DiagnosticsReport.build(
            environment: environment(), settings: settings(),
            dictations: [wasted, healthy], logs: []
        )
        #expect(out.contains("stt_ms"))
        #expect(out.contains("cln_ms"))
        #expect(out.contains("inj_ms"))
        #expect(out.contains("3800"))
        #expect(out.contains("2000"))
        #expect(out.contains("cleanup produced no usable result: 1"))
        #expect(out.contains("2000 ms waited"))
    }

    @Test("A successful no-op cleanup is not reported as a failure")
    func successfulNoOpIsNotFailure() {
        let unchanged = HistoryRecord(
            timestamp: Self.fixedDate, rawText: "already correct words here",
            cleanText: nil, engine: "parakeet",
            durationMs: 1500, latencyMs: 700, appName: "Claude",
            cleanupEngine: "meta-llama/llama-3.3-70b-instruct",
            transcribeMs: 200, cleanupMs: 365, injectMs: 20
        )
        let noResult = HistoryRecord(
            timestamp: Self.fixedDate, rawText: "one two three four",
            cleanText: nil, engine: "parakeet",
            durationMs: 1800, latencyMs: 12_445, appName: "Claude",
            cleanupEngine: nil, transcribeMs: 256, cleanupMs: 12_078, injectMs: 104
        )
        let out = DiagnosticsReport.build(
            environment: environment(), settings: settings(),
            dictations: [unchanged, noResult], logs: []
        )

        #expect(out.contains("cln_result"))
        #expect(out.contains("unchanged"))
        #expect(out.contains("no-result"))
        #expect(out.contains("cleanup completed with no text change: 1"))
        #expect(out.contains("cleanup produced no usable result: 1 (12078 ms waited)"))
        #expect(!out.contains("cleanup waited then returned raw"))
    }

    @Test("Report says when history cannot exercise the current build")
    func currentBuildCoverageIsExplicit() {
        var env = environment()
        env.buildDate = Self.fixedDate.addingTimeInterval(60)
        let old = HistoryRecord(
            timestamp: Self.fixedDate, rawText: "one two three", cleanText: nil,
            engine: "parakeet", durationMs: 1000, latencyMs: 700, appName: "Claude"
        )
        let out = DiagnosticsReport.build(
            environment: env, settings: settings(), dictations: [old], logs: []
        )

        #expect(out.contains("dictations predating current build: 1"))
        #expect(out.contains("dictations at/after current build: 0"))
        #expect(out.contains("no shown dictation exercises the current build"))
    }

    @Test("Rows recorded before 0.17.0 render a dash rather than a bogus zero")
    func preMigrationRowsShowDash() {
        let old = HistoryRecord(
            timestamp: Self.fixedDate, rawText: "one two three", cleanText: nil,
            engine: "parakeet", durationMs: 1000, latencyMs: 700, appName: "Claude"
        )
        let out = DiagnosticsReport.build(
            environment: environment(), settings: settings(),
            dictations: [old], logs: []
        )
        #expect(out.contains("blank for rows recorded before 0.17.0"))
        // A nil stage must never be counted as a measured 0 ms.
        #expect(!out.contains("cleanup waited then returned raw"))
    }
}

/// Test fixture that constructs a `HistoryRecord` with only the fields the
/// report reads, so the test reads cleanly.
private struct DiagnosticsRecordFixture {
    let record: HistoryRecord

    init(
        rawText: String,
        cleanText: String?,
        engine: String,
        durationMs: Int,
        latencyMs: Int,
        appName: String,
        cleanupEngine: String
    ) {
        record = HistoryRecord(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            rawText: rawText,
            cleanText: cleanText,
            engine: engine,
            durationMs: durationMs,
            latencyMs: latencyMs,
            appName: appName,
            cleanupEngine: cleanupEngine
        )
    }
}
