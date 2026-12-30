import CursusCore
import Testing

@Suite struct DateCorrectionTests {
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)

    @Test func wholeDates() {
        for (spoken, wanted, source, target) in [
            ("Can we book a call for next week, Monday?  No, I mean next week, Tuesday.  No, I mean this week, this week, Tuesday.",
             "Can we book a call for Tuesday this week?", "next week, Monday", "Tuesday this week"),
            ("Could we meet next Friday? No, I mean this Monday.", "Could we meet this Monday?", "next Friday", "this Monday"),
            ("Can we meet Tuesday next week? No, I mean Wednesday this week at 3 PM with Priya.  Also send the deck.",
             "Can we meet Wednesday this week at 3 PM with Priya?  Also send the deck.", "Tuesday next week", "Wednesday this week"),
            ("Book Tuesday next week, no I mean Wednesday, no I mean Thursday this week.",
             "Book Thursday this week.", "Tuesday next week", "Thursday this week"),
            ("Move it to Thursday, no wait, Friday.", "Move it to Friday.", "Thursday", "Friday"),
            ("Don’t cancel. Can we book Tuesday next week, no I mean Wednesday this week?",
             "Don’t cancel. Can we book Wednesday this week?", "Tuesday next week", "Wednesday this week"),
            ("book next week Tuesday no I mean this week Wednesday", "book Wednesday this week", "next week Tuesday", "Wednesday this week"),
            ("Meet Monday? NO, I MEAN next Friday at 3pm", "Meet next Friday at 3pm?", "Monday", "next Friday"),
            ("Meet Tuesday, I meant Friday next week with Alex.", "Meet Friday next week with Alex.", "Tuesday", "Friday next week"),
            ("I really, really, really like this. Meet Monday, no wait, next Friday.",
             "I really, really, really like this. Meet next Friday.", "Monday", "next Friday"),
            ("I really, really, really like this. Scratch that. Meet next Tuesday, no wait, next Friday.",
             "Meet next Friday.", "next Tuesday", "next Friday")
        ] {
            for language in [nil, "en_AU"] {
                let live = TranscriptCleanup.live(spoken, vocabulary: words, language: language)
                #expect(live.text == wanted)
                #expect(TranscriptCleanup.rules(spoken, vocabulary: words, language: language) == wanted)
                let dates = live.corrections.filter { !$0.replacement.isEmpty }
                #expect(dates.map(\.original) == [source])
                #expect(dates.map(\.replacement) == [target])
            }
        }
    }

    @Test func noPartialEdits() {
        let unsupported = ["last", "past", "previous", "following", "coming", "every", "first", "second",
                           "each", "other", "third", "next this", "maybe", "either", "only", "not"]
        let inputs = [
            "We met last Tuesday, no I mean Wednesday this week.", "Meet every Friday, no wait, Saturday.",
            "Meet Tuesday and Wednesday, no I mean Thursday.", "Meet Monday to Wednesday, no I mean Thursday.",
            "Meet Monday through Wednesday, no I mean Thursday.", "Meet Monday, Wednesday, no wait, Thursday.",
            "Meet Monday-Wednesday, no wait, Thursday.", "Meet Monday – Wednesday, no wait, Thursday.",
            "Let’s sync next week. Tuesday, no wait, Wednesday works.",
            "Are you free Monday next week? No, I mean Tuesday next week is better.",
            "Can we meet Tuesday next week at 3 pm? No, I mean Wednesday next week.",
            "Meet Monday with Lee, no wait, Friday.", "Book next Tuesday, no I mean Wednesday.",
            "Do not book Tuesday, no wait, Wednesday", "Book Tuesday, no, I mean Wednesday or Friday.",
            "Book Tuesday? No, I mean Wednesday. No, I mean…", "I meant to email her.",
            "Book Tuesday? No, I mean Wednesday. No, I", "Book Monday, no wait, Tuesday, no wait, last Friday.",
            "Book Monday, no wait, Tuesday, no wait, Friday to Saturday.",
            "Book Monday, no wait, Tuesday and Friday.", "Book Monday, no wait, Tuesday, Friday.",
            "Book Monday, no wait, Tuesday-Friday.", "Book Monday, no wait, Tuesday at 3pm or 4pm.",
            "Book Monday, no wait, Tuesday with Lee and Maya.", "Book Monday, no wait, Tuesday at 30pm.",
            "Book Monday, no wait, next Friday this week.", "Book next Monday this week, no wait, next Friday.",
            "Book 2 cars Monday, no wait, Tuesday.", "Book at three on Monday, no wait, Tuesday.",
            "Book Monday, no wait. Friday.", "Book Monday, no wait, next week. Friday.",
            "Book Tuesday? No, I mean Wednesday. No, I mean.", "Book Monday, no wait, Tuesday unless approved.",
            "Say “Meet Tuesday, no wait, Wednesday.”", "echo /tmp/Tuesday, no wait, Wednesday.",
            "Book Tuesday,\nno wait, Wednesday."
        ] + unsupported.map { "Meet \($0) Tuesday, no wait, Friday." }
        for spoken in inputs {
            let live = TranscriptCleanup.live(spoken, vocabulary: words)
            #expect(live.text == spoken)
            #expect(live.corrections.isEmpty, "\(spoken)")
            #expect(TranscriptCleanup.rules(spoken, vocabulary: words) == spoken)
        }
    }

    @Test func localProtection() {
        let dictionary = Vocabulary(terms: [], replacements: ["Friday": "Monday", "team": "group"], takeBacks: TakeBack.defaults)
        let input = "Um, tell the team. Meet next Monday, no wait, this Friday. Tell the team."
        #expect(TranscriptCleanup.rules(input, vocabulary: dictionary) == "Tell the group. Meet this Friday. Tell the group.")
        let rejected = "Meet next Friday, no wait, Monday."
        #expect(TranscriptCleanup.rules(rejected, vocabulary: dictionary) == rejected)
        for cues in [[], ["actually"], ["I meant"]] {
            let raw = "Meet Tuesday, no wait, Friday."
            #expect(TranscriptCleanup.rules(raw, vocabulary: Vocabulary(terms: [], takeBacks: cues)) == raw)
        }
        let raw = "Meet Tuesday, no wait, Friday."
        #expect(TranscriptCleanup.rules(raw, vocabulary: words, language: "de_DE") == raw)
    }

    @Test func dateDecisionAndUTF8Offsets() throws {
        let input = "Um, café next Friday? No, I mean this Monday at 3 pm with Priya."
        let live = TranscriptCleanup.live(input, vocabulary: words)
        let final = TranscriptCleanup.result(input, vocabulary: words)
        #expect(live == final)
        #expect(final.dateDisposition == .resolved)
        let event = try #require(live.corrections.first)
        let from = try #require(event.originalUTF8)
        let to = try #require(event.replacementUTF8)
        #expect(Array(input.utf8)[from].elementsEqual("next Friday".utf8))
        #expect(Array(final.text.utf8)[to].elementsEqual("this Monday".utf8))
        let incomplete = input + " No, I mean"
        let refused = TranscriptCleanup.live(incomplete, vocabulary: words)
        #expect(refused.dateDisposition == .preserved)
        #expect(refused.corrections.isEmpty)
        #expect(TranscriptCleanup.live("I meant to call.", vocabulary: words).dateDisposition == .none)
    }

    @Test func adjacentThoughts() {
        for (raw, wanted) in [
            ("Meet Monday, no wait, Friday. Scratch that. Meet Friday, no wait, Sunday. Scratch that. Keep this.", "Keep this."),
            ("Keep this. Meet Monday, no wait, Friday. Scratch that.", "Keep this."),
            ("Keep this. Meet Monday, no wait, Friday. Scratch that. Send the memo.", "Keep this. Send the memo."),
            ("Meet next Friday, no wait, this Monday. Meet Monday, no wait, next Thursday.",
             "Meet this Monday. Meet next Thursday."),
            ("Meet next Monday, no wait, Tuesday. Also book Friday, no wait, Saturday.",
             "Meet next Monday, no wait, Tuesday. Also book Saturday."),
            ("Meet Monday? No, I mean Tuesday at 3 pm with Priya. Also bring lunch.",
             "Meet Tuesday at 3 pm with Priya? Also bring lunch.")
        ] {
            #expect(TranscriptCleanup.rules(raw, vocabulary: words) == wanted)
        }
    }

    @Test func unfinishedAndUnsupportedChains() {
        for raw in [
            "Meet Monday, no wait, Friday. No, I mean last week, Tuesday.",
            "Meet Monday, no wait, Friday. No, I mean this week, next week, Tuesday.",
            "Meet Monday, no wait, Friday. No, I mean Tuesday at 3pm with Them.",
            "Meet Monday, no wait, Friday. No, I mean Tuesday with Anyone.",
            "Meet Monday, no wait, Friday. No, I mean Tuesday with You.",
            "Meet Monday, no wait, Friday. No, I mean Tuesday with Alice or Maya.",
            "Meet Friday? No, I mean Tuesday, no I mean this week.",
            "Meet Monday, no wait, Friday. No, I mean Tuesday with Priya at 3 pm.",
            "Meet Monday, no wait, Friday. No, I mean Tuesday with Priya at 3 pm. No wait, Wednesday.",
            "Meet Monday, no wait, Friday. No, I mean Tuesday, no I mean next Monday next week.",
            "Meet next Monday, no wait, Friday. No, I mean Tuesday.",
            "Meet Monday, no wait, Friday. No, I mean next Tuesday, no I mean last Sunday."
        ] {
            let live = TranscriptCleanup.live(raw, vocabulary: words)
            #expect(live.dateDisposition == .preserved)
            #expect(live.text == raw)
            #expect(live.corrections.isEmpty)
        }
    }

    @Test func preservesBoundaries() {
        for (raw, wanted) in [
            ("Monday, no wait, Friday. Meet Monday, no wait, Tuesday. Scratch that. Finish.",
             "Friday. Finish."),
            ("Keep it. Meet Monday, no wait, Friday. Scratch that. Meet Monday, no wait, Saturday.",
             "Keep it. Meet Saturday."),
            ("Meet Monday, no wait, Tuesday new line of credit.", "Meet Monday, no wait, Tuesday new line of credit."),
            ("Meet Monday, no wait, Tuesday new line items.", "Meet Monday, no wait, Tuesday new line items."),
            ("Meet Monday, no wait, Tuesday with Me.", "Meet Monday, no wait, Tuesday with Me."),
            ("Meet Monday, no wait, Tuesday at 3, pm.", "Meet Monday, no wait, Tuesday at 3, pm."),
            ("Meet Monday, no wait, Tuesday with, Alex.", "Meet Monday, no wait, Tuesday with, Alex."),
            ("Meet Monday, no wait, Tuesday with Alex.", "Meet Tuesday with Alex.")
        ] {
            #expect(TranscriptCleanup.rules(raw, vocabulary: words) == wanted)
        }
    }
}
