import Foundation
import CoreGraphics
import Dispatch
import Testing
import CursusCore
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

    @Test func aListenerWithoutPermissionStaysPausedUntilManualRetry() {
        let keys = GlobalKeys(permitted: { false })
        keys.checkHealth()
        keys.checkHealth()
        #expect(keys.paused && !keys.mayStart)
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
    @Test func lateEventsArriveInOrderAndLeaveTheNextShortcutWorking() async {
        let relay = TapRelay(timeout: .seconds(1)) { Issue.record("Ordinary typing paused shortcuts") }
        let spy = Spy()
        #expect(!relay.submit(needsReply: false) { _ in spy.events.append(1) })
        #expect(!relay.submit(needsReply: false) { _ in spy.events.append(2) })
        func holdTestUI() { Thread.sleep(forTimeInterval: 0.24) }
        holdTestUI()
        let next = await Task.detached { relay.submit(needsReply: true) { claim in _ = claim() } }.value
        #expect(spy.events == [1, 2])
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
        var clock = 100.0, losses = 0
        let keys = GlobalKeys(permitted: { true }, now: { clock })
        keys.unavailable = { losses += 1 }
        keys.checkHealth()
        #expect(losses == 0 && keys.mayStart)
        keys.checkHealth()
        #expect(losses == 1 && !keys.paused && !keys.mayStart)
        clock += 1
        #expect(keys.mayStart)
    }

    @Test func onlyReturningFromKeyboardSetupOffersRearming() async throws {
        var resumes = 0
        let prompts = PermissionPrompts { _ in .settingsOpened }
        prompts.keyboardSetupFinished = { resumes += 1 }
        await prompts.receive(.request(.microphone))
        let mic = try #require(prompts.token)
        prompts.resume(mic)
        #expect(resumes == 0)
        await prompts.receive(.request(.accessibility))
        let keyboard = try #require(prompts.token)
        prompts.resume(mic)
        #expect(resumes == 0 && prompts.isRequesting)
        prompts.resume(keyboard)
        prompts.resume(keyboard)
        #expect(resumes == 1)
    }
}

// The real relay, key state and policy, with the main actor held for `busy` ms as each key lands.
// 0 is a healthy app, 60 is past the 40 ms reply limit, 250 is a visible stall.
@MainActor @Suite(.serialized) struct BusyAppDictationTests {
    @MainActor private final class Clock: PolicyClock { var now: TimeInterval = 100 }
    @MainActor private final class Rig {
        let clock = Clock()
        let policy: Policy
        var revokedPastes = 0
        private var input: TapInput!
        private let tap = DispatchQueue(label: "tap")
        private final class Box: @unchecked Sendable { let input: TapInput; init(_ input: TapInput) { self.input = input } }

        // A healthy run waits longer for replies so a loaded test machine can't look busy.
        init(busy: Int) {
            policy = Policy(clock: clock)
            policy.setListener(Listener(shortcutsEnabled: true, suppressingTapActive: true, competingBindingsAcknowledged: true))
            input = TapInput(relay: TapRelay(timeout: .milliseconds(busy == 0 ? 2000 : 40)) {}) { [weak self] key, _, _, claim in
                guard let self else { return }
                if case .escape = key { revokedPastes += 1 }   // App.swift revokes before the policy sees Esc.
                policy.key(key, context: Context(destination: nil), claim: claim)
                input.relay.dictationActive = policy.isActive
            }
        }
        // Returns whether the key was kept from the app in front.
        @discardableResult func send(_ type: CGEventType, _ code: CGKeyCode, fn: Bool, busy: Int) async throws -> Bool {
            let box = Box(input)
            return try await withCheckedThrowingContinuation { done in
                let go = DispatchSemaphore(value: 0)
                tap.async {
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: type == .keyDown) else {
                        done.resume(throwing: CancellationError()); return
                    }
                    event.flags = fn ? .maskSecondaryFn : []
                    go.wait()
                    let kept = box.input.consume(type, event)
                    DispatchQueue.main.async { done.resume(returning: kept) }
                }
                DispatchQueue.main.async { go.signal(); Thread.sleep(forTimeInterval: Double(busy) / 1000) }
            }
        }
        func holdFn() async throws {
            try await send(.flagsChanged, 63, fn: true, busy: 0)
            let ready = Availability(frameworkAvailable: true, localeSupported: true, assetsInstalled: true,
                                     microphone: .authorized, speech: .authorized)
            policy.send(.startupCompleted(try #require(policy.activeGeneration), ready, acquiredAdapter: true))
            clock.now += 10
        }
    }

    @Test(arguments: [0, 60, 250]) func releasingFnTranscribes(busy: Int) async throws {
        let rig = Rig(busy: busy)
        try await rig.holdFn()
        try await rig.send(.flagsChanged, 63, fn: false, busy: busy)
        #expect(rig.policy.state == .finalizing)
    }

    @Test(arguments: [0, 60, 250]) func spaceStartsAndStopsHandsFree(busy: Int) async throws {
        let rig = Rig(busy: busy)
        try await rig.holdFn()
        let kept = try await rig.send(.keyDown, 49, fn: true, busy: busy)
        #expect(rig.policy.state == .recordingToggle && kept == (busy == 0))
        // Whoever saw the space go down also sees it come up.
        #expect(try await rig.send(.keyUp, 49, fn: true, busy: 0) == kept)
        try await rig.send(.flagsChanged, 63, fn: false, busy: 0)
        #expect(rig.policy.state == .recordingToggle)
        try await rig.send(.flagsChanged, 63, fn: true, busy: 0)
        try await rig.send(.keyDown, 49, fn: true, busy: busy)
        #expect(rig.policy.state == .finalizing)
    }

    @Test(arguments: [0, 60, 250]) func escapeCancelsAndRevokesAPendingPaste(busy: Int) async throws {
        let rig = Rig(busy: busy)
        try await rig.send(.keyDown, 53, fn: false, busy: busy)
        #expect(rig.revokedPastes == 1)
        try await rig.holdFn()
        let kept = try await rig.send(.keyDown, 53, fn: true, busy: busy)
        #expect(kept == (busy == 0))
        #expect(!rig.policy.isActive && rig.revokedPastes == 2)
    }
}

@MainActor @Test func idleEscapeIsDeliveredWithoutOfferingAClaim() async throws {
    let relay = TapRelay(timeout: .seconds(1)) {}
    let received = EscapeCount()
    let consumed = try await Task.detached {
        let input = TapInput(relay: relay) { event, _, _, claim in
            if case .escape = event { received.count += 1; _ = claim() }
        }
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        return input.consume(.keyDown, event)
    }.value
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    #expect(!consumed)
    #expect(received.count == 1)
}
@MainActor private final class EscapeCount { var count = 0 }
