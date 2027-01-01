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
    init(_ words: String, _ start: Int64, _ end: Int64, _ through: Int64, scale: Int32 = 1) {
        self.words = words
        range = CMTimeRange(start: CMTime(value: start, timescale: scale),
                            duration: CMTime(value: end - start, timescale: scale))
        self.through = CMTime(value: through, timescale: scale)
    }
}

@MainActor private final class StandInRecognizer: LocalRecognizer {
    var previewLocale: Locale?
    var publish: (@MainActor (String, Bool) -> Void)?
    var language: String?
    var fixedText: String?
    var phrases: [Phrase] = []
    var transcript = DictationTranscript()
    var prepared = false
    var batches: [Int] = []
    var starts = 0
    var consumed = 0
    var failStart = false
    var failFinish = false
    var failBatch = false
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
        publish = report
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
        return incomplete ? "shortened" : (fixedText ?? "complete live transcript")
    }
    func transcribe(_ batch: AudioBatch) async throws -> String {
        batches.append(batch.frames)
        if failBatch { throw AudioFailure.conversion }
        return fixedText ?? "full recording"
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
    var spool: RecordingSpool?
    func prepare() throws {
        samples = try AudioAccumulator(source: format, budget: budget, spool: spool ?? RecordingSpool())
    }
    var failStart = false
    var failFinish = false
    func start() throws {
        if failStart { throw AudioFailure.device }
        try append(4000)
    }
    func setPreviewTap(_ tap: (@Sendable (AVAudioPCMBuffer, AudioLease) -> Void)?) { samples?.setTap(tap) }
    func append(_ frames: AVAudioFrameCount) throws {
        let chunk = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        chunk.frameLength = frames
        chunk.int16ChannelData?[0].update(repeating: 123, count: Int(frames))
        try #require(samples).append(chunk)
    }
    func changeInput() { samples?.inputChanged() }
    func finish(allowInterruptedInput: Bool) throws -> AudioBatch {
        if failFinish || (!allowInterruptedInput && failure != nil) { throw AudioFailure.device }
        defer { samples = nil }
        return try #require(samples).seal()
    }
    func close() { samples?.cancel(); samples = nil }
}

