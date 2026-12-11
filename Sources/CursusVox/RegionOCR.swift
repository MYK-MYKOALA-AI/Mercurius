import AppKit
import ScreenCaptureKit

extension ScreenOCR {
    // Pin this *before* showing the drag UI. No pixels or AX document content are read here.
    struct RegionAnchor {
        fileprivate let origin: ScreenText.Origin
        let windowID: CGWindowID
        let windowQuartz: CGRect
    }

    // Picker must report its drag in Cocoa global points, and the exact display hosting
    // it. Drag across display/window edges is rejected (not clipped to another source).
    struct RegionPick: Sendable {
        let displayID: CGDirectDisplayID
        let cocoaRect: CGRect
        let cocoaDisplayAtSelection: CGRect
        let quartzDisplayAtSelection: CGRect
    }

    // Converts two coordinate spaces of this same display. An inward whole-point crop
    // avoids rounding outwards into an unselected pixel. Source rectangle stays in
    // display-local points; only output dimensions are scaled into pixels.
    nonisolated static func regionRect(drag: CGRect, cocoaDisplay: CGRect,
                                       quartzDisplay: CGRect, window: CGRect) -> CGRect? {
        func valid(_ r: CGRect) -> Bool {
            [r.minX,r.maxX,r.minY,r.maxY].allSatisfy(\.isFinite) &&
                r.size.width > 0 && r.size.height > 0 && !r.isNull && !r.isInfinite
        }
        guard [drag,cocoaDisplay,quartzDisplay,window].allSatisfy(valid),
              cocoaDisplay.size == quartzDisplay.size, cocoaDisplay.contains(drag) else { return nil }
        let local = CGRect(x: drag.minX - cocoaDisplay.minX, y: cocoaDisplay.maxY - drag.maxY,
                           width: drag.width, height: drag.height)
        let global = local.offsetBy(dx: quartzDisplay.minX, dy: quartzDisplay.minY)
        guard window.contains(global) else { return nil }
        let l = ceil(local.minX), t = ceil(local.minY), r = floor(local.maxX), b = floor(local.maxY)
        guard r > l, b > t else { return nil }
        return CGRect(x: l, y: t, width: r-l, height: b-t)
    }

