import CursusCore
import Foundation
import Testing
@testable import CursusVox

@MainActor private final class RefreshClock: PolicyClock { var now: TimeInterval = 0 }

@MainActor @Test func idlePumpSkipsRefreshAndStillExpiresRecovery() {
    let clock = RefreshClock()
    let policy = Policy(clock: clock)
    var refreshes = 0, finishes = 0
    func pump() {
        Application.pumpActions(policy, handle: { _ in }, finish: { finishes += 1 }, refresh: { refreshes += 1 })
    }
    for tick in 0..<20 {
        clock.now = Double(tick) * 0.05
        policy.send(.tick)
        pump()
        pump()
    }
    print("MEASURE full refreshes for 20 idle ticks", refreshes)
    #expect(refreshes == 0)
    #expect(finishes == 40)
    #expect(policy.offerRecovery("fixture", expectedGeneration: 0))
    pump()
    #expect(refreshes == 1)
    clock.now += Policy.recoveryLifetime
    policy.send(.tick)
    pump()
    pump()
    #expect(policy.recovery == nil)
    #expect(refreshes == 2)
}

@MainActor @Test func retentionWakeUsesTheEarliestOutstandingExpiry() {
    let now = Date(timeIntervalSince1970: 1000)
    #expect(Application.retentionDeadline(text: nil, names: nil, audio: nil) == .distantFuture)
    #expect(Application.retentionDeadline(text: now, names: now, audio: nil) == now.addingTimeInterval(86400))
    #expect(Application.retentionDeadline(text: now, names: nil, audio: nil) == now.addingTimeInterval(604800))
    #expect(Application.retentionDeadline(text: now, names: now, audio: now.addingTimeInterval(-10)) == now.addingTimeInterval(590))
    #expect(Application.retentionDeadline(text: nil, names: now, audio: nil) == now.addingTimeInterval(86400))
}

@MainActor @Test func repeatedSecureObservationsClearRecoveryOnce() {
    let policy = Policy(clock: RefreshClock())
    #expect(policy.offerRecovery("fixture", expectedGeneration: 0))
    _ = policy.drainActions()
    var refreshes = 0
    for _ in 0..<20 {
        policy.send(.observed(Context(destination: nil, secureEventInput: true)))
        Application.pumpActions(policy, handle: { _ in }, finish: {}, refresh: { refreshes += 1 })
    }
    #expect(policy.recovery == nil)
    #expect(refreshes == 1)
}
