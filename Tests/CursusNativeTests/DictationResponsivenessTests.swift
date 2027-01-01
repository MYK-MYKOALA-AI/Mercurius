import AppKit
import AVFoundation
import CursusCore
import Testing
@testable import CursusVox

private extension DictationTranscript {
    mutating func hear(_ text: String, _ start: Int64, _ end: Int64, final: Bool = false) {
        let range = CMTimeRange(start: CMTime(value: start, timescale: 10_000),
                                end: CMTime(value: end, timescale: 10_000))
        receive(text, range: range, final: final, finalizedThrough: final ? range.end : .zero) { _, _ in }
    }
}

@Test func exactFinalReissuesCoverBothTrimmedEdges() throws {
    var transcript = DictationTranscript()
    let first = "Can we book a meeting for next week, Tuesday?"
    let last = " No, I mean this week, Wednesday."
    transcript.hear("Can", 0, 39600)
    transcript.hear(first, 0, 39600)
    transcript.hear(first, 0, 30000, final: true)
    #expect(try transcript.complete() == first)
    #expect(transcript.completionFailure == nil)
    transcript.hear(" No", 30000, 40800)
    transcript.hear(last, 30000, 60325)
    #expect(throws: AudioFailure.empty) { try transcript.complete() }
    #expect(transcript.completionFailure == .unfinished)
    transcript.hear(last, 31200, 59400, final: true)
    #expect(try transcript.complete() == first + " " + last)
}

@Test func ambiguousReissuesKeepBatchFallback() {
    for (guess, final, start, end) in [
        ("keep all words", "keep words", 0, 30000),
        ("go go", "go go", 0, 30000),
        ("Wait, wait.", "Wait, wait.", 0, 30000),
        ("", "", 0, 30000),
        ("café here", "cafe\u{301} here", 0, 30000),
        ("book it", "book it", 15000, 20000),
        ("book it", "book it", 0, 20000),
        ("book it", "book it", 5000, 41000)
    ] {
        var transcript = DictationTranscript()
        transcript.hear(guess, 0, 39600)
        transcript.hear(final, Int64(start), Int64(end), final: true)
        #expect(throws: AudioFailure.empty) { try transcript.complete() }
    }
    var revised = DictationTranscript()
    revised.hear("Please book it twice", 0, 39600)
    revised.hear("Please book it", 0, 39600)
    revised.hear("Please book it", 0, 30000, final: true)
    #expect(throws: AudioFailure.empty) { try revised.complete() }

    var split = DictationTranscript()
    split.hear("first", 0, 20000)
    split.hear("second", 20000, 39600)
    split.hear("first", 0, 30000, final: true)
    #expect(throws: AudioFailure.empty) { try split.complete() }

    var overlap = DictationTranscript()
    overlap.hear("first", 0, 30000, final: true)
    overlap.hear("later", 29999, 60000, final: true)
    #expect(throws: AudioFailure.empty) { try overlap.complete() }
    #expect(overlap.completionFailure == .invalidRange)

    var skipped = DictationTranscript()
    skipped.hear("keep all words", 0, 39600)
    skipped.hear("keep words", 1200, 30000, final: true)
    skipped.hear("next", 30000, 60000, final: true)
    #expect(skipped.completionFailure == .skippedInterval)
    #expect(throws: AudioFailure.empty) { try skipped.complete() }
}

@MainActor @Test(arguments: [false, true])
func instantPillStartsOpaqueAndReopensCleanly(reduced: Bool) async throws {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.reduceMotion = { reduced }
    var orders = 0
    pill.orderPanel = { panel in
        #expect(panel.alphaValue == 1)
        #expect(panel.frame.width > 0 && panel.frame.height > 0)
        orders += 1
    }
    defer { pill.hide() }
    #expect(pill.content == nil && !pill.panel.isVisible)
    #expect((pill.panel.contentView?.bounds.width ?? 0) > 0)
    for pass in 1...2 {
        pill.show(.starting, now: 0)
        #expect(pill.state.sign == .ready && pill.shownPreview.isEmpty)
        pill.show(.listening, now: 0)
        #expect(pill.state.koa && pill.state.peek == PopupState.peekHeight)
        pill.tick(now: 0.05)
        #expect(pill.state.peek == PopupState.peekHeight)
        pill.preview(settled: "old", volatile: "guess")
        pill.preview(settled: "", volatile: "")
        #expect(pill.shownPreview.isEmpty && pill.state.words.isEmpty && pill.state.pending.isEmpty)
        pill.preview(settled: "", volatile: "discard this")
        if pass == 1 { pill.hide() }
    }
    try await Task.sleep(for: .milliseconds(160))
    #expect(orders == 2 && pill.panel.alphaValue == 1)
    #expect(pill.state.sign == .live && !pill.panel.isVisible)
}

@MainActor @Test func duplicatePreviewDoesNotRepeatWork() {
    let preview = LivePreview()
    var changes = 0
    preview.changed = { changes += 1 }
    preview.report("next Tuesday", final: false)
    preview.report("next Tuesday", final: false)
    #expect(changes == 1)
    preview.report("next Tuesday", final: true)
    #expect(changes == 2)
    preview.end()
    #expect(changes == 3)
}

@MainActor @Test func provisionalWordsNeverLeaveAStaleAnimation() {
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    pill.reduceMotion = { false }
    defer { pill.hide() }
    pill.show(.listening, now: 0)
    let vocabulary = Vocabulary(terms: [], replacements: ["coala": "Koa"])
    let result = TranscriptCleanup.live("Tell coala", vocabulary: vocabulary, language: "en_AU")
    pill.preview(result, pending: true, unavailable: nil, now: 0)
    #expect(pill.state.pending == "Koa" && pill.state.correction == nil)
    pill.preview(result, pending: false, unavailable: nil, now: 1)
    #expect(pill.state.correction?.replacement == "Koa")
    pill.preview(LiveTranscript(text: ""), pending: true, unavailable: nil, now: 1.1)
    #expect(pill.state.words.isEmpty && pill.state.pending.isEmpty && pill.state.correction == nil)
    #expect(pill.shownPreview.isEmpty)
}

@MainActor @Test func liveMeterStopsOnReleaseAndIgnoresLayoutNeutralChanges() async throws {
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    var reads = 0
    pill.meterLevel = { reads += 1; return 0.75 }
    defer { pill.hide() }
    let now = ProcessInfo.processInfo.systemUptime
    pill.show(.listening, now: now)
    let before = pill.state
    let deadline = ContinuousClock.now + .seconds(2)
    while reads == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(reads > 0 && pill.state.levels.last == 0.75)
    #expect(!pill.state.needsLayout(after: before))
    pill.preview(settled: "settled", volatile: "pending")
    #expect(pill.state.needsLayout(after: before))
    pill.show(.transcribing, now: now + 1)
    #expect(pill.state.words.isEmpty)
    let stopped = reads
    try await Task.sleep(for: .milliseconds(110))
    #expect(stopped == reads)
}
