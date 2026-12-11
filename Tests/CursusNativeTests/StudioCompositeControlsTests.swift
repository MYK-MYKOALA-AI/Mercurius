import AppKit
import CursusCore
import Testing
@testable import CursusVox

@MainActor @Suite struct StudioCompositeControlsTests {
    typealias UI = StudioCompositeControls

    @Test func refusalsAndOptionalInputs() {
        var s = UI.Snapshot()
        s.sourcePixels = CGSize(width:1920,height:1080); s.outputPixels = s.sourcePixels
        #expect(!s.canRecord)
        s.source = .window; s.sourceReady = true
        #expect(!s.canRecord)
        s.destination = .moviesReady
        #expect(s.canRecord)
        s.sourceReady = false
        #expect(!s.canRecord)
        s.sourceReady = true; s.camera = .pending
        #expect(!s.canRecord)
        s.camera = .off; s.system.availability = .unavailable
        #expect(!s.canRecord)
        s.system.availability = .off
        #expect(s.canRecord && !s.canMove)
        s.camera = .ready
        #expect(s.canRecord && s.canMove)
    }

    @Test func primaryIntentNeverInventsARecordingOrSave() {
        let ui = UI()
        var s = UI.Snapshot()
        s.sourcePixels = CGSize(width:1920,height:1080); s.outputPixels = s.sourcePixels
        s.source = .screen; s.sourceReady = true; s.destination = .otherReady
        var received = [String](), ids = [UUID]()
        ui.onAction = { id, action in
            ids.append(id)
            switch action { case .record: received.append("record"); case .stop: received.append("stop"); default: break }
            return true
        }
        _ = ui.view
        ui.render(s); ui.mainAction()
        #expect(received == ["record"] && ui.state.phase == .setup)
        for phase: UI.Phase in [.starting,.recording,.stopUnconfirmed] {
            s.phase=phase; ui.render(s); ui.mainAction()
        }
        for phase: UI.Phase in [.stopping,.finalizing] {
            s.phase=phase; ui.render(s); ui.mainAction()
        }
        #expect(received == ["record","stop","stop","stop"])
        #expect(ids.allSatisfy { $0 == s.id })
        #expect(ui.state.phase == .finalizing)
    }

    @Test func unconfirmedStopAndSaveAreNotPresentedAsSuccess() {
        var s = UI.Snapshot()
        s.failureDetail = "Final folder status is unknown. Check the chosen location."
        s.phase = .failed
        #expect(UI.statusDetail(s) == s.failureDetail)
        s.phase = .stopUnconfirmed
        #expect(UI.statusDetail(s).contains("may still be active"))
        s.phase = .setup
        #expect(!UI.statusDetail(s).contains("Final folder status"))
        s.phase = .failed; s.failureDetail = nil
        #expect(UI.statusDetail(s).contains("Save not confirmed"))
    }

    @Test func saveIssueOnlyMentionsActuallyRetainedPartial() {
        typealias C = StudioCompositeSessionCoordinator
        for issue: C.SaveIssue in [.failed, .timedOut, .commitUnknown] {
            let without = C.saveIssue(issue, hasStagedFile: false)
            let with = C.saveIssue(issue, hasStagedFile: true)
            #expect(without.contains("Check the chosen folder"))
            #expect(!without.contains("partial"))
            #expect(with.contains("private partial file was kept"))
            #expect(with.contains("may not be playable"))
        }
    }

