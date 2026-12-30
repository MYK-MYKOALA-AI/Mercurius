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
    #expect(picker.panel.window.contentView!.frame.height < 320)
    #expect(buttons.last?.title == "Install and use")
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

@MainActor @Test func manyLanguagesStayScrollableWithTheActionLast() async throws {
    _ = NSApplication.shared
    let picker = LanguageWindow()
    let locales = ["en_AU", "es_ES", "de_DE", "en_US", "en_CA", "en_GB", "fr_CA", "fr_FR", "zh_CN",
                   "zh_TW", "ja_JP", "ko_KR", "it_IT", "es_MX", "es_AR", "pt_BR", "pt_PT", "nl_NL",
                   "da_DK", "sv_SE", "fi_FI", "ru_RU", "pl_PL", "hi_IN"]
    await picker.build(locales: { locales }, selection: { SpeechLanguageChoice(chosen: ["en_AU"], active: "en_AU") })
    let scroll = try #require(picker.panel.window.contentView as? NSScrollView)
    scroll.layoutSubtreeIfNeeded()
    #expect(scroll.frame.height <= 540)
    #expect(picker.panel.stack.fittingSize.height > scroll.frame.height)
    #expect((picker.panel.stack.arrangedSubviews.last as? NSButton)?.title == "Install and use")
}
