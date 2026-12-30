import CursusCore
import Testing

@Suite struct DateBoundaryTests {
    let vocabulary = Vocabulary(terms: [], takeBacks: TakeBack.defaults)

    private func check(_ raw: String, _ expected: String, _ disposition: LiveTranscript.DateDisposition,
                       breaks: Bool = true, dictionary: Vocabulary? = nil) {
        let words = dictionary ?? vocabulary
        for locale in [nil, "en-AU"] {
            let result = TranscriptCleanup.result(raw, vocabulary: words, language: locale, spokenBreaks: breaks)
            #expect(result.dateDisposition == disposition, "\(raw)")
            #expect(result.text == expected, "\(raw)")
            #expect(TranscriptCleanup.live(raw, vocabulary: words, language: locale, spokenBreaks: breaks) == result)
            #expect(TranscriptCleanup.rules(raw, vocabulary: words, language: locale, spokenBreaks: breaks) == expected)
            if raw == expected { #expect(result.corrections.isEmpty) }
        }
    }

    @Test func invalidFirstTargetProtectsEveryAttempt() {
        for raw in [
            "Meet next week, no wait, last Tuesday, no wait, Wednesday.",
            "Meet next week, no wait, next Tuesday, no wait, Wednesday.",
            "Book next week, no I mean Tuesday, no I mean Wednesday this week.",
            "Call Priya, no wait, Tuesday, no wait, Wednesday or Friday.",
            "Let's meet next week, no wait, Tuesday this week.",
            "Let's meet tomorrow. No, I mean next week Tuesday. No wait, Wednesday.",
            "Meet at 3pm, no wait, Wednesday, no wait, Friday.",
            "Meet next week, no wait, Friday. No, I",
            "Meet tomorrow, no wait, last Monday.",
            "Meet next week, no wait, on Monday."
        ] { check(raw, raw, .preserved) }
        check("Call Alex, no wait, Jordan on Monday.", "Call Jordan on Monday.", .none)
        check("Meet next week, no wait, Tuesday. Scratch that. Keep this.", "Keep this.", .resolved)
        check("Meet next week, no wait, Tuesday. Scratch that. Meet Monday, no wait, Friday. Scratch that. Keep this.",
              "Keep this.", .resolved)
    }

    @Test func cancellationNeverConsumesAnEarlierThought() {
        check("Keep the notes. No wait, Friday. Scratch that.", "Keep the notes.", .resolved)
        check("Meet Monday, no wait, Friday. Scratch that. No wait, Tuesday. Scratch that. Keep this.",
              "Keep this.", .resolved)
        check("Keep this. No, wait, let's check Friday, no wait, Saturday. Scratch that.",
              "Keep this.", .resolved)
        check("Meet Monday, no wait, Friday. Scratch that. No wait, Tuesday, no wait, Wednesday or Thursday.",
              "No wait, Tuesday, no wait, Wednesday or Thursday.", .preserved)
    }

    @Test func literalLinePhrasesAreNotCommands() {
        for raw in [
            "Meet Monday, no wait, Tuesday on a new line.",
            "Book Monday, no wait, Tuesday for a new paragraph about pricing.",
            "Meet Monday, no wait, Tuesday, our new line starts Friday.",
            "Meet Monday, no wait, Tuesday on the new line.",
            "Meet Monday, no wait, Tuesday, write your new paragraph here.",
            "Meet Monday, no wait, Tuesday new line items."
        ] {
            for breaks in [true, false] { check(raw, raw, .preserved, breaks: breaks) }
        }
        check("Meet Monday, no wait, Tuesday new line hello", "Meet Tuesday\nHello", .resolved)
        check("Meet Monday, no wait, Tuesday new line hello", "Meet Tuesday new line hello", .resolved, breaks: false)
        for literal in [
            "Meet next Monday, no wait, Tuesday new line Wednesday, no wait, Friday.",
            "Meet Monday, no wait, Tuesday new paragraph or Friday.",
            "Meet Monday, no wait, Tuesday new line not Friday."
        ] { check(literal, literal, .preserved, breaks: false) }
    }

    @Test func sentenceBoundaries() {
        for end in ["No.", "No!", "No?", "I meant to email Priya too.", "I meant at the conference.",
                    "No, wait, also send the deck.", "No, wait, this is important.", "No, wait, on second thought, call Jo."] {
            check("Can we meet Monday? No, I mean Tuesday. " + end, "Can we meet Tuesday? " + end, .resolved)
        }
        check("Monday is a holiday. No, wait, let's check Friday, no wait, Saturday.",
              "Monday is a holiday. No, wait, let's check Saturday.", .resolved)
        check("Can we meet Tuesday next week? No, I mean Wednesday this week at 3 pm with Priya. No, wait, also send the deck.",
              "Can we meet Wednesday this week at 3 pm with Priya? No, wait, also send the deck.", .resolved)
        let terms = Vocabulary(terms: [], replacements: ["team": "group"], takeBacks: TakeBack.defaults)
        check("Um, did the team meet Monday? No.", "Did the group meet Monday? No.", .none, dictionary: terms)
        check("Um, tell the team about Monday. I meant to, um, email her.",
              "Tell the group about Monday. I meant to email her.", .none, dictionary: terms)
        for end in ["No", "No,", "No, I", "No, I mean…", "No, I mean ...", "No, I mean next", "I meant last Friday.",
                    "No, wait, on Thursday.", "No, I mean not Friday.", "No, I mean 3pm."] {
            let raw = "Can we meet Monday? No, I mean Tuesday. " + end
            check(raw, raw, .preserved)
        }
    }

    @Test func localFillerPunctuation() {
        check("Uh, did you call?", "Did you call?", .none)
        check("We meant to, uh, send the notes.", "We meant to send the notes.", .none)
        check("We need to, um, ship today.", "We need to, ship today.", .none)
        check("I meant to, um, but forgot.", "I meant to, but forgot.", .none)
        check("Let's eat, um, Grandma.", "Let's eat, Grandma.", .none)
        check("I meant to, email her.", "I meant to, email her.", .none)
    }

    @Test func joinedPreferenceClause() {
        check("I really, really, really like what we are building.Can we book a call for next week, Thursday?  No, I mean, next week Friday.  No, I mean this week, this week, Friday.",
              "I really, really, really like what we are building. Can we book a call for Friday this week?", .resolved)
        check("We love what you are creating.Could we meet next Monday? No, I mean this Thursday.",
              "We love what you are creating. Could we meet this Thursday?", .resolved)
        check("I enjoy what they are designing.Can we meet Monday? No wait, Friday.",
              "I enjoy what they are designing. Can we meet Friday?", .resolved)
        for prefix in ["We love what you are Project.", "I like what we are building.swift.",
                       "We love what you are file.", "We love what you are customThing.",
                       "I like what we are test_building.", "I like what we are compiling/.",
                       "We love what we are reading.txt.", "I like what they are xbuilding.",
                       "We love what you are “creating”.", "I like what we are https://example.org/building."] {
            let raw = prefix + "Can we meet Monday? No wait, Friday."
            #expect(TranscriptCleanup.rules(raw, vocabulary: vocabulary) == raw)
        }
    }

    @Test func separatedRequestKeepsOriginalOffsets() throws {
        let raw = "I really, really, really like the work.Can we book a call for next week, Thursday? No, I mean next week Friday. No, I mean this week, this week, Friday."
        let expected = "I really, really, really like the work. Can we book a call for Friday this week?"
        check(raw, expected, .resolved)
        check("We enjoyed the show.Could we meet next Friday? No, I mean this Monday.",
              "We enjoyed the show. Could we meet this Monday?", .resolved)
        check("I really, really like this.Can we schedule a meeting on Monday? No, I mean Friday.",
              "I really, really like this. Can we schedule a meeting on Friday?", .resolved)
        #expect(TranscriptCleanup.isTechnical(raw))
        #expect(TranscriptCleanup.rules(raw, vocabulary: vocabulary, language: "de-DE") == raw)
        #expect(TranscriptCleanup.rules(raw, vocabulary: Vocabulary(terms: [])) == raw)
        let result = TranscriptCleanup.result(raw, vocabulary: vocabulary)
        let change = try #require(result.corrections.first)
        let original = try #require(change.originalUTF8)
        let replacement = try #require(change.replacementUTF8)
        #expect(Array(raw.utf8)[original].elementsEqual("next week, Thursday".utf8))
        #expect(Array(expected.utf8)[replacement].elementsEqual("Friday this week".utf8))
    }

    @Test func dottedTokensStillStayLiteral() {
        let request = "Can we meet next Friday? No, I mean this Monday."
        for prefix in ["source.", "File.", "Use the member widget.", "Please open the file.",
                       "I like the work.swift.", "I like the work/.", "I like the project_id.",
                       "We like the example.com.", "This is https://example.", "Run git status.",
                       "I like the Work.", "I like the file.", "We liked the class.", "We liked the method.",
                       "I like the foo.", "I like the namespace.", "I like the customtoken.",
                       "I like the module.", "I like the identifier.", "I like the type.", "I like the code.", "We like the 'demo'.", "They said “hello”."] {
            let raw = prefix + request
            #expect(TranscriptCleanup.rules(raw, vocabulary: vocabulary) == raw)
        }
        for ending in ["Can we book it? Meet Tuesday? No, I mean Wednesday.",
                       "Can we meet later. Book Monday? No, I mean Tuesday.",
                       "Can we meet Monday? No, I mean…", "Can we meet next Friday? No wait, Monday.",
                       "Can we meet Monday? No wait, Thursday or Friday.", "Can we open file.txt on Monday? No wait, Tuesday.",
                       "Can we meet Monday? No, I mean Tuesday. See example.org.", "Can we meet Tuesday?",
                       "Can we meet Monday? No, I mean Tuesday. Scratch that.", "Can we meet Monday, no wait, Tuesday."] {
            let raw = "I like the work." + ending
            #expect(TranscriptCleanup.rules(raw, vocabulary: vocabulary) == raw)
        }
    }
}