    @Test func changingScreenKeepsExplicitDevicesAndStartingViewForCurrentTakeOnly() {
        var state=UI.Snapshot()
        state.camera = .ready;state.cameraName="Example camera"
        state.microphone = .init(availability:.ready,gain:0.65,muted:true)
        state.microphoneName="Example voice";state.startingView = .cameraOnly
        state.resetSource(preserveDevices:true)
        #expect(state.camera == .ready && state.cameraName == "Example camera")
        #expect(state.microphone.availability == .ready && state.microphone.muted)
        #expect(state.microphone.gain == 0.65 && state.microphoneName == "Example voice")
        #expect(state.startingView == .cameraOnly)
        state.resetSource(preserveDevices:false)
        #expect(state.camera == .off && state.microphone.availability == .off)
        #expect(state.microphoneName == nil && state.startingView == .screenAndCamera)
    }
    @Test func interruptedDiscoveryCannotLeaveTheNextSelectionPending() {
        var s=UI.Snapshot()
        s.camera = .pending
        s.microphone = .init(availability:.ready,gain:0.5,muted:true)
        s.microphoneName="Selected mic"
        s.resetSource(preserveDevices:true)
        #expect(s.camera == .off)
        #expect(s.microphone.availability == .ready && s.microphone.muted && s.microphoneName == "Selected mic")
        s.microphone.availability = .pending
        s.resetSource(preserveDevices:true)
        #expect(s.microphone.availability == .off && s.microphoneName == nil)
    }
    @Test func startingViewControlsPreviewTextAndInsetEditing() {
        var state=UI.Snapshot()
        state.camera = .ready; state.source = .window; state.sourceReady=true
        state.sourcePixels=CGSize(width:1920,height:1080);state.outputPixels=state.sourcePixels
        state.startingView = .cameraOnly
        #expect(state.diagramView == .cameraOnly && !state.canMove)
        #expect(UI.frameDescription(state).contains("screen stays active"))
        state.startingView = .screenOnly
        #expect(state.diagramView == .screenOnly && !state.canMove)
        #expect(UI.frameDescription(state).contains("No camera inset"))
        state.startingView = .screenAndCamera
        #expect(state.diagramView == .screenAndCamera && state.canMove)
        #expect(UI.frameDescription(state).contains("centre-cropped"))
    }
    @Test func pipStaysBoundedAndUnavailableControlsStayOff() {
        #expect(UI.unit(.nan) == 0 && UI.unit(.infinity) == 0)
        var s = UI.Snapshot()
        s.sourcePixels = CGSize(width:1920,height:1080); s.outputPixels = s.sourcePixels
        s.sourceReady = true; s.camera = .ready; s.phase = .recording
        #expect(s.canMove && !s.canRecord && !s.editing)
        for p: UI.Phase in [.starting,.stopping,.stopUnconfirmed,.finalizing] {
            s.phase = p
            #expect(!s.canMove && !s.canRecord && !s.editing)
        }
    }
    @Test func formatIntentIsPreRunOnlyAndDoesNotRecordOrDuplicate() {
        let ui = UI(); var s = UI.Snapshot()
        #expect(s.format == .original)
        #expect(UI.formats == [.portrait9x16,.wide16x9,.original])
        var choices = [StudioCanvasPreset]()
        ui.onAction = { id, action in
            guard id == s.id, case let .setFormat(f) = action else { Issue.record("Unexpected intent"); return false }
            choices.append(f); return true
        }
        ui.render(s)
        #expect(ui.requestFormat(.portrait9x16))
        #expect(ui.state.format == .original) // only an authoritative reply changes it
        s.format = .portrait9x16
        for p: UI.Phase in [.starting,.recording,.stopping,.stopUnconfirmed,.finalizing] {
            s.phase = p; ui.render(s); #expect(!ui.requestFormat(.wide16x9))
        }
        #expect(choices == [.portrait9x16])
    }

    @Test func portraitAndWideShowWholeSourceAndNameTheBars() {
        var s = UI.Snapshot(); s.source = .window; s.sourceReady = true; s.destination = .moviesReady
        s.sourcePixels = CGSize(width:1920,height:1080); s.format = .portrait9x16
        s.outputPixels = CGSize(width:1080,height:1920)
        #expect(s.canRecord); #expect(UI.frameDescription(s).contains("above and below"))
        s.outputPixels = s.sourcePixels; #expect(!s.canRecord) // stale geometry
        s.format = .wide16x9; s.sourcePixels = CGSize(width:1080,height:1920)
        #expect(s.canRecord); #expect(UI.frameDescription(s).contains("on the sides"))
        s.format = .original; s.outputPixels = CGSize(width:1080,height:1920)
        #expect(s.canRecord); #expect(UI.frameDescription(s).contains("No bars"))
        s.sourcePixels = .zero; #expect(!s.canRecord)
    }
}
