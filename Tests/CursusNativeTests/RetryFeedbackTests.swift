import AppKit
import Foundation
import Testing
@testable import CursusVox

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
    let newer = Application.beginRetryProgress(pill, now: 2)
    newer(false)
    #expect(pill.content == .transcribing)
    pill.show(.failed("No speech was heard. Try recording again"), now: 3)
    newer(true)
    #expect(pill.content == .failed("No speech was heard. Try recording again"))
}
