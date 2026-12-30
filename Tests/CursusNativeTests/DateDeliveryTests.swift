import AppKit
import CursusCore
import Testing
@testable import CursusVox

@Test func dateStrikeIsUniqueAndReversibleAcrossHypotheses() throws {
    var tracker = LiveCorrection()
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    let input = "Meet next Friday? No, I mean this Monday."
    let live = TranscriptCleanup.live(input, vocabulary: words)
    let change = tracker.update(live)
    let event = try #require(change)
    #expect(event.removed == "next Friday" && event.replacement == "this Monday")
    #expect(event.prefix + event.replacement + event.suffix == live.text)
    #expect(tracker.update(live) == nil)
    let unfinished = TranscriptCleanup.live(input + " No, I mean", vocabulary: words)
    #expect(tracker.update(unfinished) == nil)
    #expect(unfinished.text == input + " No, I mean")
    for prefix in ["Remember next Friday. ", "Remember this Monday. "] {
        var fresh = LiveCorrection()
        #expect(fresh.update(TranscriptCleanup.live(prefix + input, vocabulary: words)) == nil)
    }
}

@MainActor @Test func dateGateBeforePolish() async {
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    for mode in ["on", "off", "unavailable"] {
        var requests = 0
        let model = LocalPolish {
            guard mode != "unavailable" else { return nil }
            return { _ in requests += 1; return nil }
        }
        model.setEnabled(mode != "off")
        var context = CleanupContext(language: "en_AU", vocabulary: words)
        for (raw, wanted) in [
            ("Meet next week, no wait, next Tuesday, no wait, Wednesday.",
             "Meet next week, no wait, next Tuesday, no wait, Wednesday."),
            ("Meet next week, no wait, Tuesday this week.", "Meet next week, no wait, Tuesday this week."),
            ("We liked the show.Can we meet Monday? No wait, Friday.", "We liked the show. Can we meet Friday?"),
            ("Meet next Friday, no wait, this Monday.", "Meet this Monday."),
            ("Meet next Friday, no wait, Monday.", "Meet next Friday, no wait, Monday."),
            ("Meet Friday, no wait, Monday or Thursday.", "Meet Friday, no wait, Monday or Thursday."),
            ("Meet Friday? No, I mean Monday at 3 pm with Priya.", "Meet Monday at 3 pm with Priya?")
        ] {
            let outcome = await context.process(raw, vocabulary: words) { text in
                Issue.record("Date reached optional processing")
                return await model.apply(text, budget: 1)
            }
            #expect(outcome.text == wanted && outcome.model == nil)
        }
        #expect(requests == 0)
        _ = await context.process("Ordinary prose.", vocabulary: words) { await model.apply($0, budget: 1) }
        #expect(requests == (mode == "on" ? 1 : 0))
        context.bundleID = "com.t3tools.t3code"
        context.style = CleanupContext.style(for: context.bundleID, custom: [])
        let strict = await context.process("Meet next Monday, no wait, this Friday.", vocabulary: words) { text in
            Issue.record("Strict text reached optional processing")
            return await model.apply(text, budget: 1)
        }
        #expect(strict.text == "Meet this Friday.")
    }
}

@MainActor @Test func dateStrikeWaitsForSettledWords() {
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    let live = TranscriptCleanup.live("Meet next Friday? No, I mean this Monday.", vocabulary: words)
    for reduced in [false, true] {
        let pill = RecordingPill()
        pill.orderPanel = { _ in }
        pill.reduceMotion = { reduced }
        pill.show(.listening, now: 0)
        pill.preview(live, pending: true, unavailable: nil, now: 1)
        #expect(pill.state.correction == nil)
        pill.preview(live, pending: false, unavailable: nil, now: 2)
        #expect((pill.state.correction != nil) == !reduced)
        #expect(pill.state.words == "Meet this Monday?")
        pill.hide()
    }
}

@MainActor private final class DateEditor: NSTextView {
    let edits = UndoManager()
    override var undoManager: UndoManager? { edits }
}

@MainActor @Test func datePasteIsOneUndoInAnOffscreenEditor() throws {
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    let final = TranscriptCleanup.rules("Can we meet next Monday? No, I mean this Friday at 3 pm with Priya.", vocabulary: words)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let editor = DateEditor(frame: .init(x: 0, y: 0, width: 480, height: 80))
    editor.allowsUndo = true
    editor.isRichText = false
    editor.edits.groupsByEvent = false
    #expect(board.setString(final, forType: .string))
    editor.edits.beginUndoGrouping()
    let inserted = editor.readSelection(from: board, type: .string)
    editor.edits.endUndoGrouping()
    try #require(inserted)
    #expect(editor.string == "Can we meet this Friday at 3 pm with Priya?")
    editor.edits.undo()
    #expect(editor.string.isEmpty)
    #expect(!editor.edits.canUndo)
}
