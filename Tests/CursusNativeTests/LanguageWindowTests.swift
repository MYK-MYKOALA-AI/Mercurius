import AppKit
import CursusCore
import Testing
@testable import CursusVox

@MainActor @Test func reopeningSpeechLanguagesIgnoresLateResults() async throws {
    _ = NSApplication.shared
    let picker = LanguageWindow()
    let selected = SpeechLanguageChoice(chosen: ["en_AU"], active: "en_AU")
    var waiting: CheckedContinuation<[String], Never>?
    let first = Task { @MainActor in
        await picker.build(locales: { await withCheckedContinuation { waiting = $0 } }, selection: { selected })
    }
    for _ in 0..<100 where waiting == nil { await Task.yield() }
    let reply = try #require(waiting)
    await picker.build(locales: { ["en_AU", "de_DE"] }, selection: { selected })
    reply.resume(returning: ["en_AU", "fr_FR"])
    await first.value
    let buttons = picker.panel.stack.arrangedSubviews.compactMap { $0 as? NSButton }
    #expect(buttons.filter { $0.title == "Install and use" }.count == 1)
    #expect(buttons.compactMap { $0.identifier?.rawValue } == ["en_AU", "de_DE"])
    guard let dir = ProcessInfo.processInfo.environment["CURSUS_RENDER_UI"],
          let stage = ProcessInfo.processInfo.environment["CURSUS_RENDER_STAGE"] else { return }
    let frame = try #require(picker.panel.window.contentView?.superview)
    frame.layoutSubtreeIfNeeded()
    frame.displayIfNeeded()
    let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
    frame.cacheDisplay(in: frame.bounds, to: bitmap)
    try #require(bitmap.representation(using: .png, properties: [:]))
        .write(to: URL(fileURLWithPath: dir).appendingPathComponent(stage + "-reopen.png"))
}
