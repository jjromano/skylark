import ApplicationServices
import Foundation
import Testing
@testable import SkylarkCore

// MARK: - Test doubles

private final class ResilienceCapture: AudioCapturing, @unchecked Sendable {
    let levels: AsyncStream<Float>
    init() {
        let (stream, continuation) = AsyncStream<Float>.makeStream()
        continuation.finish()
        levels = stream
    }
    func prepare() {}
    func start() throws {}
    func stop() -> AudioClip { AudioClip(samples: [0.1, 0.2, 0.3, 0.4], sampleRate: 16_000, duration: 0.5) }
}

/// Counts pre-connects, and reports a fixed fallback reason.
private final class ResilienceTranscriber: Transcriber, @unchecked Sendable {
    let id: TranscriberID = .cloud("stub")
    let lastFallbackReason: String?
    private let lock = NSLock()
    private var prepared = 0
    var prepareCount: Int { lock.withLock { prepared } }
    init(fallbackReason: String? = nil) { lastFallbackReason = fallbackReason }
    func warmUp() async throws {}
    func prepareConnection() async { lock.withLock { prepared += 1 } }
    func transcribe(_ clip: AudioClip, hint: TranscriptionHint) async throws -> String {
        "please send the quarterly report to the whole team today"
    }
}

private actor ResilienceInjector: TextInjecting {
    let direct: Bool
    private(set) var inserted: [String] = []
    init(direct: Bool) { self.direct = direct }
    func insert(_ text: String) async throws -> InsertionToken {
        inserted.append(text)
        return InsertionToken(
            method: direct ? .ax(AXUIElementCreateSystemWide()) : .paste, text: text, pasteUncertain: false
        )
    }
    func replace(_ token: InsertionToken, with text: String) async throws {}
    func canInsertDirectly() async -> Bool { direct }
}

private final class ResilienceCleaner: Cleaner, @unchecked Sendable {
    enum Behaviour: Sendable { case after(Duration, String); case fail(CleanerError); case ignoreCancellation(Duration) }
    let tier: CleanupTier
    let behaviour: Behaviour
    private let lock = NSLock()
    private var runs = 0
    private var prepared = 0
    var runCount: Int { lock.withLock { runs } }
    var prepareCount: Int { lock.withLock { prepared } }
    init(tier: CleanupTier, _ behaviour: Behaviour) { self.tier = tier; self.behaviour = behaviour }
    func prepareConnection() async { lock.withLock { prepared += 1 } }
    func clean(_ transcript: String, context: CleanupContext) async throws -> String {
        lock.withLock { runs += 1 }
        switch behaviour {
        case let .after(delay, text):
            try await Task.sleep(for: delay)
            return text
        case let .fail(error):
            throw error
        case let .ignoreCancellation(delay):
            await Task.detached { try? await Task.sleep(for: delay) }.value
            return "LATE"
        }
    }
}

private final class RecordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [HistoryRecord] = []
    func add(_ record: HistoryRecord) { lock.withLock { stored.append(record) } }
    var all: [HistoryRecord] { lock.withLock { stored } }
}

private let cloudTier = CleanupTier.cloud(slug: "test")
private let raw = "please send the quarterly report to the whole team today"

@Suite("Slow or failing cloud")
struct CloudResilienceTests {
    private struct Run {
        let text: String?
        let record: HistoryRecord?
        let updates: [HistoryRecord]
        let seconds: Double
    }

    private func dictate(
        cloud: ResilienceCleaner, local: ResilienceCleaner, parallel: Bool, timeout: Duration,
        direct: Bool = false, transcriber: ResilienceTranscriber = .init(), tier: CleanupTier = cloudTier
    ) async -> Run {
        let injector = ResilienceInjector(direct: direct)
        let appended = RecordBox()
        let updated = RecordBox()
        let orchestrator = DictationOrchestrator(
            capture: ResilienceCapture(),
            transcriber: transcriber,
            injector: injector,
            cleaners: CleanerRegistry(local: local, cloud: ["test": cloud]),
            modeProvider: InMemoryModeProvider(modes: [
                DictationMode(id: "d", name: "Default", bundleIDPattern: nil, cleanupTier: tier, isDefault: true),
            ]),
            historyRecord: { record, _ in appended.add(record) },
            historyUpdate: { updated.add($0) },
            waitForCleanTimeout: timeout
        )
        await orchestrator.setParallelLocalCleanupEnabled(parallel)
        await orchestrator.handle(.startRecording)
        let started = ContinuousClock.now
        await orchestrator.handle(.stopRecording)
        let elapsed = started.duration(to: ContinuousClock.now)
        for _ in 0..<60 { try? await Task.sleep(for: .milliseconds(2)) }
        return Run(
            text: await injector.inserted.first, record: appended.all.first, updates: updated.all,
            seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        )
    }

