import AppKit
import Testing
import CursusCore
@testable import CursusVox

@MainActor @Suite struct PasteFocusTests {
    let launch = Date(timeIntervalSince1970: 123)
    let field = Destination(process: "42:123.0", window: "private window", element: "private field",
                            classification: .normal, enabled: true, editable: true, route: .qualifiedClipboard)

    func target(_ context: Context, _ name: String = "Notes", pid: pid_t = 42, state: State = .recordingHeld,
                copy: Bool = true) -> PasteFocus? {
        PasteFocus.prediction(context, state: state, copyEnabled: copy, pid: pid, launched: launch, name: name)
    }

    @Test func onlyEligibleFreshAppIdentityIsShown() {
        let context = Context(destination: field)
        for phase in [State.startingHeld, .startingToggle, .recordingHeld, .recordingToggle, .finalizing] {
            #expect(target(context, state: phase)?.name == "Notes")
        }
        for phase in [State.idle, .delivering, .recoverableError] { #expect(target(context, state: phase) == nil) }
        #expect(target(context, copy: false) == nil)
        var destination = field
        destination.route = .qualifiedAX
        #expect(target(Context(destination: destination), copy: false)?.name == "Notes")
        destination.route = .unavailable
        #expect(target(Context(destination: destination)) == nil)
        destination = field; destination.editable = false
        #expect(target(Context(destination: destination)) == nil)
        destination = field; destination.enabled = false
        #expect(target(Context(destination: destination)) == nil)
        for blocked in [Classification.secure, .unknown, .terminal, .custom, .remote, .elevated] {
            destination = field; destination.classification = blocked
            #expect(target(Context(destination: destination)) == nil)
        }
        #expect(target(Context(destination: nil)) == nil)
        #expect(target(Context(destination: field, secureEventInput: true)) == nil)
        #expect(target(context, "Mail", pid: 43) == nil)
        #expect(PasteFocus.prediction(context, state: .startingHeld, copyEnabled: true, pid: 42,
                                     launched: Date(timeIntervalSince1970: 124), name: "Notes") == nil)
        #expect(PasteFocus.prediction(context, state: .startingHeld, copyEnabled: true, pid: 42,
                                     launched: nil, name: "Notes") == nil)
        for name in ["", " ", "Mail\nNotes", "Notes\u{202E}", String(repeating: "A", count: 257)] {
            #expect(target(context, name) == nil)
        }
    }

    @Test func switchingAppsWhileListeningDoesNotRestartOrLeakThePreviousTarget() throws {
        let cache = FocusCache()
        let pill = RecordingPill()
        pill.reduceMotion = { true }
        defer { pill.hide() }
        let capsule = try #require(pill.panel.contentView?.subviews.first {
            $0.accessibilityLabel() == "Mercurius dictation status"
        })
        cache.update(Context(destination: field), at: 1)
        let first = target(cache.read(at: 1.1, secureInput: false))
        pill.show(.starting, now: 1)
        pill.updatePasteFocus(first)
        #expect(pill.shownState == "Starting · Auto-Paste: Notes")
        pill.show(.listening, now: 1.1)
        pill.updatePasteFocus(first)
        #expect(pill.shownState == "Listening · Auto-Paste: Notes")
        pill.preview(settled: "Synthetic text", volatile: "")
        pill.updatePasteFocus(target(cache.read(at: 1.11, secureInput: false), "Mail", pid: 43))
        #expect(pill.shownState == "Listening")
        var app = field
        app.process = "43:123.0"
        app.element = NativeTargets.appLevelElement; app.window = app.element
        cache.update(Context(destination: app), at: 1.12)
        pill.updatePasteFocus(target(cache.read(at: 1.2, secureInput: false), "Mail", pid: 43))
        #expect(pill.shownState == "Listening · Auto-Paste: Mail")
        #expect(capsule.accessibilityValue() as? String == pill.shownState)
        #expect(pill.content == .listening && pill.bubbleFrame.height > 0)
        pill.updatePasteFocus(target(cache.read(at: 1.5, secureInput: false), "Mail", pid: 43))
        #expect(pill.shownState == "Listening" && capsule.accessibilityValue() as? String == "Listening")
        pill.show(.transcribing, now: 1.6)
        pill.updatePasteFocus(first)
        #expect(pill.shownState == "Processing · Auto-Paste: Notes")
        pill.updatePasteFocus(nil)
        #expect(pill.shownState == "Processing")
        pill.show(.delivered(status: "Insertion sent · check editor", transcript: "Old words"), now: 2)
        pill.updatePasteFocus(first)
        #expect(pill.shownState == "Check editor")
        #expect(capsule.accessibilityValue() as? String == "Insertion sent · check editor")
        pill.show(.listening, now: 3)
        pill.updatePasteFocus(first)
        pill.hide()
        #expect(pill.shownState.isEmpty && capsule.accessibilityValue() == nil)
    }
}
