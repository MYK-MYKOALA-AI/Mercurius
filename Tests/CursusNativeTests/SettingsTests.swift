import AppKit
import CursusCore
import Testing
@testable import CursusVox

@MainActor private final class ShortcutClock: PolicyClock { var now: TimeInterval = 0 }

@MainActor @Test func shortcutMenuRechecksRecordingAndDeliveryWhenAnItemIsChosen() {
    _ = NSApplication.shared
    let policy = Policy(clock: ShortcutClock())
    let home = HomePanel()
    let permit = EffectPermit(expiresAt: .infinity)
    var deliveryPending = false
    let choose = {
        Application.applyShortcutChange(policy: policy, deliveryPending: deliveryPending, home: home) {
            permit.revoke()
            policy.setBinding(.controlOption)
        }
    }
    #expect(policy.start(context: .init(destination: nil)))
    let id = policy.generation
    choose()
    #expect(policy.state == .startingToggle)
    policy.send(.inputReady(id))
    choose()
    #expect(policy.state == .recordingToggle)
    policy.stop()
    choose()
    #expect(policy.state == .finalizing)
    #expect(policy.binding == .fn && permit.valid)
    #expect(home.shortcutProblem == "Finish dictating before changing shortcuts.")
    policy.cancel()
    deliveryPending = true
    choose()
    #expect(policy.binding == .fn && permit.valid)
    deliveryPending = false
    choose()
    #expect(policy.binding == .controlOption && !permit.valid)
    #expect(home.shortcutProblem == nil)
}