@MainActor private final class DictationRig {
    let clock = DictationClock()
    let policy: Policy
    let input = DictationInput()
    var context = CleanupContext()
    let preview = StandInPreview()
    let recognizer = StandInRecognizer()
    var commits = 0
    let speech: LocalSpeech
    let display = DisplayProbe()
    init(showPreview: Bool = true, outbox: AudioOutbox? = nil, rejectPreview: Bool = false) {
        policy = Policy(clock: clock)
        speech = LocalSpeech(audio: input, displayActivity: display.handlers,
            microphoneStatus: { .authorized }, speechStatus: { .authorized },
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
            case let .startupRequested(id): speech.startup(id, context: context)
            case let .captureStarted(id): speech.capture(id)
            case let .finalizeRequested(id, _): speech.finalize(id)
            case let .saveTimedOutAudio(id):
                policy.reportTimedOutAudio(id, saved: speech.saveTimedOutAudio(id), problem: nil)
            case let .closeAdapters(id):
                speech.close(id, keepingForHistory: policy.recovery?.generation == id)
            case .commitReady: commits += 1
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
    #expect(rig.display.finishedExactlyOnce)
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

@MainActor @Test(arguments: [true, false], [true, false])
func localRecognitionPreservesLanguageThroughCleanup(preview: Bool, fallback: Bool) async throws {
    let rig = DictationRig(showPreview: preview)
    defer { rig.speech.shutdown() }
    rig.recognizer.language = "pt_BR"
    rig.recognizer.fixedText = "Um, dois, três."
    rig.recognizer.failFinish = fallback
    rig.speech.cleanup = { text, _, context in
        #expect(context.language == "pt_BR")
        let rules = TranscriptCleanup.rules(text, vocabulary: Vocabulary(terms: []), language: context.language)
        return CleanupOutcome(text: rules, model: nil, millis: 0, note: nil)
    }
    try await rig.start()
    try rig.input.append(12000)
    try await rig.wait { rig.recognizer.consumed == 16000 }
    try await rig.stop()
    #expect(rig.recognizer.batches == (fallback ? [16000] : []))
    #expect(rig.policy.recovery?.text == "Um, dois, três.")
}

@MainActor @Test(arguments: [false, true])
func lossAfterMinuteFourUsesOneWholeRecording(batchFails: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let box = AudioOutbox(directory: folder)
    let rig = DictationRig(outbox: box)
    defer { rig.speech.shutdown() }
    rig.recognizer.failBatch = batchFails
    try await rig.start()
    for _ in 0..<241 { try rig.input.append(16_000) }
    rig.input.setPreviewTap(nil)
    try rig.input.append(12_000)
    rig.clock.now = 242
    rig.policy.stop()
    rig.pump()
    try await rig.wait { rig.policy.state != .finalizing }
    #expect(rig.recognizer.batches == [242 * 16_000])
    #expect(rig.commits == (batchFails ? 0 : 1))
    #expect(rig.speech.recordingSave.canRetry == batchFails)
    if batchFails {
        #expect(box.list().map(\.seconds) == [242])
        #expect(rig.policy.recovery == nil)
    } else {
        #expect(box.list().isEmpty)
        #expect(rig.policy.recovery?.text == "full recording")
    }
}

@MainActor @Test func strictAppsKeepRulesAndTerminalNeverExpandsSpokenBreaks() {
    for id in ["com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.apple.Terminal"] {
        let speech = LocalSpeech()
        defer { speech.shutdown() }
        var context = CleanupContext(bundleID: id, style: .strict)
        context.vocabulary = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
        speech.startup(1, context: context)
        speech.preview.report("um book Friday, no wait, Saturday new line hello new paragraph bye", final: true)
        let live = speech.liveTranscript
        let expected = id == "com.apple.Terminal" ? "book Saturday new line hello new paragraph bye" : "book Saturday\nHello\n\nBye"
        #expect(live.text == expected)
        #expect(context.rules(speech.preview.settled, vocabulary: context.vocabulary!) == expected)
        #expect(live.corrections.first?.original == "Friday")
    }
}

@MainActor @Test func secureInputCancelsAndErasesPendingRecovery() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let rig = DictationRig(outbox: AudioOutbox(directory: directory))
    defer { rig.speech.shutdown() }
    let spool = RecordingSpool(outboxDirectory: directory)
    rig.input.spool = spool
    try await rig.start()
    for _ in 0..<44 { try rig.input.append(4000) }
    spool.flush()
    let file = directory.appendingPathComponent("in-progress").appendingPathComponent(spool.name)
    try #require(FileManager.default.fileExists(atPath: file.path))
    rig.policy.send(.observed(Context(destination: nil, secureEventInput: true)))
    rig.pump()
    #expect(!rig.policy.isActive)
    #expect(rig.display.finishedExactlyOnce)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(AudioOutbox(directory: directory).list().isEmpty)
    #expect(rig.policy.recovery == nil && rig.speech.lastFacts == nil)
}

@MainActor @Test func longBatchLeavesTheSameScaledCleanupBudget() async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    var seconds: TimeInterval = 0
    rig.speech.cleanup = { raw, budget, _ in
        seconds = budget
        return CleanupOutcome(text: raw, model: nil, millis: 0, note: nil)
    }
    try await rig.start()
    rig.input.setPreviewTap(nil)
    for _ in 0..<300 { try rig.input.append(16_000) }
    rig.clock.now = 300
    rig.policy.stop()
    rig.pump()
    try await rig.wait { rig.policy.state != .finalizing }
    #expect((70...74).contains(seconds))
    #expect(rig.commits == 1)
}

@MainActor @Test func secureStopWhileFinalizingSuppressesCheckpointAndLateResult() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let rig = DictationRig(outbox: AudioOutbox(directory: directory))
    defer { rig.recognizer.releaseFinish(); rig.speech.shutdown() }
    let spool = RecordingSpool(outboxDirectory: directory)
    rig.input.spool = spool
    rig.recognizer.holdFinish = true
    try await rig.start()
    for _ in 0..<40 { try rig.input.append(4000) }
    rig.clock.now = 10
    rig.policy.stop()
    rig.pump()
    try await rig.wait { rig.recognizer.suspended != nil }
    let file = directory.appendingPathComponent("in-progress").appendingPathComponent(spool.name)
    #expect(FileManager.default.fileExists(atPath: file.path))
    rig.policy.send(.observed(Context(destination: nil, secureEventInput: true)))
    rig.pump()
    rig.recognizer.releaseFinish()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(AudioOutbox(directory: directory).list().isEmpty)
    #expect(rig.policy.recovery == nil && rig.commits == 0)
}