    @Test("A slow cloud is overtaken by local inside the same budget")
    func localOvertakesSlowCloud() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .after(.seconds(30), "CLOUD"))
        let local = ResilienceCleaner(tier: .local, .after(.milliseconds(10), "LOCAL"))
        let run = await dictate(cloud: cloud, local: local, parallel: true, timeout: .milliseconds(1500))
        #expect(run.text == "LOCAL")
        #expect(run.seconds < 1.4)
        #expect(run.record?.cleanupFailure == "slow, local finished first")
        #expect(run.record?.cleanupEngine == "local")
    }

    @Test("With the setting off, a slow cloud still pastes raw at the timeout")
    func settingOff() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .after(.seconds(30), "CLOUD"))
        let local = ResilienceCleaner(tier: .local, .after(.zero, "LOCAL"))
        let run = await dictate(cloud: cloud, local: local, parallel: false, timeout: .milliseconds(300))
        #expect(run.text == raw)
        #expect(local.runCount == 0)
        #expect(run.record?.cleanupFailure == "timed out")
    }

    @Test("A prompt cloud never starts local")
    func promptCloud() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .after(.milliseconds(5), "CLOUD"))
        let local = ResilienceCleaner(tier: .local, .after(.zero, "LOCAL"))
        let run = await dictate(cloud: cloud, local: local, parallel: true, timeout: .seconds(3))
        #expect(run.text == "CLOUD")
        #expect(local.runCount == 0)
        #expect(run.record?.cleanupFailure == nil)
    }

    @Test("Cloud still wins when it answers before the local run it overlapped")
    func cloudWinsOverlap() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .after(.milliseconds(700), "CLOUD"))
        let local = ResilienceCleaner(tier: .local, .after(.seconds(30), "LOCAL"))
        let run = await dictate(cloud: cloud, local: local, parallel: true, timeout: .milliseconds(1500))
        #expect(run.text == "CLOUD")
        #expect(local.runCount == 1)
        #expect(run.record?.cleanupFailure == nil)
    }

    @Test("A cleaner that ignores cancellation cannot hold the paste past the timeout")
    func uncancellableCleaner() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .ignoreCancellation(.seconds(3)))
        let local = ResilienceCleaner(tier: .local, .fail(.unusableOutput))
        for direct in [false, true] {
            let run = await dictate(
                cloud: cloud, local: local, parallel: true, timeout: .milliseconds(300), direct: direct
            )
            #expect(run.text == raw)
            #expect(run.seconds < 1.5)
        }
    }

    @Test("The reason is recorded even when a fallback rescues the cleanup")
    func rescuedReason() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .fail(.rejected(.changedFigure)))
        let local = ResilienceCleaner(tier: .local, .after(.zero, "LOCAL"))
        let speech = ResilienceTranscriber(fallbackReason: "timed out")
        let run = await dictate(
            cloud: cloud, local: local, parallel: false, timeout: .seconds(2), transcriber: speech
        )
        #expect(run.text == "LOCAL")
        #expect(run.record?.cleanupFailure == "rejected by safety check: changed a figure")
        #expect(run.record?.sttFallback == "timed out")
    }

    @Test("In-place cleanup that fails everywhere reports why, with no text")
    func detachedReason() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .fail(.rejected(.lostContent)))
        let local = ResilienceCleaner(tier: .local, .fail(.unusableOutput))
        let run = await dictate(cloud: cloud, local: local, parallel: true, timeout: .seconds(1), direct: true)
        #expect(run.updates.count == 1)
        #expect(run.updates.first?.cleanText == nil)
        #expect(run.updates.first?.cleanupFailure == "rejected by safety check: lost content")
    }

    @Test("Fn-down pre-connects cloud cleanup, and only cloud cleanup")
    func preconnectFollowsTier() async {
        let cloud = ResilienceCleaner(tier: cloudTier, .after(.zero, "CLOUD"))
        let local = ResilienceCleaner(tier: .local, .after(.zero, "LOCAL"))
        let speech = ResilienceTranscriber()
        _ = await dictate(cloud: cloud, local: local, parallel: true, timeout: .seconds(1), transcriber: speech)
        #expect(cloud.prepareCount == 1)
        #expect(speech.prepareCount == 1)
        _ = await dictate(cloud: cloud, local: local, parallel: true, timeout: .seconds(1), tier: .local)
        #expect(cloud.prepareCount == 1)
        #expect(local.prepareCount == 0)
    }
}

