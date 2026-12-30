import Foundation
import CursusCore

// The rule engine supplies the replaced phrase. Never infer it by diffing two
// tentative speech results. Ambiguous locations get plain corrected text.
struct LiveCorrection {
    private var previous: [LiveTranscript.Correction] = []

    mutating func update(_ live: LiveTranscript) -> PopupState.Correction? {
        defer { previous = live.corrections }
        let date = live.dateDisposition != .none
        if date, live.dateDisposition != .resolved || live.corrections.count != 1 { return nil }
        guard let change = live.corrections.last, change.uniqueSource, !previous.contains(change),
              !change.original.isEmpty, !change.replacement.isEmpty,
              change.original.count <= 120, change.replacement.count <= 120 else { return nil }
        let text = live.text
        let options: String.CompareOptions = date ? [.caseInsensitive, .literal] : .literal
        guard let location = text.range(of: change.replacement, options: options),
              text.range(of: change.replacement, options: options.union(.backwards)) == location,
              text[..<location.lowerBound].last.map({ !$0.isLetter && !$0.isNumber }) ?? true,
              text[location.upperBound...].first.map({ !$0.isLetter && !$0.isNumber }) ?? true else { return nil }
        let suffix = text[location.upperBound...]
        guard suffix.count < 100 else { return nil }
        return .init(prefix: String(text[..<location.lowerBound].suffix(240)), removed: change.original,
                     replacement: change.replacement, suffix: String(suffix))
    }
}
