import Testing
@testable import SkylarkCore

@Suite("Figure notation")
struct FigureNotationTests {
    @Test("Versions, units and money use compact notation, however they were transcribed", arguments: [
        ("We are on version three point one now.", "We are on v3.1 now."),
        ("We are on version 3.1 now.", "We are on v3.1 now."),
        ("Upgrade to V 3.1 today.", "Upgrade to v3.1 today."),
        ("Upgrade to version one point two point three.", "Upgrade to v1.2.3."),
        ("Add one hundred milliliters of water.", "Add 100ml of water."),
        ("Add a hundred milliliters of water.", "Add 100ml of water."),
        ("Add 100 milliliters of water.", "Add 100ml of water."),
        ("Add 100 mL of water.", "Add 100ml of water."),
        ("Give 2.5 milligrams twice.", "Give 2.5mg twice."),
        ("It costs three dollars and fifty six cents.", "It costs $3.56."),
        ("It costs 3 dollars and 56 cents.", "It costs $3.56."),
        ("It costs $3 and 5 cents.", "It costs $3.05."),
        ("Usage rose forty percent.", "Usage rose 40%."),
        ("Usage rose 40 percent.", "Usage rose 40%."),
        ("They raised 5 million dollars.", "They raised $5 million."),
    ])
    func compact(_ spoken: String, _ expected: String) {
        let once = SpokenNumbers.format(spoken)
        #expect(once == expected)
        #expect(SpokenNumbers.format(once) == once)
    }

    @Test("Ordinary prose is left alone", arguments: [
        "Version 2 ships tomorrow.",
        "DeepSeek V3.1 is out.",
        "I ran 5 meters in 9 seconds.",
        "Section 3 and 56 cents.",
        "He weighs 80 pounds.",
        "Already v3.1, 100ml and $3.56.",
    ])
    func untouched(_ text: String) {
        #expect(SpokenNumbers.format(text) == text)
    }

    @Test("A dictation that is only a figure gets no period or capital", arguments: [
        "v3.1", "100ml", "$3.56", "40%",
    ])
    func loneFigure(_ text: String) {
        #expect(ShortTranscript.format(text) == text)
    }
}

@Suite("Faithfulness guard: stutters, corrections and figures")
struct RetractedSpeechGuardTests {
    private func rejection(_ said: String, _ cleaned: String) -> CleanupRejection? {
        do {
            _ = try CleanupHygiene.validate(cleaned, transcript: said)
            return nil
        } catch CleanerError.rejected(let why) { return why } catch { return .empty }
    }

    @Test("Correct cleanups pass", arguments: [
        ("I don't don't think we should ship it today", "I don't think we should ship it today."),
        ("It's not it's not working on the staging server", "It's not working on the staging server."),
        ("We should not I mean we should ship the build on Friday", "We should ship the build on Friday."),
        ("I can't make it Tuesday, scratch that, I can make it Tuesday afternoon", "I can make it Tuesday afternoon."),
        ("I'm not sure I'm not sure that this is the right approach", "I'm not sure that this is the right approach."),
        ("Send it to twenty people, scratch that, send it to everyone on the team", "Send it to everyone on the team."),
        ("This is the one I mean this is the version we should use for launch", "This is the version we should use for launch."),
        ("The meeting takes two and a half hours", "The meeting takes 2.5 hours."),
        ("Let's meet at half past two", "Let's meet at 2:30."),
        ("The table has a dozen columns", "The table has 12 columns."),
        ("The plan is to rewrite the importer in Rust and deploy it, scratch that, keep Python", "Keep Python."),
        ("It costs three fifty six at the store", "It costs $3.56 at the store."),
        ("We are on version three point one", "We are on v3.1."),
        ("Add one hundred milliliters of water", "Add 100ml of water."),
    ])
    func accepted(_ said: String, _ cleaned: String) {
        #expect(rejection(said, cleaned) == nil)
    }

    @Test("Changed meanings stay blocked", arguments: [
        ("I can't see anything in the log", "I can see anything in the log."),
        ("I can't see it I mean it's broken", "I can see it. It's broken."),
        ("I think we should not actually ship this", "I think we should ship this."),
        ("It's not Tuesday no wait Friday", "It's Friday."),
        ("it is not broken I mean it works", "It is broken. It works."),
        ("transfer twenty dollars I mean to the vendor", "Transfer to the vendor."),
        ("I don't want Tuesday no wait Friday", "I want Friday."),
        ("It costs three fifty six at the store", "It costs $4.56 at the store."),
    ])
    func blocked(_ said: String, _ cleaned: String) {
        #expect(rejection(said, cleaned) != nil)
    }
}
