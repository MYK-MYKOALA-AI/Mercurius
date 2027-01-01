import AVFoundation
import CursusCore
import Speech
import Testing
@testable import CursusVox

@MainActor @Test func quickPreviewIsProvisionalAndRevertsToCompleteAccurateDraft() {
    let preview = LivePreview()
    var updates = 0
    preview.changed = { updates += 1 }
    preview.report("first", final: true)
    preview.showQuick("wrong guess")
    preview.report("next", final: false)
    #expect(preview.draftText == "wrong guess" && preview.isPending)
    #expect(updates == 2)
    preview.showQuick(nil)
    #expect(preview.draftText == "first next" && preview.isPending)
    preview.showQuick("late")
    preview.end()
    #expect(preview.draftText.isEmpty && !preview.isPending)
}

@MainActor @Test func overflowingQuickQueueCannotAffectFinalDrain() async throws {
    let audio = DictationStream()
    var dropped = false
    let stream = audio.mirror(limit: 1) { dropped = true }
    let budget = AudioBudget()
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true))
    for _ in 0..<3 {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
        buffer.frameLength = 320
        audio.append(buffer, try budget.reserve(640))
    }
    audio.finish()
    for await _ in audio {}
    for await _ in stream {}
    let deadline = ContinuousClock.now + .seconds(2)
    while !dropped && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(dropped && audio.covers(960) && audio.drained(960))
    #expect(budget.highWater == 1920)
}