@MainActor @Test(arguments: ["sleep", "lock", "finalizing", "short", "cancel", "protected"])
func interruptedCaptureOnlySavesEligibleAudio(reason: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let box = AudioOutbox(directory: directory)
    let rig = DictationRig(outbox: box)
    defer { rig.recognizer.releaseFinish(); rig.speech.shutdown() }
    rig.input.spool = RecordingSpool(outboxDirectory: directory)
    try #require(rig.policy.start(mode: reason == "short" ? .held : .toggle, context: Context(destination: nil)))
    rig.pump()
    try await rig.wait { rig.recognizer.prepared }
    if reason != "short" {
        for _ in 0..<40 { try rig.input.append(4000) }
        rig.clock.now = 10.25
    }
    if reason == "finalizing" {
        rig.recognizer.holdFinish = true
        rig.policy.stop()
        rig.pump()
        try await rig.wait { rig.recognizer.suspended != nil }
    }
    if reason == "cancel" { rig.policy.cancel() }
    for _ in 0..<2 {
        rig.speech.preserveForInterruption(policy: rig.policy, permitted: reason != "protected")
        rig.policy.send(.interrupted(reason))
        rig.pump()
    }
    let expected: [Double] = ["sleep", "lock", "finalizing"].contains(reason) ? [10.25] : []
    #expect(rig.display.finishedExactlyOnce)
    #expect(box.list().map(\.seconds) == expected)
    #expect(AudioOutbox(directory: directory).list().map(\.seconds) == expected)
    #expect(rig.policy.recovery == nil && rig.commits == 0)
}

@MainActor @Test(arguments: [false, true])
func onlyTheRecognizedGenerationHandsOffAudioToHistory(timeout: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("outbox")
    let box = AudioOutbox(directory: directory)
    let rig = DictationRig(outbox: box)
    var cleanupStarted = false
    let resume = AsyncStream<Void>.makeStream()
    defer { resume.continuation.finish(); rig.speech.shutdown() }
    let spool = RecordingSpool(outboxDirectory: directory)
    rig.input.spool = spool
    rig.speech.cleanup = { raw, _, _ in
        cleanupStarted = true
        if timeout { for await _ in resume.stream {} }
        return CleanupOutcome(text: "Edited fixture", model: nil, millis: 0, note: nil)
    }
    try await rig.start()
    for _ in 0..<40 { try rig.input.append(4000) }
    rig.clock.now = 10.25
    rig.policy.stop()
    rig.pump()
    try await rig.wait { cleanupStarted }
    if timeout {
        rig.clock.now += 17
        rig.policy.send(.tick)
        rig.pump()
    }
    let result = try #require(rig.policy.recovery)
    #expect(result.text == (timeout ? "complete live transcript" : "Edited fixture"))
    #expect(rig.speech.takeCheckpoint(for: result.generation + 1) == nil)
    let checkpoint = try #require(rig.speech.takeCheckpoint(for: result.generation))
    #expect(rig.speech.takeCheckpoint(for: result.generation) == nil)
    let file = directory.appendingPathComponent("in-progress").appendingPathComponent(spool.name)
    #expect(FileManager.default.fileExists(atPath: file.path))
    let history = DictationHistory(directory: root.appendingPathComponent("history"))
    #expect(history.add(DictationItem(text: result.text), permitted: true, checkpoint: checkpoint))
    history.flush()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(AudioOutbox(directory: directory).list().isEmpty)
    #expect(rig.commits == 1)
}

