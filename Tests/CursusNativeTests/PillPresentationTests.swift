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