@MainActor @Test func optionalPreviewDeadlineDropsLateCallbacksAndReleasesItsSlot() async throws {
    var rendered: [String?] = []
    var starts = 0
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let quick = QuickPreview(firstWord: .milliseconds(25), lifetime: .milliseconds(50)) { _, _, report in
        starts += 1
        if starts == 1 {
            for await _ in gate.stream {}
            report("late")
        } else { report("early"); throw AudioFailure.format }
    }
    let stream = DictationStream()
    let locale = Locale(identifier: "en_AU")
    quick.start(stream, locale: locale) { rendered.append($0) }
    let deadline = ContinuousClock.now + .seconds(1)
    while rendered.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(rendered == [nil])
    gate.continuation.finish()
    let ready = ContinuousClock.now + .seconds(2)
    while starts == 1 && ContinuousClock.now < ready {
        quick.start(DictationStream(), locale: locale) { rendered.append($0) }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(rendered == [nil, "early", nil])
    #expect(starts == 2)
    quick.stop()
}

@MainActor @Test func optionalPreviewDoesNotStackWhenCancellationIsStalled() async throws {
    var resume: CheckedContinuation<Void, Never>?
    var calls = 0
    var words: [String?] = []
    let quick = QuickPreview(firstWord: .seconds(1), lifetime: .milliseconds(75)) { _, _, emit in
        calls += 1
        emit("provisional")
        await withCheckedContinuation { resume = $0 }
        emit("retired")
    }
    defer { resume?.resume(); quick.stop() }
    let locale = Locale(identifier: "en_AU")
    quick.start(DictationStream(), locale: locale) { words.append($0) }
    let deadline = ContinuousClock.now + .seconds(2)
    while words.count < 2 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(words == ["provisional", nil])
    quick.start(DictationStream(), locale: locale) { words.append($0) }
    await Task.yield()
    #expect(calls == 1)
    resume?.resume()
    resume = nil
    await Task.yield()
    #expect(words == ["provisional", nil])
}

@MainActor @Test func quickPreviewHoldsAheadOfAccurateAtLifetimeEnd() async throws {
    let preview = LivePreview()
    preview.report("please", final: false)
    let quick = QuickPreview(firstWord: .seconds(1), lifetime: .milliseconds(80)) { _, _, emit in
        emit("please call the office")
        try await Task.sleep(for: .seconds(10))
    }
    defer { quick.stop(); preview.end() }
    var retired = false
    quick.start(DictationStream(), locale: Locale(identifier: "en_AU")) { draft in
        preview.showQuick(draft)
        if draft == nil { retired = true }
    }
    let deadline = ContinuousClock.now + .seconds(2)
    while !retired && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(retired)
    #expect(preview.draftText == "please call the office")
    preview.report("please call", final: true)
    #expect(preview.draftText == "please call the office")
    preview.report("the office", final: false)
    #expect(preview.draftText == "please call the office")
    preview.report("the office tomorrow", final: false)
    #expect(preview.draftText == "please call the office tomorrow")
}

@MainActor @Test func quickPreviewEmptyCannotMaskAccurateWords() {
    let preview = LivePreview()
    preview.report("hello there", final: false)
    preview.showQuick("")
    #expect(preview.draftText == "hello there")
    preview.showQuick("hello")
    preview.showQuick("   ")
    #expect(preview.draftText == "hello there")
}

@MainActor @Test func quickPreviewKeepsListeningAcrossThreeSecondPause() async throws {
    var seen: [String] = []
    let quick = QuickPreview { _, _, emit in
        emit("call the")
        try await Task.sleep(for: .seconds(3))
        emit("call the office")
    }
    defer { quick.stop() }
    quick.start(DictationStream(), locale: Locale(identifier: "en_AU")) { if let text = $0 { seen.append(text) } }
    let deadline = ContinuousClock.now + .seconds(5)
    while seen.count < 2 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(seen == ["call the", "call the office"])
}

@MainActor @Test func quickPreviewIgnoresBlankBeforeAndBetweenWords() async throws {
    let preview = LivePreview()
    preview.report("hello there", final: false)
    var seen: [String] = []
    let quick = QuickPreview { _, _, emit in
        emit("  ")
        seen.append(preview.draftText)
        emit("hello")
        emit("")
        seen.append(preview.draftText)
        emit("hello again")
        seen.append(preview.draftText)
    }
    defer { quick.stop(); preview.end() }
    quick.start(DictationStream(), locale: Locale(identifier: "en_AU")) { preview.showQuick($0) }
    let deadline = ContinuousClock.now + .seconds(1)
    while seen.count < 3 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(seen == ["hello there", "hello", "hello again"])
}

@MainActor @Test func quickPreviewHoldHasADeadlineAndCannotCrossSessions() async throws {
    let preview = LivePreview()
    preview.handoverLimit = .milliseconds(50)
    preview.report("still", final: false)
    preview.showQuick("still here")
    preview.showQuick(nil)
    #expect(preview.draftText == "still here")
    let deadline = ContinuousClock.now + .seconds(2)
    while preview.draftText != "still" && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(preview.draftText == "still")
    preview.showQuick("old held words")
    preview.showQuick(nil)
    preview.end()
    preview.showQuick("next recording")
    try await Task.sleep(for: .milliseconds(100))
    #expect(preview.draftText == "next recording")
    preview.end()
}

@MainActor @Test func quickPreviewHandoverWaitsForCompleteLastWord() {
    let preview = LivePreview()
    var displayed = [String]()
    preview.changed = { [weak preview] in displayed.append(preview?.draftText ?? "") }
    preview.report("call the off", final: false)
    preview.showQuick("call the office")
    preview.showQuick(nil)
    preview.report("call the offic", final: false)
    #expect(displayed == ["call the off", "call the office"])
    preview.report("call the office.", final: true)
    #expect(displayed.last == "call the office.")
    #expect(!preview.isPending)
    preview.end()
}

@MainActor @Test func quickPreviewProgressNeedsNewContent() {
    let preview = LivePreview()
    defer { preview.end() }
    preview.showQuick("hello")
    preview.report("hello ...", final: false)
    #expect(!preview.accurateAhead)
    preview.showQuick("你好")
    preview.report("你好世界", final: false)
    #expect(preview.accurateAhead)
}
