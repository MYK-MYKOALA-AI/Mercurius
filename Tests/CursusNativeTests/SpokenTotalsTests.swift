import Foundation
import CursusCore
import Testing
@testable import CursusVox

@MainActor @Test func totalsSeedOnlyWhenMissingAndRollAtLocalMidnight() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Australia/Sydney"))
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 4, hour: 23, minute: 59)))
    defaults.set(17, forKey: "spokenWordsToday")
    defaults.set("2026-10-04", forKey: "costDay")
    let totals = SpokenTotals(defaults: defaults)
    #expect(totals.snapshot(at: now, calendar: calendar) == .init(lifetime: 17, today: 17))
    #expect(defaults.integer(forKey: "spokenWordsAllTime") == 17)
    #expect(totals.snapshot(at: now + 60, calendar: calendar) == .init(lifetime: 17, today: 0))
    totals.recognized(4, raw: "I can't deploy 42 builds.")
    totals.decided(4, outcomes: [.copied, .pasteSentUnconfirmed], permitted: true, row: nil,
                   at: now + 60, calendar: calendar)
    #expect(defaults.string(forKey: "costDay") == "2026-10-05")
    #expect(SpokenTotals(defaults: defaults).snapshot(at: now + 60, calendar: calendar) == .init(lifetime: 22, today: 5))
    defaults.set(0, forKey: "spokenWordsAllTime")
    #expect(SpokenTotals(defaults: defaults).snapshot(at: now + 60, calendar: calendar).lifetime == 0)
}

@MainActor @Test func onlyTheFirstSuccessfulDeliveryCountsRawWords() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(123_456, forKey: "spokenWordsAllTime")
    defaults.set(700, forKey: "spokenWordsToday")
    defaults.set("2025-01-01", forKey: "costDay")
    let totals = SpokenTotals(defaults: defaults)
    #expect(totals.snapshot() == .init(lifetime: 123_456, today: 0))
    #expect(SpokenTotals.wordCount(" … !!! 👋 ") == 0)
    let row = UUID()
    totals.recognized(1, raw: "um send this no wait send that")
    totals.decided(1, outcomes: [.recognized, .copied, .pasteSentUnconfirmed, .pasteConfirmed], permitted: true, row: row)
    totals.recognized(1, raw: "duplicate")
    totals.decided(1, outcomes: [.insertedConfirmed], permitted: true, row: row)
    totals.copied(row)
    totals.recognized(2, raw: "cancelled or secure")
    totals.decided(2, outcomes: [.copied], permitted: false, row: nil)
    totals.recognized(3, raw: "failed")
    totals.decided(3, outcomes: [.recognized, .deliveryBlocked], permitted: true, row: nil)
    #expect(totals.snapshot() == .init(lifetime: 123_463, today: 7))
    let retry = UUID()
    totals.awaitCopy(retry, count: SpokenTotals.wordCount("two words"))
    #expect(totals.snapshot().today == 7)
    let relaunched = SpokenTotals(defaults: defaults)
    relaunched.copied(retry)
    relaunched.copied(retry)
    relaunched.copied(UUID())
    relaunched.retainPending(in: [])
    #expect(SpokenTotals(defaults: defaults).snapshot() == .init(lifetime: 123_465, today: 9))
    #expect(defaults.persistentDomain(forName: suite)?.values.contains(where: { $0 is String && ($0 as? String)?.contains("send") == true }) == false)
}

@MainActor @Test func policySubmissionCountsOnceIncludingLateConfirmation() throws {
    final class Clock: PolicyClock { var now: TimeInterval = 0 }
    let clock = Clock()
    let policy = Policy(clock: clock)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let words = SpokenTotals(defaults: defaults)
    let field = Destination(process: "app", window: "window", element: "field", classification: .normal,
                            enabled: true, editable: true, route: .qualifiedClipboard)
    var context = Context(destination: field, clipboardCounter: 10)
    policy.setCopyEnabled(true)
    func recognize() -> UInt64 {
        #expect(policy.start(context: context))
        let id = policy.generation
        policy.send(.startClipboardSample(id, 10))
        policy.send(.inputReady(id))
        policy.stop()
        let event = Event.recognizedSpeech(id, "um send this no wait send that", Vocabulary(terms: []),
                                            language: "en", spokenBreaks: true)
        words.observe(event, policy: policy)
        policy.send(event)
        return id
    }
    func drain() -> CommitToken? {
        var token: CommitToken?
        for action in policy.drainActions() {
            if case .commitReady(let next) = action { token = next }
            if case let .decision(id, outcomes) = action {
                words.decided(id, outcomes: outcomes, permitted: policy.generation == id, row: nil)
            }
        }
        return token
    }

    let cancelled = recognize()
    policy.send(.final(cancelled, "send that"))
    policy.cancel()
    _ = drain()
    let secure = recognize()
    policy.send(.final(secure, "send that"))
    policy.send(.observed(.init(destination: nil, secureEventInput: true)))
    _ = drain()
    #expect(words.snapshot().today == 0)

    let id = recognize()
    policy.send(.final(id, "send that"))
    let copy = try #require(drain())
    _ = policy.commit(copy, context: context) { _ in .copied(attributableCounter: 11) }
    let paste = try #require(drain())
    context.clipboardCounter = 11
    _ = policy.commit(paste, context: context) { _ in .pasteSent }
    _ = drain()
    policy.confirmPaste(id)
    _ = drain()
    #expect(policy.lastOutcomes.contains(.pasteConfirmed))
    #expect(words.snapshot() == .init(lifetime: 7, today: 7))
}

@MainActor @Test func clearingOrExpiringHistoryKeepsTotalsAndRemovesPendingCounts() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    let words = SpokenTotals(defaults: defaults)
    let store = DictationHistory(directory: directory)
    let now = Date()
    let first = DictationItem(text: "Synthetic words", at: now)
    let second = DictationItem(text: "Pending retry", at: now)
    #expect(store.add(first, permitted: true))
    #expect(store.add(second, permitted: true))
    words.recognized(1, raw: first.text)
    words.decided(1, outcomes: [.insertedConfirmed], permitted: true, row: first.id)
    words.awaitCopy(second.id, count: 2)
    store.purge(now: now.addingTimeInterval(DictationItem.lifetime))
    words.retainPending(in: store.items)
    #expect(store.items.isEmpty)
    words.copied(second.id)
    #expect(store.clearAll())
    #expect(SpokenTotals(defaults: defaults).snapshot().lifetime == 2)
}
