import Foundation
import Testing
import CursusCore
@testable import CursusVox

@MainActor @Test func admittedRetryCanFinishAfterAutomaticExpiry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let box = AudioOutbox(directory: root)
    let item = try #require(box.save(Data(repeating: 0, count: 100)))
    let speech = LocalSpeech(recoveryOutbox: box)
    defer { speech.shutdown() }
    speech.retryLocal = { _ in
        box.purge(now: item.at + AudioOutbox.lifetime + 1)
        return ("Move the review.", "en_AU")
    }
    let result = await speech.retry(item, outbox: box)
    #expect(box.list().isEmpty)
    #expect(result?.text == "Move the review.")
}

@MainActor private final class RetryFixture {
    let suite = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    lazy var defaults = UserDefaults(suiteName: suite)!
    lazy var words = SpokenTotals(defaults: defaults)
    lazy var history = DictationHistory(directory: root.appendingPathComponent("History"))
    lazy var box = AudioOutbox(directory: root.appendingPathComponent("Audio"))
    var revoked = false
    lazy var speech = LocalSpeech(microphoneStatus: { .authorized },
                                  speechStatus: { [weak self] in self?.revoked == false ? .authorized : .denied },
                                  recoveryOutbox: box)
    var permitted = true

    func recording() throws -> AudioOutbox.Item {
        try #require(box.save(Data(repeating: 0, count: 100)))
    }

    func run(_ item: AudioOutbox.Item) async -> LocalSpeech.RetryOutcome {
        await speech.recover(item, outbox: box, history: history, words: words, context: .init(),
                             permitted: { self.permitted })
    }

    func expire(_ item: AudioOutbox.Item) {
        box.purge(now: item.at + AudioOutbox.lifetime + 1)
    }

    func close() {
        speech.shutdown()
        speech.retryLocal = { _ in nil }; speech.cleanup = nil
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor @Test func expiryBeforeAdmissionDoesNotReadOrTranscribe() async throws {
    let f = RetryFixture()
    defer { f.close() }
    let item = try f.recording()
    f.expire(item)
    f.speech.retryLocal = { _ in Issue.record("Expired audio reached speech"); return nil }
    let result = await f.run(item)
    guard case let .failed(message) = result else { Issue.record("Missing feedback"); return }
    #expect(message.contains("no longer available"))
    #expect(f.history.items.isEmpty)
}

@MainActor @Test(arguments: [false, true]) func intentionalRemovalAfterAutomaticExpiryRevokesRetry(purge: Bool) async throws {
    let f = RetryFixture()
    defer { f.close() }
    let item = try f.recording()
    f.speech.retryLocal = { _ in ("Move the review.", "en_AU") }
    f.speech.cleanup = { text, _, _ in
        f.expire(item)
        if purge { f.box.purge(all: true) } else { f.box.discard(item) }
        return CleanupOutcome(text: text, model: nil, millis: 0, note: nil)
    }
    #expect(await f.run(item) == .cancelled)
    #expect(f.history.items.isEmpty && f.words.snapshot().lifetime == 0)
}

@MainActor @Test func expiredRetryWithAnUnrelatedShortTapSavesOnceAndNeverPastes() async throws {
    final class Clock: PolicyClock { var now: TimeInterval = 0 }
    let f = RetryFixture()
    defer { f.close() }
    let clock = Clock()
    let policy = Policy(clock: clock)
    let initial = policy.generation
    let item = try f.recording()
    f.speech.retryLocal = { _ in
        f.expire(item)
        #expect(policy.start(mode: .held, context: .init(destination: nil)))
        policy.send(.inputReady(policy.generation))
        clock.now += 0.1
        policy.stop()
        return ("um move the review", "en_AU")
    }
    f.speech.cleanup = { _, _, context in
        #expect(context.savedConfiguration == .recovered)
        return CleanupOutcome(text: "Move the review.", model: nil, millis: 0, note: nil)
    }
    #expect(await f.run(item) == .saved)
    #expect(policy.generation != initial && !policy.isActive)
    #expect(policy.recovery == nil)
    #expect(!policy.drainActions().contains { if case .commitReady = $0 { true } else { false } })
    #expect(f.history.items.map(\.text) == ["Move the review."])
    #expect(f.words.snapshot().lifetime == 0)
    let row = try #require(f.history.items.first)
    f.words.copied(row.id); f.words.copied(row.id)
    #expect(f.words.snapshot().lifetime == 4)
    #expect(f.box.list().isEmpty)
}

@MainActor @Test(arguments: ["cancel", "protected", "quit", "revoked"])
func interruptedRetryCannotCommit(reason: String) async throws {
    let f = RetryFixture()
    defer { f.close() }
    let item = try f.recording()
    f.speech.retryLocal = { _ in ("Synthetic words", "en_AU") }
    f.speech.cleanup = { text, _, _ in
        switch reason {
        case "quit": f.speech.shutdown()
        case "revoked": f.revoked = true
        case "cancel": withUnsafeCurrentTask { $0?.cancel() }
        default: f.permitted = false
        }
        return CleanupOutcome(text: text, model: nil, millis: 0, note: nil)
    }
    let task = Task { await f.run(item) }
    #expect(await task.value == .cancelled)
    #expect(f.history.items.isEmpty && f.words.snapshot().lifetime == 0)
    #expect(f.box.list().count == 1)
}

@MainActor @Test(arguments: ["silent", "failed", "too long", "after cleanup", "disk"])
func feedbackDescribesRetryFailureWithoutClaimingDelivery(reason: String) async throws {
    let f = RetryFixture()
    defer { f.close() }
    let item = try f.recording()
    if reason == "disk" {
        try Data().write(to: f.root.appendingPathComponent("History"))
    }
    f.speech.retryLocal = { _ in
        if reason == "failed" { f.expire(item); return nil }
        if reason == "silent" { return ("   ", "en_AU") }
        return (reason == "too long" ? String(repeating: "w", count: Policy.textLimit + 1) : "some speech", "en_AU")
    }
    if reason == "after cleanup" {
        f.speech.cleanup = { _,_,_ in
            .init(text: String(repeating: "w", count: Policy.textLimit + 1), model: nil, millis: 0, note: nil)
        }
    }
    let outcome = await f.run(item)
    guard case let .failed(message) = outcome else { Issue.record("Missing error"); return }
    #expect(message.contains("no longer available") == (reason == "failed"))
    #expect(f.box.list().isEmpty == (reason == "failed"))
    #expect(f.history.items.isEmpty && f.words.snapshot().lifetime == 0)
}

@MainActor @Test func dateRetrySavesOnceAndCountsOnlyOnCopy() async throws {
    let f = RetryFixture()
    defer { f.close() }
    let item = try f.recording()
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    f.speech.retryLocal = { _ in ("Meet next Friday, no wait, this Monday.", "en_AU") }
    f.speech.cleanup = { raw, _, context in
        #expect(context.savedConfiguration == .recovered)
        return await context.process(raw, vocabulary: words) { text in
            Issue.record("Retry reached optional processing")
            return CleanupOutcome(text: text, model: nil, millis: 0, note: nil)
        }
    }
    #expect(await f.run(item) == .saved)
    #expect(f.history.items.map(\.text) == ["Meet this Monday."])
    #expect(f.words.snapshot().lifetime == 0)
    let row = try #require(f.history.items.first)
    f.words.copied(row.id)
    f.words.copied(row.id)
    #expect(f.words.snapshot().lifetime == 7)
    #expect(f.box.list().isEmpty)
}
