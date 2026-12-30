import AVFoundation
import CursusCore
import Foundation
import Speech
import Testing
@testable import CursusVox

@MainActor private final class DictationClock: PolicyClock { var now: TimeInterval = 0 }

@MainActor private final class StandInPreview: LivePreview {
    var passes = 0
    override func begin() -> @Sendable (AVAudioPCMBuffer, AudioLease) -> Void {
        passes += 1
        return { _, _ in }
    }
}

private struct Phrase {
    let words: String
    let range: CMTimeRange
    let through: CMTime
    init(_ words: String, _ start: Int64, _ end: Int64, _ through: Int64) {
        self.words = words
        range = CMTimeRange(start: CMTime(value: start, timescale: 1),
                            duration: CMTime(value: end - start, timescale: 1))
        self.through = CMTime(value: through, timescale: 1)
    }
}

@MainActor private final class StandInRecognizer: LocalRecognizer {
    var phrases: [Phrase] = []
    var transcript = DictationTranscript()
    var prepared = false
    var batches: [Int] = []
    var starts = 0
    var consumed = 0
    var failStart = false
    var failFinish = false
    var incomplete = false
    var holdFinish = false
    var suspended: CheckedContinuation<Void, Never>?
    var preparationGate: AsyncStream<Void>?
    var reader: Task<Void, Never>?
    func prepare() async throws {
        prepared = true
        if let preparationGate { for await _ in preparationGate {} }
    }
    func start(_ audio: DictationStream, report: @escaping @MainActor (String, Bool) -> Void) async throws {
        starts += 1
        if failStart { throw AudioFailure.conversion }
        reader = Task {
            for await input in audio {
                consumed += Int(input.buffer.frameLength)
                if phrases.isEmpty {
                    report("tentative", false)
                } else if consumed == Int(input.buffer.frameLength) {
                    for phrase in phrases {
                        transcript.receive(phrase.words, range: phrase.range, final: phrase.through >= phrase.range.end,
                                           finalizedThrough: phrase.through, report: report)
                    }
                }
                if incomplete { break }
            }
        }
    }
    func finish() async throws -> String {
        await reader?.value
        if holdFinish {
            await withCheckedContinuation { suspended = $0 }
        }
        if failFinish { throw AudioFailure.conversion }
        if !phrases.isEmpty { return try transcript.complete() }
        return incomplete ? "shortened" : "complete live transcript"
    }
    func transcribe(_ batch: AudioBatch) async throws -> String {
        batches.append(batch.frames)
        return "full recording"
    }
    func releaseFinish() { suspended?.resume(); suspended = nil }
    func cancel() async { reader?.cancel() }
}

@MainActor private final class DictationInput: SpeechInput {
    let budget = AudioBudget()
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var samples: AudioAccumulator?
    var level: Float { 0 }
    var durationLimitReached: Bool { samples?.durationLimitReached == true }
    var failure: AudioFailure? { samples?.error }
    func prepare() throws { samples = try AudioAccumulator(source: format, budget: budget) }
    func start() throws { try append(4000) }
    func setPreviewTap(_ tap: (@Sendable (AVAudioPCMBuffer, AudioLease) -> Void)?) { samples?.setTap(tap) }
    func append(_ frames: AVAudioFrameCount) throws {
        let chunk = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        chunk.frameLength = frames
        chunk.int16ChannelData?[0].update(repeating: 123, count: Int(frames))
        try #require(samples).append(chunk)
    }
    func changeInput() { samples?.inputChanged() }
    func finish(allowInterruptedInput: Bool) throws -> AudioBatch {
        if !allowInterruptedInput, failure != nil { throw AudioFailure.device }
        defer { samples = nil }
        return try #require(samples).seal()
    }
    func close() { samples?.cancel(); samples = nil }
}

