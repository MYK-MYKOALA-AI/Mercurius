import Foundation
import Testing
import CursusCore

@Test func onlyReplacementTargetsAcceptVerbatimText() {
    let targets = ["hello@example.org", "https://example.org/a?q=one&b=2", "This is a very long sentence containing more than fifty characters (indeed)."]
    for target in targets {
        let empty = Vocabulary(terms: [])
        let result = DictionaryImport.parse("my phrase -> " + target, existing: empty)
        #expect(result.newReplacements.first?.to == target)
        #expect(result.newTerms.isEmpty)
        #expect(DictionaryImport.parse(target, existing: empty).newTerms.isEmpty)
        #expect(DictionaryImport.parse(target + " -> hello", existing: empty).newReplacements.isEmpty)
    }
}

@Test func retiredEnginesCannotReturnThroughRecovery() {
    for engine in [RecoveryConfiguration.Engine.cloud, .oneStep, .elevenLabs, .local] {
        let old = RecoveryConfiguration(engine: engine, speechModel: "old", cleanupEnabled: true)
        for current in [true, false] {
            let config = RecoveryConfiguration.retryConfiguration(stored: old, current: old, useCurrent: current)
            #expect(config.engine == .local && !config.cleanupEnabled)
        }
    }
}

@Test func spokenEditsRequireARecognisableReplacement() {
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    for phrase in TakeBack.defaults {
        let input = "Book Friday, " + phrase + ", Saturday."
        #expect(TranscriptCleanup.rules(input, vocabulary: words) == "Book Saturday.")
    }
    for input in ["That is what I meant yesterday.", "Friday. No wait.", "Book Friday, no wait, bring lunch.", "I meant to call.", "Don't scratch that door."] {
        #expect(TranscriptCleanup.rules(input, vocabulary: words) == input)
    }
    #expect(TranscriptCleanup.rules("Send to Ali, scratch that, send to Rory.", vocabulary: words) == "Send to Rory.")
    #expect(TranscriptCleanup.rules("first new line second new paragraph third", vocabulary: words) == "first\nSecond\n\nThird")
}

@Test func popupCorrectionsMatchFinalAndCaretUsesOnlyNeighbours() {
    let words = Vocabulary(terms: [], replacements: ["sample name": "SampleName"], takeBacks: TakeBack.defaults)
    let live = TranscriptCleanup.live("sample name Friday no wait Saturday", vocabulary: words)
    #expect(live.text == "SampleName Saturday")
    #expect(live.corrections.map(\.original) == ["Friday", "sample name"])
    #expect(live.corrections.map(\.replacement) == ["Saturday", "SampleName"])
    #expect(TranscriptCleanup.atCaret("The quick.", before: "and", after: "fox") == " the quick ")
    #expect(TranscriptCleanup.atCaret("hello", before: "end. ", after: "") == "Hello")
}

@Test func explicitScratchUsesSentenceClauseOrMatchingValue() {
    let vocabulary = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    for (spoken, wanted) in [
        ("Call the dentist tomorrow, scratch that, on Thursday morning.", "Call the dentist on Thursday morning."),
        ("Keep this. Sentence one. Scratch that. Sentence two.", "Keep this. Sentence two."),
        ("Keep this. Cancel this. Scratch that.", "Keep this."),
        ("Pack lunch, bring drinks, scratch that.", "Pack lunch."),
        ("Keep this. Cancel the meeting scratch that", "Keep this. Cancel the meeting scratch that"),
        ("Scrub the pan. Tell him to scratch that itch.", "Scrub the pan. Tell him to scratch that itch."),
        ("Please, scratch that itch.", "Please, scratch that itch."),
        ("Please don't scratch that.", "Please don't scratch that."),
        ("The price is forty, no wait, fifty dollars, scratch that, sixty dollars.", "The price is sixty dollars."),
        ("Book Monday, no wait, Tuesday, no wait, Wednesday.", "Book Wednesday."),
        ("Meet on Friday, scratch that, on Thursday morning.", "Meet on Thursday morning.")
    ] {
        #expect(TranscriptCleanup.rules(spoken, vocabulary: vocabulary) == wanted)
    }
    let live = TranscriptCleanup.live("The price is forty, no wait, fifty dollars, scratch that, sixty dollars.", vocabulary: vocabulary)
    #expect(live.corrections.map(\.original) == ["forty", "fifty dollars"])
    #expect(live.corrections.map(\.replacement) == ["fifty", "sixty dollars"])
    let undo = TranscriptCleanup.live("Save this. Forget this. Scratch that.", vocabulary: vocabulary)
    #expect(undo.corrections.first?.original == "Forget this.")
    #expect(undo.corrections.first?.replacement == "")
}
