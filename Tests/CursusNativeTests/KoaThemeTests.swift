import AppKit
import Testing
@testable import CursusVox

private let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/Koa/ThemeSets", isDirectory: true)

@Test func koaThemeCuesAreOneShotAndNeverInventSuccess() {
    #expect(KoaThemeCue.select(mood: .listening, expressive: true, reduced: false, elapsed: 0).art == .walk)
    #expect(KoaThemeCue.select(mood: .listening, expressive: false, reduced: false, elapsed: 0).art == .settle)
    #expect(KoaThemeCue.select(mood: .thinking, expressive: true, reduced: false, elapsed: 1).index == 24)
    #expect(KoaThemeCue.select(mood: .thinking, expressive: true, reduced: false, elapsed: 2) == .resting)
    #expect(KoaThemeCue.select(mood: .happy, expressive: true, reduced: false, elapsed: 0).art == .jump)
    #expect(KoaThemeCue.select(mood: .happy, expressive: true, reduced: false, elapsed: 0.82) == .resting)
    for mood: KoaDirector.Mood in [.oops, .shrug] {
        #expect(KoaThemeCue.select(mood: mood, expressive: true, reduced: false, elapsed: 0) == .resting)
    }
    for mood: KoaDirector.Mood in [.listening,.thinking,.happy,.oops,.shrug] {
        for time in [0.0, 0.45, 0.81, 90.0, Double.infinity, -1.0] {
            #expect(KoaThemeCue.select(mood: mood, expressive: true, reduced: true, elapsed: time) == .resting)
        }
    }
}

@Test func koaThemeAssetStripsDecodeAtTheExpectedSizeWithAlpha() async throws {
    for theme in ["amber","ocean","mint"] {
        for art in KoaThemeArt.allCases {
            let found = await KoaThemeDecoder.shared.read(root: folder, theme: theme, art: art)
            let sheet = try #require(found)
            #expect(sheet.count == art.count)
            #expect(sheet.frame(-1) == nil && sheet.frame(art.count) == nil)
            for index in Set([0,art.count/2,art.count-1]) {
                let img = try #require(sheet.frame(index))
                #expect(img.width == 144 && img.height == 144)
                let context = try #require(CGContext(data:nil, width:144, height:144, bitsPerComponent:8,
                    bytesPerRow:144*4, space:CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(img,in:CGRect(x:0,y:0,width:144,height:144))
                let bytes=try #require(context.data?.assumingMemoryBound(to:UInt8.self))
                #expect(bytes[3] < 10)
                #expect(bytes[(72 * 144 + 72) * 4 + 3] > 245)
            }
        }
    }
    let bad = await KoaThemeDecoder.shared.read(root:folder,theme:"no-such-theme",art:.walk)
    #expect(bad == nil)
}

private actor ThemeLoadSpy {
    var requests: [String] = []
    func mark(theme: String, art: KoaThemeArt) { requests.append(theme + "/" + art.rawValue) }
}

@MainActor @Test func koaThemeStillRequestsNoMotionFilesAndMissingArtIsNotRetriedEveryTick() async {
    let spy = ThemeLoadSpy()
    let shelf = KoaThemeShelf(root:folder,load:{ _,theme,art in
        await spy.mark(theme:theme,art:art);return nil
    })
    for _ in 0..<50 { _=shelf.image(theme:"mint",cue:.resting) }
    for _ in 0..<100 {
        if !(await spy.requests).isEmpty { break }
        try? await Task.sleep(for:.milliseconds(3))
    }
    let requests = await spy.requests
    #expect(requests == ["mint/still"])
    for _ in 0..<50 { #expect(shelf.image(theme:"mint",cue:.resting) == nil) }
    let repeated = await spy.requests
    #expect(repeated == requests)
    shelf.reset()
}

@MainActor @Test func copiedFallbackStaysNeutralWithoutExposingAStaleRecoveryAction() throws {
    let manual = try #require(PillDisplay.result([.recognized, .copied], onDevice: false))
    #expect(RecordingPill.mood(manual) == .happy)
    let pill = RecordingPill()
    pill.reduceMotion = { true }
    defer { pill.hide() }
    let capsule = try #require(pill.panel.contentView?.subviews.first {
        $0.accessibilityLabel() == "Mercurius dictation status"
    })
    let cleanup = CleanupOutcome(text: "Private fixture", model: nil, millis: 0, note: "AI cleanup off")
    let detail = try #require(PillDisplay.cleanupStatus(cleanup))
    for noField in [false, true] {
        let value = try #require(PillDisplay.result([.recognized, .copied, .deliveryBlocked],
            onDevice: false, noTextField: noField, transcript: "Old words", cleanup: cleanup,
            recoveryGeneration: 7, controllerGeneration: 8))
        let prefix = noField ? "Copied, no text field" : "Copied, not inserted"
        let label = prefix + ". Check the clipboard before pasting · " + detail
        #expect(value == .copiedFallback(label))
        #expect(value.isTerminal && !value.allowsRecoveryCopy(recoveryGeneration: 7, controllerGeneration: 8))
        let mood = RecordingPill.mood(value)
        #expect(mood == .shrug)
        for expressive in [false, true] {
            #expect(KoaThemeCue.select(mood: mood, expressive: expressive, reduced: false, elapsed: 0.32) == .resting)
        }
        pill.show(manual, now: 99)
        pill.show(value, now: 100)
        #expect(pill.shownResult == label)
        #expect(capsule.accessibilityValue() as? String == label)
        pill.tick(now: 103)
        #expect(pill.content == value)
        pill.tick(now: 110)
        #expect(pill.content == nil && capsule.accessibilityValue() == nil)
    }
}
