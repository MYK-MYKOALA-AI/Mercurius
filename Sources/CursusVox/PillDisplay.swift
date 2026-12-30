import CursusCore

enum PillContent: Equatable {
    case starting, listening, transcribing
    case done(String), failed(String)
    case blockedDelivery(recoveryGeneration: UInt64, controllerGeneration: UInt64)
    case delivered(status: String, transcript: String)
    case busy(String)   // non-dictation work in progress ("Clipping page…")

    var isTerminal: Bool {
        switch self { case .done, .delivered, .failed, .blockedDelivery: true; default: false }
    }
    func allowsRecoveryCopy(recoveryGeneration: UInt64?, controllerGeneration: UInt64) -> Bool {
        guard case let .blockedDelivery(recovery, controller) = self else { return false }
        return recovery == recoveryGeneration && controller == controllerGeneration
    }

}

// What the recording pill shows. Active states follow the controller; the
// result is shown briefly after delivery finishes.
enum PillDisplay {
    static let blockedMessage = "Couldn’t paste. Open Mercurius to copy."
    static func active(_ state: State) -> PillContent? {
        switch state {
        case .startingHeld, .startingToggle: .starting
        case .recordingHeld, .recordingToggle: .listening
        case .finalizing, .delivering: .transcribing
        case .idle, .recoverableError: nil
        }
    }
    // One honest phrase about the AI pass, for the result popup and History. nil: nothing worth saying.
    static func cleanupStatus(_ outcome: CleanupOutcome?) -> String? {
        outcome?.model == nil ? nil : "cleaned"
    }
    static func result(_ outcomes: [Outcome], onDevice: Bool, noTextField: Bool = false,
                       transcript: String? = nil, cleanup: CleanupOutcome? = nil,
                       recoveryGeneration: UInt64? = nil, controllerGeneration: UInt64? = nil) -> PillContent? {
        let pasted: [Outcome] = [.pasteSentUnconfirmed, .pasteConfirmed, .insertedConfirmed, .insertedUnconfirmed]
        if outcomes.contains(where: pasted.contains) {
            let submission = outcomes.contains(.insertedConfirmed) || outcomes.contains(.pasteConfirmed) ? "Inserted"
                : outcomes.contains(.insertedUnconfirmed) ? "Insertion sent · check editor" : "Paste sent · check editor"
            let base = onDevice ? submission + " · on-device" : submission
            let status = cleanupStatus(cleanup).map { base + " · " + $0 } ?? base
            if outcomes.contains(.recognized), let transcript, !transcript.isEmpty {
                let preview = String(transcript.prefix(240)) + (transcript.count > 240 ? "…" : "")
                return .delivered(status: status, transcript: preview)
            }
            return .done(status)
        }
        if outcomes.contains(.copied) {
            let base = noTextField ? "Copied, no text field — ⌘V to paste" : "Copied — ⌘V to paste"
            return .done(cleanupStatus(cleanup).map { base + " · " + $0 } ?? base)
        }
        if outcomes.contains(.deliveryBlocked) {
            if let recoveryGeneration, let controllerGeneration {
                return .blockedDelivery(recoveryGeneration: recoveryGeneration, controllerGeneration: controllerGeneration)
            }
            return .failed("Couldn't paste. Open Mercurius to copy or retry.")
        }
        return nil
    }
}
