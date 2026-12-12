import Foundation
import XCTest
@testable import CursusCore

final class StudioRecordingViewPolicyTests: XCTestCase {
    private func frozen(camera:Bool=true, audio:Bool=true) throws -> StudioCompositeInputs {
        let id=UUID(), window=StudioCompositeSource.window(7)
        var p=StudioCompositePlan(sessionID:id)
        XCTAssertTrue(p.chooseSource(window))
        if camera {XCTAssertTrue(p.chooseCamera("deliberate-camera"))}
        if audio {XCTAssertTrue(p.chooseMicrophone("deliberate-mic"));XCTAssertTrue(p.chooseSystemAudio(true))}
        return try XCTUnwrap(p.begin(sessionID:id,available:.init(sources:[window],cameras:["deliberate-camera"],
                microphones:["deliberate-mic"],systemAudioSources:[window]),visibleStop:true))
    }

    func testFirstSceneCanBeSelectedWithoutClaimingAFrameWasRecorded() throws {
        for view in StudioRecordingView.allCases {
            let i=try frozen(),id=i.sessionID;var p=StudioRecordingViewPolicy(inputs:i)
            XCTAssertEqual(p.requested,.screenAndCamera);XCTAssertNil(p.committed)
            XCTAssertTrue(p.request(view,sessionID:id));XCTAssertTrue(p.changePending)
            let f=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:0))
            XCTAssertEqual(f.view,view);XCTAssertNil(p.committed)
            XCTAssertTrue(p.didAppend(f,sessionID:id));XCTAssertEqual(p.committed,f);XCTAssertFalse(p.changePending)
        }
    }

    func testSixDirectedTransitionsPreserveFrozenSourcesAndAudioEvenWhenNotDrawn() throws {
        for from in StudioRecordingView.allCases {
            for to in StudioRecordingView.allCases where from != to {
                let i=try frozen(),id=i.sessionID;var p=StudioRecordingViewPolicy(inputs:i)
                XCTAssertTrue(p.request(from,sessionID:id))
                let a=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:0));XCTAssertTrue(p.didAppend(a,sessionID:id))
                XCTAssertTrue(p.request(to,sessionID:id));XCTAssertEqual(p.committed?.view,from)
                let b=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:1));XCTAssertTrue(p.didAppend(b,sessionID:id))
                XCTAssertEqual(p.committed?.view,to);XCTAssertEqual(p.inputs,i);XCTAssertTrue(p.inputs.systemAudio)
            }
        }
        XCTAssertTrue(StudioRecordingView.screenOnly.includesScreen);XCTAssertFalse(StudioRecordingView.screenOnly.includesCamera)
        XCTAssertTrue(StudioRecordingView.screenAndCamera.includesScreen);XCTAssertTrue(StudioRecordingView.screenAndCamera.includesCamera)
        XCTAssertFalse(StudioRecordingView.cameraOnly.includesScreen);XCTAssertTrue(StudioRecordingView.cameraOnly.includesCamera)
    }

    func testNoCameraRefusesTwoViewsWithoutActivatingAnythingOrChangingAudio() throws {
        for audio in [false,true] {
            let i=try frozen(camera:false,audio:audio),id=i.sessionID;var p=StudioRecordingViewPolicy(inputs:i)
            XCTAssertEqual(p.requested,.screenOnly)
            XCTAssertFalse(p.request(.cameraOnly,sessionID:id));XCTAssertFalse(p.request(.screenAndCamera,sessionID:id))
            XCTAssertEqual(p.requested,.screenOnly);XCTAssertEqual(p.inputs,i);XCTAssertNil(p.inputs.cameraID)
        }
    }

    func testAcceptedAInFlightDoesNotLoseNewestRequestB() throws {
        let i=try frozen(),id=i.sessionID;var p=StudioRecordingViewPolicy(inputs:i)
        let a=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:0))
        for _ in 0..<400 {XCTAssertTrue(p.request(.cameraOnly,sessionID:id));XCTAssertTrue(p.request(.screenOnly,sessionID:id))}
        XCTAssertNil(p.candidate(sessionID:id,frameIndex:1))
        XCTAssertTrue(p.didAppend(a,sessionID:id));XCTAssertEqual(p.committed?.view,.screenAndCamera)
        XCTAssertEqual(p.requested,.screenOnly);XCTAssertTrue(p.changePending)
        let b=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:1))
        XCTAssertGreaterThan(b.generation,a.generation);XCTAssertEqual(b.view,.screenOnly)
        XCTAssertTrue(p.didAppend(b,sessionID:id));XCTAssertFalse(p.changePending)
        XCTAssertFalse(p.didAppend(a,sessionID:id));XCTAssertEqual(p.committed,b)
    }

    func testBackpressureRetryOfSameOrdinalUsesLatestSelectionAndNewReceipt() throws {
        let i=try frozen(),id=i.sessionID;var p=StudioRecordingViewPolicy(inputs:i)
        XCTAssertNil(p.candidate(sessionID:id,frameIndex:-1))
        let a=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:10))
        XCTAssertTrue(p.request(.cameraOnly,sessionID:id));XCTAssertTrue(p.didNotAppend(a,sessionID:id))
        XCTAssertNil(p.committed);XCTAssertNil(p.candidate(sessionID:id,frameIndex:9))
        let b=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:10));XCTAssertEqual(b.view,.cameraOnly)
        XCTAssertFalse(p.didAppend(a,sessionID:id));XCTAssertTrue(p.didNotAppend(b,sessionID:id))
        let c=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:10));XCTAssertNotEqual(b,c)
        XCTAssertFalse(p.didNotAppend(b,sessionID:id));XCTAssertTrue(p.didAppend(c,sessionID:id))
        XCTAssertNil(p.candidate(sessionID:id,frameIndex:10));XCTAssertFalse(p.didAppend(c,sessionID:id))
    }

    func testWrongSessionIndependentInstanceAndAfterStopReceiptsRefused() throws {
        let i=try frozen(),id=i.sessionID,other=UUID()
        var p=StudioRecordingViewPolicy(inputs:i),separate=StudioRecordingViewPolicy(inputs:i)
        XCTAssertFalse(p.request(.cameraOnly,sessionID:other));XCTAssertNil(p.candidate(sessionID:other,frameIndex:0))
        let f=try XCTUnwrap(p.candidate(sessionID:id,frameIndex:0)),g=try XCTUnwrap(separate.candidate(sessionID:id,frameIndex:0))
        XCTAssertFalse(p.didAppend(g,sessionID:id));XCTAssertFalse(p.didAppend(f,sessionID:other));XCTAssertFalse(p.stop(sessionID:other))
        XCTAssertTrue(p.stop(sessionID:id));XCTAssertTrue(p.stop(sessionID:id))
        XCTAssertFalse(p.didAppend(f,sessionID:id));XCTAssertFalse(p.didNotAppend(f,sessionID:id))
        XCTAssertFalse(p.request(.screenOnly,sessionID:id));XCTAssertNil(p.candidate(sessionID:id,frameIndex:1))
        XCTAssertNil(p.committed);XCTAssertFalse(p.changePending)
    }
}
