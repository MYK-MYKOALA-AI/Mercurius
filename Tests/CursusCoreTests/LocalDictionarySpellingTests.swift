import Testing
@testable import CursusCore

struct LocalDictionarySpellingTests {
    @Test func acceptedCompoundHandlesSplitAndJoinedLocalResultsWithoutNewProviderRules() {
        let terms = ["BlueRiver", "Kestrel"]
        let vocab = Vocabulary.effective(terms: terms, replacements: [:])
        #expect(vocab.terms == terms && vocab.cleanupTerms == terms)
        #expect(vocab.replacements.count == 1)
        #expect(vocab.replacements.first?.from == "blue river")
        #expect(vocab.replacements.first?.to == "BlueRiver")
        #expect(TranscriptCleanup.rules("Please ask blue river.", vocabulary: vocab) == "Please ask BlueRiver.")
        #expect(TranscriptCleanup.rules("Please ask blueriver.", vocabulary: vocab) == "Please ask BlueRiver.")
        #expect(TranscriptCleanup.rules("Please ask blue rover.", vocabulary: vocab) == "Please ask blue rover.")
        #expect(vocab.apply("blueriver   BLUERIVER, blueriver!") == "BlueRiver   BlueRiver, BlueRiver!")
        #expect(vocab.appliedCorrections(in: "blueriver blueriver!") == ["blueriver → BlueRiver"])
        #expect(vocab.appliedCorrections(in: "BlueRiver").isEmpty)
    }

    @Test func recognitionOnlyNeverCreatesAnAutomaticSpellingOrSplitRule() {
        let terms = ["BlueRiver", "Kestrel"]
        let hints = Vocabulary.effective(terms: terms, replacements: [:], recognitionOnly: ["blueriver"])
        #expect(hints.terms == terms && hints.cleanupTerms == ["Kestrel"])
        #expect(hints.replacements.isEmpty)
        #expect(hints.apply("blueriver or blue river") == "blueriver or blue river")
        #expect(hints.appliedCorrections(in: "blueriver").isEmpty)
        let manual = Vocabulary.effective(terms: terms, replacements: ["blue rover": "BlueRiver"],
                                          recognitionOnly: ["BlueRiver"])
        #expect(manual.apply("blueriver or blue rover") == "blueriver or BlueRiver")
        #expect(manual.cleanupTerms == ["Kestrel"])
    }

    @Test func explicitMappingsWinAndDoNotReportAnIntermediateChange() {
        let manual = Vocabulary.effective(terms: ["BlueRiver"], replacements: [
            "BlueRiver": "BR", "blue river": "the blue river"
        ])
        #expect(manual.apply("blueriver") == "BR")
        #expect(manual.appliedCorrections(in: "blueriver") == ["BlueRiver → BR"])
        #expect(manual.apply("blue river") == "the blue river")
        let replacement = Vocabulary.effective(terms: ["BlueRiver"], replacements: ["blue rover": "BlueRiver"])
        #expect(replacement.apply("please ask blue rover") == "please ask BlueRiver")
    }

    @Test func preserveAmbiguousWordsAndTechnicalLiterals() {
        let vocab = Vocabulary.effective(terms: ["BlueRiver", "CaféKit", "US", "May", "Kestrel"], replacements: [:])
        #expect(vocab.apply("We may take a kestrel with us.") == "We may take a kestrel with us.")
        #expect(vocab.apply("A cafékit, not a cafekit.") == "A CaféKit, not a cafekit.")
        for literal in ["\"blueriver\"", "“blueriver”", "`blueriver`", "see /tmp/blueriver",
                        "blueriver.example", "xblueriver", "blueriver2", "--blueriver", "let blueriver = 1"] {
            #expect(vocab.apply(literal) == literal)
            #expect(vocab.appliedCorrections(in: literal).isEmpty)
        }
    }
}
