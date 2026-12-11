import AppKit

// Deliberately contains no AX / screen-reading API, screenshot, pasteboard or event monitor.
// Own this for the App lifetime; call invalidate() on origin loss, sleep, or permit cancellation.
@MainActor final class TextRegionSelector {
    private var panels: [NSPanel] = []
    private let reply = RegionChoice()
    var isActive: Bool { reply.active != nil }

    // A selector instance belongs to exactly one Fn+T run. Cancellation cannot touch its successor.
    func pick(anchor: ScreenOCR.RegionAnchor) async -> ScreenOCR.RegionPick? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, begin(anchor: anchor, completion: {
                    continuation.resume(returning: $0)
                }) else { continuation.resume(returning: nil); return }
            }
        } onCancel: { Task { @MainActor in self.invalidate() } }
    }

    @discardableResult
    func begin(anchor: ScreenOCR.RegionAnchor, completion: @escaping (ScreenOCR.RegionPick?) -> Void) -> Bool {
        guard !isActive, let primary = NSScreen.screens.first,
              let window = TextRegionGeometry.globalWindow(anchor.windowQuartz, primaryTop: primary.frame.maxY) else { return false }
        let tiles = NSScreen.screens.compactMap { s -> (CGRect, CGRect, CGDirectDisplayID, CGRect)? in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let tile = TextRegionGeometry.tile(window, display: s.visibleFrame) else { return nil }
            let id = CGDirectDisplayID(n.uint32Value)
            return (tile, s.frame, id, CGDisplayBounds(id))
        }
        guard !tiles.isEmpty, let token = reply.begin(completion) else { return false }
        for (tile, frame, displayID, quartz) in tiles {
            let p = RegionPanel(contentRect: tile, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            p.level = .floating; p.isReleasedWhenClosed = false
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
            p.isMovable = false; p.isExcludedFromWindowsMenu = true; p.hidesOnDeactivate = false
            p.becomesKeyOnlyIfNeeded = true; p.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
            let v = RegionView(frame: CGRect(origin: .zero, size: tile.size))
            v.complete = { [weak self] local in
                guard let self, reply.active == token else { return }
                let global = local.offsetBy(dx: tile.minX, dy: tile.minY)
                guard window.contains(global), frame.contains(global) else { invalidate(); return }
                let pick = ScreenOCR.RegionPick(displayID: displayID, cocoaRect: global,
                    cocoaDisplayAtSelection: frame, quartzDisplayAtSelection: quartz)
                let own = Set(panels.compactMap { CGWindowID(exactly: $0.windowNumber) })
                guard ScreenOCR.regionVisible(anchor, pick: pick, ignoringSelector: own) else {
                    invalidate(); return
                }
                finish(pick)
            }
            v.cancel = { [weak self] in guard self?.reply.active == token else { return }; self?.invalidate() }
            p.contentView = v
            p.setFrame(tile, display: false)
            panels.append(p)
        }
        for p in panels { p.orderFrontRegardless() } // never NSApp.activate or makeKey/orderFront
        return true
    }

    func invalidate() {
        guard let id = reply.active, let callback = reply.take(id) else { return }
        let old = panels; panels.removeAll()
        DispatchQueue.main.async { for panel in old { panel.orderOut(nil) }; callback(nil) }
    }
    private func finish(_ selected: ScreenOCR.RegionPick) {
        guard let id = reply.active, !panels.isEmpty else { return }
        for p in panels { p.orderOut(nil) }; panels.removeAll()
        // Escape or an origin change may still revoke a pending successful selection.
        DispatchQueue.main.async { [weak self] in self?.reply.take(id)?(selected) }
    }
}

// One-shot handoff shared by release, cancel, revoke and timeout. The callback is taken before
// closing UI or resuming the waiter. A delayed release from a previous run cannot answer again.
@MainActor final class RegionChoice {
    typealias Reply = (ScreenOCR.RegionPick?) -> Void
    private(set) var active: UUID?
    private var callback: Reply?
    func begin(_ completion: @escaping Reply) -> UUID? {
        guard active == nil else { return nil }
        let id = UUID(); active = id; callback = completion; return id
    }
    func take(_ id: UUID) -> Reply? {
        guard active == id else { return nil }
        active = nil; defer { callback = nil }; return callback
    }
}
@MainActor private final class RegionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
@MainActor private final class RegionView: NSView {
    var complete: ((CGRect) -> Void)?
    var cancel: (() -> Void)?
    private var origin: CGPoint?
    private var selection: CGRect?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { super.resetCursorRects(); addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        origin = bounds.contains(p) ? p : nil; selection = nil; needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let origin else { return }
        selection = TextRegionGeometry.dragged(from: origin, to: convert(event.locationInWindow, from: nil), in: bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard let origin else { cancel?(); return }
        self.origin = nil
        let end = convert(event.locationInWindow, from: nil)
        guard bounds.contains(end), let r = TextRegionGeometry.dragged(from: origin, to: end, in: bounds),
              TextRegionGeometry.usable(r) else { cancel?(); return }
        complete?(r)
    }
    override func rightMouseDown(with event: NSEvent) { cancel?() }
    override func draw(_ dirtyRect: NSRect) {
        let mask = NSBezierPath(rect: bounds); mask.windingRule = .evenOdd
        if let r = selection { mask.append(NSBezierPath(rect: r)) }
        NSColor.black.withAlphaComponent(0.20).setFill(); mask.fill()
        if let r = selection {
            let stroke = NSBezierPath(rect: r); stroke.lineWidth = 3; NSColor.black.setStroke(); stroke.stroke()
            stroke.lineWidth = 1; NSColor.white.setStroke(); stroke.stroke()
        }
    }
}
