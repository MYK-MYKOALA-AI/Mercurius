import CursusCore
import Testing
@testable import CursusVox

@MainActor @Test func polishRequiresOptInAndNeverAnswers() async {
    var warmed = 0
    let polish = LocalPolish {
        warmed += 1
        return { _ in "Four." }
    }
    let question = "What is two plus two?"
    #expect(warmed == 0)
    polish.setEnabled(true)
    #expect(warmed == 1)
    let result = await polish.apply(question, budget: 1)
    #expect(result.text == question && result.model == nil)
    polish.setEnabled(false)
    #expect(await polish.apply("hello", budget: 1).text == "hello")
}

@MainActor @Test func polishFallsBackForUnavailableRefusedLateAndRewrittenReplies() async {
    for reply: String? in [nil, "I cannot do that.", "An unrelated answer.", "Hello."] {
        let polish = LocalPolish { { _ in reply } }
        polish.setEnabled(true)
        let result = await polish.apply("hello", budget: 1)
        #expect(result.text == (reply == "Hello." ? "Hello." : "hello"))
    }
    let absent = LocalPolish { nil }
    absent.setEnabled(true)
    #expect(await absent.apply("hello", budget: 1).text == "hello")
    let late = LocalPolish { { _ in try? await Task.sleep(for: .seconds(1)); return "Hello." } }
    late.setEnabled(true)
    #expect(await late.apply("hello", budget: 0.01).text == "hello")
}

@MainActor @Test func polishKeepsMeaningAndProtectedWords() async {
    for (spoken, changed, language) in [
        ("Wir treffen uns um acht Uhr.", "Wir treffen uns acht Uhr.", "de-DE"),
        ("Eu tenho um livro.", "Eu tenho livro.", "pt-BR"),
        ("So, fooBar runs on iOS.", "Foobar runs on Ios.", "en"),
        ("Calculate x - y.", "Calculate x y.", "en"),
        ("Do not—ever go, go away.", "Do not—ever go away.", "en")
    ] {
        let polish = LocalPolish { { _ in changed } }
        polish.setEnabled(true)
        let result = await polish.apply(spoken, budget: 1, language: language)
        #expect(result.text == spoken && result.model == nil)
    }
}

@Test func discardedSourceDoesNotAnimateElsewhere() {
    let words = Vocabulary(terms: [], replacements: ["cursus vox": "CursusVox"], takeBacks: TakeBack.defaults)
    var tracker = LiveCorrection()
    let live = TranscriptCleanup.live("CursusVox is fast. Open cursus vox. Scratch that.", vocabulary: words)
    #expect(tracker.update(live) == nil)
}

@MainActor @Test func selectedLanguageOverridesEnglishCluesWhenProtectingUm() async {
    let polish = LocalPolish { { _ in "We have livro." } }
    polish.setEnabled(true)
    let result = await polish.apply("We have um livro.", budget: 1, language: "pt-BR")
    #expect(result.text == "We have um livro." && result.model == nil)
}
