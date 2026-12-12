import AppKit
import Testing
@testable import CursusVox

@Suite struct RegionOCRTests {
    // Primary, left and above desktops mix signs and y axes; no global main-height shortcut.
    @Test func sourceRectangleIsLocalTopLeftForEachDisplay() {
        let cw = CGRect(x: -1440, y: -240, width: 1440, height: 900)
        let qw = CGRect(x: -1440, y: 240, width: 1440, height: 900)
        let win = CGRect(x: -1300, y: 540, width: 600, height: 430)
        let drag = CGRect(x: -1220, y: 80, width: 180, height: 120)
        #expect(ScreenOCR.regionRect(drag: drag, cocoaDisplay: cw, quartzDisplay: qw, window: win)
                == CGRect(x: 220, y: 460, width: 180, height: 120))
        let top = CGRect(x: 0, y: 900, width: 1440, height: 900)
        let tq = CGRect(x: 0, y: -900, width: 1440, height: 900)
        #expect(ScreenOCR.regionRect(drag: CGRect(x: 10,y: 1710,width: 80,height: 30),
                cocoaDisplay: top, quartzDisplay: tq, window: tq) == CGRect(x: 10,y: 60,width: 80,height: 30))
    }

    @Test func fractionalCropRoundsInAndRejectsOffWindowOrOffDisplay() {
        let d = CGRect(x:0,y:0,width:200,height:150), w = CGRect(x:10,y:10,width:180,height:130)
        let selected = CGRect(x:14.2,y:113.8,width:20.4,height:21)
        #expect(ScreenOCR.regionRect(drag:selected,cocoaDisplay:d,quartzDisplay:d,window:w) ==
                CGRect(x:15,y:16,width:19,height:20))
        for bad in [CGRect(x:9,y:113,width:22,height:14),CGRect(x:-1,y:12,width:20,height:20),
                    CGRect(x:14.3,y:54,width:0.3,height:5),.null,.infinite] {
            #expect(ScreenOCR.regionRect(drag:bad,cocoaDisplay:d,quartzDisplay:d,window:w) == nil)
        }
        #expect(ScreenOCR.regionRect(drag:selected,cocoaDisplay:d,
                quartzDisplay:CGRect(x:0,y:0,width:201,height:150),window:w) == nil)
    }

    @Test func overlapsAreDeniedRegardlessOfWindowOwnerOrKind() {
        typealias Row = ScreenOCR.StackingRow
        let window = CGRect(x: 10, y: 30, width: 300, height: 200)
        let region = CGRect(x: 40, y: 80, width: 60, height: 50)
        let target = Row(id: 1, owner: 41, bounds: window)
        let popup = Row(id: 2, owner: 41, bounds: region)
        let overlay = Row(id: 3, owner: 99, bounds: window)
        func visible(_ rows: [Row], ignore: Set<CGWindowID> = []) -> Bool {
            ScreenOCR.regionUncovered(region, in: rows, source: 1, pid: 41, window: window,
                selectorIDs: ignore, selectorPID: 99)
        }
        #expect(visible([target, popup])) // an overlapping surface BEHIND the source is harmless
        #expect(!visible([popup, target])) // another window of the same app is not exempt
        #expect(!visible([overlay, target]))
        #expect(visible([overlay, target], ignore: [3]))
        #expect(!visible([Row(id: 3, owner: 42, bounds: region),target], ignore: [3]))
        #expect(!visible([Row(id: 6, owner: 99, bounds: region),target], ignore: [3]))
        #expect(visible([Row(id: 4, owner: 14, bounds: CGRect(x: 200,y: 180,width: 80,height: 20)),target]))
        #expect(!visible([Row(id: 4, owner: 14, bounds: CGRect(x: 99,y: 80,width: 80,height: 20)),target]))
        #expect(!visible([Row(id: nil, owner: 1, bounds: nil),target]))
        #expect(!visible([Row(id: 5, owner: nil, bounds: window),target]))
        #expect(!visible([Row(id: 5, owner: 12, bounds: .infinite),target]))
        #expect(!visible([Row(id: 1, owner: 44, bounds: window)]))
        #expect(!visible([Row(id: 1, owner: 41, bounds: region)]))
        #expect(!visible([]))
    }

    @MainActor @Test func newOccluderAfterScreenshotCannotReachVisionOrClipboard() async {
        var uncovered = true, recognitions = 0
        let result = await ScreenOCR.guarded(admitted: { uncovered }, discover: { 1 },
            capture: { _ in uncovered = false; return 2 },
            recognize: { _ in recognitions += 1; return "synthetic" })
        #expect(recognitions == 0 && result == .failure(.cancelled))
    }

    @MainActor @Test func revokeAfterRecognitionYieldsNoCommittableRegionText() async {
        var allowed = true, calls = 0
        let result = await ScreenOCR.guarded(admitted:{allowed}, discover:{1}, capture:{_ in 2},
                                            recognize:{_ in calls += 1; allowed = false; return "synthetic"})
        #expect(calls == 1)
        #expect(result == .failure(.cancelled))
    }
}