@MainActor private final class DictationRig {
    let clock = DictationClock()
    let policy: Policy
    let input = DictationInput()
    let preview = StandInPreview()
    let recognizer = StandInRecognizer()
    let speech: LocalSpeech
    init(showPreview: Bool = true, outbox: AudioOutbox? = nil, rejectPreview: Bool = false) {
        policy = Policy(clock: clock)
        speech = LocalSpeech(audio: input, microphoneStatus: { .authorized }, speechStatus: { .authorized },
            recoveryOutbox: outbox, preview: preview, prepareLocalSpeech: { [recognizer] preview in
                if rejectPreview && preview { throw AudioFailure.format }
                return (Availability(frameworkAvailable: true, localeSupported: true, assetsInstalled: true,
                    microphone: .authorized, speech: .authorized), recognizer)
            })
        speech.previewEnabled = showPreview
        speech.event = { [weak self] event in self?.policy.send(event); self?.pump() }
    }
    func pump() {
        for action in policy.drainActions() {
            switch action {
            case let .startupRequested(id): speech.startup(id)
            case let .captureStarted(id): speech.capture(id)
            case let .finalizeRequested(id, _): speech.finalize(id)
            case let .saveTimedOutAudio(id):
                policy.reportTimedOutAudio(id, saved: speech.saveTimedOutAudio(id), problem: nil)
            case let .closeAdapters(id): speech.close(id)
            default: break
            }
        }
    }
    func start() async throws {
        try #require(policy.start(mode: .held, context: Context(destination: nil)))
        pump()
        try await wait { self.recognizer.prepared }
    }
    func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(ready())
    }
    func stop() async throws {
        clock.now = 1
        policy.stop()
        pump()
        try await wait { self.policy.state != .finalizing }
    }
}

@MainActor @Test(arguments: [true, false], [1, 60])
func liveDictationFinishesInOnePass(showPreview: Bool, seconds: Int) async throws {
    let rig = DictationRig(showPreview: showPreview)
    defer { rig.speech.shutdown() }
    try await rig.start()
    for _ in 1..<(seconds * 4) { try rig.input.append(4000) }
    try await rig.wait { rig.recognizer.consumed == seconds * 16000 }
    #expect(rig.preview.volatile == (showPreview ? "tentative" : ""))
    try await rig.stop()
    let passes = rig.preview.passes + rig.recognizer.starts + rig.recognizer.batches.count
    print("MEASURE seconds", seconds, "preview", showPreview, "passes", passes, "batch frames", rig.recognizer.batches)
    #expect(passes == 1)
    #expect(rig.recognizer.batches.isEmpty)
    #expect(rig.input.budget.highWater <= AudioBudget.limit)
    #expect(rig.policy.recovery?.text == "complete live transcript")
}

private enum InterruptedRun: CaseIterable, Sendable {
    case lateStart, dropped, startFailure, finishFailure, incomplete
}

@MainActor @Test(arguments: InterruptedRun.allCases)
private func unreliableLiveRunUsesTheEntireOriginal(_ scenario: InterruptedRun) async throws {
    let rig = DictationRig()
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish(); rig.speech.shutdown() }
    if scenario == .lateStart { rig.recognizer.preparationGate = gate.stream }
    rig.recognizer.failStart = scenario == .startFailure
    rig.recognizer.failFinish = scenario == .finishFailure
    rig.recognizer.incomplete = scenario == .incomplete
    try await rig.start()
    if scenario == .dropped { rig.input.setPreviewTap(nil) }
    try rig.input.append(12000)
    rig.clock.now = 1
    rig.policy.stop()
    rig.pump()
    gate.continuation.finish()
    try await rig.wait { rig.policy.state != .finalizing }
    print("MEASURE fallback", scenario, "live", rig.recognizer.starts, "batch frames", rig.recognizer.batches)
    #expect(rig.recognizer.starts == (scenario == .lateStart ? 0 : 1))
    #expect(rig.recognizer.batches == [16000])
    #expect(rig.policy.recovery?.text == "full recording")
    #expect(rig.input.budget.highWater <= AudioBudget.limit)
}

@MainActor @Test func liveInputChangeFinalizesOnlyTheCapturedAudio() async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    try await rig.start()
    try rig.input.append(4000)
    rig.clock.now = 0.5
    rig.input.changeInput()
    try rig.input.append(4000)
    rig.speech.poll()
    try await rig.wait { rig.policy.state == .delivering }
    #expect(rig.recognizer.consumed == 8000)
    #expect(rig.recognizer.starts == 1 && rig.recognizer.batches.isEmpty)
    #expect(rig.policy.recovery?.text == "complete live transcript")
}

