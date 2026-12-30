import AppKit
import Testing
import CursusCore
@testable import CursusVox

@MainActor @Test func nativeNonDictationKeyDownIsForwardedWithoutPostingEvents() {
    let arrow = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: true)!
    guard case .otherKeyDown? = GlobalKeys.keyEvent(type: .keyDown, event: arrow) else {
        Issue.record("Navigation must reach controller admission"); return
    }
    #expect(GlobalKeys.keyEvent(type: .keyUp, event: arrow) == nil)
    let space = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true)!
    guard case .spaceDown(repeated: false)? = GlobalKeys.keyEvent(type: .keyDown, event: space) else {
        Issue.record("Space must retain its explicit toggle mapping"); return
    }
}

@MainActor @Test func modifiedControlOptionMustRearmBeforeRecording() throws {
    for extra in [CGEventFlags.maskCommand, .maskShift, .maskSecondaryFn] {
        let policy = Policy(clock: MonotonicClock())
        policy.setBinding(.controlOption)
        policy.setListener(Listener(shortcutsEnabled: true, suppressingTapActive: true,
                                    competingBindingsAcknowledged: true))
        let event = try #require(CGEvent(source: nil))
        let chord: CGEventFlags = [.maskControl, .maskAlternate]
        func update(_ flags: CGEventFlags) throws {
            event.flags = flags
            let key = try #require(GlobalKeys.keyEvent(type: .flagsChanged, event: event))
            policy.key(key, context: Context(destination: nil))
        }
        try update(chord.union(extra))
        try update(chord)
        #expect(!policy.isActive)
        #expect(!policy.key(.spaceDown(repeated: false), context: Context(destination: nil)))
        try update([])
        try update(chord)
        #expect(policy.state == .startingHeld)
        try update(chord.union(extra))
        #expect(!policy.isActive)
    }
}

@MainActor private final class ModifierClock: PolicyClock { var now: TimeInterval = 0 }

@MainActor @Test func modifierBrushPreservesEstablishedAndHandsFreeRecordings() throws {
    for binding in [Binding.fn, .controlOption] {
        let chord: CGEventFlags = binding == .fn ? .maskSecondaryFn : [.maskControl, .maskAlternate]
        for extra in [CGEventFlags.maskShift, .maskCommand, .maskControl, .maskSecondaryFn] {
            for elapsed in [Policy.minimumHeld - 0.001, Policy.minimumHeld + 0.001, 30] {
                for mode in [Mode.held, .toggle] {
                    let clock = ModifierClock()
                    let policy = Policy(clock: clock)
                    policy.setBinding(binding)
                    policy.setListener(Listener(shortcutsEnabled: true, suppressingTapActive: true,
                                                competingBindingsAcknowledged: true))
                    let context = Context(destination: nil)
                    func send(_ flags: CGEventFlags) throws {
                        let event = try #require(CGEvent(source: nil))
                        event.flags = flags
                        let key = try #require(GlobalKeys.keyEvent(type: .flagsChanged, event: event))
                        policy.key(key, context: context)
                    }
                    try send(chord)
                    if mode == .toggle { _ = policy.key(.spaceDown(repeated: false), context: context) }
                    let id = try #require(policy.activeGeneration)
                    policy.send(.startupCompleted(id, Availability(frameworkAvailable: true, localeSupported: true,
                        assetsInstalled: true, microphone: .authorized, speech: .authorized), acquiredAdapter: true))
                    clock.now = elapsed
                    try send(chord.union(extra))
                    let keep = mode == .toggle || elapsed >= Policy.minimumHeld || chord.contains(extra)
                    #expect(policy.activeGeneration == (keep ? id : nil))
                    try send([])
                    if mode == .toggle { #expect(policy.state == .recordingToggle) }
                    else { #expect(policy.state == (elapsed >= Policy.minimumHeld ? .finalizing : .idle)) }
                }
            }
        }
    }
}
