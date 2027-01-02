import AVFoundation
import Foundation
import Speech
import Testing
@testable import CursusVox

private func fixture(rate: Double = 16_000, frames: UInt32 = 1600) throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16,
        sampleRate: rate, channels: 1, interleaved: true))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let samples = try #require(buffer.int16ChannelData?[0])
    for i in 0..<Int(frames) { samples[i] = Int16(sin(Double(i) * 0.1) * 1000) }
    return buffer
}

@Test func pcmOwnersReleaseBudgetAndRejectOverflow() throws {
    let budget = AudioBudget()
    var owner: AudioLease? = try budget.reserve(AudioBudget.limit)
    #expect(owner?.bytes == AudioBudget.limit)
    #expect(budget.allocatedBytes == AudioBudget.limit)
    #expect(throws: AudioFailure.self) { try budget.reserve(1) }
    owner = nil
    #expect(budget.allocatedBytes == 0)
    #expect(budget.highWater == AudioBudget.limit)
    #expect(throws: AudioFailure.self) { try budget.reserve(0) }
    #expect(throws: AudioFailure.self) { try budget.reserve(-1) }
}

@Test func previewBufferKeepsItsLeaseAfterTheSideArrayIsCleared() throws {
    let budget = AudioBudget()
    let held = HeldLeases()
    var buffer: AVAudioPCMBuffer? = try fixture()
    held.add(try budget.reserve(3200), buffer: try #require(buffer))
    held.clear()
    #expect(budget.allocatedBytes == 3200)
    buffer = nil
    #expect(budget.allocatedBytes == 0)
}

@Test func previewLeasesHaveNoRollingEviction() throws {
    let budget = AudioBudget()
    let held = HeldLeases()
    for _ in 0...LivePreview.queueLimit {
        held.add(try budget.reserve(2), buffer: try fixture(frames: 1))
    }
    #expect(budget.allocatedBytes == (LivePreview.queueLimit + 1) * 2)
    held.clear()
    #expect(budget.allocatedBytes == 0)
}

@MainActor @Test func endingPreviewDoesNotReleaseARetainedQueuedBuffer() async throws {
    let budget = AudioBudget()
    let preview = LivePreview(authorization: { .denied })
    var buffer: AVAudioPCMBuffer?
    let tap = preview.begin()
    // Drain Objective-C temporaries before asserting ownership across suspension.
    try autoreleasepool {
        buffer = try fixture()
        tap(try #require(buffer), try budget.reserve(3200))
    }
    weak var retained = buffer
    await preview.end().value
    // Teardown has released its side array; the test still owns the PCM buffer.
    #expect(budget.allocatedBytes == 3200)
    // A tap retained by the audio worker must refuse chunks after end.
    tap(try fixture(), try budget.reserve(3200))
    #expect(budget.allocatedBytes == 3200)
    buffer = nil
    #expect(retained == nil)
    #expect(budget.allocatedBytes == 0)
}

@MainActor private final class PreviewDrainGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

@MainActor @Test func previewLeasesReleaseAfterDrainOrDeadline() async throws {
    let budget = AudioBudget()
    let held = HeldLeases()
    held.add(try budget.reserve(3200), buffer: try fixture())
    let gate = PreviewDrainGate()
    let drained = LivePreview.releaseLeases(held, deadline: .seconds(60)) { await gate.wait() }
    #expect(budget.allocatedBytes == 3200)
    gate.open()
    await drained.value
    #expect(budget.allocatedBytes == 0)

    var retained: AVAudioPCMBuffer? = try fixture()
    held.add(try budget.reserve(3200), buffer: try #require(retained))
    held.add(try budget.reserve(3200), buffer: try fixture())
    let stuck = PreviewDrainGate()
    let deadline = LivePreview.releaseLeases(held, deadline: .milliseconds(5)) { await stuck.wait() }
    #expect(budget.allocatedBytes == 6400)
    await deadline.value
    #expect(budget.allocatedBytes == 3200)
    retained = nil
    #expect(budget.allocatedBytes == 0)
    stuck.open()
}

@Test @MainActor func wavHeaderMatchesAuthoredPCMAndOwnership() throws {
    let buffer = try fixture()
    let budget = AudioBudget()
    let owner = try budget.reserve(Int(buffer.frameCapacity) * 2)
    let batch = AudioBatch(input: AnalyzerInput(buffer: buffer), lease: owner, budget: budget)
    do {
        let (wav, wavOwner) = try NativeAudio.wav(batch)
        #expect(wav.count == 3244)
        #expect(String(data: wav.prefix(4), encoding: .utf8) == "RIFF")
        #expect(String(data: wav[8..<16], encoding: .utf8) == "WAVEfmt ")
        #expect(String(data: wav[36..<40], encoding: .utf8) == "data")
        #expect(wav[40..<44].elementsEqual([0x80, 0x0c, 0, 0]))
        #expect(budget.allocatedBytes == 6444)
        withExtendedLifetime(wavOwner) {}
    }
    #expect(budget.allocatedBytes == 3200)
}

@Test @MainActor func providerConversionPreservesFullDuration() throws {
    let buffer = try fixture()
    let budget = AudioBudget()
    let owner = try budget.reserve(Int(buffer.frameCapacity) * 2)
    let batch = AudioBatch(input: AnalyzerInput(buffer: buffer), lease: owner, budget: budget)
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16,
        sampleRate: 8_000, channels: 1, interleaved: true))
    let result = try NativeAudio.compatible(batch, format: format)
    #expect(result.input.buffer.format == format)
    #expect(result.frames == 800)
    #expect(budget.highWater <= AudioBudget.limit)
}

@Test func captureConversionDrainsTailAndReleasesScratch() throws {
    let buffer = try fixture(rate: 48_000, frames: 4800)
    let budget = AudioBudget()
    let accumulator = try AudioAccumulator(source: buffer.format, budget: budget)
    accumulator.append(buffer)
    let batch = try accumulator.seal()
    #expect(batch.frames == 1600)
    #expect(batch.input.buffer.format.sampleRate == 16_000)
    #expect(budget.allocatedBytes == 160_000)
    #expect(budget.highWater < AudioBudget.limit)
}

@Test func inputFormatChangePreservesOnlyTheOriginalRecording() throws {
    let original = try fixture(rate: 48_000, frames: 4800)
    let accumulator = try AudioAccumulator(source: original.format, budget: AudioBudget())
    accumulator.append(original)
    accumulator.append(try fixture(rate: 16_000))
    #expect(accumulator.error == .device)
    accumulator.append(original)
    let batch = try accumulator.seal()
    #expect(batch.frames == 1600)
    #expect(!batch.durationLimitReached)
}

@Test func engineChangeStopsAcceptingSamplesEvenAtTheSameRate() throws {
    let chunk = try fixture()
    let accumulator = try AudioAccumulator(source: chunk.format, budget: AudioBudget())
    accumulator.append(chunk)
    accumulator.inputChanged()
    accumulator.append(chunk)
    #expect(accumulator.error == .device)
    #expect(try accumulator.seal().frames == 1600)
}

@Test func tenMinuteBoundaryKeepsTheCompleteDeclaredSegment() throws {
    let chunk = try fixture(frames: 1024)
    let budget = AudioBudget()
    let accumulator = try AudioAccumulator(source: chunk.format, budget: budget)
    for _ in 0..<9376 { accumulator.append(chunk) }
    #expect(accumulator.error == nil)
    let batch = try accumulator.seal()
    #expect(batch.frames == 9_600_000)
    #expect(batch.durationLimitReached)
    #expect(budget.highWater <= AudioBudget.limit)
}

@Test func silenceEmptyAndCancelledCaptureCannotInventAudio() throws {
    let buffer = try fixture()
    let budget = AudioBudget()
    let accumulator = try AudioAccumulator(source: buffer.format, budget: budget)
    accumulator.cancel()
    accumulator.append(buffer)
    #expect(throws: AudioFailure.self) { try accumulator.seal() }
}

@Test @MainActor func unsupportedAnalyzerLayoutFailsBeforeFrameworkTrap() throws {
    let buffer = try fixture()
    let budget = AudioBudget()
    let owner = try budget.reserve(Int(buffer.frameCapacity) * 2)
    let batch = AudioBatch(input: AnalyzerInput(buffer: buffer), lease: owner, budget: budget)
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
        sampleRate: 24_000, channels: 1, interleaved: false))
    #expect(throws: AudioFailure.self) { try NativeAudio.compatible(batch, format: format) }
    #expect(budget.allocatedBytes == 3200)
}

