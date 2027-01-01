import Foundation
import Testing
import CursusCore
@testable import CursusVox

@MainActor @Test func spellCheckerUsesEnglishAndPreservesCase() {
    let common = CorrectionWatch.isCommonWord("Monday") { word, language in
        #expect(word == "Monday")
        #expect(language == "en")
        return NSRange(location: NSNotFound, length: 0)
    }
    #expect(common)
}

@MainActor @Test func spellCheckerRejectsFlaggedWords() {
    for start in [0, 3] {
        let common = CorrectionWatch.isCommonWord("qzxqzxqzx") { _, _ in
            NSRange(location: start, length: 3)
        }
        #expect(!common)
    }
}

// The system service can time out on hosted runners and report no misspelling.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["CURSUS_TEST_SPELL_CHECKER"] == "1"))
func commonWordsAreRecognisedByTheSpellChecker() {
    #expect(CorrectionWatch.isCommonWord("blue"))
    // Brand names can enter Apple's dictionary or the user's learned words.
    #expect(!CorrectionWatch.isCommonWord("qzxqzxqzx"))
}

@Test func missingOrInvalidCursorDoesNotBecomeACharacterIndex() {
    let text = "A🙂B"
    #expect(CorrectionWatch.caret(in: text, selected: CFRange(location: -1, length: 0)) == nil)
    #expect(CorrectionWatch.caret(in: text, selected: CFRange(location: 5, length: 0)) == nil)
    #expect(CorrectionWatch.caret(in: text, selected: CFRange(location: 2, length: 0)) == nil)
    #expect(CorrectionWatch.caret(in: text, selected: CFRange(location: 0, length: 1)) == nil)
    #expect(CorrectionWatch.caret(in: text, selected: CFRange(location: 0, length: 0)) == 0)
    #expect(CorrectionWatch.caret(in: text, selected: CFRange(location: 3, length: 0)) == 2)
    #expect(CorrectionWatch.caret(in: text, selected: CFRange(location: 4, length: 0)) == 3)
}

@MainActor @Test func thePasteIsFoundEvenWhenTheCaretDoesNotSayWhere() {
    #expect(CorrectionWatch.pastedStart(in: "Note: hello there", pasted: "hello there", caret: 17) == 6)
    #expect(CorrectionWatch.pastedStart(in: "Note: hello there", pasted: "hello there", caret: 0) == 6)
    #expect(CorrectionWatch.pastedStart(in: "Note: hello there", pasted: "hello there", caret: nil) == 6)
    #expect(CorrectionWatch.pastedStart(in: "hi hi", pasted: "hi", caret: nil) == nil)
    #expect(CorrectionWatch.pastedStart(in: "hi hi", pasted: "hi", caret: 5) == 3)
    #expect(CorrectionWatch.pastedStart(in: "nothing", pasted: "hello", caret: nil) == nil)
}

@MainActor @Test func germanNounsStayOrdinaryWhenLearningCorrections() {
    let code = CorrectionWatch.spellingLanguage("de-DE", text: "Haus")
    let common = CorrectionWatch.isCommonWord("Haus", language: code) { word, language in
        #expect(language == "de")
        return NSRange(location: word == "Haus" && language == "de" ? NSNotFound : 0, length: 0)
    }
    #expect(common)
}
