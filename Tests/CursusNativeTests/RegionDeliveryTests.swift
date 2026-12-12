import AppKit
import Testing
@testable import CursusVox

@MainActor private final class TestRegionBoard: RegionPasteboard {
    var count = 10
    var text = "previous"
    var samples = 0, clears = 0, writes = 0
    var refusePreparation = false
    var afterClear: (() -> Void)?
    var duringWrite: (() -> Void)?
    var changeCount: Int { samples += 1; return count }
    func copyElsewhere() { count += 1; text = "newer copy" }
    func prepare(_ value: String) -> NSPasteboardItem? {
        refusePreparation ? nil : SystemRegionPasteboard().prepare(value)
    }
    func clearContents() -> Int {
        clears += 1; count += 1; text = ""
        let owner = count
        afterClear?()
        return owner
    }
    func write(_ item: NSPasteboardItem) -> Bool {
        writes += 1
        if let duringWrite { duringWrite(); return false }
        text = item.string(forType: .string) ?? ""
        return true
    }
}

@MainActor @Suite struct RegionDeliveryTests {
    private let text = "selected text"

    @Test func newerCopySurvivesTheWaitForOCR() {
        let board = TestRegionBoard()
        let pending = RegionDelivery(board: board, copy: true, timeout: 20)
        board.copyElsewhere()
        var saved = ""
        let status = pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { saved = $0; return true })
        #expect(saved == text && board.clears == 0 && board.writes == 0)
        #expect(board.text == "newer copy")
        guard case let .failed(message) = status else { Issue.record("Missing copy warning"); return }
        #expect(message.contains("Not copied") && message.contains("Kept 2 words"))
    }

    @Test func unchangedBoardAcceptsExactlyOnePreparedSelection() {
        let board = TestRegionBoard()
        let pending = RegionDelivery(board: board, copy: true, timeout: 20)
        var saved: [String] = []
        let status = pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { saved.append($0); return true })
        #expect(saved == [text] && board.text == text && board.clears == 1 && board.writes == 1)
        #expect(status == .done("Copied 2 words from selected area (OCR)"))
    }

    @Test func offAtEitherEndMeansAppOnly() {
        for start in [false, true] {
            let board = TestRegionBoard()
            let pending = RegionDelivery(board: board, copy: start, timeout: 20)
            var saved = ""
            let status = pending.commit(text, board: board, admitted: { true }, copy: { !start }, keep: { saved = $0; return true })
            #expect(saved == text && board.text == "previous" && board.clears == 0 && board.writes == 0)
            if !start { #expect(board.samples == 0) }
            #expect(status == .done("Kept 2 words from selected area (OCR) in Clipboard"))
        }
    }

    @Test func stagingFailureNeverClearsAnExistingCopy() {
        let board = TestRegionBoard()
        board.refusePreparation = true
        let pending = RegionDelivery(board: board, copy: true, timeout: 20)
        var saved = ""
        let status = pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { saved = $0; return true })
        #expect(saved == text && board.text == "previous" && board.clears == 0 && board.writes == 0)
        guard case .failed = status else { Issue.record("Preparation failure claimed success"); return }
    }

    @Test func newerOwnershipDuringDeliveryNeverTriggersAnotherClear() {
        for step in 0...2 {
            let board = TestRegionBoard()
            let pending = RegionDelivery(board: board, copy: true, timeout: 20)
            if step == 1 { board.afterClear = { [weak board] in board?.copyElsewhere() } }
            if step == 2 { board.duringWrite = { [weak board] in board?.copyElsewhere() } }
            var saved = ""
            let status = pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: {
                saved = $0
                if step == 0 { board.copyElsewhere() }
                return true
            })
            #expect(saved == text && board.text == "newer copy")
            #expect(board.clears == (step == 0 ? 0 : 1) && board.writes == (step == 2 ? 1 : 0))
            guard case .failed = status else { Issue.record("Lost ownership claimed success"); return }
        }
    }

    @Test func lateRecognitionCannotCommitBeforeTheTimeoutTaskRuns() async throws {
        let board = TestRegionBoard()
        let began = ContinuousClock.now
        let pending = RegionDelivery(board: board, copy: true, timeout: 20, now: began)
        var now = began, saves = 0
        let result = await ScreenOCR.guarded(admitted: { true }, discover: { 1 }, capture: { _ in 2 },
            recognize: { _ in now = began.advanced(by: .milliseconds(28_565)); return "selected text" })
        let recognized = try result.get()
        let status = pending.commit(recognized, board: board, admitted: { true }, copy: { true },
                                    keep: { _ in saves += 1; return true }, now: { now })
        #expect(status == RegionDelivery.timeoutStatus)
        #expect(saves == 0 && board.text == "previous" && board.clears == 0 && board.writes == 0)
    }

    @Test func cancellationOrSecureInputPreventsBothStores() async {
        let board = TestRegionBoard()
        let pending = RegionDelivery(board: board, copy: true, timeout: 20)
        var saves = 0
        let denied = pending.commit(text, board: board, admitted: { false }, copy: { true }, keep: { _ in saves += 1; return true })
        let task = Task { @MainActor in
            pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { _ in saves += 1; return true })
        }
        task.cancel()
        let cancelled = await task.value
        #expect(denied == nil && cancelled == nil && saves == 0)
        #expect(board.text == "previous" && board.clears == 0 && board.writes == 0)
    }

    @Test func fullPinnedClipboardDoesNotPromiseASelectionItImmediatelyDrops() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = root.appendingPathComponent("vault")
        let folder = root.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let original = ClipboardStore(root: folder, vault: vault, cap: 1)
        await original.ready()
        let pin = original.add(capture: "existing pin", title: "Pinned", source: nil, url: nil)
        original.setPinned(pin, true)
        await original.settled()

        let store = ClipboardStore(root: folder, vault: vault, cap: 1)
        let retry = "Not kept in Mercurius. Unpin a Clipboard item and retry."
        @MainActor func deliver(_ board: TestRegionBoard, copy: Bool, newer: Bool = false) async -> PillContent? {
            let pending = RegionDelivery(board: board, copy: copy, timeout: 20)
            if newer { board.copyElsewhere() }
            await store.waitForIndex()
            return pending.commit(text, board: board, admitted: { true }, copy: { copy }, keep: store.keepRegion)
        }
        let off = TestRegionBoard()
        let cold = await deliver(off, copy: false)
        await store.settled()
        #expect(cold == .failed(retry))
        #expect(await deliver(off, copy: false) == .failed(retry))
        #expect(off.samples == 0 && off.writes == 0 && off.clears == 0)

        let changed = TestRegionBoard()
        #expect(await deliver(changed, copy: true, newer: true) == .failed("Not copied: your clipboard changed. " + retry))
        #expect(changed.text == "newer copy" && changed.clears == 0 && changed.writes == 0)

        let refused = TestRegionBoard()
        refused.refusePreparation = true
        #expect(await deliver(refused, copy: true) == .failed("Not copied: could not prepare the text. " + retry))
        #expect(refused.text == "previous" && refused.clears == 0 && refused.writes == 0)

        let lost = TestRegionBoard()
        lost.duringWrite = { [weak lost] in lost?.copyElsewhere() }
        let warning = "Not copied: the system clipboard did not keep the text. " + retry
        #expect(await deliver(lost, copy: true) == .failed(warning))
        #expect(lost.text == "newer copy" && lost.clears == 1 && lost.writes == 1)
        let label = NSAttributedString(string: warning, attributes: [.font: RecordingPill.textFont])
        #expect(RecordingPill.firstLines(label).string == warning)

        let permitted = TestRegionBoard()
        #expect(await deliver(permitted, copy: true) == .done("Copied to the system clipboard. Not kept in Mercurius."))
        #expect(permitted.text == text && permitted.writes == 1 && permitted.clears == 1)
        await store.settled()
        #expect(store.items.map(\.id) == [pin] && store.item(pin)?.pinned == true)
        #expect(await store.text(pin) == "existing pin")

        store.setPinned(pin, false)
        #expect(await deliver(off, copy: false) == .done("Kept 2 words from selected area (OCR) in Clipboard"))
        await store.settled()
        let retained = try #require(store.items.first?.id)
        #expect(retained != pin && store.count == 1)
        #expect(await store.text(retained) == text)
    }
}