@Suite("Connection pre-warm")
struct ConnectionWarmerTests {
    private final class Counter: @unchecked Sendable {
        let requests = LockedBox<[URLRequest]>([])
    }

    @Test("Sends one keyless HEAD, then throttles; sends nothing without a key")
    func warm() async throws {
        let host = "warm-\(UUID().uuidString.lowercased()).test"
        let seen = Counter()
        let session = OpenRouterStubURLProtocol.makeSession(host: host) { request in
            seen.requests.update { $0 + [request] }
            return .init(status: 200, headers: [:], body: Data())
        }
        defer { OpenRouterStubURLProtocol.unregister(host: host) }
        let base = URL(string: "https://\(host)")!

        await OpenRouterClient(keyProvider: { nil }, session: session, baseURL: base).preconnect()
        #expect(seen.requests.value.isEmpty)

        let client = OpenRouterClient(keyProvider: { "sk-test" }, session: session, baseURL: base)
        await client.preconnect()
        await client.preconnect()
        #expect(seen.requests.value.count == 1)
        let request = try #require(seen.requests.value.first)
        #expect(request.httpMethod == "HEAD")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpBody == nil)
    }

    @Test("Warms again once the connection may have gone idle")
    func rewarm() async {
        let host = "rewarm-\(UUID().uuidString.lowercased()).test"
        let seen = Counter()
        let session = OpenRouterStubURLProtocol.makeSession(host: host) { request in
            seen.requests.update { $0 + [request] }
            return .init(status: 200, headers: [:], body: Data())
        }
        defer { OpenRouterStubURLProtocol.unregister(host: host) }
        let warmer = ConnectionWarmer(url: URL(string: "https://\(host)/")!, session: session)
        let now = Date()
        await warmer.warm(now: now)
        await warmer.warm(now: now.addingTimeInterval(ConnectionWarmer.interval - 1))
        await warmer.warm(now: now.addingTimeInterval(ConnectionWarmer.interval + 1))
        #expect(seen.requests.value.count == 2)
    }
}

@Suite("Failure reasons in history")
struct FailureReasonHistoryTests {
    @Test("A detached outcome without text is stored, and leaves the text alone")
    func storesOutcome() async throws {
        let store = HistoryStore(db: try SkylarkDatabase.inMemory())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let hub = HistoryHub(store: store, audioDirectory: directory, audioRetentionEnabled: { false })
        let stamp = Date()
        await hub.record(
            HistoryRecord(
                timestamp: stamp, rawText: "hello", engine: "stub", durationMs: 1, latencyMs: 1, sttFallback: "timed out"
            ),
            clip: AudioClip(samples: [0.1], sampleRate: 16_000, duration: 0.1)
        )
        await hub.updateClean(HistoryRecord(
            timestamp: stamp, rawText: "", engine: "", durationMs: 0, latencyMs: 0, cleanupFailure: "timed out"
        ))
        let row = try #require(try await store.recent(limit: 1).first)
        #expect(row.rawText == "hello")
        #expect(row.cleanText == nil)
        #expect(row.cleanupFailure == "timed out")
        #expect(row.sttFallback == "timed out")

        // Re-transcribing starts over, so stale reasons go too.
        try await store.replaceTranscription(id: try #require(row.id), rawText: "again", engine: "stub")
        let replaced = try #require(try await store.recent(limit: 1).first)
        #expect(replaced.cleanupFailure == nil)
        #expect(replaced.sttFallback == nil)
    }
}
