import Foundation
import Testing
@testable import CursusCore

@Suite struct CorrectionLearningTests {
    @Test func spokenProductNames() {
        for heard in ["tea three code", "tee three code", "t3 code", "T three code", "T3 code"] {
            let before = "Open \(heard) now."
            let result = CorrectionLearner.compare(before: before, pastedAt: 0, pasted: before,
                now: "Open T3 Code now.", isCommonWord: { _ in true })
            guard case .learned(let fix) = result else { Issue.record("Missed \(heard)"); continue }
            #expect(fix.heard == heard)
            #expect(fix.correct == "T3 Code")
        }
    }

    @Test func spokenRestarts() {
        let v = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
        for (heard, expected) in [
            ("Call Alex, no wait, call Sam.", "Call Sam."),
            ("Call Alex, no wait.  Call Sam.", "Call Sam."),
            ("Let's meet at 2 actually 3.", "Let's meet at 3."),
            ("Meet at two, actually three.", "Meet at three."),
            ("Meet at two, actually three days later.", "Meet at two, actually three days later."),
            ("I actually liked it.", "I actually liked it."),
            ("Don't call Alex, no wait, call Sam.", "Don't call Alex, no wait, call Sam."),
            ("Call Alex, no wait, call.", "Call Alex, no wait, call."),
            ("Call Alex, no wait, call off the meeting.", "Call Alex, no wait, call off the meeting.")
        ] {
            #expect(TranscriptCleanup.rules(heard, vocabulary: v, language: "en") == expected)
        }
    }
}

extension CorrectionLearningTests {
    @Test func learnPromoteAndUndoAcrossRestart() throws {
        let app = LearningApp(id: "example.editor", name: "Editor")
        var inbox = VocabularyInbox()
        inbox.suggest(term: "Koda", from: "Coda", source: .correction, app: app)
        let id = try #require(inbox.pending.first?.id)
        func apply(_ appID: String?) -> String {
            let v = Vocabulary.effective(terms: [], replacements: inbox.replacements(for: appID, manual: [:]))
            return TranscriptCleanup.rules("Ask Coda.", vocabulary: v, language: "en")
        }
        #expect(apply(app.id) == "Ask Coda.")
        try inbox.choose(.here, id: id, manual: [:])
        inbox = try JSONDecoder().decode(VocabularyInbox.self, from: JSONEncoder().encode(inbox))
        #expect(apply(app.id) == "Ask Koda.")
        #expect(apply("other") == "Ask Coda.")
        #expect(apply(nil) == "Ask Coda.")
        let local = try #require(inbox.rules.first)
        #expect(throws: VocabularyInbox.Failure.conflict) {
            try inbox.choose(.everywhere, id: local.id, manual: ["coda":"CODA"])
        }
        try inbox.choose(.everywhere, id: local.id, manual: [:])
        #expect(apply("other") == "Ask Koda.")
        #expect(throws: VocabularyInbox.Failure.unavailable) {
            try inbox.choose(.undo, id: local.id, manual: [:])
        }
        try inbox.choose(.undo, id: try #require(inbox.rules.first?.id), manual: [:])
        #expect(apply("other") == "Ask Coda.")
        #expect(apply(app.id) == "Ask Koda.")
        try inbox.choose(.remove, id: try #require(inbox.rules.first?.id), manual: [:])
        #expect(apply(app.id) == "Ask Coda.")
    }

    @Test func skipAndExpireAreScoped() throws {
        var inbox = VocabularyInbox()
        let a = LearningApp(id: "a", name: "A")
        let b = LearningApp(id: "b", name: "B")
        for app in [a, b] { inbox.suggest(term: "T3 Code", from: "tea three code", source: .correction, app: app) }
        #expect(inbox.pending.count == 2)
        try inbox.choose(.skip, id: try #require(inbox.pending.first?.id), manual: [:])
        inbox.suggest(term: "T3 Code", from: "tea three code", source: .correction, app: a)
        #expect(inbox.pending.map(\.app) == [b])
        let id = try #require(inbox.pending.first?.id)
        #expect(throws: VocabularyInbox.Failure.unavailable) {
            try inbox.choose(.everywhere, id: id, manual: [:], now: Date().addingTimeInterval(31 * 86400))
        }
        #expect(inbox.rules.isEmpty)
    }
}

extension CorrectionLearningTests {
    @Test func fusedNameStaysInContext() throws {
        let text = "Send this Dakota."
        guard case let .learned(fix) = CorrectionLearner.compare(before: text, pastedAt: 0,
                pasted: text, now: "Send this to Koda.") else {
            Issue.record("No suggestion for a merged preposition")
            return
        }
        var inbox = VocabularyInbox()
        inbox.suggest(term: fix.correct, from: fix.heard, source: .correction)
        try inbox.choose(.everywhere, id: try #require(inbox.pending.first?.id), manual: [:])
        let v = Vocabulary.effective(terms: [], replacements: inbox.replacements(for: nil, manual: [:]))
        #expect(v.apply(text) == "Send this to Koda.")
        #expect(v.apply("North Dakota.") == "North Dakota.")
    }
}

extension CorrectionLearningTests {
    @Test func legacyInboxAndLaterLocalEditsSurvivePromotionUndo() throws {
        var inbox = try JSONDecoder().decode(VocabularyInbox.self,
            from: Data(#"{"version":1,"pending":[],"ignored":[],"accepted":[]}"#.utf8))
        let app = LearningApp(id: "app", name: "Editor")
        inbox.suggest(term: "Koda", from: "Coda", source: .correction, app: app)
        try inbox.choose(.here, id: try #require(inbox.pending.first?.id), manual: [:])
        try inbox.choose(.everywhere, id: try #require(inbox.rules.first?.id), manual: [:])
        let promoted = try #require(inbox.rules.first?.id)
        inbox.suggest(term: "KODA", from: "Coda", source: .correction, app: app)
        try inbox.choose(.here, id: try #require(inbox.pending.first?.id), manual: [:])
        try inbox.choose(.undo, id: promoted, manual: [:])
        #expect(inbox.rules.count == 1)
        #expect(inbox.replacements(for: app.id, manual: [:]) == ["coda": "KODA"])
        #expect(inbox.replacements(for: nil, manual: [:]).isEmpty)
    }
}

extension CorrectionLearningTests {
    @Test func changingCapitalisationInvalidatesEarlierApproval() throws {
        var inbox = VocabularyInbox()
        let app = LearningApp(id: "editor", name: "Editor")
        inbox.suggest(term: "Koda", from: "Coda", source: .correction, app: app)
        let oldID = try #require(inbox.pending.first?.id)
        inbox.suggest(term: "KODA", from: "Coda", source: .correction, app: app)
        #expect(inbox.pending.map(\.term) == ["KODA"])
        #expect(throws: VocabularyInbox.Failure.unavailable) {
            try inbox.choose(.here, id: oldID, manual: [:])
        }
        #expect(inbox.rules.isEmpty)
    }
}
