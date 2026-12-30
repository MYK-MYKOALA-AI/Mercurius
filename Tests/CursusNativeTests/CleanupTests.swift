import Foundation
import Testing
import CursusCore
@testable import CursusVox

@Test func recordingFactsExpireWithTheRecoveryWindow() {
    let facts = LocalSpeech.Facts(generation: 1, raw: "heard", engine: .apple, speechMillis: 1, fallback: nil,
                                  cleanup: nil, at: 100)
    #expect(!facts.expired(now: 100 + Policy.recoveryLifetime - 1))
    #expect(facts.expired(now: 100 + Policy.recoveryLifetime))
}

@Test func captureGateRecoversAfterStaleLeaseExpiry() {
    let gate = CaptureGate()
    let t1 = gate.begin(now: 100.0)
    #expect(t1 != nil)
    #expect(gate.begin(now: 100.5) == nil)
    let t2 = gate.begin(now: 102.5)
    #expect(t2 != nil)
    gate.end(t1)
    gate.end(t2)
    #expect(gate.tryBegin())
    gate.end()
}

@Test func duplicateClipboardCompletionCannotReleaseAnotherExpiredRead() throws {
    let gate = CaptureGate()
    let first = try #require(gate.begin(now: 0))
    let second = try #require(gate.begin(now: 3))
    let third = try #require(gate.begin(now: 6))
    #expect(gate.begin(now: 9) == nil)
    gate.end(first)
    gate.end(first)
    let fourth = try #require(gate.begin(now: 9))
    #expect(gate.begin(now: 12) == nil)
    gate.end(second); gate.end(third); gate.end(fourth)
}
