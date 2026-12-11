import AppKit
import Testing
@testable import CursusVox

// The popup sits beside the text cursor.
private let area = NSRect(x: 0, y: 30, width: 1440, height: 840)   // visibleFrame: Dock below, menu bar above
private let size = NSSize(width: 380, height: 106)

@Test func withNoCaretThePopupSitsBottomCentre() {
    #expect(RecordingPill.safeOrigin(for: size, anchor: nil, area: area) == NSPoint(x: 530, y: 48))
}

@Test func aKnownCaretLineHasRoomForTheWholeShellAndShadow() throws {
    let line = NSRect(x: 700, y: 600, width: 2, height: 18)
    let origin = try #require(RecordingPill.safeOrigin(for: size, anchor: line, area: area))
    #expect(origin.y + size.height <= line.minY - RecordingPill.anchorGap - 8)
    #expect(area.contains(NSRect(origin: origin, size: size)))
    let bottom = NSRect(x: 700, y: 60, width: 2, height: 18)
    let above = try #require(RecordingPill.safeOrigin(for: size, anchor: bottom, area: area))
    #expect(above.y >= bottom.maxY + RecordingPill.anchorGap + 8)
}

@Test func aCaretOutOfSightFallsBackToBottomCentre() {
    let offscreen = NSRect(x: 700, y: -400, width: 2, height: 18)
    #expect(RecordingPill.safeOrigin(for: size, anchor: offscreen, area: area) == RecordingPill.safeOrigin(for: size, anchor: nil, area: area))
}

@Test func impossibleKnownPlacementSuppressesRatherThanOverlaps() {
    let tall = NSRect(x: 700, y: 80, width: 2, height: 740)
    #expect(RecordingPill.safeOrigin(for: size, anchor: tall, area: area) == nil)
    #expect(RecordingPill.safeOrigin(for: NSSize(width: 2000, height: 108), anchor: nil, area: area) == nil)
    #expect(RecordingPill.safeOrigin(for: NSSize(width: 416, height: 108), anchor: nil, area: NSRect(x: 0, y: 0, width: 432, height: 124)) == nil)
    let exact = NSRect(x: 0, y: 0, width: 444, height: 136)
    let ribbon = NSSize(width: 416, height: 108)
    #expect(RecordingPill.safeOrigin(for: ribbon, anchor: nil, area: exact) == NSPoint(x: 14, y: 14))
    #expect(RecordingPill.safeOrigin(for: ribbon, anchor: NSRect(x: 100, y: -100, width: 1, height: 18), area: exact) == NSPoint(x: 14, y: 14))
    let zeroWidthCaret = NSRect(x: 700, y: 600, width: 0, height: 18)
    #expect(RecordingPill.safeOrigin(for: size, anchor: zeroWidthCaret, area: area)?.y == 600 - RecordingPill.anchorGap - 14 - size.height)
}

@Test func theFullPopupStaysOnScreenAtBothEdges() throws {
    for x in [4.0, 1436.0] {
        let point = try #require(RecordingPill.safeOrigin(for: size, anchor: NSRect(x: x, y: 600, width: 2, height: 18), area: area))
        let rect = NSRect(origin: point, size: size)
        #expect(rect.minX >= area.minX + 8 && rect.maxX <= area.maxX - 8)
    }
}

@Test func axRectanglesFlipToCocoa() {
    // AX: 100 pt down from the top of a 900 pt primary display, 18 pt tall.
    #expect(RecordingPill.cocoaRect(fromAX: CGRect(x: 50, y: 100, width: 2, height: 18), primaryTop: 900)
        == NSRect(x: 50, y: 782, width: 2, height: 18))
}

@MainActor @Test func anAnchoredPopupMovesAndHidingForgetsTheCaret() {
    let pill = RecordingPill()
    pill.reduceMotion = { true }
    pill.show(.listening, now: 0)
    let line = NSRect(x: 700, y: 600, width: 2, height: 18)
    pill.anchor = line
    let capsuleBottom = pill.panel.frame.minY + pill.capsuleFrame.minY
    #expect(pill.panel.frame.maxY <= line.minY - RecordingPill.anchorGap)
    // Words appear and the popup grows, but the capsule stays where it was (no jump).
    pill.preview(settled: String(repeating: "more words ", count: 30), volatile: "now")
    #expect(pill.panel.frame.minY + pill.capsuleFrame.minY == capsuleBottom)
    #expect(pill.panel.frame.height <= RecordingPill.tallest)
    #expect(pill.panel.frame.maxY <= line.minY - RecordingPill.anchorGap)
    pill.show(.transcribing, now: 1)
    #expect(pill.panel.frame.minY + pill.capsuleFrame.minY == capsuleBottom)
    #expect(pill.panel.frame.height <= RecordingPill.tallest)
    pill.hide()
    #expect(pill.anchor == nil)
}

@MainActor @Test func thinkingMovesOnlyWithMotion() {
    let pill = RecordingPill()
    pill.reduceMotion = { false }
    pill.show(.listening, now: 0)
    pill.show(.transcribing, now: 1)
    #expect(pill.matrixProcessing && !pill.thinkingCloudVisible && !pill.shimmering)
    pill.show(.busy("Clipping page…"), now: 2)   // no confetti on screen
    #expect(!pill.thinkingCloudVisible && !pill.shimmering)
    pill.hide()
}
