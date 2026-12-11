import AVFAudio
import CoreMedia
import ScreenCaptureKit
import Testing
@testable import CursusCore
@testable import CursusVox

@Suite("Studio already-selected stream audio conversion")
struct StudioAudioSampleAdapterTests {
    typealias Adapter = StudioAudioSampleAdapter
    let run = UUID()
    let origin = CMTime(value: 100, timescale: 1)

    private func fixture(frames: Int, channels: Int, planar: Bool, int16: Bool = false,
                         rate: Int32 = 48_000, pts: CMTime? = nil, nan: Bool = false) throws -> CMSampleBuffer {
        let fmt = try #require(AVAudioFormat(commonFormat: int16 ? .pcmFormatInt16 : .pcmFormatFloat32,
            sampleRate: Double(rate), channels: AVAudioChannelCount(channels), interleaved: !planar))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)))
        pcm.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            for ch in 0..<channels {
                let plane = planar ? ch : 0, index = planar ? i : i * channels + ch
                if int16 { pcm.int16ChannelData![plane][index] = ch == 0 ? 8192 : -16384 }
                else { pcm.floatChannelData![plane][index] = nan ? .nan : (ch == 0 ? 0.25 : -0.5) }
            }
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
            presentationTimeStamp: pts ?? origin, decodeTimeStamp: .invalid)
        let rc = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt.formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        try #require(rc == noErr)
        let buffer = try #require(sample)
        try #require(CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList) == noErr)
        try #require(CMSampleBufferSetDataReady(buffer) == noErr)
        return buffer
    }

    @Test func stereoPCMFormatsAndContiguousTimestamps() throws {
        for planar in [false, true] {
            for int16 in [false, true] {
                let stamp = CMTimeAdd(origin, CMTime(value: 37, timescale: 48_000))
                let buffer = try fixture(frames: 481, channels: 2, planar: planar, int16: int16, pts: stamp)
                let blocks = try Adapter.normalizedPCM(buffer, session: run, source: .system, origin: origin)
                #expect(blocks.map(\.firstFrame) == [37, 517])
                #expect(blocks.map { $0.samples.count } == [960, 2])
                #expect(blocks.allSatisfy { $0.sessionID == run && $0.source == .system && $0.channels == 2 })
                #expect(blocks[0].samples.prefix(2).elementsEqual([0.25, -0.5]))
                #expect(blocks[1].samples == [0.25, -0.5])
            }
        }
    }

    @Test func monoAndFormatClockByteBounds() throws {
        let mono = try fixture(frames: 1, channels: 1, planar: true)
        let mic = StudioAudioMix.Source.microphone(deviceID: "synthetic-mic")
        let blocks = try Adapter.normalizedPCM(mono, session: run, source: mic, origin: origin)
        #expect(blocks.first?.samples == [0.25] && blocks.first?.source == mic)
        for bad in [try fixture(frames: 4801, channels: 1, planar: false),
                    try fixture(frames: 16, channels: 1, planar: true, rate: 44_100),
                    try fixture(frames: 16, channels: 1, planar: false, nan: true)] {
            #expect(throws: Adapter.Failure.format) {
                try Adapter.normalizedPCM(bad, session: run, source: mic, origin: origin)
            }
        }
        #expect(throws: Adapter.Failure.timestamp) {
            try Adapter.normalizedPCM(mono, session: run, source: mic, origin: CMTimeAdd(origin, CMTime(value: 1, timescale: 10)))
        }
    }

    @Test func windowSelectionDoesNotGrantAppWideAudioOrMic() throws {
        let source = StudioCompositeSource.window(50)
        func plan(_ audio: Bool, _ mic: String?) -> StudioCompositeInputs {
            .init(sessionID: run, source: source, cameraID: nil, microphoneID: mic, systemAudio: audio,
                  format: .original, placement: .corner(.bottomRight))
        }
        let named = Adapter.LiveScope(sessionID: run, source: source, permittedMicrophoneID: "mic",
                                      provenSystemAudioSource: nil)
        #expect(throws: Adapter.Failure.notAdmitted) { try Adapter.admit(.audio, inputs: plan(true, nil), live: named) }
        #expect(throws: Adapter.Failure.notAdmitted) { try Adapter.admit(.microphone, inputs: plan(false, nil), live: named) }
        #expect(throws: Adapter.Failure.notAdmitted) { try Adapter.admit(.microphone, inputs: plan(false, "other"), live: named) }
        #expect(throws: Adapter.Failure.notAdmitted) { try Adapter.admit(.screen, inputs: plan(true, "mic"), live: named) }
        #expect(throws: Adapter.Failure.changedScope) { try Adapter.admit(.microphone, inputs: plan(false, "mic"), live: nil) }
        #expect(try Adapter.admit(.microphone, inputs: plan(false, "mic"), live: named) == .microphone(deviceID: "mic"))
        let proven = Adapter.LiveScope(sessionID: run, source: source, permittedMicrophoneID: nil, provenSystemAudioSource: source)
        #expect(try Adapter.admit(.audio, inputs: plan(true, nil), live: proven) == .system)
        #expect(throws: Adapter.Failure.notAdmitted) { try Adapter.admit(.audio, inputs: plan(false, nil), live: proven) }
    }
}
