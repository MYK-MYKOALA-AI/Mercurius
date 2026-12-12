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
        let status = pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { saved = $0 })
        #expect(saved == text && board.clears == 0 && board.writes == 0)
        #expect(board.text == "newer copy")
        guard case let .failed(message) = status else { Issue.record("Missing copy warning"); return }
        #expect(message.contains("Not copied") && message.contains("Kept 2 words"))
    }

    @Test func unchangedBoardAcceptsExactlyOnePreparedSelection() {
        let board = TestRegionBoard()
        let pending = RegionDelivery(board: board, copy: true, timeout: 20)
        var saved: [String] = []
        let status = pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { saved.append($0) })
        #expect(saved == [text] && board.text == text && board.clears == 1 && board.writes == 1)
        #expect(status == .done("Copied 2 words from selected area (OCR)"))
    }

    @Test func offAtEitherEndMeansAppOnly() {
        for start in [false, true] {
            let board = TestRegionBoard()
            let pending = RegionDelivery(board: board, copy: start, timeout: 20)
            var saved = ""
            let status = pending.commit(text, board: board, admitted: { true }, copy: { !start }, keep: { saved = $0 })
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
        let status = pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { saved = $0 })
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
                                    keep: { _ in saves += 1 }, now: { now })
        #expect(status == RegionDelivery.timeoutStatus)
        #expect(saves == 0 && board.text == "previous" && board.clears == 0 && board.writes == 0)
    }

    @Test func cancellationOrSecureInputPreventsBothStores() async {
        let board = TestRegionBoard()
        let pending = RegionDelivery(board: board, copy: true, timeout: 20)
        var saves = 0
        let denied = pending.commit(text, board: board, admitted: { false }, copy: { true }, keep: { _ in saves += 1 })
        let task = Task { @MainActor in
            pending.commit(text, board: board, admitted: { true }, copy: { true }, keep: { _ in saves += 1 })
        }
        task.cancel()
        let cancelled = await task.value
        #expect(denied == nil && cancelled == nil && saves == 0)
        #expect(board.text == "previous" && board.clears == 0 && board.writes == 0)
    }
}
