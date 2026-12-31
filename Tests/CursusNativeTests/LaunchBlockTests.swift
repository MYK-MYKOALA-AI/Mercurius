import Foundation
import Testing
@testable import CursusVox

@Test func onlyAnInstalledSingleCopyStarts() {
    let now = Date(timeIntervalSinceReferenceDate: 1_000)
    #expect(LaunchBlock.find(readOnly: false, launched: now, others: []) == nil)
    #expect(LaunchBlock.find(readOnly: true, launched: now, others: []) == .notInstalled)
    #expect(LaunchBlock.find(readOnly: false, launched: now, others: [now - 60]) == .otherCopy)
    #expect(LaunchBlock.find(readOnly: false, launched: now, others: [nil]) == .otherCopy)
}

@Test func twoCopiesOpenedTogetherLeaveOneRunning() {
    let first = Date(timeIntervalSinceReferenceDate: 1_000), second = first + 0.2
    #expect(LaunchBlock.find(readOnly: false, launched: first, others: [second]) == nil)
    #expect(LaunchBlock.find(readOnly: false, launched: second, others: [first]) == .otherCopy)
}
