import AVFoundation
import ScreenCaptureKit
import Testing
@testable import CursusCore
@testable import CursusVox

@Suite("Optional selected-stream microphone, synthetic only")
@MainActor struct StudioMicrophoneDriverTests {
    let id = UUID()
    func inputs(_ mic: String? = "fake-mic", system: Bool = false) -> StudioCompositeInputs {
        .init(sessionID: id, source: .window(7), cameraID: nil, microphoneID: mic, systemAudio: system,
              format: .original, placement: .corner(.bottomRight))
    }
    func block(_ source: StudioAudioMix.Source, _ at: Int64, _ samples: [Float]) -> StudioAudioMix.Block {
        .init(sessionID: id, source: source, sampleRate: 48_000, firstFrame: at, channels: 1, samples: samples)
    }
    @Test func optInOnlyAndExactConfiguration() async throws {
        var requests = 0
        let refuse = StudioMicrophoneDriver(request: { requests += 1; return true }, available: { _ in true })
        for i in [inputs(nil), inputs(system: true)] {
            await #expect(throws: StudioMicrophoneDriver.Failure.refused) { try await refuse.arm(i) }
        }
        #expect(requests == 0)
        let denied = StudioMicrophoneDriver(request: { requests += 1; return false }, available: { _ in true })
        await #expect(throws: StudioMicrophoneDriver.Failure.refused) { try await denied.arm(inputs()) }
        let driver = StudioMicrophoneDriver(request: { requests += 1; return true }, available: { $0 == "fake-mic" })
        let config = SCStreamConfiguration()
        try await driver.arm(inputs()); try driver.configure(config, inputs: inputs())
        #expect(config.captureMicrophone && config.microphoneCaptureDeviceID == "fake-mic" && !config.capturesAudio)
        #expect(throws: StudioMicrophoneDriver.Failure.refused) { try driver.configure(config, inputs: inputs("other")) }
        try await driver.stop(sessionID: id)
        #expect(throws: StudioMicrophoneDriver.Failure.refused) { try driver.configure(config, inputs: inputs()) }
        #expect(requests == 2)
    }

    @Test func stopDuringPendingPermissionDoesNotAdmitLateGrant() async throws {
        var completion: CheckedContinuation<Bool,Never>?
        let driver = StudioMicrophoneDriver(request: { await withCheckedContinuation { completion = $0 } },
                                              available: { _ in true })
        let arm = Task { @MainActor in try await driver.arm(inputs()) }
        for _ in 0..<100 where completion == nil { try await Task.sleep(for: .milliseconds(1)) }
        try #require(completion != nil)
        try await driver.stop(sessionID: id)
        completion?.resume(returning: true)
        await #expect(throws: (any Error).self) { try await arm.value }
        #expect(throws: StudioMicrophoneDriver.Failure.refused) { try driver.configure(SCStreamConfiguration(), inputs: inputs()) }
    }

    @Test func rendezvousSplitsAndNeverMixesUnrelatedSessions() throws {
        let m = try #require(StudioAudioMix(sessionID: id, microphoneID: "fake-mic", systemAudioEnabled: true))
        let mic = StudioAudioMix.Source.microphone(deviceID: "fake-mic")
        var j = StudioAudioRendezvous(mix: m)
        #expect(try j.push(block(mic, 0, [0.25, 0.5, -0.5])).isEmpty)
        let a = try j.push(block(.system, 0, [0.5]))
        let b = try j.push(block(.system, 1, [0.25, -0.25]))
        #expect(a.map(\.firstFrame) == [0] && a[0].interleavedStereo == [0.75, 0.75])
        #expect(b.map(\.firstFrame) == [1] && b[0].interleavedStereo == [0.75, 0.75, -0.75, -0.75])
        #expect(throws: StudioAudioRendezvous.Failure.clock) { try j.push(block(mic, 4, [1])) }
        #expect(throws: StudioAudioRendezvous.Failure.ended) { try j.push(block(mic, 3, [1])) }
    }

    @Test func startupSilenceIsBoundedAndNeverRepairsLaterGap() throws {
        let mic = StudioAudioMix.Source.microphone(deviceID: "fake-mic")
        let m = try #require(StudioAudioMix(sessionID: id, microphoneID: "fake-mic"))
        var j = StudioAudioRendezvous(mix: m)
        let packets = try j.push(block(mic, 2, [0.5]))
        #expect(packets.map(\.firstFrame) == [0, 2])
        #expect(packets[0].interleavedStereo == [0, 0, 0, 0])
        #expect(packets[1].interleavedStereo == [0.5, 0.5])
        #expect(throws: StudioAudioRendezvous.Failure.clock) { try j.push(block(mic, 4, [0.25])) }
        var late = StudioAudioRendezvous(mix: m)
        #expect(throws: StudioAudioRendezvous.Failure.clock) { try late.push(block(mic, 4_801, [1])) }
        var old = StudioAudioRendezvous(mix: m)
        #expect(throws: StudioAudioRendezvous.Failure.format) {
            try old.push(.init(sessionID: UUID(), source: mic, sampleRate: 48_000, firstFrame: 0, channels: 1, samples: [0]))
        }
    }

    @Test func hostOriginTrimsPreRollWithoutReadingPreviousSession() throws {
        let mic = StudioAudioMix.Source.microphone(deviceID: "fake-mic")
        let b = block(mic, 0, [0.125, 0.25, 0.5])
        #expect(StudioMicrophoneRelay.map(b, offset: -3) == nil)
        let clipped = try #require(StudioMicrophoneRelay.map(b, offset: -1))
        #expect(clipped.firstFrame == 0 && clipped.samples == [0.25, 0.5] && clipped.source == mic)
        #expect(StudioMicrophoneRelay.map(b, offset: 7)?.firstFrame == 7)
    }
}
