import Foundation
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
            #expect(!relay.submit(needsReply: true) { claim in if claim() { spy.actions += 1 } })
            #expect(relay.active)
            relay.interrupt()
            #expect(!relay.active)
            #expect(!relay.submit(needsReply: true) { _ in spy.actions += 1 })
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
            let ordinary = relay.submit(needsReply: false) { _ in spy.events.append(1) }
            let chord = relay.submit(needsReply: true) { claim in if claim() { spy.events.append(2) } }
            let refused = relay.submit(needsReply: true) { _ in spy.events.append(3) }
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
        let input = TapInput(relay: relay) { _, code, held, claim in if held && code == 13 { _ = claim() } }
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

extension TapSafetyTests {
    @Test func staleTypingDoesNotDisableTheNextShortcut() async {
        let relay = TapRelay(timeout: .seconds(1)) { Issue.record("Ordinary typing paused shortcuts") }
        let spy = Spy()
        #expect(!relay.submit(needsReply: false) { _ in spy.actions += 1 })
        func holdTestUI() { Thread.sleep(forTimeInterval: 0.24) }
        holdTestUI()
        let next = await Task.detached { relay.submit(needsReply: true) { claim in _ = claim() } }.value
        #expect(spy.actions == 0)
        #expect(next && relay.active)
    }

    @Test func lateDecisionCannotActOnAPassedThroughKey() async {
        let spy = Spy()
        let relay = TapRelay(timeout: .milliseconds(30)) {}
        let swallowed = await Task.detached {
            relay.submit(needsReply: true) { claim in
                Thread.sleep(forTimeInterval: 0.08)
                if claim() { spy.actions += 1 }
            }
        }.value
        #expect(!swallowed)
        #expect(spy.actions == 0)
    }

    @Test func unassignedControlOptionDoesNotRequestAReply() async throws {
        let relay = TapRelay(timeout: .seconds(1)) {}
        let swallowed = try await Task.detached {
            let input = TapInput(relay: relay) { _, code, _, claim in if code == 13 { _ = claim() } }
            let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 13, keyDown: true))
            event.flags = [.maskControl, .maskAlternate]
            let before = input.consume(.keyDown, event)
            relay.controlOptionChords = true
            let after = input.consume(.keyDown, event)
            return [before, after]
        }.value
        #expect(swallowed == [false, true])
    }
}

extension TapSafetyTests {
    @Test func committedShortcutStaysSuppressedWhileItsHandlerFinishes() async {
        let relay = TapRelay(timeout: .milliseconds(60)) { Issue.record("Claimed event paused input") }
        let spy = Spy()
        let swallowed = await Task.detached {
            relay.submit(needsReply: true) { claim in
                guard claim() else { return }
                Thread.sleep(forTimeInterval: 0.09)
                spy.actions += 1
            }
        }.value
        #expect(swallowed && spy.actions == 1)
    }

    @Test func oneFailedHealthCheckDoesNotLatchAPause() {
        let keys = GlobalKeys()
        keys.checkHealth()
        #expect(!keys.paused)
        keys.checkHealth()
        #expect(keys.paused)
    }

    @Test func onlyReturningFromKeyboardSetupOffersRearming() async {
        var resumes = 0
        let prompts = PermissionPrompts { _ in .settingsOpened }
        prompts.keyboardSetupFinished = { resumes += 1 }
        await prompts.receive(.request(.microphone))
        await prompts.receive(.resumed)
        #expect(resumes == 0)
        await prompts.receive(.request(.accessibility))
        #expect(resumes == 0)
        await prompts.receive(.resumed)
        await prompts.receive(.resumed)
        #expect(resumes == 1)
    }
}