@MainActor @Test func clearedTextNeverComesBackAsAFailedRecording() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let rig = DictationRig(outbox: AudioOutbox(directory: root))
    defer { rig.speech.shutdown() }
    let spool = RecordingSpool(outboxDirectory: root)
    rig.input.spool = spool
    try await rig.start()
    for _ in 0..<40 { try rig.input.append(4000) }
    try await rig.stop()
    let file = root.appendingPathComponent("in-progress").appendingPathComponent(spool.name)
    #expect(FileManager.default.fileExists(atPath: file.path))
    rig.speech.dropCheckpoint()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(AudioOutbox(directory: root).list().isEmpty)
}

@MainActor private final class DisplayProbe {
    var begins = 0
    var ends = 0
    var token: NSObject?
    var finishedExactlyOnce: Bool { begins == 1 && ends == 1 && token == nil }

    var handlers: LocalSpeech.DisplayActivity {
        .init(begin: { [self] options, reason in
            #expect(options == .idleDisplaySleepDisabled)
            #expect(!reason.isEmpty)
            #expect(token == nil)
            begins += 1
            let value = NSObject()
            token = value
            return value
        }, end: { [self] value in
            #expect(value === token)
            ends += 1
            token = nil
        })
    }
}

@MainActor @Test(arguments: [Mode.held, .toggle])
func displayActivityFollowsOnlyMicrophoneCapture(_ mode: Mode) async throws {
    let rig = DictationRig()
    defer { rig.recognizer.releaseFinish(); rig.speech.shutdown() }
    rig.recognizer.holdFinish = true
    #expect(rig.display.begins == 0)
    try #require(rig.policy.start(mode: mode, context: .init(destination: nil)))
    rig.pump()
    #expect(rig.display.begins == 0)
    try await rig.wait { rig.recognizer.prepared }
    #expect(rig.policy.state == (mode == .held ? .recordingHeld : .recordingToggle))
    #expect(rig.display.begins == 1 && rig.display.ends == 0)
    rig.speech.capture(rig.policy.generation) // Duplicate start and stale close must leave this hold intact.
    rig.speech.close(rig.policy.generation - 1)
    for second in [120, 300, 540, 599] {
        rig.clock.now = Double(second)
        rig.policy.send(.tick)
        rig.pump()
        rig.speech.poll()
        #expect(rig.display.begins == 1 && rig.display.ends == 0)
    }
    if mode == .toggle {
        rig.clock.now = 600
        rig.policy.send(.tick)
    } else { rig.policy.stop() }
    rig.pump()
    #expect(rig.policy.state == .finalizing)
    #expect(rig.display.finishedExactlyOnce)
    try await rig.wait { rig.recognizer.suspended != nil }
    #expect(rig.display.finishedExactlyOnce)
    rig.recognizer.releaseFinish()
    try await rig.wait { rig.policy.state == .delivering }
    #expect(rig.display.finishedExactlyOnce)
    rig.speech.shutdown()
    #expect(rig.display.finishedExactlyOnce)
}

@MainActor @Test(arguments: [false, true])
func displayActivityOnAudioFailure(atStart: Bool) async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    rig.input.failStart = atStart
    rig.input.failFinish = !atStart
    if atStart {
        try #require(rig.policy.start(context: .init(destination: nil)))
        rig.pump()
        try await rig.wait { rig.policy.state == .recoverableError }
        #expect(rig.display.begins == 0 && rig.display.ends == 0)
    } else {
        try await rig.start()
        try await rig.stop()
        #expect(rig.policy.state == .recoverableError)
        #expect(rig.display.finishedExactlyOnce)
    }
}

@MainActor @Test(arguments: [false, true])
func displayActivityEndsOnShutdownOrDeinit(shutdown: Bool) async throws {
    var rig: DictationRig? = DictationRig()
    let display = try #require(rig?.display)
    let recognizer = try #require(rig?.recognizer)
    let input = try #require(rig?.input)
    defer { recognizer.reader?.cancel(); input.close() }
    try await rig?.start()
    #expect(display.begins == 1 && display.ends == 0)
    if shutdown {
        rig?.speech.shutdown()
        #expect(display.finishedExactlyOnce)
    }
    rig = nil
    #expect(display.finishedExactlyOnce)
}

