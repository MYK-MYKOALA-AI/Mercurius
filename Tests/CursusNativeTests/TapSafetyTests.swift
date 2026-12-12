import CoreGraphics
import Dispatch
import Testing
@testable import CursusVox

@MainActor @Suite(.serialized) struct TapSafetyTests {
    @MainActor private final class Spy {
        var actions = 0
        var events: [Int] = []
    }

    @Test func blockedMainQueuePassesInputThroughAndDropsStaleActions() async {
        let spy = Spy()
        var stops = 0
        let relay = TapRelay(timeout: .milliseconds(10)) { stops += 1 }
        let returned = DispatchSemaphore(value: 0)
        // Hold this test process's main actor. No real tap or keyboard is used.
        DispatchQueue.global().async {
            #expect(!relay.submit(needsReply: false) { spy.actions += 1; return false })
            #expect(!relay.submit(needsReply: true) { spy.actions += 1; return true })
            #expect(!relay.active)
            #expect(!relay.submit(needsReply: true) { spy.actions += 1; return true })
            relay.interrupt()
            returned.signal()
        }
        func holdTestUI() { #expect(returned.wait(timeout: .now() + 1) == .success) }
        holdTestUI()
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(spy.actions == 0)
        #expect(stops == 1)
    }

    @Test func healthyShortcutsKeepPolicyOrderAndSuppressionDecision() async {
        let spy = Spy()
        let relay = TapRelay(timeout: .seconds(1)) { Issue.record("Unexpected interruption") }
        let result = await Task.detached {
            let ordinary = relay.submit(needsReply: false) { spy.events.append(1); return true }
            let chord = relay.submit(needsReply: true) { spy.events.append(2); return true }
            let refused = relay.submit(needsReply: true) { spy.events.append(3); return false }
            return !ordinary && chord && !refused
        }.value
        #expect(result)
        #expect(spy.events == [1, 2, 3])
    }

    @Test func interruptedListenerStaysPausedUntilManualRetry() {
        let keys = GlobalKeys()
        keys.pause()
        #expect(keys.paused)
        #expect(!keys.active)
        keys.resume()
        #expect(!keys.paused)
        #expect(!keys.active)
    }
}

// Construct events in memory only. Never install a tap or post them.
@Test func nativeNonDictationKeyDownAndChordRouting() async throws {
    let relay = TapRelay(timeout: .seconds(1)) { Issue.record("Unexpected interruption") }
    let result = try await Task.detached {
        let input = TapInput(relay: relay) { _, code, held in held && code == 13 }
        func send(_ type: CGEventType, _ code: CGKeyCode, _ flags: CGEventFlags = []) throws -> Bool {
            let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: type == .keyDown))
            event.flags = flags
            return input.consume(type, event)
        }
        return try [send(.flagsChanged, 63, .maskSecondaryFn), send(.keyDown, 13),
                    send(.keyDown, 13), send(.flagsChanged, 63), send(.keyUp, 13),
                    send(.keyDown, 13), send(.keyDown, 49), send(.keyDown, 17, .maskCommand)]
    }.value
    #expect(result == [false, true, true, false, true, false, false, false])
}