@MainActor @Test func changedInputFormatNeverReachesTapInstallation() throws {
    let original = try fixture(rate: 48_000).format
    let changed = try fixture(rate: 16_000).format
    let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let accumulator = try AudioAccumulator(source: original, budget: AudioBudget())
    var installs = 0
    for current in [changed, stereo] {
        #expect(throws: AudioFailure.device) {
            try accumulator.installTap(using: current) { _ in installs += 1 }
        }
    }
    #expect(installs == 0)
    try accumulator.installTap(using: original) { _ in installs += 1 }
    #expect(installs == 1)
    accumulator.inputChanged()
    #expect(throws: AudioFailure.device) {
        try accumulator.installTap(using: original) { _ in installs += 1 }
    }
    #expect(installs == 1)
}

@MainActor @Test func diskFullAfterFourMinutesPreservesEveryFrameInOrder() throws {
    let chunk = try fixture(frames: 16_000)
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: storage) }
    let spool = RecordingSpool(outboxDirectory: storage) { fd, data, offset in
        if offset >= 4 * 60 * 32_000 { return false }
        return data.withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, off_t(offset)) == $0.count }
    }
    let budget = AudioBudget()
    let accumulator = try AudioAccumulator(source: chunk.format, budget: budget, spool: spool)
    for second in 0..<361 {
        chunk.int16ChannelData?[0].update(repeating: Int16(second), count: 16_000)
        accumulator.append(chunk)
    }
    let batch = try accumulator.seal()
    #expect(batch.frames == 361 * 16_000)
    let buffer = batch.input.buffer
    defer { withExtendedLifetime(buffer) {} }
    let pcm = try #require(buffer.int16ChannelData?[0])
    for second in 0..<361 { #expect(pcm[second * 16_000] == Int16(second)) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let outbox = AudioOutbox(directory: directory)
    let speech = LocalSpeech(recoveryOutbox: outbox)
    #expect(speech.retainFailedAudio(batch))
    #expect(speech.recordingSave.canRetry)
    let saved = try #require(outbox.list().first)
    let wav = try #require(outbox.data(saved))
    #expect(wav.count == 361 * 32_000 + 44)
    #expect(try LocalFileRetry.batch(wav).frames == 361 * 16_000)
    #expect(throws: AudioFailure.self) { try LocalFileRetry.batch(Data(wav.dropLast(2))) }
    #expect(outbox.list(now: saved.at.addingTimeInterval(600)).isEmpty)
    #expect(!speech.recordingSave.canRetry)
    try FileManager.default.removeItem(at: directory)
    try Data().write(to: directory)
    #expect(!speech.retainFailedAudio(batch))
    #expect(!speech.recordingSave.canRetry)
}

