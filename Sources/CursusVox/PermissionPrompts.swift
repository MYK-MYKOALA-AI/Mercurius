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

    func receive(_ event: PermissionSetup.Event) async {
        // Completion belongs to the operation that owns the pending request.
        switch event {
        case .completed, .handedOff: return
        case .resumed:
            guard setup.awaitingSettings else { return }
            let permission = setup.pending
            _ = setup.receive(event)
            if permission == .accessibility || permission == .inputMonitoring {
                keyboardSetupFinished?()
            }
            changed?()
            return
        default: break
        }
        guard let permission = setup.receive(event) else { return }
        changed?()
        guard !Task.isCancelled else {
            _ = setup.receive(.completed(permission)); changed?(); return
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
