import SkylarkCore
import Testing

@Suite("OrdinaryWordGuard")
struct OrdinaryWordGuardTests {
    private let terms = [
        VocabularyTerm(text: "CLAUDE.md", aliases: ["Cloud.md"]),
        VocabularyTerm(text: "Claude", aliases: ["clod"]),
        VocabularyTerm(text: "Kubernetes"),
        VocabularyTerm(text: "John"),
    ]
    private static let checker = SystemCommonWordChecker()

    private func apply(_ raw: String, _ items: (String, String, Range<Int>?)...) -> String? {
        OrdinaryWordGuard.apply(
            items.map { VocabularyReplacement(original: $0.0, replacement: $0.1, wordRange: $0.2) },
            to: raw, terms: terms, isOrdinary: Self.checker.isOrdinaryWord
        )
    }

    @Test("A correctly heard ordinary word is never overwritten",
          arguments: ["cloud", "clouds", "closed", "crowd", "close", "clouded"])
    func ordinaryWordKept(word: String) {
        #expect(apply("the \(word) demo", (word, "Claude", 1..<2)) == nil)
    }

    @Test("Mishearings still get fixed")
    func mishearings() {
        #expect(apply("update the claw.md file", ("claw.md", "CLAUDE.md", 2..<3)) == "update the CLAUDE.md file")
        #expect(apply("we run cooper netties, daily", ("cooper netties,", "Kubernetes", 2..<4))
            == "we run Kubernetes, daily")
    }

    @Test("A listed misspelling, a capitals-only fix and a person's name are allowed")
    func explicitAllowances() {
        #expect(apply("ask clod.", ("clod.", "Claude", 1..<2)) == "ask Claude.")
        #expect(apply("ask claude", ("claude", "Claude", 1..<2)) == "ask Claude")
        #expect(apply("ask Jon today", ("Jon", "John", 1..<2)) == "ask John today")
    }

    @Test("Good replacements survive when a bad one is dropped")
    func mixed() {
        #expect(apply("the cloud runs cooper netties and claw.md",
                      ("cloud", "Claude", 1..<2), ("cooper netties", "Kubernetes", 3..<5), ("claw.md", "CLAUDE.md", 6..<7))
            == "the cloud runs Kubernetes and CLAUDE.md")
    }

    @Test("Ranges that don't match the text keep the raw transcript")
    func misaligned() {
        #expect(apply("update claw.md", ("claw.md", "CLAUDE.md", 0..<1)) == nil)
        #expect(apply("update claw.md", ("claw.md", "CLAUDE.md", 5..<6)) == nil)
        #expect(apply("update claw.md", ("claw.md", "CLAUDE.md", nil)) == nil)
    }
}
