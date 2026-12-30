import CursusCore
import Foundation
import AVFoundation
import Speech
import Testing
@testable import CursusVox

@MainActor @Test func failedCommandAudioCannotEnterTheDictationOutbox() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("command-outbox-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let outbox = AudioOutbox(directory: directory)
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
    buffer.frameLength = 160
    buffer.int16ChannelData?.pointee.update(repeating: 0, count: 160)
    let budget = AudioBudget()
    let batch = AudioBatch(input: AnalyzerInput(buffer: buffer), lease: try budget.reserve(320), budget: budget)
    let command = LocalSpeech(credentialRead: { nil }, credentialAuthorize: { nil }, retention: .transient)
    let dictation = LocalSpeech(credentialRead: { nil }, credentialAuthorize: { nil })
    defer { command.shutdown(); dictation.shutdown() }
    #expect(!command.retainFailedAudio(batch, outbox: outbox))
    #expect(outbox.list().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(dictation.retainFailedAudio(batch, outbox: outbox))
    #expect(outbox.list().count == 1)
}

@MainActor private final class TimeoutClock: PolicyClock { var now: TimeInterval = 0 }

@MainActor @Test(arguments: [true, false])
func timeoutMessageReflectsTheActualSave(writable: Bool) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    if !writable { try Data().write(to: directory) }
    let outbox = AudioOutbox(directory: directory)
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
    buffer.frameLength = 160
    buffer.int16ChannelData?.pointee.update(repeating: 0, count: 160)
    let budget = AudioBudget()
    let batch = AudioBatch(input: AnalyzerInput(buffer: buffer), lease: try budget.reserve(320), budget: budget)
    let speech = LocalSpeech()
    defer { speech.shutdown() }
    let clock = TimeoutClock()
    let policy = Policy(clock: clock)
    #expect(policy.start(context: Context(destination: nil)))
    let id = policy.generation
    policy.send(.startupCompleted(id, Availability(frameworkAvailable: true, localeSupported: true,
        assetsInstalled: true, microphone: .authorized, speech: .authorized), acquiredAdapter: true))
    policy.stop()
    clock.now = 15
    policy.send(.tick)
    try #require(policy.drainActions().contains(.saveTimedOutAudio(id)))
    let saved = speech.retainFailedAudio(batch, outbox: outbox)
    policy.reportTimedOutAudio(id, saved: saved, problem: outbox.problem)
    #expect(saved == writable)
    if writable {
        #expect(policy.message.contains("10 minutes"))
        #expect(policy.message.contains("Retry it from the panel"))
    } else {
        #expect(policy.message == outbox.problem)
        #expect(!policy.message.contains("10 minutes"))
    }
}