@MainActor @Test func coalescedPreviewIsProvisionalAndEndsWithItsGeneration() async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    rig.recognizer.language = "en_AU"
    let words = Vocabulary(terms: [], replacements: ["coala": "Koa"], takeBacks: TakeBack.defaults)
    rig.context.vocabulary = words
    try await rig.start()
    try await rig.wait { rig.recognizer.consumed > 0 }
    var seen: [(LiveTranscript, Bool)] = []
    rig.speech.observePreview { [weak rig] id, live, pending, _ in
        #expect(rig?.policy.activeGeneration == id)
        seen.append((live, pending))
    }
    for i in 0..<50 { rig.preview.report("intermediate \(i)", final: false) }
    rig.preview.report("Um, send the, uh, the file to coala.", final: false)
    try await rig.wait { !seen.isEmpty }
    #expect(seen.count == 1)
    #expect(seen.last?.0.text == "Send the file to Koa.")
    #expect(seen.last?.1 == true)

    let date = "Meet next Friday? No, I mean this Monday."
    rig.preview.report(date, final: false)
    try await rig.wait { seen.count == 2 }
    #expect(seen.last?.0.text == "Meet this Monday?")
    #expect(seen.last?.0.dateDisposition == .resolved && seen.last?.1 == true)
    rig.preview.report(date + " No, I mean", final: false)
    try await rig.wait { seen.count == 3 }
    #expect(seen.last?.0.text == date + " No, I mean")
    rig.preview.report("", final: false)
    try await rig.wait { seen.count == 4 }
    #expect(seen.last?.0.text.isEmpty == true)
    #expect(rig.policy.recovery == nil && rig.commits == 0)
    rig.preview.report("do not show after release", final: false)
    try await rig.stop()
    #expect(seen.count == 4)
    #expect(rig.policy.recovery?.text == "complete live transcript")
}

@MainActor @Test func queuedPreviewCannotCrossCancellationAndRestart() async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    try await rig.start()
    try await rig.wait { rig.recognizer.consumed > 0 }
    var displayed: [String] = []
    rig.speech.observePreview { _, live, _, _ in displayed.append(live.text) }
    rig.preview.report("obsolete words", final: false)
    rig.policy.cancel()
    rig.pump()
    try await rig.start()
    try await rig.wait { rig.recognizer.starts == 2 && rig.recognizer.consumed >= 8000 }
    rig.preview.report("new words", final: false)
    try await rig.wait { displayed.last == "new words" }
    #expect(!displayed.contains("obsolete words"))
    #expect(rig.commits == 0)
}

@MainActor @Test(arguments: [false, true])
func shortenedPhrasesRequireCompleteAudioAndMatchingWords(mismatch: Bool) async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    let first = "Can we book a meeting for next week, Tuesday?"
    let last = " No, I mean this week, Wednesday."
    rig.recognizer.phrases = [
        Phrase("Can", 0, 39600, 0, scale: 10000),
        Phrase(first, 0, 39600, 0, scale: 10000),
        Phrase(first, 0, 30000, 30000, scale: 10000),
        Phrase(" No", 30000, 40800, 30000, scale: 10000),
        Phrase(last, 30000, 60325, 30000, scale: 10000),
        Phrase(mismatch ? " No, Wednesday." : last, 31200, 59400, 59400, scale: 10000)
    ]
    try await rig.start()
    for _ in 1..<24 { try rig.input.append(4000) }
    try rig.input.append(520)
    try await rig.wait { rig.recognizer.consumed == 96520 }
    try await rig.stop()
    #expect(rig.recognizer.batches == (mismatch ? [96520] : []))
    #expect(rig.policy.recovery?.text == (mismatch ? "full recording" : first + " " + last))
    #expect(rig.commits == 1)
}