@MainActor @Test(arguments: ["short", "cancel", "escape"])
func cancelledLiveInputNeverRunsTheBatch(_ reason: String) async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    try await rig.start()
    try await rig.wait { rig.recognizer.consumed > 0 }
    if reason == "short" {
        rig.clock.now = Policy.minimumHeld - 0.001
        rig.policy.stop()
    } else if reason == "escape" {
        rig.policy.setListener(Listener(shortcutsEnabled: true, suppressingTapActive: true,
                                        competingBindingsAcknowledged: true))
        _ = rig.policy.key(.escape(repeated: false), context: Context(destination: nil))
    } else { rig.policy.cancel() }
    rig.pump()
    await rig.recognizer.reader?.value
    #expect(rig.policy.state == .idle && rig.policy.recovery == nil)
    #expect(rig.recognizer.batches.isEmpty)
    #expect(rig.speech.lastFacts == nil && rig.preview.isEmpty)
}

@Test func liveTranscriptRequiresFinalPhrasesAndKeepsMoreThanThePreview() throws {
    var transcript = DictationTranscript()
    let range = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
    let opening = String(repeating: "opening ", count: 400) + "middle"
    let tail = CMTimeRange(start: range.end, duration: range.duration)
    transcript.receive("early guess", range: range, final: false, finalizedThrough: .zero) { _, _ in }
    transcript.receive(opening, range: range, final: true, finalizedThrough: range.end) { _, _ in }
    transcript.receive("unfinished ending", range: tail, final: false, finalizedThrough: range.end) { _, _ in }
    #expect(throws: AudioFailure.empty) { try transcript.complete() }
    transcript.receive("last words", range: tail, final: true, finalizedThrough: tail.end) { _, _ in }
    #expect(try transcript.complete() == opening + " last words")
}

@MainActor @Test func overflowingLiveQueueCannotQualifyAsComplete() throws {
    let stream = DictationStream(limit: 1)
    let input = DictationInput()
    try input.prepare()
    input.setPreviewTap { stream.append($0, $1) }
    try input.start()
    try input.append(4000)
    let batch = try input.finish(allowInterruptedInput: false)
    stream.finish()
    #expect(batch.frames == 8000)
    #expect(!stream.covers(batch.frames))
    #expect(!stream.drained(batch.frames))
}

@Test func laterFinalCannotHideAnUnresolvedLivePhrase() throws {
    var transcript = DictationTranscript()
    let second = CMTime(value: 1, timescale: 1)
    let early = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1))
    let later = CMTimeRange(start: second, duration: second)
    transcript.receive("first words", range: early, final: false, finalizedThrough: .zero) { _, _ in }
    transcript.receive("other words", range: later, final: true, finalizedThrough: later.end) { _, _ in }
    #expect(throws: AudioFailure.empty) { try transcript.complete() }
}

@MainActor @Test func lateLiveFinishCannotDeliverOrRetryInANewerSession() async throws {
    let rig = DictationRig()
    defer { rig.recognizer.releaseFinish(); rig.speech.shutdown() }
    rig.recognizer.holdFinish = true
    try await rig.start()
    let previous = try #require(rig.policy.activeGeneration)
    rig.clock.now = 1
    rig.policy.stop()
    rig.pump()
    try await rig.wait { rig.recognizer.suspended != nil }
    rig.policy.cancel()
    rig.pump()
    try #require(rig.policy.start(context: Context(destination: nil)))
    rig.pump()
    rig.recognizer.releaseFinish()
    try await rig.wait { !rig.speech.isFinalizing(previous) }
    #expect(rig.recognizer.batches.isEmpty)
    #expect(rig.policy.recovery == nil)
    #expect(rig.policy.activeGeneration != previous)
    #expect(rig.speech.lastFacts == nil)
}

@MainActor @Test func liveStreamIncludesResamplerTail() async throws {
    let budget = AudioBudget()
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                            channels: 1, interleaved: true))
    let chunk = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
    chunk.frameLength = 4800
    chunk.int16ChannelData?[0].update(repeating: 123, count: 4800)
    let stream = DictationStream()
    let samples = try AudioAccumulator(source: format, budget: budget)
    samples.setTap { stream.append($0, $1) }
    samples.append(chunk)
    let batch = try samples.seal()
    stream.finish()
    for await _ in stream {}
    #expect(batch.frames == 1600)
    #expect(stream.drained(batch.frames))
}

