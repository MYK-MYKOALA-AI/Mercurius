import Foundation

public struct LearningApp: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

public struct VocabularySuggestion: Codable, Equatable, Sendable, Identifiable {
    public enum Source: String, Codable, Sendable { case correction, repeated }
    public let id: UUID
    public var term: String
    public var from: String?
    public var source: Source
    public var count: Int
    public var timestamp: Date
    public var app: LearningApp?
    public var label: String { from.map { $0 + " → " + term } ?? term }
    var key: String { (app?.id ?? "") + ":" + (from ?? "").lowercased() + "→" + term.lowercased() }
}
public struct VocabularyChange: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let term: String
    public let from: String?
    public let addedTerm: Bool
    public let addedRule: Bool
    public let revision: Int
    public var recognitionOnlyBefore: Bool? = nil
    public var recognitionOnlyAfter: Bool? = nil
}
public struct VocabularyInbox: Codable, Equatable, Sendable {
    public enum Approval: Sendable { case hintOnly, hintAndReplacement }
    public var version = 1
    public private(set) var pending: [VocabularySuggestion] = []
    public private(set) var ignored: [VocabularySuggestion] = []
    public private(set) var accepted: [VocabularyChange] = []
    // Separate from the bounded legacy change history. Evicting an undo entry
    // must never delete a rule. Optional storage decodes existing V1 inboxes.
    private var saved: [LearnedRule]?
    public var rules: [LearnedRule] { saved ?? [] }
    public init() {}
    // `pending` ages out and `accepted` is capped, but `ignored` had no bound at all: every
    // dismissed suggestion stayed for the life of the install, inside one UserDefaults value.
    // The oldest dismissals are now dropped first, which is the only case in which a dismissed
    // suggestion can be offered again; recent dismissals are still remembered.
    public static let ignoredLimit = 200
    public mutating func purge(now: Date = Date()) {
        pending.removeAll { now.timeIntervalSince($0.timestamp) >= 30*86400 }
        if ignored.count > Self.ignoredLimit { ignored.removeFirst(ignored.count - Self.ignoredLimit) }
    }
    public mutating func suggest(term: String, from: String?, source: VocabularySuggestion.Source, count: Int = 1, now: Date = Date(), app: LearningApp? = nil) {
        purge(now: now)
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.count <= Vocabulary.maxTermLength else { return }
        let suggestion = VocabularySuggestion(id: UUID(),term: term,from: from,source: source,count: count,timestamp: now,app: app)
        guard !ignored.contains(where: { $0.key == suggestion.key }) else { return }
        if let i = pending.firstIndex(where: { $0.key == suggestion.key }) {
            // Consent is bound to the exact spellings displayed. Replace
            // the ID too so a stale button cannot approve a revised proposal.
            if pending[i].term != term || pending[i].from != from {
                pending[i] = suggestion
                return
            }
            pending[i].count = min(Int.max-1, max(pending[i].count,count))
            pending[i].timestamp = now
        } else if pending.count < 100 { pending.append(suggestion) }
    }
    public mutating func ignore(_ id: UUID) {
        guard let i = pending.firstIndex(where: { $0.id == id }) else { return }
        // Ignored choices stay until the user restores them, or until `purge` drops the oldest
        // past `ignoredLimit`. A forgotten dismissal is never reactivated silently: it can only
        // come back as a fresh suggestion the user sees again.
        ignored.append(pending.remove(at: i))
    }
    @discardableResult public mutating func restore(_ id: UUID, now: Date = Date()) -> Bool {
        purge(now: now)
        guard pending.count < 100, let index = ignored.firstIndex(where: { $0.id == id }) else { return false }
        var suggestion = ignored.remove(at: index)
        suggestion.timestamp = now
        pending.append(suggestion)
        return true
    }
    public mutating func accept(_ id: UUID, editedTerm: String? = nil, terms: [String], replacements: [String:String], revision: Int = 0, approval: Approval = .hintAndReplacement, wasRecognitionOnly: Bool? = nil, now: Date = Date()) -> (terms: [String], replacements: [String:String])? {
        purge(now: now)
        guard let suggestion = pending.first(where: { $0.id == id }) else { return nil }
        let term = (editedTerm ?? suggestion.term).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.count <= Vocabulary.maxTermLength else { return nil }
        let added = !terms.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame })
        guard !added || terms.count < Vocabulary.maxTerms else { return nil }
        var rules = replacements; var addedRule = false
        if approval == .hintAndReplacement, let from = suggestion.from, from.caseInsensitiveCompare(term) != .orderedSame {
            if let existing = rules.first(where: { $0.key.caseInsensitiveCompare(from) == .orderedSame }) {
                guard existing.value == term else { return nil }
            } else { rules[from.lowercased()] = term; addedRule = true }
        }
        var change = VocabularyChange(id: UUID(),term: term,from: suggestion.from,addedTerm: added,addedRule: addedRule,revision: revision)
        change.recognitionOnlyBefore = wasRecognitionOnly
        change.recognitionOnlyAfter = wasRecognitionOnly.map { approval == .hintAndReplacement ? false : added ? true : $0 }
        accepted.append(change); if accepted.count > 100 { accepted.removeFirst() }
        pending.removeAll { $0.id == id }
        return (added ? terms+[term] : terms,rules)
    }
    public mutating func undo(_ id: UUID, terms: [String], replacements: [String:String], revision: Int = 0, recognitionOnly: Bool? = nil) -> (terms: [String], replacements: [String:String])? {
        guard let change = accepted.first(where: { $0.id == id }), change.revision == revision else { return nil }
        if let expected = change.recognitionOnlyAfter, recognitionOnly != expected { return nil }
        var rules = replacements
        if change.addedRule, let from = change.from {
            let keys = rules.keys.filter { $0.lowercased() == from.lowercased() }
            guard keys.count == 1, let key = keys.first, rules[key] == change.term else { return nil }
            rules.removeValue(forKey: key)
        }
        var words = terms
        if change.addedTerm {
            guard words.contains(change.term) else { return nil }
            // Another accepted or manually entered correction may now depend on this term.
            if !rules.values.contains(change.term) { words.removeAll { $0 == change.term } }
        }
        accepted.removeAll { $0.id == id }; return (words,rules)
    }
}


