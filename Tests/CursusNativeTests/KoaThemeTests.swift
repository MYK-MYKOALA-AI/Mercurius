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
