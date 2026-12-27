import Foundation
import Testing
@testable import SkylarkCore

@Suite("Dictionary terms for cloud speech")
struct CloudVocabularyTests {
    @Test("Typed words come first, duplicates and unusable terms are dropped, misspellings never travel")
    func terms() {
        let terms = CloudVocabulary.terms(from: [
            .init(phrase: "Learned", misspellings: ["lurned"], source: .autoCorrection),
            .init(phrase: " Kyverno ", misspellings: ["kiverno"], source: .manual),
            .init(phrase: "kyverno", misspellings: [], source: .manual),
            .init(phrase: "  ", misspellings: [], source: .manual),
            .init(phrase: String(repeating: "x", count: 101), misspellings: [], source: .manual),
        ])
        #expect(terms == ["Kyverno", "Learned"])
    }

    @Test("The list is capped")
    func cap() {
        let many = (0..<500).map { DictionaryEntry(phrase: "term\($0)", misspellings: [], source: .manual) }
        #expect(CloudVocabulary.terms(from: many).count == CloudVocabulary.maxTerms)
    }

    // MARK: - Requests

    private let clip = AudioClip(samples: (0..<16_000).map { 0.3 * sin(Float($0) * 0.1) }, sampleRate: 16_000, duration: 1)

    /// Transcribes `times` times and returns the texts plus each request's terms
    /// (nil when the field was absent).
    private func run(
        slug: String, times: Int = 1, refuseTerms: Bool = false, alwaysStatus: Int? = nil
    ) async throws -> (texts: [String], terms: [[String]?]) {
        let sent = LockedBox<[[String]?]>([])
        let host = "stub-\(UUID().uuidString).test"
        let session = OpenRouterStubURLProtocol.makeSession(host: host) { _ in
            let body = OpenRouterStubURLProtocol.lastRequestBody(host: host) ?? Data()
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let terms = json?["keyterms"] as? [String]
            sent.update { $0 + [terms] }
            let status = alwaysStatus ?? (refuseTerms && terms != nil ? 400 : 200)
            return .init(status: status, headers: ["Content-Type": "application/json"],
                         body: Data((status == 200 ? #"{"text":"ok"}"# : #"{"error":{"message":"no"}}"#).utf8))
        }
        defer { OpenRouterStubURLProtocol.unregister(host: host) }
        let engine = OpenRouterCloud(
            client: OpenRouterClient(
                keyProvider: { "test-key" }, session: session, baseURL: URL(string: "https://\(host)")!
            ),
            entry: .init(slug: slug, label: slug, providerPin: nil, kind: .stt, sort: 0),
            vocabulary: { ["Kyverno"] }
        )
        var texts: [String] = []
        do {
            for _ in 0..<times { texts.append(try await engine.transcribe(clip, hint: .none)) }
        } catch {
            texts.append("threw")
        }
        return (texts, sent.value)
    }

    @Test("A supporting model gets the terms; another model gets none")
    func onlySupported() async throws {
        #expect(try await run(slug: "microsoft/mai-transcribe-2.5").terms == [["Kyverno"]])
        #expect(try await run(slug: "cohere/transcribe-2").terms == [nil])
    }

    @Test("Refused terms are dropped, the dictation survives, and they are not tried again")
    func refusedTerms() async throws {
        let result = try await run(slug: "microsoft/mai-transcribe-2.5", times: 2, refuseTerms: true)
        #expect(result.texts == ["ok", "ok"])
        #expect(result.terms == [["Kyverno"], nil, nil])
    }

    @Test("A server error is not retried as if the terms caused it")
    func otherErrors() async throws {
        let result = try await run(slug: "microsoft/mai-transcribe-2.5", alwaysStatus: 500)
        #expect(result.texts == ["threw"])
        #expect(result.terms == [["Kyverno"]])
    }
}

@Suite("Move from MAI Transcribe 2 to 2.5")
@MainActor
struct MAIUpgradeTests {
    private let key = "modelSelection.sttChoice"
    private let old = "cloud:microsoft/mai-transcribe-2"
    private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "mai-\(UUID().uuidString)")! }

    @Test("Moves once and is saved; choosing 2 again sticks")
    func movesOnce() {
        let defaults = freshDefaults()
        defaults.set(old, forKey: key)
        let first = ModelSelection(defaults: defaults)
        #expect(first.sttChoice == .cloud(slug: "microsoft/mai-transcribe-2.5"))
        #expect(defaults.string(forKey: key) == "cloud:microsoft/mai-transcribe-2.5")
        first.sttChoice = .cloud(slug: "microsoft/mai-transcribe-2")
        #expect(ModelSelection(defaults: defaults).sttChoice == .cloud(slug: "microsoft/mai-transcribe-2"))
    }

    @Test("Other choices are untouched")
    func othersUntouched() {
        let defaults = freshDefaults()
        defaults.set("cloud:deepgram/nova-3", forKey: key)
        #expect(ModelSelection(defaults: defaults).sttChoice == .cloud(slug: "deepgram/nova-3"))
        #expect(ModelSelection(defaults: freshDefaults()).sttChoice == .localParakeet)
    }
}

@Suite("Suggested words")
@MainActor
struct SuggestedWordTests {
    private struct NeverClock: WatchClock {
        func sleep(for duration: Duration) async -> Bool {
            try? await Task.sleep(for: .seconds(3600))
            return false
        }
    }
    private let kyverno = DictionaryEntry(phrase: "Kyverno", misspellings: ["kiverno"], source: .autoCorrection)

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<5000 where !condition() { await Task.yield() }
    }

    @Test("Asks first and saves only on Add, then offers Undo")
    func asksFirst() async {
        let saved = LockedBox<[String]>([])
        let controller = LearnedBannerController(clock: NeverClock())
        controller.add = { entry in saved.update { $0 + [entry.phrase] }; return 7 }
        controller.suggest(kyverno)
        #expect(controller.banner?.text == "Add “Kyverno” to your dictionary?")
        #expect(saved.value.isEmpty)
        controller.accept()
        await until { controller.banner?.phase == .learned }
        #expect(saved.value == ["Kyverno"])
        #expect(controller.banner?.entries == [.init(word: "Kyverno", entryID: 7)])
        controller.dismiss()
    }

    @Test("No means no: nothing saved, and the word isn't offered again")
    func declined() {
        let controller = LearnedBannerController(clock: NeverClock())
        controller.suggest(kyverno)
        controller.decline()
        #expect(controller.banner == nil)
        controller.suggest(kyverno)
        #expect(controller.banner == nil)
    }

    @Test("A failed save says so")
    func failedSave() async {
        let controller = LearnedBannerController(clock: NeverClock())
        controller.suggest(kyverno)
        controller.accept()
        await until { controller.banner?.phase == .failed }
        #expect(controller.banner?.text == "Couldn’t add “Kyverno”")
        controller.dismiss()
    }

    @Test("Two corrections share one question, and a new dictation doesn't hide it")
    func combinesAndSurvives() {
        let controller = LearnedBannerController(clock: NeverClock())
        controller.suggest(kyverno)
        controller.suggest(.init(phrase: "Istio", misspellings: ["easter"], source: .autoCorrection))
        controller.dictationStarted()
        #expect(controller.banner?.text == "Add “Kyverno”, “Istio” to your dictionary?")
        controller.learned(word: "X", entryID: 1)
        controller.dictationStarted()
        #expect(controller.banner == nil)
    }
}
