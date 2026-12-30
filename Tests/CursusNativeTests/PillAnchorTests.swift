import AppKit
import Testing
import CursusCore
@testable import CursusVox

// Synthetic coordinates only. Never inspect a real editor or sample its contents.
private let area = NSRect(x: 0, y: 30, width: 1440, height: 840)   // visibleFrame: Dock below, menu bar above
private let size = NSSize(width: 380, height: 106)

private func safeOrigin(for size: NSSize, anchor: NSRect?, area: NSRect) -> NSPoint? {
    PillPlacement(caret: anchor).frame(size: size, areas: [area], pointer: CGPoint(x: -200, y: -200))?.origin
}

@Test func withNoCaretThePopupKeepsTheBottomComposerClear() {
    #expect(safeOrigin(for: size, anchor: nil, area: area) == NSPoint(x: 530, y: 750))
}

@Test func aKnownCaretLineHasRoomForTheWholeShellAndShadow() throws {
    let line = NSRect(x: 700, y: 600, width: 2, height: 18)
    let origin = try #require(safeOrigin(for: size, anchor: line, area: area))
    #expect(origin.y + size.height <= line.minY - PillPlacement.lineGap - 8)
    #expect(area.contains(NSRect(origin: origin, size: size)))
    let bottom = NSRect(x: 700, y: 60, width: 2, height: 18)
    let above = try #require(safeOrigin(for: size, anchor: bottom, area: area))
    #expect(above.y >= bottom.maxY + PillPlacement.lineGap + 8)
}

@Test func aCaretOutOfSightAlsoKeepsTheBottomComposerClear() {
    let offscreen = NSRect(x: 700, y: -400, width: 2, height: 18)
    #expect(safeOrigin(for: size, anchor: offscreen, area: area) == safeOrigin(for: size, anchor: nil, area: area))
}

@Test func impossibleKnownPlacementSuppressesRatherThanOverlaps() {
    let tall = NSRect(x: 700, y: 80, width: 2, height: 740)
    #expect(safeOrigin(for: size, anchor: tall, area: area) == nil)
    #expect(safeOrigin(for: NSSize(width: 2000, height: 108), anchor: nil, area: area) == nil)
    #expect(safeOrigin(for: NSSize(width: 416, height: 108), anchor: nil, area: NSRect(x: 0, y: 0, width: 432, height: 124)) == nil)
    let exact = NSRect(x: 0, y: 0, width: 444, height: 136)
    let ribbon = NSSize(width: 416, height: 108)
    #expect(safeOrigin(for: ribbon, anchor: nil, area: exact) == NSPoint(x: 14, y: 14))
    #expect(safeOrigin(for: ribbon, anchor: NSRect(x: 100, y: -100, width: 1, height: 18), area: exact) == NSPoint(x: 14, y: 14))
    let zeroWidthCaret = NSRect(x: 700, y: 600, width: 0, height: 18)
    #expect(safeOrigin(for: size, anchor: zeroWidthCaret, area: area)?.y == 600 - PillPlacement.lineGap - 14 - size.height)
}

@Test func theFullPopupStaysOnScreenAtBothEdges() throws {
    for x in [4.0, 1436.0] {
        let point = try #require(safeOrigin(for: size, anchor: NSRect(x: x, y: 600, width: 2, height: 18), area: area))
        let rect = NSRect(origin: point, size: size)
        #expect(rect.minX >= area.minX + 8 && rect.maxX <= area.maxX - 8)
    }
}

@Test func axRectanglesFlipToCocoa() {
    // AX: 100 pt down from the top of a 900 pt primary display, 18 pt tall.
    #expect(PillPlacement(caret: CGRect(x: 50, y: 100, width: 2, height: 18)).cocoa(primaryTop: 900).caret
        == NSRect(x: 50, y: 782, width: 2, height: 18))
}

