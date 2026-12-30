import AppKit
import AVFoundation
import Speech
import CursusPlatform
import CursusCore

@MainActor final class PermissionPrompts {
    enum Outcome { case completed, settingsOpened }
    private var setup = PermissionSetup()
    private let perform: (PermissionSetup.Permission) async -> Outcome
    private var requested = Set<PermissionSetup.Permission>()
    private let openSettings: @MainActor (String) -> Void
    var changed: (() -> Void)?
    var keyboardSetupFinished: (() -> Void)?
    var isRequesting: Bool { setup.pending != nil }
    var pendingGrant: Grant? { setup.pending }
    var awaitingSettings: Bool { setup.awaitingSettings }

    func button(for permission: PermissionSetup.Permission) -> String {
        requested.contains(permission) ? "Open Settings" : "Allow"
    }

    convenience init(perform: @escaping (PermissionSetup.Permission) async -> Outcome = PermissionPrompts.perform) {
        self.init(openSettings: SystemChecks.openPrivacy, perform: perform)
    }

    init(openSettings: @escaping @MainActor (String) -> Void,
         perform: @escaping (PermissionSetup.Permission) async -> Outcome) {
        self.openSettings = openSettings
        self.perform = perform
    }

    private(set) var token: UUID?

    func settle(granted: (Grant) -> Bool, settingsInFront: Bool) {
        guard !settingsInFront, let permission = setup.pending, granted(permission), let token else { return }
        resume(token)
    }

    // Some denied grants return without a sheet or a trip to Settings. A
    // second click targets the original grant without releasing the tap gate.
    func openPane(_ permission: Grant, token answer: UUID, granted: (Grant) -> Bool) {
        guard token == answer, setup.awaitingSettings, setup.pending == permission else { return }
        if granted(permission) { resume(answer); return }
        let pane = switch permission {
        case .microphone: "Privacy_Microphone"
        case .speech: "Privacy_SpeechRecognition"
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
        openSettings(pane)
    }

    func resume(_ answer: UUID) {
        guard answer == token, setup.awaitingSettings else { return }
        let permission = setup.pending
        _ = setup.receive(.resumed)
        token = nil
        if permission == .accessibility || permission == .inputMonitoring { keyboardSetupFinished?() }
        changed?()
    }

    func receive(_ event: PermissionSetup.Event) async {
        guard case .request = event, let permission = setup.receive(event) else { return }
        token = UUID()
        changed?()
        guard !Task.isCancelled else {
            token = nil; _ = setup.receive(.completed(permission)); changed?(); return
        }
        // macOS may offer to open Settings in its own prompt. Only a later
        // explicit click should open the pane if that prompt never appeared.
        let outcome: Outcome
        if permission == .accessibility || permission == .inputMonitoring {
            if requested.insert(permission).inserted {
                outcome = await perform(permission)
            } else {
                openSettings(permission == .accessibility ? "Privacy_Accessibility" : "Privacy_ListenEvent")
                outcome = .settingsOpened
            }
        } else {
            outcome = await perform(permission)
        }
        if outcome == .completed { token = nil }
        _ = setup.receive(outcome == .settingsOpened ? .handedOff(permission) : .completed(permission))
        changed?()
    }

    private static func perform(_ permission: PermissionSetup.Permission) async -> Outcome {
        switch permission {
        case .microphone:
            if SystemChecks.microphoneUndecided {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            } else if !SystemChecks.microphone {
                SystemChecks.openPrivacy("Privacy_Microphone")
                return .settingsOpened
            }
        case .speech:
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    let reply: @Sendable (SFSpeechRecognizerAuthorizationStatus) -> Void = { _ in done.resume() }
                    SFSpeechRecognizer.requestAuthorization(reply)
                }
            } else if !SystemChecks.speech {
                SystemChecks.openPrivacy("Privacy_SpeechRecognition")
                return .settingsOpened
            }
        case .accessibility:
            guard !SystemChecks.accessibility else { return .completed }
            _ = CursusRequestAccessibilityTrust()
            return .settingsOpened
        case .inputMonitoring:
            guard !SystemChecks.inputMonitoring else { return .completed }
            _ = CGRequestListenEventAccess()
            return .settingsOpened
        }
        return .completed
    }
}
