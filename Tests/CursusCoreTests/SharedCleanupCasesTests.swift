import Foundation
import Testing
@testable import CursusCore

// The Linux and Windows app has its own copy of the spoken-word cleanup. Both apps
// read these cases, so a rule changed on one side fails the other until it follows.
// After a deliberate rule change: UPDATE_CLEANUP_CASES=1 swift test --filter SharedCleanupCases
private struct SharedCases: Codable {
    struct Words: Codable { var language: String?; var terms: [String]; var replacements: [String: String] }
    struct Case: Codable { var vocabulary: String; var heard: String; var typed: String }
    var vocabularies: [String: Words]
    var cases: [Case]
}

@Suite struct SharedCleanupCasesTests {
    @Test func cleanupMatchesTheSharedCases() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Shared/cleanup-cases.json")
        var shared = try JSONDecoder().decode(SharedCases.self, from: Data(contentsOf: file))
        let words = shared.vocabularies.mapValues { Vocabulary.effective(terms: $0.terms, replacements: $0.replacements) }
        let update = ProcessInfo.processInfo.environment["UPDATE_CLEANUP_CASES"] != nil
        for index in shared.cases.indices {
            let item = shared.cases[index]
            let typed = TranscriptCleanup.rules(item.heard, vocabulary: try #require(words[item.vocabulary]),
                                                language: shared.vocabularies[item.vocabulary]?.language)
            if update { shared.cases[index].typed = typed } else { #expect(typed == item.typed, "\(item.heard)") }
        }
        #expect(shared.cases.count > 1000)
        guard update else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(shared).write(to: file)
    }
}
