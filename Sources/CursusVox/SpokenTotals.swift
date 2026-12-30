import Foundation
import CursusCore

struct SpokenCounts: Equatable {
    var lifetime = 0
    var today = 0
}

// One active recording, one final decision. Count the recogniser's words before
// rules or polish, even when the policy times out waiting for the polish result.
@MainActor final class SpokenTotals {
    private let defaults: UserDefaults
    private var active: (id: UInt64, count: Int)?
    private var lastDecision: UInt64?
    private static let pendingKey = "pendingSpokenCounts"
    private var awaitingCopy: [String: Int]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        awaitingCopy = defaults.dictionary(forKey: Self.pendingKey) as? [String: Int] ?? [:]
        if defaults.object(forKey: "spokenWordsAllTime") == nil {
            defaults.set(max(0, defaults.integer(forKey: "spokenWordsToday")), forKey: "spokenWordsAllTime")
        }
    }

    private static func day(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func snapshot(at date: Date = Date(), calendar: Calendar = .current) -> SpokenCounts {
        let today = defaults.string(forKey: "costDay") == Self.day(date, calendar: calendar)
        return SpokenCounts(lifetime: max(0, defaults.integer(forKey: "spokenWordsAllTime")),
                            today: today ? max(0, defaults.integer(forKey: "spokenWordsToday")) : 0)
    }

    static func wordCount(_ raw: String) -> Int {
        var count = 0
        raw.enumerateSubstrings(in: raw.startIndex..., options: [.byWords, .substringNotRequired]) {
            _, _, _, _ in count += 1
        }
        return count
    }

    func observe(_ event: Event, policy: Policy) {
        guard case let .recognizedSpeech(id, raw, _, _, _) = event,
              policy.activeGeneration == id, policy.state == .finalizing,
              raw.utf8.count <= Policy.textLimit else { return }
        recognized(id, raw: raw)
    }

    func recognized(_ generation: UInt64, raw: String) {
        guard lastDecision.map({ generation > $0 }) ?? true,
              active.map({ generation > $0.id }) ?? true else { return }
        active = (generation, Self.wordCount(raw))
    }

    func decided(_ generation: UInt64, outcomes: [Outcome], permitted: Bool, row: UUID?,
                 at date: Date = Date(), calendar: Calendar = .current) {
        guard let recording = active, recording.id == generation else { return }
        active = nil
        lastDecision = generation
        guard permitted, recording.count > 0 else { return }
        let success: [Outcome] = [.copied, .insertedConfirmed, .insertedUnconfirmed, .pasteSentUnconfirmed, .pasteConfirmed]
        if outcomes.contains(where: success.contains) {
            add(recording.count, at: date, calendar: calendar)
        } else if let row {
            awaitCopy(row, count: recording.count)
        }
    }

    // A recovered recording is offered in the list. Saving it alone is not
    // delivery. Persist only its row ID and count until the first verified copy.
    func awaitCopy(_ id: UUID, count: Int) {
        guard count > 0 else { return }
        awaitingCopy[id.uuidString] = count
        defaults.set(awaitingCopy, forKey: Self.pendingKey)
    }

    func copied(_ id: UUID, at date: Date = Date(), calendar: Calendar = .current) {
        guard let count = awaitingCopy.removeValue(forKey: id.uuidString), count > 0 else { return }
        add(count, at: date, calendar: calendar)
        defaults.set(awaitingCopy, forKey: Self.pendingKey)
    }

    func retainPending(in history: [DictationItem]) {
        guard !awaitingCopy.isEmpty else { return }
        let kept = Set(history.map { $0.id.uuidString })
        let remaining = awaitingCopy.filter { kept.contains($0.key) }
        guard remaining.count != awaitingCopy.count else { return }
        awaitingCopy = remaining
        defaults.set(remaining, forKey: Self.pendingKey)
    }

    private func add(_ count: Int, at date: Date, calendar: Calendar) {
        let previous = snapshot(at: date, calendar: calendar)
        func plus(_ old: Int) -> Int { old > Int.max - count ? Int.max : old + count }
        defaults.set(plus(previous.lifetime), forKey: "spokenWordsAllTime")
        defaults.set(plus(previous.today), forKey: "spokenWordsToday")
        defaults.set(Self.day(date, calendar: calendar), forKey: "costDay")
    }
}
