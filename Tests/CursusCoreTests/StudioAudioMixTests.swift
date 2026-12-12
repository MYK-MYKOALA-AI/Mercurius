import Foundation
import Testing
@testable import CursusCore

@Suite("Screen Studio synthetic audio mixing")
struct StudioAudioMixTests {
    typealias Mix = StudioAudioMix
    let run = UUID()
    let mic = Mix.Source.microphone(deviceID: "synthetic-mic")

    func block(_ source: Mix.Source, _ samples: [Float], at frame: Int64 = 0, channels: Int = 1,
               rate: Int = 48_000, session: UUID? = nil) -> Mix.Block {
        Mix.Block(sessionID: session ?? run, source: source, sampleRate: rate, firstFrame: frame,
                  channels: channels, samples: samples)
    }

    @Test func disabledMeansNoTrackOrSource() throws {
        var mix = try #require(Mix(sessionID: run))
        #expect(try mix.render(sessionID: run, firstFrame: 0, frames: 1) == nil)
        #expect(throws: Mix.Failure.sourceMismatch) {
            try mix.render(sessionID: run, firstFrame: 1, frames: 1, system: block(.system, [1], at: 1))
        }
        #expect(mix.nextFrame == 1)
        #expect(Mix(sessionID: run, microphoneID: " ") == nil)
        #expect(Mix(sessionID: run, microphoneID: String(repeating: "m", count: 513)) == nil)
    }

    @Test func monoMicStereoSystemGainsAndMutedSource() throws {
        var mix = try #require(Mix(sessionID: run, microphoneID: "synthetic-mic", systemAudioEnabled: true))
        let soft = try #require(Mix.Fader(gain: 0.5))
        let mute = try #require(Mix.Fader(gain: 1, muted: true))
        let a = try #require(try mix.render(sessionID: run, firstFrame: 0, frames: 1,
                                            microphone: block(mic, [0.5]), system: block(.system, [0.5, -0.25], channels: 2),
                                            microphoneFader: soft))
        #expect(a.interleavedStereo == [0.75, 0])
        #expect(a.microphonePeak == 0.25 && a.systemPeak == 0.5 && a.outputPeak == 0.75)
        #expect(a.limitedSamples == 0)
        let b = try #require(try mix.render(sessionID: run, firstFrame: 1, frames: 1,
                                            microphone: block(mic, [0.5], at: 1), systemFader: mute))
        #expect(b.firstFrame == 1 && b.interleavedStereo == [0.5, 0.5] && b.systemPeak == 0)
        let c = try #require(try mix.render(sessionID: run, firstFrame: 2, frames: 1,
                                            system: block(.system, [-0.5], at: 2), microphoneFader: mute))
        #expect(c.microphonePeak == 0 && c.interleavedStereo == [-0.5, -0.5])
    }

    @Test func limitsSignedOutputAndRejectsNonfiniteFaders() throws {
        #expect(Mix.Fader(gain: .nan) == nil && Mix.Fader(gain: .infinity) == nil)
        #expect(Mix.Fader(gain: -0.01) == nil && Mix.Fader(gain: 2.01) == nil)
        var mix = try #require(Mix(sessionID: run, microphoneID: "synthetic-mic", systemAudioEnabled: true))
        let loud = try #require(Mix.Fader(gain: 2))
        let out = try #require(try mix.render(sessionID: run, firstFrame: 0, frames: 2,
            microphone: block(mic, [.greatestFiniteMagnitude, -.greatestFiniteMagnitude]),
            system: block(.system, [0.25, -0.25]), microphoneFader: loud))
        #expect(out.interleavedStereo == [1, 1, -1, -1] && out.limitedSamples == 4)
        #expect(out.microphonePeak == 2 && out.outputPeak == 1)
    }

    @Test func rejectsWrongSourceOrRunEvenWhenMuted() throws {
        var mix = try #require(Mix(sessionID: run, microphoneID: "synthetic-mic"))
        let mute = try #require(Mix.Fader(gain: 0, muted: true))
        #expect(throws: Mix.Failure.sourceMismatch) {
            try mix.render(sessionID: run, firstFrame: 0, frames: 1,
                           microphone: block(.microphone(deviceID: "other"), [0]), microphoneFader: mute)
        }
        #expect(throws: Mix.Failure.sourceMismatch) {
            try mix.render(sessionID: run, firstFrame: 0, frames: 1, system: block(.system, [0]),
                           microphoneFader: mute, systemFader: mute)
        }
        #expect(throws: Mix.Failure.staleSession) {
            try mix.render(sessionID: run, firstFrame: 0, frames: 1, microphone: block(mic, [0], session: UUID()))
        }
        #expect(throws: Mix.Failure.staleSession) {
            try mix.render(sessionID: UUID(), firstFrame: 0, frames: 1, microphone: block(mic, [0]))
        }
        #expect(mix.nextFrame == 0)
    }

    @Test func refusesGapsDuplicatesOversizeAndMalformedInputAtomically() throws {
        var mix = try #require(Mix(sessionID: run, systemAudioEnabled: true))
        #expect(throws: Mix.Failure.missingSource) { try mix.render(sessionID: run, firstFrame: 0, frames: 1) }
        for n in [0, 481, Int.max] {
            #expect(throws: Mix.Failure.invalidClock) { try mix.render(sessionID: run, firstFrame: 0, frames: n) }
        }
        for stamp in [Int64.min, -1, 1, Int64.max] {
            #expect(throws: Mix.Failure.invalidClock) {
                try mix.render(sessionID: run, firstFrame: 0, frames: 1, system: block(.system, [0], at: stamp))
            }
        }
        for bad in [block(.system, [0], rate: 44_100), block(.system, [0], channels: 2),
                    block(.system, [], channels: 0), block(.system, [0, 0, 0], channels: 3),
                    block(.system, [.nan]), block(.system, [.infinity])] {
            #expect(throws: Mix.Failure.invalidFormat) { try mix.render(sessionID: run, firstFrame: 0, frames: 1, system: bad) }
        }
        let out = try #require(try mix.render(sessionID: run, firstFrame: 0, frames: 480,
                                              system: block(.system, Array(repeating: 0.125, count: 480))))
        #expect(out.interleavedStereo.count == 960 && mix.nextFrame == 480)
        #expect(throws: Mix.Failure.invalidClock) {
            try mix.render(sessionID: run, firstFrame: 0, frames: 1, system: block(.system, [0]))
        }
        mix.end()
        #expect(throws: Mix.Failure.ended) {
            try mix.render(sessionID: run, firstFrame: 480, frames: 1, system: block(.system, [0], at: 480))
        }
    }
}