public struct LearnedRule: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let suggestion: VocabularySuggestion
    public let everywhere: Bool
    public let promoted: Bool
    public var source: String { suggestion.from ?? suggestion.term }
    public var scope: String { everywhere ? "Everywhere" : suggestion.app?.name ?? "This app" }
}

extension VocabularyInbox {
    public enum Choice: Sendable { case here, everywhere, skip, undo, remove }
    public enum Failure: Error, Equatable { case unavailable, conflict, full }

    // Commit the inbox as a single value so a failed write cannot lose the
    // suggestion while saving its replacement, or vice versa.
    public mutating func choose(_ choice: Choice, id: UUID, manual: [String: String], now: Date = Date()) throws {
        purge(now: now)
        if choice == .skip {
            guard pending.contains(where: { $0.id == id }) else { throw Failure.unavailable }
            ignore(id)
            return
        }
        let prior = rules.first { $0.id == id }
        if choice == .remove || choice == .undo {
            guard let prior else { throw Failure.unavailable }
            let newerLocal = rules.contains {
                !$0.everywhere && $0.suggestion.app?.id == prior.suggestion.app?.id
                    && $0.source.lowercased() == prior.source.lowercased()
            }
            saved = rules.filter { $0.id != id }
            if choice == .undo && prior.promoted && !newerLocal {
                saved?.append(LearnedRule(id: UUID(), suggestion: prior.suggestion, everywhere: false, promoted: false))
            }
            return
        }
        let global = choice == .everywhere
        guard let item = pending.first(where: { $0.id == id }) ?? prior?.suggestion,
              global || item.app != nil, prior == nil || (global && prior?.everywhere == false) else {
            throw Failure.unavailable
        }
        let source = (item.from ?? item.term).lowercased()
        guard !source.isEmpty, source.count <= Vocabulary.maxTermLength else { throw Failure.unavailable }
        let existing = rules.first {
            $0.id != id && $0.source.lowercased() == source && $0.everywhere == global
                && (global || $0.suggestion.app?.id == item.app?.id)
        }
        let manualMatch = manual.first { $0.key.lowercased() == source }
        if let existing, existing.suggestion.term != item.term { throw Failure.conflict }
        if global, let manualMatch, manualMatch.value != item.term { throw Failure.conflict }
        if existing == nil && !(global && manualMatch != nil) {
            guard prior != nil || rules.count < Vocabulary.maxTerms else { throw Failure.full }
            var updated = rules.filter { $0.id != id }
            updated.append(LearnedRule(id: UUID(), suggestion: item, everywhere: global, promoted: prior != nil))
            saved = updated
        }
        pending.removeAll { $0.id == id }
    }

    public func replacements(for appID: String?, manual: [String: String]) -> [String: String] {
        var merged = manual
        let explicit = Set(manual.keys.map { $0.lowercased() })
        for rule in rules where rule.everywhere && !explicit.contains(rule.source.lowercased()) {
            merged[rule.source.lowercased()] = rule.suggestion.term
        }
        if let appID {
            let local = rules.filter { !$0.everywhere && $0.suggestion.app?.id == appID }
            let keys = Set(local.map { $0.source.lowercased() })
            merged = merged.filter { !keys.contains($0.key.lowercased()) }
            for rule in local { merged[rule.source.lowercased()] = rule.suggestion.term }
        }
        return merged
    }
}
