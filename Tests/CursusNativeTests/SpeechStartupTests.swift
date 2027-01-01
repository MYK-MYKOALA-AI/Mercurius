import AppKit
import AVFoundation
import CursusCore
import Foundation
import Testing
@testable import CursusVox

@MainActor private final class StartupClock: PolicyClock { var now: TimeInterval = 0 }

@MainActor private final class SyntheticInput: SpeechInput {
    let budget = AudioBudget()
    var level: Float { 0 }
    var durationLimitReached: Bool { false }
    var failure: AudioFailure? { nil }
    private var samples: AudioAccumulator?
    private(set) var started = false
    private(set) var frames = 0
    var mark: (String) -> Void = { _ in }
    func prepare() { mark("prepare") }
    func start() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16,
            sampleRate: 16_000, channels: 1, interleaved: true))
        let chunk = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4000))
        chunk.frameLength = 4000
        chunk.int16ChannelData?[0].update(repeating: 123, count: 4000)
        samples = try AudioAccumulator(source: format, budget: budget)
        samples?.append(chunk)
        mark("first synthetic PCM")
        started = true
    }
    func setPreviewTap(_ tap: (@Sendable (AVAudioPCMBuffer, AudioLease) -> Void)?) {}
    func finish(allowInterruptedInput: Bool) throws -> AudioBatch {
        let batch = try #require(samples).seal()
        frames = batch.frames
        return batch
    }
    func close() { samples = nil }
}

private enum SetupResult: CaseIterable, Sendable { case throwsDuringHold, throwsAfterRelease, missingLanguage }

@MainActor @Test(arguments: [0.24, 0.25], SetupResult.allCases)
private func quickHoldCapturesWhileLanguageDiscoveryIsPending(held: TimeInterval, result: SetupResult) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let outbox = AudioOutbox(directory: directory)
    let clock = StartupClock()
    let policy = Policy(clock: clock)
    let input = SyntheticInput()
    var inspecting = false
    let resume = AsyncStream<Void>.makeStream()
    let speech = LocalSpeech(audio: input, microphoneStatus: { .authorized }, speechStatus: { .authorized },
        recoveryOutbox: outbox, prepareLocalSpeech: { _ in
            inspecting = true
            if result == .throwsDuringHold { throw AudioFailure.conversion }
            for await _ in resume.stream {}
            if result == .throwsAfterRelease { throw AudioFailure.conversion }
            return (Availability(frameworkAvailable: true, localeSupported: true,
                assetsInstalled: false, microphone: .authorized, speech: .authorized), nil)
        })
    speech.previewEnabled = false
    defer { resume.continuation.finish(); speech.shutdown() }
    speech.event = { event in
        policy.send(event)
        for action in policy.drainActions() {
            if case let .captureStarted(id) = action { speech.capture(id) }
            if case let .closeAdapters(id) = action { speech.close(id) }
        }
    }
    #expect(policy.start(mode: .held, context: Context(destination: nil)))
    let id = try #require(policy.activeGeneration)
    speech.startup(id)
    try await waitForStartup { inspecting }
    #expect(input.started)
    #expect(outbox.list().isEmpty)
    clock.now = held
    policy.stop()
    for action in policy.drainActions() {
        if case let .finalizeRequested(id, _) = action { speech.finalize(id) }
        if case let .closeAdapters(id) = action { speech.close(id) }
    }
    if held < Policy.minimumHeld {
        #expect(input.frames == 0)
        #expect(policy.state == .idle)
        #expect(outbox.list().isEmpty)
        return
    }
    #expect(input.frames == 4000)
    #expect(policy.state == .finalizing)
    resume.continuation.finish()
    try await waitForStartup { policy.state == .recoverableError }
    if result == .missingLanguage { #expect(policy.message.contains("language")) }
    #expect(policy.message.contains("10 minutes"))
    #expect(outbox.list().count == 1)
    #expect(outbox.list().first?.seconds == 0.25)
    #expect(policy.recovery == nil)
}

@MainActor @Test(arguments: [true, false])
func deniedPermissionPreventsEarlyCapture(denyMic: Bool) async throws {
    let input = SyntheticInput()
    let speech = LocalSpeech(audio: input, microphoneStatus: { denyMic ? .denied : .authorized },
        speechStatus: { denyMic ? .authorized : .denied })
    defer { speech.shutdown() }
    var failed = false
    speech.event = { event in
        if case .recognitionFailed = event { failed = true }
        if case let .inputReady(id) = event { speech.capture(id) }
    }
    speech.startup(1)
    try await waitForStartup { failed }
    #expect(!input.started)
}

@MainActor private func waitForStartup(_ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(ready())
}

@MainActor @Test func newDictationIsAdmittedWhilePreviousStartupUnwinds() {
    let speech = LocalSpeech()
    defer { speech.shutdown() }
    var failures: [UInt64] = []
    speech.event = { if case let .recognitionFailed(id, _) = $0 { failures.append(id) } }
    // Both sessions close before yielding, so neither can touch permissions or hardware.
    speech.startup(1, context: CleanupContext(app: "First"))
    speech.close(1)
    speech.startup(2, context: CleanupContext(app: "Second"))
    #expect(failures.isEmpty)
    #expect(speech.cleanupContext.app == "Second")
    speech.close(2)
}

@MainActor @Test func quitWhilePreparingSavesJustOneRecording() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let outbox = AudioOutbox(directory: directory)
    let input = SyntheticInput()
    let speech = LocalSpeech(audio: input, microphoneStatus: { .authorized }, speechStatus: { .authorized },
        recoveryOutbox: outbox, prepareLocalSpeech: { _ in throw AudioFailure.conversion })
    speech.event = { [weak speech] event in
        if case let .inputReady(id) = event { speech?.capture(id) }
    }
    speech.startup(1)
    try await waitForStartup { input.started }
    #expect(speech.saveBeforeQuit() == .saved)
    speech.shutdown()
    #expect(AudioOutbox(directory: directory).list().count == 1)
}

@MainActor @Test func opaqueStartingPanelPrecedesSyntheticCaptureWithoutWaitingForRecognition() async throws {
    _ = NSApplication.shared
    let input = SyntheticInput()
    let pill = RecordingPill()
    let clock = ContinuousClock()
    var events: [(String, ContinuousClock.Instant)] = []
    let mark: (String) -> Void = { events.append(($0, clock.now)) }
    input.mark = mark
    pill.orderPanel = { panel in
        #expect(panel.alphaValue == 1 && !panel.isVisible)
        #expect(pill.state.sign == .ready)
        mark("ordered")
    }
    let speech = LocalSpeech(audio: input, microphoneStatus: { .authorized }, speechStatus: { .authorized },
                             prepareLocalSpeech: { _ in
        mark("inspect")
        throw AudioFailure.conversion
    })
    speech.previewEnabled = false
    defer { speech.shutdown(); pill.hide(); pill.orderPanel = { _ in } }
    speech.event = { [weak speech] event in
        if case let .inputReady(id) = event {
            speech?.capture(id)
            mark("start returned")
            #expect(input.started)
            pill.show(.listening, now: 0)
        }
    }
    mark("request")
    speech.startup(1)
    pill.show(.starting, now: 0)
    try await waitForStartup { events.last?.0 == "inspect" }
    #expect(events.map(\.0) == ["request", "ordered", "prepare", "first synthetic PCM", "start returned", "inspect"])
    #expect(pill.state.sign == .live)
    for (step, time) in events { print("Synthetic capture", step, events[0].1.duration(to: time)) }
}