@MainActor @Test func previewRechecksVisibilityAfterCleanup() async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    try await rig.start()
    try await rig.wait { rig.recognizer.consumed > 0 }
    var checks = 0
    var displayed: [String] = []
    rig.speech.observePreview(allowed: { _ in
        checks += 1
        return checks != 2 && checks != 3
    }) { _, live, _, _ in displayed.append(live.text) }
    rig.preview.report("revoked while pending", final: false)
    try await rig.wait { checks == 2 }
    rig.preview.report("already revoked", final: false)
    #expect(checks == 3 && displayed.isEmpty)
    rig.preview.report("allowed", final: false)
    try await rig.wait { !displayed.isEmpty }
    #expect(displayed == ["allowed"])
}

@MainActor @Test(arguments: [true, false], [true, false])
func optionalPreviewCannotSupplyFinalWords(enabled: Bool, fail: Bool) async throws {
    let rig = DictationRig(showPreview: enabled)
    rig.recognizer.previewLocale = Locale(identifier: "en_AU")
    let gate = AsyncStream<Void>.makeStream()
    var calls = 0
    rig.speech.quickPreview = QuickPreview { _, _, emit in
        calls += 1
        if fail { throw AudioFailure.format }
        emit("wrong early words")
        for await _ in gate.stream {}
        emit("late")
    }
    defer { gate.continuation.finish(); rig.speech.shutdown() }
    try await rig.start()
    try await rig.wait { rig.recognizer.consumed > 0 && (!enabled || calls == 1) }
    if enabled && !fail {
        try await rig.wait { rig.preview.draftText == "wrong early words" }
        #expect(rig.preview.isPending)
    } else {
        #expect(rig.preview.draftText == (enabled ? "tentative" : ""))
    }
    try await rig.stop()
    #expect(calls == (enabled ? 1 : 0))
    #expect(rig.preview.isEmpty)
    #expect(rig.policy.recovery?.text == "complete live transcript")
    #expect(rig.recognizer.batches.isEmpty && rig.commits == 1)
}

@MainActor @Test(arguments: ["disabled", "cancel", "secure", "release"])
func optionalPreviewClearsHeldWordsOnExit(_ mode: String) async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    rig.recognizer.previewLocale = Locale(identifier: "en_AU")
    rig.speech.quickPreview = QuickPreview { _, _, emit in
        emit("quick words ahead")
        throw AudioFailure.format
    }
    var visible = ""
    rig.speech.observePreview { _, live, _, _ in visible = live.text }
    try await rig.start()
    try await rig.wait { visible == "quick words ahead" && rig.preview.volatile == "tentative" }
    switch mode {
    case "disabled":
        rig.speech.previewEnabled = false
        #expect(visible.isEmpty)
    case "secure":
        rig.policy.send(.observed(Context(destination: nil, secureEventInput: true)))
        rig.pump()
    case "cancel":
        rig.policy.cancel()
        rig.pump()
    default:
        try await rig.stop()
        #expect(rig.policy.recovery?.text == "complete live transcript")
    }
    #expect(rig.preview.draftText.isEmpty && !rig.preview.isPending)
}

@MainActor @Test(arguments: [false, true])
func optionalPreviewStallRequiresAccurateProgress(advanceBeforeTimeout: Bool) async throws {
    let rig = DictationRig()
    defer { rig.speech.shutdown() }
    rig.recognizer.previewLocale = Locale(identifier: "en_AU")
    var retired = false
    rig.speech.quickPreview = QuickPreview(firstWord: .milliseconds(120)) { _, _, emit in
        defer { retired = true }
        emit("please call")
        try await Task.sleep(for: .seconds(10))
    }
    try await rig.start()
    try await rig.wait { rig.preview.draftText == "please call" && rig.recognizer.consumed > 0 }
    let publish = try #require(rig.recognizer.publish)
    if !advanceBeforeTimeout {
        publish("Please call.", false)
        try await Task.sleep(for: .milliseconds(220))
        #expect(!retired && rig.preview.draftText == "please call")
    }
    publish("Please call the office.", false)
    try await rig.wait { retired }
    #expect(rig.preview.draftText == "Please call the office.")
    try await rig.stop()
    #expect(rig.policy.recovery?.text == "complete live transcript")
    #expect(rig.recognizer.batches.isEmpty)
}
