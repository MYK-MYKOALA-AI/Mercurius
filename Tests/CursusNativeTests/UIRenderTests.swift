import AppKit
import SwiftUI
import Testing
import CursusCore
@testable import CursusVox

// Reflect active control colours without ordering an actual window or activating the test host.
@MainActor private final class RenderWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

// No activation or window ordering, clipboard, microphone, speech or permission adapters.
@MainActor @Test func renderSliceOne() async throws {
    guard let output = ProcessInfo.processInfo.environment["CURSUS_RENDER_UI"] else { return }
    _ = NSApplication.shared
    let old = Artwork.root
    defer { Artwork.root = old }
    Artwork.root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
    let directory = URL(fileURLWithPath: output)
    for dark in [false,true] {
        let folder = directory.appendingPathComponent(dark ? "dark" : "light")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func save<V: View>(_ view: V, _ name: String, _ width: CGFloat, _ height: CGFloat) async throws {
            let size = NSSize(width: width, height: height)
            let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light).environment(\.appearsActive, true))
            host.sizingOptions = []
            let window = RenderWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.backgroundColor = dark ? .init(white: 0.12, alpha: 1) : .white
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(35))
            let root = try #require(host.superview)
            root.layoutSubtreeIfNeeded(); root.displayIfNeeded(); CATransaction.flush()
            let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: folder.appendingPathComponent(name + ".png"))
            #expect(!window.isVisible)
        }
        let setup = SetupSession()
        for (i, grant) in SetupSession.order.enumerated() {
            try await save(SetupView(state: setup), i == 2 ? "setup" : "setup-\(i)", 680, 365)
            setup.allowed.insert(grant)
        }
        setup.allowed.remove(.inputMonitoring)
        setup.track(UUID(), grant: .inputMonitoring, waiting: true)
        setup.leftWindow()
        try await save(SetupView(state: setup), "settings-away", 680, 365)
        setup.returnedToWindow()
        try await save(SetupView(state: setup), "settings-unconfirmed", 680, 365)
        setup.allowed.insert(.inputMonitoring)
        setup.ready = true
        try await save(SetupView(state: setup), "settings-return", 680, 365)
        setup.ready = false
        setup.track(nil, grant: nil, waiting: false)
        setup.language = "en_AU"; setup.progress = 0.55
        try await save(SetupView(state: setup), "download", 680, 365)
        setup.progress = nil; setup.ready = true
        setup.warnings = ["In Keyboard settings, set “Press 🌐 key to” to Do Nothing.", "Another dictation app may also use fn."]
        try await save(SetupView(state: setup), "practice", 680, 365)
        setup.pressed = true
        try await save(SetupView(state: setup), "practice-live", 680, 365)
        let model = HomePanel()
        func home(_ name: String) async throws { try await save(HomeView(model: model), name, 394, 486) }
        model.totals.spend = RecordedSpend(status: .missing)
        try await home("empty")
        model.totals.counts = .init(lifetime: 40_319, today: 2_100)
        model.totals.spend = RecordedSpend(status: .available, earliest: Date(timeIntervalSince1970: 1_795_929_600),
            lifetime: .init(usd: 82.56, credits: 315, priced: 84, unpriced: 3, unknownCredits: 1),
            today: .init(usd: 0.0312, credits: 4, priced: 5))
        func item(_ title: String, _ source: String, _ kind: ClipboardStore.Kind, _ day: Int, _ hour: Int, _ minute: Int) -> ClipboardStore.Item {
            let date = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!
            return .init(id: UUID(), kind: kind, title: title, source: source, at: date.addingTimeInterval(Double(day)*86400), bytes: title.utf8.count)
        }
        model.items = [
            item("Move the design review to Thursday at half past three.", "Slack", .dictation, 0, 15, 42),
            item("How to plan a small garden", "Safari, whole page", .clip, 0, 15, 18),
            item("Thanks Priya, I’ll send the budget tonight.", "Mail", .dictation, -1, 17, 6),
            item("Quote 2041", "Preview, all 6 pages", .clip, -1, 13, 30)]
        model.selected = model.items[1].id
        try await home("list")
        model.page = .totals
        try await home("cost-details")
        model.page = .home
        let regular = model.totals.counts
        model.totals.counts = .init(lifetime: 9_876_543_210_123, today: 12_345_678)
        try await home("large-totals")
        model.totals.counts = .init(lifetime: Int.max, today: 1)
        try await home("maximum-totals")
        model.totals.counts = regular
        model.failed = [.init(id: UUID(), at: model.items[0].at, seconds: 4)]
        model.items[2].pinned = true
        try await home("retry-list")
        model.failed = []
        model.items[0].title = String(repeating: "Thursday", count: 20)
        try await save(HomeView(model: model).environment(\.dynamicTypeSize, .accessibility2), "long-words", 394, 486)
        let picker = LanguageWindow()
        await picker.build(locales: { ["en_AU","de_DE"] },
                           selection: { SpeechLanguageChoice(chosen: ["en_AU"], active: "en_AU") })
        let window = picker.panel.window
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("language.png"))
        func configureSettings(_ panel: HomePanel) {
            panel.page = .settings; panel.language = "English (Australia)"; panel.microphone = "AirPods Pro"
            panel.level = 0.65; panel.login = true
            panel.dictionary = (["Priya","Slack","Safari"], ["preeya":"Priya"])
            panel.recent = ["Priya"]
        }
        configureSettings(model)
        try await home("settings")
        // The previous view clears its warning on disappearance. Isolate this
        // fixture so window teardown cannot erase the state being captured.
        let busySettings = HomePanel()
        configureSettings(busySettings)
        busySettings.shortcutProblem = "Finish dictating before changing shortcuts."
        try await save(HomeView(model: busySettings), "settings-busy", 394, 486)
        let regularPNG = try Data(contentsOf: folder.appendingPathComponent("settings.png"))
        let busyPNG = try Data(contentsOf: folder.appendingPathComponent("settings-busy.png"))
        #expect(regularPNG != busyPNG)
        model.microphone = "Studio Condenser Microphone with USB Audio Interface and Headphone Monitor"
        model.testingMic = true
        model.fn = false
        model.clipKey = 17
        model.polish = true
        model.login = false
        try await home("settings-long")
        model.testingMic = false
        model.fn = true
        model.clipKey = 13
        model.polish = false
        model.login = true
        model.page = .dictionary
        try await home("words")
        var inbox = VocabularyInbox()
        let editor = LearningApp(id: "example.editor", name: "T3 Code")
        inbox.suggest(term: "T3 Code", from: "tea three code", source: .correction, app: editor)
        try inbox.choose(.here, id: try #require(inbox.pending.first?.id), manual: [:])
        inbox.suggest(term: "Koda", from: "Coda", source: .correction, app: editor)
        model.suggestions = inbox.pending
        model.learnedRules = inbox.rules
        model.latestText = "Send it to Coda."
        try await home("learning")
        model.suggestions = []
        try await home("learning-promotion")
        let pendingImage = try Data(contentsOf: folder.appendingPathComponent("learning.png"))
        let promotionImage = try Data(contentsOf: folder.appendingPathComponent("learning-promotion.png"))
        #expect(pendingImage != promotionImage)
        let suggestion = try #require(inbox.pending.first)
        let notice = PopupState(sign: .copied, label: suggestion.label, prompt: suggestion)
        try await save(PopupView(state: notice), "learning-prompt", 394, 150)
        let card = ClipCard()
        let token = card.begin("Reading the page…", site: "Safari")
        func clip(_ name: String) async throws {
            let view = ClipView(card: card)
            let height = NSHostingView(rootView: view).fittingSize.height
            try await save(view, name, 340, height)
        }
        try await clip("clip-working")
        for source in ClipSource.allCases {
            let prompt = AsyncStream<Bool>.makeStream()
            card.question = .init(source: source, response: prompt.continuation)
            try await clip("clip-" + source.rawValue)
            card.cancelQuestion()
        }
        let draft = ClipDraft(title: "How to plan a small garden", properties: [],
            body: "Start with the light. Watch where the sun falls in the morning and again at three o’clock, then choose plants that suit each spot.")
        card.offer(draft, token: token, storeID: nil)
        try await clip("clip")
        card.offer(draft, token: card.begin("Reading…", site: "Safari"), storeID: nil, visibleOnly: true)
        try await clip("clip-partial")
        card.fail("Couldn’t read the page.", token: card.begin("Reading…", site: "Safari"))
        try await clip("clip-failed")
        let pill = RecordingPill()
        pill.orderPanel = { _ in }
        func popup(_ name: String) async throws {
            let frame = pill.state
            try await save(PopupView(state: frame).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 24).background(dark ? Color(white: 0.10) : .white), name, 416, 150)
        }
        pill.show(.starting, now: 0); try await popup("00-ready")
        pill.show(.listening, now: 0.2); pill.tick(now: 0.35); try await popup("01-listening")
        for value: Float in [0.1,0.5,0.8,0.4,0.2,0.7,0.9,0.4] { pill.level(value) }
        pill.preview(settled: "Can we move the review to", volatile: "Tuesday")
        try await popup("02-tuesday")
        pill.preview(settled: "Can we move the review to", volatile: "Tuesday, no wait,")
        try await popup("listening")
        let busy = Canvas { context, size in
            let shades: [Color] = dark ? [.indigo, .purple, .black, .teal] : [.yellow, .white, .mint, .orange]
            for index in 0..<36 {
                let x = CGFloat(index * 14)
                var band = Path()
                band.move(to: CGPoint(x: x-60, y: 0))
                band.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(band, with: .color(shades[index % shades.count]), lineWidth: 16)
            }
        }
        try await save(PopupView(state: pill.state).frame(width: 416, height: 150).background(busy),
                       "listening-busy", 416, 150)
        pill.reduceMotion = { false }
        let live = TranscriptCleanup.live("Can we move the review to Tuesday, no wait, Thursday",
                                          vocabulary: Vocabulary(terms: [], takeBacks: TakeBack.defaults))
        pill.preview(live, pending: false, unavailable: nil, now: 2.55)
        #expect(pill.state.correction?.removed == "Tuesday")
        try await popup("03-strike")
        pill.tick(now: 2.81); try await popup("04-collapse")
        pill.tick(now: 2.88); try await popup("05-correction")
        pill.preview(settled: "Can we move the review to Thursday at half past three?", volatile: "")
        pill.tick(now: 3.5); try await popup("06-settled")
        try await save(PopupView(state: pill.state).environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: 416, height: 150), "settled", 416, 150)
        pill.show(.transcribing, now: 4.5); pill.tick(now: 4.58); try await popup("07-working")
        pill.show(.done("Inserted"), now: 4.8); try await popup("08-tick")
        pill.tick(now: 5.04)
        #expect(pill.content == nil)
        pill.show(.transcribing, now: 6); try await popup("working")
        pill.handsFree = true; pill.show(.listening, now: 10)
        pill.preview(settled: draft.body, volatile: "")
        pill.tick(now: 52); try await popup("hands-free")
        pill.tick(now: 550); try await popup("one-minute")
        for (name, value) in [("copied",PillContent.done("Copied")), ("silence", .failed("No speech text received")),
                              ("short",.failed("Too short")), ("secure",.failed("Paused in a password box")),
                              ("not-saved",.failed("Couldn’t write that. The recording wasn’t saved."))] {
            pill.show(value, now: 600)
            try await popup(name)
        }
        pill.show(.failed("Failed"), now: 610, saved: UUID())
        try await popup("retry")
        pill.show(.failed("The recording is no longer available."), now: 611)
        try await popup("retry-unavailable")
        pill.show(.failed("The transcript was too long. You can retry while the recording is available."), now: 612)
        try await popup("retry-oversized")
        pill.handsFree = false; pill.showKoa = false
        pill.show(.listening, now: 615); try await popup("no-koa")
        pill.tick(now: 1155); try await popup("held-warning")
        try await save(Image(nsImage: Artwork.helmet()).renderingMode(.template), "helmet", 34, 24)
    }
}