@MainActor @Test func anAnchoredPopupMovesAndHidingForgetsTheCaret() async {
    let pill = RecordingPill()
    pill.reduceMotion = { true }
    let line = NSRect(x: 700, y: 600, width: 2, height: 18)
    pill.placementSource = { PillPlacement(caret: line) }
    pill.visibleAreas = { [area] }
    pill.pointer = { .zero }
    pill.show(.listening, now: 0)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    #expect(pill.placement?.caret == line)
    let capsuleBottom = pill.panel.frame.minY + pill.capsuleFrame.minY
    #expect(pill.panel.frame.maxY <= line.minY - PillPlacement.lineGap)
    // Words appear and the popup grows, but the capsule stays where it was (no jump).
    pill.preview(settled: String(repeating: "more words ", count: 30), volatile: "now")
    #expect(pill.panel.frame.minY + pill.capsuleFrame.minY == capsuleBottom)
    #expect(pill.panel.frame.height <= RecordingPill.tallest)
    #expect(pill.panel.frame.maxY <= line.minY - PillPlacement.lineGap)
    pill.show(.transcribing, now: 0.1)
    #expect(pill.panel.frame.minY + pill.capsuleFrame.minY == capsuleBottom)
    #expect(pill.panel.frame.height <= RecordingPill.tallest)
    pill.hide()
    #expect(pill.placement == nil)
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

@Test func bottomComposerAndPointerRemainClearEvenWithNoCaret() throws {
    let box = CGRect(x: 290, y: 36, width: 860, height: 140)
    let caret = CGRect(x: 1120, y: 75, width: 0, height: 18)
    let mouse = CGPoint(x: 715, y: 72)
    for placement in [PillPlacement(), PillPlacement(editor: box), PillPlacement(caret: caret, editor: box)] {
        for height in [108.0, 148.0] {
            let panel = try #require(placement.frame(size: CGSize(width: 416, height: height), areas: [area], pointer: mouse))
            #expect(!panel.intersects(box.insetBy(dx: -25, dy: -25)))
            #expect(!panel.insetBy(dx: -47, dy: -47).contains(mouse))
            #expect(area.insetBy(dx: 14, dy: 14).contains(panel))
        }
    }
}

@Test func displayEdgesPointerChangesAndFullHeightEditors() throws {
    let left = CGRect(x: -1024, y: -300, width: 1024, height: 740)
    let upper = CGRect(x: 0, y: 900, width: 1280, height: 720)
    let areas = [area, left, upper]
    for screen in areas {
        for x in [screen.minX, screen.midX, screen.maxX - 1] {
            for y in [screen.minY, screen.midY, screen.maxY - 20] {
                let caret = CGRect(x: x, y: y, width: 0, height: 18)
                let box = CGRect(x: x - 60, y: y - 70, width: 120, height: 154)
                let placement = PillPlacement(caret: caret, editor: box)
                let first = try #require(placement.frame(size: size, areas: areas, pointer: .zero))
                let mouse = CGPoint(x: first.midX, y: first.midY)
                let second = try #require(placement.frame(size: size, areas: areas, pointer: mouse, previous: first))
                #expect(second == first && screen.insetBy(dx: 14, dy: 14).contains(second))
                #expect(!second.intersects(box))
            }
        }
    }
    let covered = PillPlacement(editor: area)
    #expect(covered.frame(size: size, areas: [area, left], pointer: .zero) == nil)
    #expect(PillPlacement().frame(size: size, areas: [], pointer: .zero) == nil)
}

// The common full-screen case: nothing but editor. The popup keeps to the edge away from the typing line.
@Test func aMaximisedEditorShowsThePopupAwayFromTheTypingLine() throws {
    for screen in [CGRect(x: 0, y: 30, width: 1440, height: 840), CGRect(x: 0, y: 30, width: 1728, height: 1055),
                   CGRect(x: 0, y: 30, width: 2560, height: 1380)] {
        var shown: CGRect?
        for y in stride(from: screen.minY, through: screen.maxY - 18, by: 9) {
            let caret = CGRect(x: screen.midX, y: y, width: 0, height: 18)
            let placement = PillPlacement(caret: caret, editor: screen)
            let frame = try #require(placement.frame(size: size, areas: [screen], pointer: .zero, previous: shown))
            #expect(screen.contains(frame))
            #expect(frame.minY >= caret.maxY + PillPlacement.lineGap || frame.maxY <= caret.minY - PillPlacement.lineGap)
            shown = frame
        }
    }
    #expect(PillPlacement(editor: area).frame(size: size, areas: [area], pointer: .zero) == nil)
}

@MainActor @Test func pointerIgnoredAndFieldRecheckedAcrossEveryStateWithoutInvokingAnAction() async throws {
    let pill = RecordingPill()
    defer { pill.hide() }
    var mouse = CGPoint.zero, field = CGRect(x: 310, y: 34, width: 800, height: 145)
    var presses = 0, probes = 0
    pill.clicked = { presses += 1 }
    pill.visibleAreas = { [area] }; pill.pointer = { mouse }
    pill.placementSource = { probes += 1; return PillPlacement(editor: field) }
    pill.reduceMotion = { true }
    let long = String(repeating: "Long warning for the editor. ", count: 9)
    let states: [PillContent] = [.starting, .listening, .transcribing, .busy("Checking…"),
        .done(long), .delivered(status: long, transcript: "Synthetic"), .failed(long),
        .blockedDelivery(recoveryGeneration: 7, controllerGeneration: 8)]
    for (index, state) in states.enumerated() {
        let now = Double(index)
        pill.show(state, now: now)
        if state == .listening { pill.preview(settled: long, volatile: "preview") }
        for _ in 0..<100 where pill.placement == nil { await Task.yield() }
        try #require(pill.placement?.editor == field)
        let original = pill.panel.frame
        #expect(!original.intersects(field) && original.size == pill.capsuleFrame.size)
        #expect(pill.capsuleFrame.contains(pill.mascotFrame))
        mouse = CGPoint(x: original.midX, y: original.midY)
        pill.animationFrame(now: now + 0.03)
        #expect(pill.panel.frame == original && !pill.panel.frame.intersects(field))
        let count = probes
        for _ in 0..<10 { pill.tick(now: now + 0.04) }
        #expect(count == probes)
    }
    #expect(presses == 0 && !PillDisplay.blockedMessage.contains("Click"))
    #expect(PillDisplay.blockedMessage.contains("Activity") && !PillDisplay.blockedMessage.contains("Clipboard"))
    field = area
    pill.tick(now: 7.2)
    for _ in 0..<100 where pill.placement?.editor != area { await Task.yield() }
    #expect(!pill.panel.isVisible && pill.content == states.last && !pill.isAnimating)
    field = CGRect(x: 120, y: 500, width: 1020, height: 210)
    pill.tick(now: 7.4)
    for _ in 0..<100 where pill.placement?.editor != field { await Task.yield() }
    #expect(pill.panel.isVisible && !pill.panel.frame.intersects(field) && presses == 0)
    pill.hide()
    let stopped = probes
    pill.tick(now: 9)
    await Task.yield()
    #expect(probes == stopped && !pill.panel.isVisible && pill.placement == nil)
}

@MainActor @Test func geometryReplyAfterHideCannotRestoreAStalePanel() async throws {
    let pill = RecordingPill()
    var reply: CheckedContinuation<PillPlacement?, Never>?
    pill.placementSource = { await withCheckedContinuation { reply = $0 } }
    pill.show(.listening, now: 0)
    for _ in 0..<100 where reply == nil { await Task.yield() }
    let pending = try #require(reply)
    #expect(!pill.panel.isVisible)
    pill.hide()
    pending.resume(returning: PillPlacement(editor: area))
    await Task.yield()
    #expect(!pill.panel.isVisible && pill.placement == nil && pill.content == nil)
}

@MainActor @Test func placementRequiresFreshForegroundEvidenceEvenWithoutAnEditor() {
    let cache = FocusCache()
    let target = Destination(process: "app", window: NativeTargets.appLevelElement,
        element: NativeTargets.appLevelElement, classification: .normal, enabled: true,
        editable: true, route: .qualifiedClipboard)
    func current(_ t: TimeInterval, _ app: String = "app", secure: Bool = false) -> Destination? {
        cache.placementTarget(at: t, secureInput: secure, foreground: app)
    }
    #expect(current(10) == nil)
    cache.update(Context(destination: nil), at: 10)
    #expect(current(10) == nil)
    cache.update(Context(destination: target), at: 10)
    #expect(current(10.1) == target && current(10.1, "other") == nil)
    #expect(current(10.1, secure: true) == nil && current(10.31) == nil && current(9) == nil)
    cache.invalidate()
    #expect(current(10.1) == nil)
}

@MainActor @Test func staleFrameAndPendingSwitchCannotShowATopFallback() async throws {
    let pill = RecordingPill()
    defer { pill.hide() }
    var clock = ContinuousClock.now
    pill.placementClock = { clock }
    pill.reduceMotion = { true }
    pill.visibleAreas = { [area] }; pill.pointer = { .zero }
    pill.placementSource = { PillPlacement() }
    pill.show(.listening, now: 0)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    try #require(pill.panel.isVisible)
    let topEditor = pill.panel.frame
    clock = clock.advanced(by: .milliseconds(300))
    pill.animationFrame(now: 0.01) // tick stalled
    #expect(!pill.panel.isVisible && pill.placement == nil)
    var reply: CheckedContinuation<PillPlacement?, Never>?
    pill.placementSource = { await withCheckedContinuation { reply = $0 } }
    pill.tick(now: 1)
    for _ in 0..<100 where reply == nil { await Task.yield() }
    let pending = try #require(reply)
    pill.invalidatePlacement()
    pill.placementSource = { nil }
    pill.show(.listening, now: 1.1)
    pending.resume(returning: PillPlacement())
    for _ in 0..<10 { await Task.yield(); #expect(!pill.panel.isVisible && pill.placement == nil) }
    pill.placementSource = { PillPlacement(editor: topEditor) }
    pill.tick(now: 1.3)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    #expect(pill.panel.isVisible && !pill.panel.frame.intersects(topEditor))
    pill.reattach()
    #expect(!pill.panel.isVisible && pill.placement == nil)
}

@MainActor @Test func finalizingWaitsForStablePlacementAfterAnInterruption() async throws {
    let pill = RecordingPill()
    defer { pill.hide() }
    var orders = 0
    pill.orderPanel = { _ in orders += 1 } // Never put a window on the desktop.
    pill.visibleAreas = { [area] }
    pill.pointer = { .zero }
    pill.reduceMotion = { true }
    var clock = ContinuousClock.now
    pill.placementClock = { clock }
    pill.placementSource = { PillPlacement() }
    pill.show(.transcribing, now: 0)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    try #require(orders == 1)
    for i in 1...3 {
        pill.invalidatePlacement()
        clock += .milliseconds(180)
        pill.tick(now: Double(i))
        for _ in 0..<100 where pill.placement == nil { await Task.yield() }
        try #require(pill.placement != nil)
        pill.tick(now: Double(i) + 0.04)
        #expect(orders == 1)
    }
    clock += .milliseconds(180)
    pill.tick(now: 4)
    for _ in 0..<100 where orders == 1 { await Task.yield() }
    #expect(orders == 2)
    #expect(pill.panel.alphaValue == 1)
}

@MainActor @Test func finalizingWaitsForStablePlacementDespitePointerMotion() async throws {
    let pill = RecordingPill()
    defer { pill.hide() }
    var orders = 0, clock = ContinuousClock.now
    var mouse = CGPoint.zero
    pill.orderPanel = { _ in orders += 1 }
    pill.visibleAreas = { [area] }
    pill.pointer = { mouse }
    pill.reduceMotion = { true }
    pill.placementClock = { clock }
    pill.placementSource = { PillPlacement() }
    pill.show(.transcribing, now: 0)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    try #require(orders == 1)
    let previous = pill.panel.frame
    pill.invalidatePlacement()
    clock += .milliseconds(170)
    pill.tick(now: 1)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    try #require(orders == 1)
    pill.placementSource = {
        mouse = CGPoint(x: previous.midX, y: previous.midY)
        return PillPlacement()
    }
    clock += .milliseconds(170)
    pill.tick(now: 2)
    for _ in 0..<100 where orders == 1 { await Task.yield() }
    #expect(orders == 2)
    #expect(pill.panel.frame == previous)
}

@MainActor @Test func stationaryPreviewUpdatesWhileSpeakingAndYieldsToTheEditor() async throws {
    let pill = RecordingPill()
    defer { pill.hide() }
    pill.orderPanel = { _ in } // No windows on the desktop.
    let other = area.offsetBy(dx: area.width, dy: 0)
    var reads = 0
    var clock = ContinuousClock.now
    pill.placementClock = { clock }
    pill.visibleAreas = { [area, other] }
    pill.pointer = { reads += 1; return CGPoint(x: area.midX, y: area.midY) }
    pill.placementSource = { PillPlacement() }
    pill.reduceMotion = { true }
    pill.show(.listening, now: 0)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    try #require(pill.placement != nil)
    let initial = pill.panel.frame
    try #require(area.contains(initial))
    pill.pointer = { reads += 1; return CGPoint(x: initial.midX, y: initial.midY) }
    pill.preview(settled: "", volatile: "The garden")
    #expect(pill.shownPreview == "The garden")
    #expect(pill.panel.frame == initial)
    pill.pointer = { reads += 1; return CGPoint(x: other.midX, y: other.midY) }
    pill.preview(settled: "The garden", volatile: "gate is blue")
    #expect(pill.shownPreview == "The garden gate is blue")
    #expect(pill.panel.frame == initial)
    pill.show(.listening, now: 0.1)
    #expect(pill.panel.frame == initial && reads == 1)
    pill.placementSource = { PillPlacement(editor: initial) }
    clock += .milliseconds(160)
    pill.tick(now: 0.16)
    for _ in 0..<100 where pill.placement?.editor == nil { await Task.yield() }
    try #require(pill.placement?.editor == initial)
    #expect(!pill.panel.frame.intersects(initial) && area.contains(pill.panel.frame))
    #expect(pill.shownPreview == "The garden gate is blue")
    let moved = pill.panel.frame
    pill.preview(settled: String(repeating: "garden gate ", count: 20), volatile: "still blue")
    #expect(pill.shownPreview.hasSuffix("still blue") && pill.panel.frame == moved)
    pill.show(.transcribing, now: 0.2)
    #expect(pill.shownPreview.isEmpty && pill.panel.frame == moved)
    pill.hide()
    pill.placementSource = { PillPlacement() }
    pill.show(.starting, now: 1)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    #expect(other.contains(pill.panel.frame) && reads == 2)
}

@MainActor @Test func resultRefreshKeepsOnlyTheSameSafePlacement() async throws {
    let pill = RecordingPill()
    defer { pill.hide() }
    pill.orderPanel = { _ in } // Offscreen. Observe the decision to show rather than window ordering.
    pill.reduceMotion = { true }
    pill.visibleAreas = { [area] }
    pill.pointer = { .zero }
    let clock = ContinuousClock.now
    pill.placementClock = { clock }
    var target = Destination(process: "fixture", window: "one", element: "field", classification: .normal,
                             enabled: true, editable: true, route: .qualifiedClipboard)
    pill.placementTarget = { target }
    var reads = 0
    pill.placementSource = { reads += 1; return PillPlacement() }
    pill.show(.transcribing, now: 0)
    for _ in 0..<100 where reads == 0 { await Task.yield() }
    try #require(pill.placement != nil)
    var sequence = [pill.placementAvailable]
    for (i, status) in ["Paste sent", "Inserted"].enumerated() {
        pill.show(.delivered(status: status, transcript: "Test message"), now: Double(i + 1) / 10)
        sequence.append(pill.placementAvailable)
        for _ in 0..<100 where reads < i + 2 { await Task.yield() }
        sequence.append(pill.placementAvailable)
    }
    print("Result placement sequence", sequence)
    #expect(sequence == [true, true, true, true, true])
    #expect(reads == 3)
    target.process = "other"
    pill.show(.done("Other app"), now: 0.3)
    #expect(!pill.placementAvailable)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    try #require(pill.placementAvailable)
    pill.placementTarget = { nil } // Password or stale focus.
    pill.placementSource = { reads += 1; return nil }
    pill.show(.done("Secure"), now: 0.4)
    #expect(!pill.placementAvailable)
    for _ in 0..<100 where reads < 5 { await Task.yield() }
    try #require(reads == 5 && !pill.placementAvailable)
    pill.placementTarget = { target }
    pill.placementSource = { PillPlacement() }
    pill.tick(now: 0.6)
    for _ in 0..<100 where pill.placement == nil { await Task.yield() }
    try #require(pill.placementAvailable)
    pill.visibleAreas = { [] }
    pill.show(.done("No safe frame"), now: 0.7)
    #expect(!pill.placementAvailable)
}
