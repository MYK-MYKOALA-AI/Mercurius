import AppKit
import Speech
import CursusCore
import Testing
@testable import CursusVox

@MainActor @Test func unavailablePreviewExplainsMissingPermissionAndClearsOnEnd() async {
    let preview = LivePreview(authorization: { .denied })
    var updates = 0
    preview.changed = { updates += 1 }
    _ = preview.begin()
    for _ in 0..<100 where preview.unavailable == nil { await Task.yield() }
    #expect(preview.unavailable == .permission)
    #expect(preview.isEmpty)
    #expect(updates > 0)
    await preview.end().value
    #expect(preview.unavailable == nil)
}

@MainActor @Test func unavailablePreviewShowsAReasonWithoutReplacingHeardWords() {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.reduceMotion = { true }
    defer { pill.hide() }
    pill.show(.listening, now: 0)
    pill.preview(settled: "", volatile: "", unavailable: .permission)
    #expect(pill.shownPreview.contains("Speech Recognition"))
    pill.preview(settled: "Synthetic words", volatile: "", unavailable: .recognition)
    #expect(pill.shownPreview.contains("Synthetic words"))
    pill.hide()
    #expect(pill.shownPreview.isEmpty)
    pill.show(.starting, now: 1)
    #expect(pill.shownPreview.isEmpty)
}

@MainActor @Test func repeatingRecordingStateRecoversAnOffscreenPopup() throws {
    _ = NSApplication.shared
    let screens = NSScreen.screens
    try #require(!screens.isEmpty)
    let pill = RecordingPill()
    pill.reduceMotion = { true }
    defer { pill.hide() }
    pill.show(.listening, now: 0)
    pill.panel.setFrameOrigin(NSPoint(x: -100_000, y: -100_000))
    pill.show(.listening, now: 0.05)
    #expect(screens.contains { $0.visibleFrame.intersects(pill.panel.frame) })
}


@MainActor @Test func dictationFeedbackUsesCurrentShortcutLanguageAndMotion() throws {
    final class Clock: PolicyClock { var now: TimeInterval = 0 }
    let policy = Policy(clock: Clock())
    policy.setBinding(.controlOption)
    policy.setListener(Listener(shortcutsEnabled: true, suppressingTapActive: true,
                                competingBindingsAcknowledged: true))
    _ = policy.start(mode: .held, context: Context(destination: nil))
    let ready = Availability(frameworkAvailable: true, localeSupported: true, assetsInstalled: true,
                             microphone: .authorized, speech: .authorized)
    policy.send(.startupCompleted(try #require(policy.activeGeneration), ready, acquiredAdapter: true))
    policy.stop()
    #expect(policy.message.contains("Control + Option"))
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    pill.reduceMotion = { false }
    defer { pill.hide() }
    func render(_ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["CURSUS_RENDER_UI"],
              let stage = ProcessInfo.processInfo.environment["CURSUS_RENDER_STAGE"] else { return }
        pill.settleForSnapshot(); pill.panel.alphaValue = 1
        let view = try #require(pill.panel.contentView?.superview)
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent(stage + "-" + name + ".png"))
    }
    func wave(_ view: NSView) -> Waveform? {
        if let result = view as? Waveform { return result }
        return view.subviews.compactMap(wave).first
    }
    let root = try #require(pill.panel.contentView)
    let waveform = try #require(wave(root))
    pill.applyAppearance(PillStyle(theme: "amber", motion: "gentle"))
    pill.applyAppearance(PillStyle(theme: "amber", motion: "still"))
    #expect(waveform.motionReduced)
    pill.applyAppearance(PillStyle(theme: "amber", motion: "gentle"))
    #expect(!waveform.motionReduced)
    pill.reduceMotion = { true }
    pill.show(.failed(policy.message), now: 0)
    try render("shortcut")
    pill.show(.listening, now: 1)
    pill.preview(settled: "", volatile: "", unavailable: .localRecognizer(language: "German"))
    #expect(pill.shownPreview.contains("German"))
    try render("language")
}
