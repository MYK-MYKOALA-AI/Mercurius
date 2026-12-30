import AppKit
import Foundation
import Testing
@testable import CursusVox

@Test @MainActor func blankRetryReportsSilenceAndRefreshesHomeWithItsCharge() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    for text in ["", " \n\t "] {
        let billed = DeliveryRecord.addToDay(speech: 0.012, cleanup: nil, count: false,
            day: nil, total: 0, dictations: 0, now: now)
        var events: [String] = []
        let stopped = Application.handleEmptyRetry(text, failure: { events.append($0) }, refresh: {
            events.append(DeliveryRecord.daySummary(day: billed.day, total: billed.total,
                words: billed.words, now: now) ?? "missing cost")
        })
        #expect(stopped)
        #expect(events == ["No speech was heard. Try recording again", "Today $0.012"])
        #expect(billed.dictations == 0)
    }
    var refreshed = false
    // A newer dictation may suppress the pill; Home must still show the charge.
    #expect(Application.handleEmptyRetry("", failure: { _ in }, refresh: { refreshed = true }))
    #expect(refreshed)
}

@Test @MainActor func retryFailureAndSuccessfulSpeechKeepDistinctFeedback() {
    var messages: [String] = [], refreshes = 0
    #expect(Application.handleEmptyRetry(nil, failure: { messages.append($0) }, refresh: { refreshes += 1 }))
    #expect(messages == ["Retry failed. Check the network and try again"])
    #expect(refreshes == 1)
    #expect(!Application.handleEmptyRetry(" Ship it today. ", failure: { messages.append($0) }, refresh: { refreshes += 1 }))
    #expect(messages.count == 1)
    #expect(refreshes == 1)
}

@MainActor @Test func retryProgressEndsWithoutHidingNewerFeedback() throws {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    pill.reduceMotion = { true }
    defer { pill.hide() }
    let finish = Application.beginRetryProgress(pill, now: 1)
    #expect(pill.content == .transcribing)
    finish(true)
    #expect(pill.content == nil)
    if let dir = ProcessInfo.processInfo.environment["CURSUS_RENDER_UI"],
       let stage = ProcessInfo.processInfo.environment["CURSUS_RENDER_STAGE"] {
        // Fixed recovery window and offscreen copy of the actual progress panel.
        let panel = FeatureWindow(title: "Recovered recording")
        panel.window.setContentSize(NSSize(width: 580, height: 280))
        panel.text("Send the build notes before lunch.")
        panel.text("Nothing has been copied or pasted. Choose an app before Paste; the focused field is checked again.")
        let view = try #require(panel.window.contentView?.superview)
        view.layoutSubtreeIfNeeded()
        if pill.content != nil {
            pill.settleForSnapshot()
            let popup = try #require(pill.panel.contentView?.superview)
            popup.layoutSubtreeIfNeeded()
            let image = try #require(popup.bitmapImageRepForCachingDisplay(in: popup.bounds))
            popup.cacheDisplay(in: popup.bounds, to: image)
            let overlay = NSImageView(frame: NSRect(x: (view.bounds.width - popup.bounds.width) / 2,
                y: 16, width: popup.bounds.width, height: popup.bounds.height))
            let copy = NSImage(size: popup.bounds.size)
            copy.addRepresentation(image); overlay.image = copy
            view.addSubview(overlay)
        }
        view.displayIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent(stage + "-recovered.png"))
    }
    let newer = Application.beginRetryProgress(pill, now: 2)
    newer(false)
    #expect(pill.content == .transcribing)
    pill.show(.failed("No speech was heard. Try recording again"), now: 3)
    newer(true)
    #expect(pill.content == .failed("No speech was heard. Try recording again"))
}
