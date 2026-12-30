import Foundation
import Testing
import CursusCore
@testable import CursusVox

@MainActor @Test func cancelledCleanupKeepsTheAdmittedAppStyle() async throws {
    let speech = LocalSpeech()
    defer { speech.shutdown() }
    let channel = AsyncStream<Void>.makeStream()
    var selected = CleanupContext(app: "Terminal", bundleID: "com.apple.Terminal", style: .strict)
    var recorded: [LocalSpeech.Facts] = []
    speech.recordedFacts = { recorded.append($0) }
    speech.cleanup = { raw, _, context in
        channel.continuation.yield(())
        // Model completion can arrive even though the caller has cancelled.
        try? await Task.sleep(for: .seconds(1))
        #expect(context.app == "Terminal")
        #expect(context.bundleID == "com.apple.Terminal")
        #expect(context.style == .strict)
        #expect(selected.style == .smart)
        return CleanupOutcome(text: raw, model: "synthetic-model", millis: 1, note: nil)
    }
    let admitted = selected
    let task = Task {
        await speech.finishRecognized(LocalSpeech.Facts(generation: 1, raw: "synthetic words", engine: .apple,
            speechMillis: 1, fallback: nil, cleanup: nil, at: 0),
            context: admitted, budget: 1, isCurrent: { !Task.isCancelled })
    }
    for await _ in channel.stream { break }
    selected = CleanupContext(app: "Slack", bundleID: "com.tinyspeck.slackmacgap", style: .smart)
    task.cancel()
    #expect(await task.value == nil)
    #expect(recorded.count == 1)
    #expect(recorded.first?.cleanup?.millis == 1)
    #expect(speech.lastFacts == recorded.first)
}

@MainActor @Test func cancelledRecognitionDoesNotRunCleanup() async {
    let speech = LocalSpeech()
    defer { speech.shutdown() }
    var count = 0
    speech.cleanup = { raw, _, _ in
        Issue.record("A cancelled recording must not start cleanup")
        return CleanupOutcome(text: raw, model: nil, millis: 0, note: nil)
    }
    speech.recordedFacts = { facts in count += 1 }
    let text = await speech.finishRecognized(LocalSpeech.Facts(generation: 1, raw: "synthetic words", engine: .apple,
        speechMillis: 1, fallback: nil, cleanup: nil, at: 0),
        context: CleanupContext(), budget: 1, isCurrent: { false })
    #expect(text == nil)
    #expect(count == 1)
}

@MainActor private final class CompletionClock: PolicyClock { var now: TimeInterval = 0 }

@MainActor @Test func cleanupTimeoutDeliversRecognizedWordsOnce() async throws {
    let clock = CompletionClock()
    let policy = Policy(clock: clock)
    let speech = LocalSpeech()
    defer { speech.shutdown() }
    speech.event = { policy.send($0) }
    let context = Context(destination: nil)
    #expect(policy.start(context: context))
    let id = try #require(policy.activeGeneration)
    policy.send(.startupCompleted(id, Availability(frameworkAvailable: true, localeSupported: true,
        assetsInstalled: true, microphone: .authorized, speech: .authorized), acquiredAdapter: true))
    policy.stop()
    _ = policy.drainActions()

    let started = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()
    speech.cleanup = { _, _, _ in
        started.continuation.finish()
        for await _ in resume.stream {}
        return CleanupOutcome(text: "late rewrite", model: nil, millis: 1, note: nil)
    }
    let task = Task {
        defer { started.continuation.finish() }
        return await speech.finishRecognized(LocalSpeech.Facts(generation: id, raw: "um keep these words",
            engine: .apple, speechMillis: 1, fallback: nil, cleanup: nil, at: 0),
            context: CleanupContext(vocabulary: Vocabulary(terms: [])), budget: 1,
            isCurrent: { policy.activeGeneration == id && policy.state == .finalizing })
    }
    for await _ in started.stream {}
    #expect(policy.recovery == nil)
    clock.now = 15
    policy.send(.tick)
    policy.send(.tick)
    #expect(policy.recovery?.text == "keep these words")
    #expect(policy.drainActions().filter { if case .commitReady = $0 { true } else { false } }.count == 1)
    policy.send(.final(id, "late rewrite"))
    #expect(policy.recovery?.text == "keep these words")
    policy.clear()
    #expect(policy.start(context: context))
    resume.continuation.finish()
    #expect(await task.value == nil)
    policy.send(.final(id, "stale rewrite"))
    #expect(policy.recovery == nil)
    #expect(policy.state == .startingToggle)
}
