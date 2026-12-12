import AppKit
import Testing
@testable import CursusVox

@Suite @MainActor struct StudioSetupTests {
    private func descendants(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap(descendants)
    }

    @Test func openingSetupIsInertWithoutAnExplicitPickerOrRecord() throws {
        _ = NSApplication.shared
        let studio = StudioSetupWindow()
        var picks = 0, starts = 0, stops = 0
        studio.onChooseSource = { picks += 1 }
        studio.onRecord = { _ in starts += 1 }
        studio.onStop = { stops += 1 }
        let view = try #require(studio.contentViewForTests)
        let buttons = descendants(view).compactMap { $0 as? NSButton }
        let record = try #require(buttons.first { $0.title == "Record" })
        let pick = try #require(buttons.first { $0.title == "Choose screen or window…" })
        #expect(!record.isEnabled)
        #expect(picks == 0 && starts == 0 && stops == 0)
        pick.performClick(nil)
        #expect(picks == 1 && starts == 0 && stops == 0)
        studio.setSelectedSource("Synthetic selected window")
        studio.setPhase(.setup)
        #expect(!record.isEnabled) // Source alone cannot start without an explicit destination.
    }

    @Test func startCanBeCancelledAndUnconfirmedStopCanBeRetried() throws {
        let studio = StudioSetupWindow()
        var stops = 0, cancellations = 0
        studio.onStop = { stops += 1 }
        studio.onCancelStart = { cancellations += 1 }
        let view = try #require(studio.contentViewForTests)
        let buttons = descendants(view).compactMap { $0 as? NSButton }
        studio.setPhase(.starting)
        let stop = try #require(buttons.first { $0.title == "Cancel start" })
        #expect(!stop.isHidden)
        stop.performClick(nil)
        #expect(cancellations == 1 && stops == 0)
        studio.setPhase(.needsAttention("Stop not confirmed"))
        #expect(stop.title == "Retry Stop")
        #expect(!stop.isHidden)
        stop.performClick(nil)
        #expect(cancellations == 1 && stops == 1)
    }

    @Test func engineStatusMapsToTruthfulControlsWithoutCapture() throws {
        let studio = StudioSetupWindow()
        let views = descendants(try #require(studio.contentViewForTests))
        let buttons = views.compactMap { $0 as? NSButton }
        let reveal = try #require(buttons.first { $0.title == "Show in Finder" })
        let record = try #require(buttons.first { $0.title == "Record" })
        let labels = views.compactMap { $0 as? NSTextField }
        studio.apply(.starting)
        #expect(reveal.isHidden && record.isHidden)
        studio.apply(.stopping)
        #expect(reveal.isHidden && labels.contains { $0.stringValue.contains("Waiting for macOS to stop") })
        studio.apply(.finalizing)
        #expect(reveal.isHidden && labels.contains { $0.stringValue.contains("Recording stopped.") })
        studio.apply(.cancelled)
        #expect(reveal.isHidden && !record.isEnabled)
        #expect(labels.contains { $0.stringValue == "Start cancelled. No recording was saved." })
        studio.apply(.failed("Possible partial"))
        #expect(reveal.isHidden && !record.isEnabled)
        studio.apply(.saved(URL(fileURLWithPath: "/synthetic/screen.mp4")))
        #expect(!reveal.isHidden)
    }

    @Test func studioAdmissionRefusesEachCompetingWorkflowOrProtectedInput() {
        #expect(StudioAdmission().refusal == nil)
        for blocked in [StudioAdmission(dictating: true), StudioAdmission(clipping: true),
                        StudioAdmission(writing: true), StudioAdmission(checkingMicrophone: true),
                        StudioAdmission(protectedInput: true)] {
            #expect(blocked.refusal != nil)
        }
    }

    @Test func idleEngineDoesNotOpenPickerOrRecordOnStop() {
        let engine = StudioScreenEngine()
        #expect(engine.status == .idle)
        #expect(!engine.isBusy)
        engine.stop()
        #expect(engine.status == .idle)
        #expect(!engine.isBusy)
        engine.cancelSetup()
        #expect(engine.status == .idle)
    }
}
