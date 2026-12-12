import AppKit
import CursusCore

// Fn+T must not read the previous clipboard. Prepare our item in private first.
@MainActor protocol RegionPasteboard {
    var changeCount: Int { get }
    func prepare(_ text: String) -> NSPasteboardItem?
    func clearContents() -> Int
    func write(_ item: NSPasteboardItem) -> Bool
}

@MainActor struct SystemRegionPasteboard: RegionPasteboard {
    var changeCount: Int { NSPasteboard.general.changeCount }
    func prepare(_ text: String) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string), item.string(forType: .string) == text else { return nil }
        return item
    }
    func clearContents() -> Int { NSPasteboard.general.clearContents() }
    func write(_ item: NSPasteboardItem) -> Bool { NSPasteboard.general.writeObjects([item]) }
}

extension ClipboardStore {
    // add returns an ID even when every older row is pinned and the new row is evicted.
    func keepRegion(_ text: String) -> Bool {
        let now = Date()
        let id = add(capture: text, title: "Selected area", source: "On-device OCR", url: nil, now: now)
        return retained(id, now: now)
    }
}

@MainActor struct RegionDelivery {
    static let timeoutStatus = PillContent.failed("Region capture timed out. Press the shortcut and drag again.")
    let deadline: ContinuousClock.Instant
    private let expected: Int?

    init(board: any RegionPasteboard, copy: Bool, timeout: TimeInterval, now: ContinuousClock.Instant = .now) {
        deadline = now.advanced(by: .seconds(timeout))
        expected = copy ? board.changeCount : nil
    }

    // No actor hop after the final source-window check. The deadline task may not
    // have run yet if OCR and its timeout both resumed on a busy main thread.
    func commit(_ text: String, board: any RegionPasteboard, admitted: () -> Bool, copy: () -> Bool,
                keep: (String) -> Bool, now: () -> ContinuousClock.Instant = { .now }) -> PillContent? {
        guard !Task.isCancelled, admitted() else { return nil }
        guard now() < deadline else { return Self.timeoutStatus }
        let kept = ClipDraft.prefix(text, bytes: ClipboardStore.textLimit)
        guard !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("No text found in the selected area.")
        }
        let wantsCopy = expected != nil && copy()
        let item = wantsCopy ? board.prepare(text) : nil
        guard !Task.isCancelled, admitted() else { return nil }
        guard now() < deadline else { return Self.timeoutStatus }
        let retained = keep(kept)
        func status(copied: Bool = false, problem: String? = nil) -> PillContent {
            if !retained {
                if copied { return .done("Copied to the system clipboard. Not kept in Mercurius.") }
                let warning = problem.map { "Not copied: \($0). " } ?? ""
                return .failed(warning + "Not kept in Mercurius. Unpin a Clipboard item and retry.")
            }
            return Application.captureStatus(words: text.split(whereSeparator: \.isWhitespace).count,
                from: "selected area (OCR)", copied: copied, copyProblem: problem,
                kept: kept, whole: text, thin: false, leftBehind: nil)
        }
        guard wantsCopy, let expected, copy() else { return status() }
        guard let item else { return status(problem: "could not prepare the text") }
        guard !Task.isCancelled, admitted(), now() < deadline else { return status(problem: "capture ended") }
        guard board.changeCount == expected else { return status(problem: "your clipboard changed") }
        // macOS has no atomic compare-and-swap. Never retry or restore over an
        // intervening copy, including when writing the prepared item fails.
        let owned = board.clearContents()
        guard board.changeCount == owned, board.write(item), board.changeCount == owned else {
            return status(problem: "the system clipboard did not keep the text")
        }
        return status(copied: true)
    }
}
