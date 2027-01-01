import AVFoundation
import ObjectiveC

// Words on screen while the user talks: the recogniser's rough text for the
// recording, shown in the pill. The preview is never pasted, logged or kept: on
// release the final text replaces it.
@MainActor final class LivePreview {
    enum Unavailable: Equatable {
        case permission, localRecognizer(language: String), recognition
        var message: String {
            switch self {
            case .permission: "Live words need Speech Recognition access. Open Mercurius setup."
            case let .localRecognizer(language): "Live words need on-device speech for \(language). Final transcription can still work."
            case .recognition: "Live words stopped. Check Speech Recognition in Mercurius setup after recording."
            }
        }
    }
    // Nothing sets this yet: recognition no longer runs here. The pill still shows it.
    private(set) var unavailable: Unavailable?
    // Words the recogniser has settled on, and the words it may still change.
    private(set) var settled = ""
    private(set) var volatile = ""
    // Never concatenate two recognisers' guesses, even across a timeout.
    private var quick: String?
    private var accurate: String { [settled, volatile].filter { !$0.isEmpty }.joined(separator: " ") }
    var draftText: String { quick ?? accurate }
    var isPending: Bool { quick != nil || !volatile.isEmpty }

    // The largest observed accurate lag on the paced fixture was 4.5 s.
    // Allow one more 100 ms sample, then resume even if the reader stalls.
    var handoverLimit: Duration = .milliseconds(4600)
    private var handover: Task<Void, Never>?

    func showQuick(_ text: String?) {
        if let text, !text.allSatisfy(\.isWhitespace) {
            guard text != quick else { return }
            handover?.cancel(); handover = nil
            quick = text
            changed?()
        } else if quick != nil, handover == nil {
            if caughtUp { discardQuick(); return }
            handover = Task { [weak self, handoverLimit] in
                do { try await Task.sleep(for: handoverLimit) } catch { return }
                guard !Task.isCancelled else { return }
                self?.discardQuick()
            }
        }
    }

    var accurateAhead: Bool {
        guard let quick else { return false }
        // Compare raw words rather than punctuation or a new final flag.
        func words(_ text: String) -> Int {
            text.split(whereSeparator: \.isWhitespace).count { token in
                token.contains { $0.isLetter || $0.isNumber }
            }
        }
        let current = accurate
        // Scripts without spaces can still show a clear extension.
        if current.hasPrefix(quick),
           current.dropFirst(quick.count).contains(where: { $0.isLetter || $0.isNumber }) { return true }
        return words(current) > words(quick)
    }

    // Compare whole raw hypotheses during handover. The cleaned display
    // can shrink legitimately on a date correction or a take-back.
    private var caughtUp: Bool {
        guard let quick else { return true }
        let current = accurate
        guard !current.isEmpty else { return false }
        if quick.hasPrefix(current), quick != current,
           let next = quick.dropFirst(current.count).first, next.isLetter || next.isNumber { return false }
        return current.split(whereSeparator: \.isWhitespace).count >= quick.split(whereSeparator: \.isWhitespace).count
    }

    private func discardQuick() {
        handover?.cancel(); handover = nil
        quick = nil
        changed?()
    }
    var changed: (() -> Void)?
    var keyterms: () -> [String] = { [] }
    // About a minute of speech; the pill shows only the tail anyway.
    static let characterLimit = 2000
    // About 20 s of audio while the recogniser starts (each chunk is ~21 ms, under 1 KB); later chunks are dropped.
    nonisolated static let queueLimit = 1000

    var isEmpty: Bool { quick == nil && settled.isEmpty && volatile.isEmpty }

    func report(_ text: String, final: Bool) {
        let words = text.trimmingCharacters(in: .whitespaces)
        if final {
            let joined = settled.isEmpty || words.isEmpty ? settled + words : settled + " " + words
            settled = String(joined.suffix(Self.characterLimit))
            volatile = ""
        } else {
            let next = String(words.suffix(Self.characterLimit))
            guard !volatile.utf8.elementsEqual(next.utf8) else { return }
            volatile = next
        }
        if quick == nil { changed?() }
        else if handover != nil, caughtUp { discardQuick() }
    }

    func end() {
        handover?.cancel(); handover = nil
        let needsUpdate = !isEmpty || unavailable != nil
        settled = ""; volatile = ""; quick = nil; unavailable = nil
        if needsUpdate { changed?() }
    }
}

// Hold every accepted lease through session teardown. Buffer ownership also keeps
// queued PCM charged if the framework retains it after teardown has returned.
final class HeldLeases: @unchecked Sendable {
    private nonisolated(unsafe) static var leaseKey: UInt8 = 0
    private let lock = NSLock()
    private var leases: [AudioLease] = []
    func add(_ lease: AudioLease, buffer: AVAudioPCMBuffer) {
        objc_setAssociatedObject(buffer, &Self.leaseKey, lease, .OBJC_ASSOCIATION_RETAIN)
        lock.withLock { leases.append(lease) }
    }
    func clear() { lock.withLock { leases.removeAll() } }
}
