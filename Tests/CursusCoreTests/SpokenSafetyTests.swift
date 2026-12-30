import CursusCore
import Testing

private let dictionary = Vocabulary(terms: [], takeBacks: TakeBack.defaults)

@Test func neverMixTheOldRestrictionWithTheNewInstruction() {
    let cases = [
        "Don't delete the file, scratch that, delete the file.",
        "Do not send it to Iris, scratch that, send it to Kai.",
        "Never delete this file, scratch that, delete this folder.",
        "Only pay 40 dollars, scratch that, 60 dollars.",
        "Don't schedule Friday, scratch that, on Thursday morning.",
        "Invite only Alice, scratch that, Bob.",
        "Don't send the file, scratch that, send the report.",
        "Move the meeting to Friday, scratch that, don't move the meeting.",
        "Do not approve 20, no wait, 50.",
        "Never book Tuesday, no wait, Wednesday.",
        "Send to no more than 30, no wait, 40.",
        "Call only Hannah, no wait, Priya.",
        "Book Friday, no wait, Saturday only.",
        "Never tell the team, no wait, tell the customer.",
        "Do not sign the offer, no wait, sign the agreement.",
        "Send without Sam, I meant, Alex.",
        "Do not pay 25, I meant, 50.",
        "Book only Monday, I meant, Tuesday.",
        "Never invite Jamie, I meant, Leslie.",
        "Use $30, I meant, $40 unless approved.",
        "Go on Friday, I meant, Saturday without notice.",
        "Do not, under any circumstances, pay 20, scratch that, 30.",
        "Don’t call on Friday, scratch that, on Thursday.",
        "Don't pay more than forty, no wait, fifty dollars, scratch that, sixty dollars."
    ]
    for sentence in cases {
        let result = TranscriptCleanup.live(sentence, vocabulary: dictionary)
        #expect(result.text == sentence)
        #expect(result.corrections.isEmpty)
    }
}

@Test func generatedReversalsNeverRetainTheStruckConstraint() {
    for cue in ["scratch that", "no wait", "I meant"] {
        for limit in ["Do not", "Don't", "Never", "Only", "Unless authorised", "Without permission", "No one should", "Can't", "Mustn't"] {
            for (old, new) in [("send the file", "send the letter"), ("pay 20", "pay 40"),
                               ("book Tuesday", "book Wednesday"), ("call Alice", "call Priya")] {
                for (first, second) in [(limit + " " + old, new), (old, limit + " " + new)] {
                    let sentence = first + ", " + cue + ", " + second + "."
                    let result = TranscriptCleanup.live(sentence, vocabulary: dictionary)
                    #expect(result.text == sentence || result.text.lowercased() == second.lowercased() + ".")
                    if !result.corrections.isEmpty {
                        #expect(result.text.lowercased() == second.lowercased() + ".")
                    }
                }
            }
        }
    }
}

@Test func sentenceOpeningAndInternalFillerPunctuation() {
    let text = "Um, send it to, uh, Morgan, no wait, Priya."
    let result = TranscriptCleanup.live(text, vocabulary: dictionary, language: "en")
    #expect(result.text == "Send it to Priya.")
    #expect(result.corrections.map(\.original) == ["Morgan"])
    #expect(TranscriptCleanup.rules("Uh, call the, um, dentist.", vocabulary: dictionary, language: "en") == "Call the dentist.")
    #expect(TranscriptCleanup.rules("Let's eat, um, Grandma.", vocabulary: dictionary) == "Let's eat, Grandma.")
}

@Test func standaloneUndoDropsWholeRestrictedSentence() {
    let cases = [
        ("Ship it without the logo. Scratch that. Ship it with the logo.", "Ship it with the logo.", "Ship it without the logo."),
        ("Keep this. Don't ship it, even on Friday. Scratch that.", "Keep this.", "Don't ship it, even on Friday."),
        ("Never call. Scratch that.", "", "Never call."),
        ("Keep this. Only send to me. Scratch that", "Keep this.", "Only send to me."),
        ("Send the draft. Scratch that. Do not send anything.", "Do not send anything.", "Send the draft."),
        ("Only pay 20, no wait, 40. Don't call. Scratch that.", "Only pay 20, no wait, 40.", "Don't call.")
    ]
    for (input, expected, removed) in cases {
        let live = TranscriptCleanup.live(input, vocabulary: dictionary)
        #expect(live.text == expected)
        #expect(TranscriptCleanup.rules(input, vocabulary: dictionary) == expected)
        #expect(live.corrections.map(\.original) == [removed])
        #expect(live.corrections.map(\.replacement) == [""])
    }
    let inline = "Ship it without the logo, scratch that, ship it with the logo."
    #expect(TranscriptCleanup.rules(inline, vocabulary: dictionary) == inline)
}

@Test func noInheritsOpeningFillersCapital() {
    #expect(TranscriptCleanup.rules("Uh, no.", vocabulary: dictionary) == "No.")
    #expect(TranscriptCleanup.live("Ready? Uh, no.", vocabulary: dictionary).text == "Ready? No.")
}

@Test func ordinaryPhrasesAreNotEditingCommands() {
    for sentence in [
        "Give it to Sam, I meant to say thank you.", "I went to Paris, I meant to call you.",
        "Talk to Sarah, I meant to send her the file.", "We met at lunch, I meant at school.",
        "The cat will scratch that", "My ring might scratch that.", "We should scratch that",
        "I have an itch, can I scratch that", "Write your new line of code", "Start each new line with a dash",
        "Every new paragraph needs a heading", "There is no new line here.", "Create new line items",
        "The brand new line arrives today.", "Add new line of credit."
    ] {
        let live = TranscriptCleanup.live(sentence, vocabulary: dictionary)
        #expect(live.text == sentence)
        #expect(live.corrections.isEmpty)
    }
}

@Test func restrictionsOnlyBlockTheAffectedCorrection() {
    let words = Vocabulary(terms: [], replacements: ["my email": "demo@example.org"], takeBacks: TakeBack.defaults)
    let input = "Um, I just wanted to say I meant well. Send it to my email. New line book Friday, no wait, Saturday."
    let wanted = "I just wanted to say I meant well. Send it to demo@example.org.\nBook Saturday."
    #expect(TranscriptCleanup.rules(input, vocabulary: words) == wanted)
    #expect(TranscriptCleanup.live(input, vocabulary: words).text == wanted)
    let protected = "Only pay 20, no wait, 40. Book Friday, no wait, Saturday."
    #expect(TranscriptCleanup.rules(protected, vocabulary: words) == "Only pay 20, no wait, 40. Book Saturday.")
}

@Test func discardedDictionarySourceNeverProducesAStrike() {
    let words = Vocabulary(terms: [], replacements: ["cursus vox": "CursusVox"], takeBacks: TakeBack.defaults)
    for clause in ["Open cursus vox.", "We only need cursus vox."] {
        let live = TranscriptCleanup.live("CursusVox is fast. " + clause + " Scratch that.", vocabulary: words)
        #expect(live.text == "CursusVox is fast.")
        #expect(live.corrections.map(\.original) == [clause])
    }
}

@Test func secretShapedCapitalizedNamesNeverBecomeRepeatedTerms() {
    let terms = RepeatedTerms.terms(in: "PasswordExample SecretAlpha CredentialDemo PlainName")
    #expect(!terms.contains("PasswordExample"))
    #expect(!terms.contains("SecretAlpha"))
    #expect(!terms.contains("CredentialDemo"))
    #expect(terms.contains("PlainName"))
}
