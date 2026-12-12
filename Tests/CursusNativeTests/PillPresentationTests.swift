import AppKit
import Testing
@testable import CursusVox

@MainActor struct PillPresentationTests {
    // Every session shows Koa, the waveform and the live words together while listening.
    @Test func everySessionShowsKoaWaveformAndWords() {
        _ = NSApplication.shared
        let pill = RecordingPill()
        pill.reduceMotion = { true }
        defer { pill.hide() }
        pill.show(.listening, now: 0)
        pill.preview(settled: "Synthetic words", volatile: "continue")
        #expect(pill.mascotVisible)
        #expect(pill.waveformVisible)
        #expect(pill.shownPreview == "Synthetic words continue")
        // On release the words leave and Koa thinks in a cloud instead.
        pill.show(.transcribing, now: 1)
        #expect(pill.mascotVisible)
        #expect(pill.shownPreview.isEmpty && pill.bubbleFrame.height == 0)
        #expect(pill.matrixProcessing && !pill.thinkingCloudVisible)
        #expect(!pill.thinkingCloudMoving && !pill.shimmering)   // Reduce Motion: still
        pill.hide()
        pill.show(.starting, now: 2)
        #expect(pill.mascotVisible)
        #expect(pill.shownPreview.isEmpty)
    }
}


@Suite @MainActor struct IllusionaryThemesTests {
    @Test func themesRetainSavedIDsAndHaveDistinctNames() {
        #expect(PillStyle.Theme.allCases.map(\.rawValue) == ["amber", "ocean", "mint"])
        #expect(PillStyle.Theme.allCases.map(\.title) == ["Flux", "Alloy", "Matrix"])
    }

    @Test func tentativeWordsGlowWithoutUnderlinesAndStillRemainsStatic() {
        for theme in PillStyle.Theme.allCases {
            let style = PillStyle(theme: theme.rawValue, motion: "gentle")
            let attributes = style.tentativeAttributes(font: .systemFont(ofSize: 15.5))
            #expect(attributes[.underlineStyle] == nil)
            #expect(attributes[.foregroundColor] as? NSColor == theme.tentative)
            #expect(attributes[.shadow] is NSShadow)
            let still = PillStyle(theme: theme.rawValue, motion: "still")
            let settledFont = NSFont.systemFont(ofSize: 15.5, weight: .medium)
            let staticAttributes = still.tentativeAttributes(font: settledFont)
            #expect(staticAttributes[.shadow] == nil)
            #expect(staticAttributes[.font] as? NSFont != settledFont)
        }
    }
}

@MainActor @Test func liveThemesShareTheirStageAndKeepWordsClear() throws {
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    pill.reduceMotion = { true }
    pill.visibleAreas = { [CGRect(x: 0, y: 0, width: 1280, height: 800)] }
    defer { pill.hide() }
    pill.show(.listening, now: 0)
    let initial = pill.panel.frame
    let sample = PillAppearancePreview(frame: CGRect(x: 0, y: 0, width: 352, height: 100))
    let shell = try #require(pill.panel.contentView?.subviews.first)
    for theme in PillStyle.Theme.allCases {
        let style = PillStyle(theme: theme.rawValue, motion: "still")
        pill.applyAppearance(style)
        sample.update(style: style)
        pill.preview(settled: "One small", volatile: "step")
        #expect(pill.panel.frame == initial)
        #expect(pill.shownPreview == "One small step" && !pill.bubbleFrame.intersects(pill.mascotFrame))
        for host in [shell, sample] {
            host.layoutSubtreeIfNeeded()
            let backdrop = try #require(host.subviews.first)
            #expect(backdrop.identifier?.rawValue == "KoaStage")
            #expect(backdrop.frame == host.bounds)
            #expect(backdrop.layer?.animationKeys()?.isEmpty ?? true)
            let wave = try #require(host.subviews.compactMap { $0 as? Waveform }.first)
            #expect(wave.color == theme.color)
        }
    }
}
