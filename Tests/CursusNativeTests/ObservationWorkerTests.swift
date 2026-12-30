import Foundation
import Testing
import CursusCore
@testable import CursusVox

private final class SlowObservation: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var main = false
    private var timedOut = false
    func read(_ deadline: ObservationDeadline) -> Context {
        lock.lock(); main = Thread.isMainThread; lock.unlock()
        // This owned callback can release the worker only if the main run loop
        // remains free. No native target, field, keyboard or clipboard is touched.
        DispatchQueue.main.async { self.release.signal() }
        let status = release.wait(timeout: .now() + 0.15)
        lock.lock(); timedOut = status == .timedOut; lock.unlock()
        return Context(destination: nil)
    }
    var result: (onMain: Bool, timedOut: Bool) {
        lock.lock(); defer { lock.unlock() }; return (main, timedOut)
    }
}

// Tests that need the main run loop to answer within 150 ms, and tests that hold it for longer
// (building Home's panel), run one at a time so one never fails because of the other.
@Suite(.serialized) struct MainRunLoop {}

extension MainRunLoop {
@MainActor @Test func slowObservationDoesNotBlockMainRunLoopCallbacks() async {
    let probe = SlowObservation()
    let native = NativeContext(observation: { probe.read($0) })
    _ = await native.snapshot()
    #expect(!probe.result.onMain)
    #expect(!probe.result.timedOut)
    await native.close()
}
}

@Test func lateObservationCannotQualifyDestination() async {
    let native = NativeContext(observation: { _ in
        Thread.sleep(forTimeInterval: 0.22)
        return Context(destination: Destination(process: "fixture", window: "window", element: "field",
            classification: .normal, enabled: true, editable: true, route: .qualifiedAX))
    })
    let result = await native.snapshot()
    #expect(result.destination == nil)
    await native.close()
}

@MainActor @Test(arguments: [true, false])
func clipboardDeliveryReadsFocusTwice(manual: Bool) async throws {
    try await exercisePaste(manual: manual, missing: 0)
}

@MainActor @Test(arguments: [1, 2])
func retryMissingCopyFocusBeforePaste(missing: Int) async throws {
    try await exercisePaste(manual: false, missing: missing)
}

@MainActor private func exercisePaste(manual: Bool, missing: Int) async throws {
    let target = Destination(process: "fixture", window: "window", element: "editor", classification: .normal,
                             enabled: true, editable: true, route: .qualifiedClipboard)
    var reads = 0
    func read() -> Context {
        reads += 1
        return Context(destination: reads <= missing ? nil : target)
    }
    let policy = Policy(clock: MonotonicClock())
    let context = Context(destination: target)
    if manual {
        #expect(policy.offerRecovery("fixture", expectedGeneration: 0))
        policy.request(.copy, context: context, expectedDestination: target)
    } else {
        #expect(policy.start(context: context))
        let id = policy.generation
        policy.send(.startupCompleted(id, Availability(frameworkAvailable: true, localeSupported: true,
            assetsInstalled: true, microphone: .authorized, speech: .authorized), acquiredAdapter: true))
        policy.stop()
        policy.send(.final(id, "fixture"))
    }
    func next() throws -> CommitToken {
        let tokens = policy.drainActions().compactMap { action -> CommitToken? in
            if case let .commitReady(token) = action { return token }
            return nil
        }
        return try #require(tokens.first)
    }
    let copy = try next()
    var initial = await Application.deliveryContext(copy, policy: policy, read: read, observed: {})
    initial.clipboardCounter = 10
    _ = policy.commit(copy, context: initial) { _ in .copied(attributableCounter: 11) }
    let paste = try next()
    var fresh = await Application.deliveryContext(paste, policy: policy, read: read, observed: {})
    #expect(fresh.clipboardCounter == nil)
    fresh.clipboardCounter = 11
    let action = policy.commit(paste, context: fresh) { _ in .pasteSent }
    if missing == 2 {
        #expect(action == nil)
        #expect(reads == 2)
        return
    }
    guard case let .pasteKey(_, admitted) = action else { Issue.record("Expected paste"); return }
    #expect(NativeContext.matchesPasteTarget(admitted, read: read))
    let count = reads
    print("MEASURE focus snapshots", manual, count)
    #expect(count == 2 + missing)
}

@Test func finalPasteReadStillRejectsMissingChangedAndSecureDestinations() {
    let target = Destination(process: "app", window: "window", element: "field", classification: .normal,
                             enabled: true, editable: true, route: .qualifiedClipboard)
    var other = target
    other.element = "different"
    for context in [Context(destination: nil), Context(destination: other),
                    Context(destination: target, secureEventInput: true)] {
        #expect(!NativeContext.matchesPasteTarget(target, read: { context }))
    }
}
