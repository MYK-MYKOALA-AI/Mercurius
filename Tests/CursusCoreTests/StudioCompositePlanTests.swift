import Foundation
import XCTest
@testable import CursusCore

final class StudioCompositePlanTests: XCTestCase {
    private let id = UUID(uuidString: "AAAAAAAA-1111-1111-1111-111111111111")!
    private let stale = UUID(uuidString: "BBBBBBBB-2222-2222-2222-222222222222")!
    private let w = StudioCompositeSource.window(7)
    private let d = StudioCompositeSource.display(7)
    private var all: StudioCompositeAvailability {
        .init(sources: [w, d], cameras: ["cam"], microphones: ["mic"], systemAudioSources: [w])
    }
    func testOpenAndAvailableDevicesNeverImplyConsent() {
        var p = StudioCompositePlan(sessionID: id)
        XCTAssertNil(p.begin(sessionID: id, available: all, visibleStop: true))
        XCTAssertFalse(p.chooseSystemAudio(true))
        p.chooseSource(w)
        XCTAssertNil(p.begin(sessionID: id, available: all, visibleStop: false))
        XCTAssertNil(p.begin(sessionID: stale, available: all, visibleStop: true))
        let inputs = p.begin(sessionID: id, available: all, visibleStop: true)
        XCTAssertEqual(inputs?.source, w); XCTAssertNil(inputs?.cameraID); XCTAssertNil(inputs?.microphoneID)
        XCTAssertEqual(inputs?.systemAudio, false); XCTAssertEqual(p.phase, .starting)
        XCTAssertNil(p.begin(sessionID: id, available: all, visibleStop: true))
    }
    func testExplicitInputsAndLossOfEverySourceOrVisibleStop() {
        for loss in 0..<5 {
            var p = StudioCompositePlan(sessionID: id)
            p.chooseSource(w); p.chooseCamera("cam"); p.chooseMicrophone("mic"); p.chooseSystemAudio(true)
            let inputs = p.begin(sessionID: id, available: all, visibleStop: true)
            XCTAssertEqual(inputs?.cameraID, "cam"); XCTAssertEqual(inputs?.microphoneID, "mic")
            XCTAssertEqual(inputs?.systemAudio, true)
            XCTAssertTrue(p.didStart(sessionID: id)); XCTAssertFalse(p.chooseSource(d))
            XCTAssertFalse(p.chooseMicrophone(nil)); XCTAssertFalse(p.chooseCamera(nil))
            XCTAssertFalse(p.chooseSystemAudio(false))
            var a = all
            switch loss {
            case 0: a.sources = [d]
            case 1: a.cameras = ["other"]
            case 2: a.microphones = ["other"]
            case 3: a.systemAudioSources = [d]
            default: break
            }
            XCTAssertFalse(p.reconcile(sessionID: stale, available: a, visibleStop: false))
            XCTAssertTrue(p.reconcile(sessionID: id, available: a, visibleStop: loss != 4))
            XCTAssertFalse(p.requestStop(sessionID: id)); XCTAssertFalse(p.didStart(sessionID: id))
            XCTAssertFalse(p.didStop(sessionID: stale)); XCTAssertTrue(p.didStop(sessionID: id))
            XCTAssertNil(p.begin(sessionID: id, available: all, visibleStop: true))
        }
    }
    func testNoFallbackAndNoConsentCarryover() {
        var p = StudioCompositePlan(sessionID: id)
        p.chooseSource(w); p.chooseSystemAudio(true); p.chooseSource(d)
        XCTAssertFalse(p.systemAudio)
        p.chooseSystemAudio(true)
        XCTAssertNil(p.begin(sessionID: id, available: all, visibleStop: true))
        p.chooseSystemAudio(false); p.chooseCamera("not-present")
        XCTAssertNil(p.begin(sessionID: id, available: all, visibleStop: true))
        XCTAssertFalse(p.chooseCamera(" ")); XCTAssertNil(p.cameraID)
        XCTAssertFalse(p.chooseMicrophone("\n")); XCTAssertNil(p.microphoneID)
        XCTAssertFalse(p.chooseSource(.display(0))); XCTAssertNil(p.source)
    }
    func testOneImmutableOutputPresetPerRun() {
        XCTAssertNil(StudioCanvasPreset.original.presetPixels)
        XCTAssertEqual(StudioCanvasPreset.portrait9x16.presetPixels?.width, 1080)
        XCTAssertEqual(StudioCanvasPreset.portrait9x16.presetPixels?.height, 1920)
        XCTAssertEqual(StudioCanvasPreset.wide16x9.presetPixels?.width, 1920)
        XCTAssertEqual(StudioCanvasPreset.wide16x9.presetPixels?.height, 1080)
        for format in [StudioCanvasPreset.original, .portrait9x16, .wide16x9] {
            var p = StudioCompositePlan(sessionID: id)
            XCTAssertEqual(p.format, .original); p.chooseSource(w)
            XCTAssertTrue(p.chooseFormat(format))
            let run = p.begin(sessionID: id, available: all, visibleStop: true)
            XCTAssertEqual(run?.format, format)
            XCTAssertFalse(p.chooseFormat(.original))
            XCTAssertNil(p.begin(sessionID: id, available: all, visibleStop: true))
        }
    }

    func testEarlyStopAndLaterCallbackIgnored() {
        var p = StudioCompositePlan(sessionID: id)
        p.chooseSource(d); XCTAssertNotNil(p.begin(sessionID: id, available: all, visibleStop: true))
        XCTAssertTrue(p.requestStop(sessionID: id)); XCTAssertFalse(p.didStart(sessionID: id))
        XCTAssertTrue(p.didStop(sessionID: id)); XCTAssertFalse(p.didStop(sessionID: id))
    }
    func testPlacementCornerDragClampsAndDoesNotEnableCamera() {
        var p = StudioCompositePlan(sessionID: id)
        XCTAssertFalse(p.setPlacement(.corner(.topLeft), sessionID: id)); XCTAssertNil(p.cameraID)
        p.chooseSource(w); p.chooseCamera("cam")
        XCTAssertTrue(p.setPlacement(.init(x: -5, y: 10), sessionID: id))
        XCTAssertEqual(p.placement, .corner(.bottomLeft))
        XCTAssertEqual(StudioPiPPlacement(x: .nan, y: .infinity), .corner(.topLeft))
        XCTAssertNotNil(p.begin(sessionID: id, available: all, visibleStop: true)); p.didStart(sessionID: id)
        XCTAssertTrue(p.setPlacement(.init(x: 0.3, y: 0.45), sessionID: id))
        XCTAssertFalse(p.setPlacement(.corner(.topRight), sessionID: stale))
        XCTAssertEqual(p.placement, .init(x: 0.3, y: 0.45))
    }
}