@Test func cancelAfterFourMinutesDoesNotSealPartialAudio() throws {
    let chunk = try fixture(frames: 16_000)
    let capture = try AudioAccumulator(source: chunk.format, budget: AudioBudget())
    for _ in 0..<245 { capture.append(chunk) }
    capture.cancel()
    #expect(throws: AudioFailure.self) { try capture.seal() }
}

@Test func aHeadsetChangingModeKeepsTheRecordingGoing() throws {
    // AirPods switch from 48 kHz to 24 kHz once their microphone turns on.
    let first = try fixture(rate: 48_000, frames: 4800)
    let second = try fixture(rate: 24_000, frames: 2400)
    let accumulator = try AudioAccumulator(source: first.format, budget: AudioBudget())
    accumulator.append(first)
    try accumulator.switchInput(to: second.format)
    accumulator.append(second)
    #expect(accumulator.error == nil)
    #expect(try accumulator.seal().frames == 3200)
}

@Test func anUnusableNewMicrophoneStillKeepsEarlierSpeech() throws {
    let chunk = try fixture()
    let accumulator = try AudioAccumulator(source: chunk.format, budget: AudioBudget())
    accumulator.append(chunk)
    accumulator.inputChanged()
    #expect(throws: AudioFailure.device) { try accumulator.switchInput(to: chunk.format) }
    #expect(accumulator.error == .device)
    #expect(try accumulator.seal().frames == 1600)
}

@MainActor @Test func onlyADifferentHardwareFormatCountsAsAChange() throws {
    let recording = try fixture(rate: 48_000).format
    let sameHardware = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    #expect(NativeAudio.sameSound(sameHardware, recording))
    #expect(!NativeAudio.sameSound(try fixture(rate: 24_000).format, recording))
    #expect(!NativeAudio.sameSound(stereo, recording))
}