@MainActor @Test func stalledLiveFinishKeepsOnlyTheFullRecordingAtDeadline() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let outbox = AudioOutbox(directory: directory)
    let rig = DictationRig(outbox: outbox)
    defer { rig.recognizer.releaseFinish(); rig.speech.shutdown() }
    rig.recognizer.holdFinish = true
    try await rig.start()
    try rig.input.append(12000)
    let id = try #require(rig.policy.activeGeneration)
    rig.clock.now = 1
    rig.policy.stop()
    rig.pump()
    try await rig.wait { rig.recognizer.suspended != nil }
    rig.clock.now += 15
    rig.policy.send(.tick)
    rig.pump()
    let item = try #require(outbox.list().first)
    #expect(item.seconds == 1)
    #expect(outbox.list().count == 1)
    rig.recognizer.releaseFinish()
    try await rig.wait { !rig.speech.isFinalizing(id) }
    #expect(rig.policy.recovery == nil)
    #expect(rig.recognizer.batches.isEmpty)
    #expect(outbox.list(now: item.at.addingTimeInterval(600)).isEmpty)
}

@MainActor @Test func unsupportedPreviewSetupFallsBackToFinalOnlySpeech() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let rig = DictationRig(outbox: AudioOutbox(directory: directory), rejectPreview: true)
    defer { rig.speech.shutdown() }
    try #require(rig.policy.start(mode: .held, context: Context(destination: nil)))
    rig.pump()
    try await rig.wait { rig.policy.state == .recordingHeld }
    try rig.input.append(12000)
    try await rig.stop()
    #expect(rig.recognizer.batches == [16000])
    #expect(rig.policy.recovery?.text == "full recording")
}

private enum PhraseSequence: CaseIterable, Sendable {
    case split, unfinished, skippedMiddle, settledByTime
    var results: [Phrase] {
        let start = [Phrase("early guess", 0, 5, 0), Phrase("first", 0, 3, 3)]
        switch self {
        case .split: return start + [Phrase("guess", 3, 6, 3), Phrase("last", 3, 6, 6)]
        case .unfinished: return start + [Phrase("guess", 3, 6, 3)]
        case .skippedMiddle:
            return start + [Phrase("later", 4, 5, 5), Phrase("still updating", 5, 6, 5),
                            Phrase("still updated", 5, 6, 6)]
        case .settledByTime:
            return [Phrase("wrong", 0, 2, 0), Phrase("first", 0, 2, 0),
                    Phrase("new guess", 2, 6, 2), Phrase("last", 2, 6, 6)]
        }
    }
}

@MainActor @Test(arguments: PhraseSequence.allCases)
private func progressiveFinalsKeepPreviewAndChooseOneCompleteTranscript(_ sequence: PhraseSequence) async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    rig.recognizer.phrases = sequence.results
    try await rig.start()
    for _ in 1..<24 { try rig.input.append(4000) }
    try await rig.wait { rig.recognizer.consumed == 96000 }
    if sequence == .skippedMiddle { #expect(rig.preview.settled.hasSuffix("still updated")) }
    if sequence == .split { #expect(rig.preview.settled == "first last") }
    try await rig.stop()
    let complete = sequence == .split || sequence == .settledByTime
    print("MEASURE progressive", sequence, "full passes", rig.recognizer.batches.count)
    #expect(rig.recognizer.starts == 1)
    #expect(rig.recognizer.batches == (complete ? [] : [96000]))
    #expect(rig.policy.recovery?.text == (complete ? "first last" : "full recording"))
}

@MainActor @Test func slowLiveFinishLeavesTimeForOneFullPass() async throws {
    let rig = DictationRig()
    defer { rig.recognizer.releaseFinish(); rig.speech.shutdown() }
    #expect(rig.speech.liveFinishLimit == .seconds(3))
    rig.speech.liveFinishLimit = .milliseconds(50)
    rig.recognizer.holdFinish = true
    try await rig.start()
    try rig.input.append(12000)
    rig.clock.now = 1
    rig.policy.stop()
    rig.pump()
    try await rig.wait { rig.recognizer.suspended != nil }
    try await rig.wait { rig.policy.state != .finalizing }
    #expect(rig.policy.recovery?.text == "full recording")
    #expect(rig.recognizer.batches == [16000])
    rig.recognizer.releaseFinish()
    await Task.yield()
    #expect(rig.policy.recovery?.text == "full recording")
}
