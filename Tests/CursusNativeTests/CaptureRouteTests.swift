import Foundation
import Testing
@testable import CursusVox

@Suite @MainActor struct CaptureRouteTests {
    @Test func physicalKeysHaveDistinctRoutes() {
        #expect(Application.CaptureRoute(keyCode: 13) == .clip)
        #expect(Application.CaptureRoute(keyCode: 17) == .text)
        #expect(Application.CaptureRoute(keyCode: 14) == nil)
        #expect(Application.CaptureRoute(keyCode: 15) == nil)
    }

    @Test func textShortcutCannotOpenStructuredCardOrReadFullWindow() {
        var clips = 0, regions = 0
        Application.CaptureRoute(keyCode: 17)?.dispatch(clip: { clips += 1 }, region: { regions += 1 })
        #expect(clips == 0 && regions == 1)
        Application.CaptureRoute(keyCode: 13)?.dispatch(clip: { clips += 1 }, region: { regions += 1 })
        #expect(clips == 1 && regions == 1)
    }

    @Test func cancellationWinsAgainstPendingMouseUpAndLeavesNextRunAlone() throws {
        let choice = RegionChoice()
        var cancelled = 0, selected = 0
        let a = try #require(choice.begin { p in if p == nil { cancelled += 1 } else { selected += 1 } })
        #expect(choice.begin { _ in } == nil)
        choice.take(a)?(nil) // Escape/sleep/timeout after mouse-up but before delivery.
        let b = try #require(choice.begin { p in if p == nil { cancelled += 1 } else { selected += 1 } })
        let pick = ScreenOCR.RegionPick(displayID: 1, cocoaRect: .zero,
            cocoaDisplayAtSelection: .zero, quartzDisplayAtSelection: .zero)
        choice.take(a)?(pick) // queued old success
        choice.take(b)?(pick)
        choice.take(b)?(nil) // repeated cancellation
        #expect(cancelled == 1 && selected == 1 && choice.active == nil)
    }

    @Test func revokedDuringDiscoveryCannotCapture() async {
        var permitted = true, captures = 0, reads = 0
        let result = await ScreenOCR.guarded(admitted: { permitted }, discover: {
            permitted = false; return 1
        }, capture: { _ in captures += 1; return 2 },
           recognize: { _ in reads += 1; return "synthetic" })
        #expect(result == .failure(.cancelled))
        #expect(captures == 0 && reads == 0)
    }

    @Test func revokedDuringScreenshotCannotRecognize() async {
        var permitted = true, reads = 0
        let result = await ScreenOCR.guarded(admitted: { permitted }, discover: { 1 },
            capture: { _ in permitted = false; return 2 },
            recognize: { _ in reads += 1; return "synthetic" })
        #expect(result == .failure(.cancelled))
        #expect(reads == 0)
    }

    @Test func plainTextOmitsMarkdownAndMetadata() {
        let capture = ScreenText.Capture(title: "Example", url: "https://example.com",
                                         blocks: [.heading("Hello"), .line("world")])
        #expect(capture.plainText == "Hello\nworld")
        #expect(capture.note().markdown.contains("## Hello"))
    }
}