    @MainActor static func pinForRegion(_ origin: ScreenText.Origin) async -> RegionAnchor? {
        guard CGPreflightScreenCaptureAccess(), await CaptureExecution.allows(origin.observation.permit,
                current: { await ScreenText.isCurrent(origin) }), let box = frame(of: origin.window) else { return nil }
        let options: CGWindowListOption = [.optionOnScreenOnly,.excludeDesktopElements]
        let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String:Any]] ?? []
        let owned = rows.compactMap { row -> Candidate? in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let pid = row[kCGWindowOwnerPID as String] as? Int, pid == Int(origin.pid),
                  let id = row[kCGWindowNumber as String] as? UInt32,
                  let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds == box else { return nil }
            return Candidate(id: id, pid: origin.pid, title: row[kCGWindowName as String] as? String ?? "", frame: bounds)
        }
        guard let id = match(owned, pid: origin.pid, title: origin.title, frame: box) else { return nil }
        return RegionAnchor(origin: origin, windowID: id, windowQuartz: box)
    }

    struct StackingRow {
        let id: CGWindowID?
        let owner: pid_t?
        let bounds: CGRect?
    }

    // Core Graphics optionOnScreenOnly promises FRONT-TO-BACK order. Unknown metadata before
    // the pinned source refuses capture, not just known app windows on layer zero. Record no
    // names, pixels, or frames. Only exact overlay IDs owned by this process may be ignored,
    // and only at mouse-up, before our own nonactivating selector panels have been ordered out.
    nonisolated static func regionUncovered(_ region: CGRect, in rows: [StackingRow],
            source: CGWindowID, pid: pid_t, window: CGRect,
            selectorIDs: Set<CGWindowID>, selectorPID: pid_t) -> Bool {
        func finite(_ r: CGRect) -> Bool {
            [r.origin.x, r.origin.y, r.width, r.height, r.maxX, r.maxY].allSatisfy(\.isFinite) &&
                r.size.width > 0 && r.size.height > 0 && !r.isInfinite && !r.isNull
        }
        guard finite(window), finite(region), window.contains(region), source != kCGNullWindowID else { return false }
        for row in rows {
            guard let id = row.id, id != kCGNullWindowID, let owner = row.owner,
                  let r = row.bounds, finite(r) else { return false }
            if id == source { return owner == pid && r == window }
            if owner == selectorPID && selectorIDs.contains(id) { continue }
            let overlap = region.intersection(r)
            if !overlap.isNull && overlap.width > 0 && overlap.height > 0 { return false }
        }
        return false // the pinned window disappeared or its stacking position is unknown
    }

    @MainActor static func regionVisible(_ anchor: RegionAnchor, pick: RegionPick,
                                        ignoringSelector ids: Set<CGWindowID> = []) -> Bool {
        guard let local = regionRect(drag: pick.cocoaRect, cocoaDisplay: pick.cocoaDisplayAtSelection,
                quartzDisplay: pick.quartzDisplayAtSelection, window: anchor.windowQuartz),
              let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String:Any]]
              else { return false }
        let global = local.offsetBy(dx: pick.quartzDisplayAtSelection.minX, dy: pick.quartzDisplayAtSelection.minY)
        let rows = list.map { row in
            StackingRow(id: row[kCGWindowNumber as String] as? UInt32,
                        owner: row[kCGWindowOwnerPID as String] as? pid_t,
                        bounds: (row[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) })
        }
        return regionUncovered(global, in: rows, source: anchor.windowID, pid: anchor.origin.pid,
            window: anchor.windowQuartz, selectorIDs: ids, selectorPID: ProcessInfo.processInfo.processIdentifier)
    }

    // Repeat the same authority/geometry check at the pasteboard/history commit boundary.
    @MainActor static func regionIsCurrent(_ anchor: RegionAnchor, pick: RegionPick? = nil) async -> Bool {
        let origin = anchor.origin
        guard await CaptureExecution.allows(origin.observation.permit, current: { await ScreenText.isCurrent(origin) }),
              CGPreflightScreenCaptureAccess(), frame(of: origin.window) == anchor.windowQuartz,
              let rows = CGWindowListCopyWindowInfo([.optionIncludingWindow], anchor.windowID) as? [[String:Any]],
              let row = rows.first, row[kCGWindowNumber as String] as? UInt32 == anchor.windowID,
              row[kCGWindowOwnerPID as String] as? Int == Int(origin.pid),
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              CGRect(dictionaryRepresentation: bounds) == anchor.windowQuartz else { return false }
        guard let pick else { return true }
        return regionVisible(anchor, pick: pick) && CGDisplayBounds(pick.displayID) == pick.quartzDisplayAtSelection &&
            NSScreen.screens.contains { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == pick.displayID &&
                    screen.frame == pick.cocoaDisplayAtSelection
            }
    }

    // Strict region-only route: nil on picker dismissal must not fall back to full
    // window OCR or AX text. This function has no storage, pasteboard or network effect.
    @MainActor static func regionText(_ anchor: RegionAnchor, pick: RegionPick?) async -> Result<String, Problem> {
        guard let pick else { return .failure(.cancelled) }
        guard CGPreflightScreenCaptureAccess() else { return .failure(.permission) }
        guard let rect = regionRect(drag: pick.cocoaRect, cocoaDisplay: pick.cocoaDisplayAtSelection,
                quartzDisplay: pick.quartzDisplayAtSelection, window: anchor.windowQuartz) else { return .failure(.cancelled) }

        let origin = anchor.origin
        return await guarded(admitted: { await regionIsCurrent(anchor, pick: pick) }, discover: { () async -> (SCDisplay,SCWindow)? in
            guard let shareable = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let display = shareable.displays.first(where: { $0.displayID == pick.displayID }),
                  display.frame == pick.quartzDisplayAtSelection,
                  let w = shareable.windows.first(where: { $0.windowID == anchor.windowID && $0.owningApplication?.processID == origin.pid }),
                  w.frame == anchor.windowQuartz, w.windowLayer == 0 else { return nil }
            return (display,w)
        }, capture: { pair in
            // Apple's SCStreamConfiguration.sourceRect is ignored for desktopIndependentWindow.
            // Use display-style *allowlisting this single window*, with the selected crop at source.
            let filter = SCContentFilter(display: pair.0, including: [pair.1])
            filter.includeMenuBar = false
            let c = SCStreamConfiguration()
            c.sourceRect = rect; c.includeChildWindows = false; c.showsCursor = false
            c.ignoreShadowsDisplay = true
            let scale = CGFloat(filter.pointPixelScale)
            let width = floor(rect.width * scale), height = floor(rect.height * scale)
            guard scale.isFinite, scale > 0, width >= 1, height >= 1,
                  width <= 8192, height <= 8192, width * height <= 16_777_216 else { return nil }
            c.width = Int(width); c.height = Int(height)
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: c),
                  image.width == c.width, image.height == c.height else { return nil }
            return image
        }, recognize: { (image: CGImage) in
            markdown(lines: await Task.detached(priority: .userInitiated) { recognise(image) }.value)
        })
    }
}
