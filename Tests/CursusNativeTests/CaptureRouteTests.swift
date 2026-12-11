import Testing
@testable import CursusVox

@Suite @MainActor struct CaptureRouteTests {
    @Test func physicalKeysHaveDistinctRoutes() {
        #expect(Application.CaptureRoute(keyCode: 13) == .clip)
        #expect(Application.CaptureRoute(keyCode: 17) == .text)
        #expect(Application.CaptureRoute(keyCode: 14) == nil)
        #expect(Application.CaptureRoute(keyCode: 15) == nil)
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
