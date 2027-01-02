import Foundation
import CursusCore

enum CleanupStyle: Sendable { case smart, strict }

struct CleanupContext: Sendable {
    var language: String?
    var app: String?
    var bundleID: String?
    var style: CleanupStyle = .smart
    var savedConfiguration: RecoveryConfiguration?
    var vocabulary: Vocabulary?
    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2",
        "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm"]
    static let literalApps: Set<String> = ["com.anthropic.claudefordesktop", "com.t3tools.t3code",
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92"]

    static func style(for id: String?, custom: [String]) -> CleanupStyle {
        guard let id, !terminals.contains(id), !literalApps.contains(id), !custom.contains(id) else { return .strict }
        return .smart
    }

    var spokenBreaks: Bool { !Self.terminals.contains(bundleID ?? "") }
    @MainActor func process(_ raw: String, vocabulary: Vocabulary,
                            optional: (String) async -> CleanupOutcome) async -> CleanupOutcome {
        let decision = TranscriptCleanup.result(raw, vocabulary: vocabulary, language: language, spokenBreaks: spokenBreaks)
        guard decision.dateDisposition == .none, style != .strict, !TranscriptCleanup.isTechnical(raw) else {
            return CleanupOutcome(text: decision.text, model: nil, millis: 0, note: nil)
        }
        return await optional(decision.text)
    }

    func rules(_ raw: String, vocabulary: Vocabulary) -> String {
        TranscriptCleanup.rules(raw, vocabulary: vocabulary, language: language, spokenBreaks: spokenBreaks)
    }
}

struct CleanupOutcome: Equatable {
    let text: String
    let model: String?
    let millis: Int
    let note: String?
}
