import Foundation
import Testing
@testable import CursusCore

@Test func aStoppedListenerRestartsAfterAShortWait() {
    var recovery = ListenerRecovery()
    #expect(recovery.mayStart(at: 0))
    recovery.started(at: 0)
    recovery.failed(at: 10, permitted: true)
    #expect(!recovery.paused && !recovery.mayStart(at: 10.5))
    #expect(recovery.mayStart(at: 11))
}

@Test func repeatedFailuresWaitLongerThenPause() {
    var recovery = ListenerRecovery(), now: TimeInterval = 0
    for delay in ListenerRecovery.delays {
        recovery.failed(at: now, permitted: true)
        #expect(!recovery.paused && !recovery.mayStart(at: now + delay - 0.1))
        now += delay
        #expect(recovery.mayStart(at: now))
        recovery.started(at: now)   // Starts, then stops again at once.
    }
    recovery.failed(at: now, permitted: true)
    #expect(recovery.paused && !recovery.mayStart(at: .infinity))
    recovery.resume()
    #expect(!recovery.paused && recovery.mayStart(at: now))
}

@Test func aSteadyListenerEarnsItsRetriesBack() {
    var recovery = ListenerRecovery(), now: TimeInterval = 0
    for _ in 0..<20 {
        recovery.started(at: now)
        now += ListenerRecovery.steadyAfter
        recovery.failed(at: now, permitted: true)
        #expect(!recovery.paused)
        now += ListenerRecovery.delays[0]
        #expect(recovery.mayStart(at: now))
    }
}

@Test func aRevokedPermissionPausesAtOnce() {
    var recovery = ListenerRecovery()
    recovery.started(at: 0)
    recovery.failed(at: 5, permitted: false)
    #expect(recovery.paused)
}
