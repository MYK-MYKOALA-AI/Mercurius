import CoreMedia
import Testing
@testable import CursusVox
import CursusCore

@Suite("Source-time mic mute, synthetic PCM and clocks")
struct StudioMicCaptureGateTests {
    let session = UUID()
    let mic = "synthetic"
    let origin = CMTime(value: 48_000_000, timescale: 48_000)
    func host(_ i: Int64) -> CMTime { origin + CMTime(value:i,timescale:48_000) }
    func packet(_ first: Int64,_ count: Int=4) -> StudioAudioMix.Block {
        .init(sessionID:session,source:.microphone(deviceID:mic),sampleRate:48_000,firstFrame:first,
              channels:2,samples:Array(repeating:0.75,count:count*2))
    }
    @Test func delayedPCMFromRapidMuteUnmuteNeverBecomesAudible() throws {
        let gate = StudioMicCaptureGate(sessionID:session,deviceID:mic)
        gate.activate(origin:origin)
        let off = try #require(StudioAudioMix.Fader(gain:1,muted:true))
        #expect(gate.set(.unity,sessionID:session,at:host(0)))
        let previouslyQueued = gate.redactForQueue(packet(20),at:host(40))
        #expect(previouslyQueued.samples.allSatisfy { $0 == 0.75 })
        #expect(gate.set(off,sessionID:session,at:host(100)))
        #expect(gate.set(.unity,sessionID:session,at:host(107)))
        for (start,n) in [(Int64(97),8),(100,6),(103,10),(107,4)] {
            let b = packet(start,n)
            let output = gate.redactForQueue(b,at:host(280))
            #expect(output.samples == Array(repeating:0,count:n*2))
            #expect(output.firstFrame == start && output.channels == b.channels && output.source == b.source)
            #expect(gate.faderFor(b,at:host(300)) == nil)
        }
        // Even an old allowed packet cannot be revived once the latest interval changed.
        #expect(gate.faderFor(previouslyQueued,at:host(280)) == nil)
        let clean = packet(109)
        #expect(gate.redactForQueue(clean,at:host(120)).samples == clean.samples)
    }
    @Test func sourceMustHaveFinishedAndUnauthorisedCallsDoNotUnmute() throws {
        let gate = StudioMicCaptureGate(sessionID:session,deviceID:mic)
        gate.activate(origin:origin)
        let b = packet(50,30)
        #expect(gate.faderFor(b,at:host(100)) == nil) // initially closed to output
        #expect(!gate.set(.unity,sessionID:UUID(),at:host(0)))
        #expect(gate.faderFor(b,at:host(100)) == nil)
        #expect(gate.set(.unity,sessionID:session,at:host(20)))
        #expect(gate.faderFor(b,at:host(80)) == nil) // rounding guard at the far boundary
        #expect(gate.faderFor(b,at:host(81)) == .unity)
        gate.end()
        #expect(!gate.set(.unity,sessionID:session,at:host(100)))
        #expect(gate.faderFor(b,at:host(110)) == nil)
    }
    @Test func gainAtZeroCannotLeakAfterGainIsRaisedAndClockRegressionFailsClosed() throws {
        let gate = StudioMicCaptureGate(sessionID:session,deviceID:mic)
        let zero = try #require(StudioAudioMix.Fader(gain:0))
        #expect(gate.set(zero,sessionID:session,at:host(0)))
        gate.activate(origin:origin)
        #expect(gate.set(.unity,sessionID:session,at:host(88)))
        #expect(gate.faderFor(packet(83,8),at:host(100)) == nil)
        #expect(gate.faderFor(packet(90),at:host(100)) == .unity)
        #expect(gate.set(zero,sessionID:session,at:host(80))) // invalidates the gate
        #expect(!gate.set(.unity,sessionID:session,at:host(120)))
        #expect(gate.faderFor(packet(125),at:host(140)) == nil)
    }
}
