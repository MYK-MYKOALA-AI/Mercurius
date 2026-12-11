import Foundation

// AppKit global points have y up; AX/Quartz window frames have y down, both about the primary display.
enum TextRegionGeometry {
    static let minimum: CGFloat = 4
    static func usable(_ r: CGRect) -> Bool {
        !r.isNull && !r.isInfinite && [r.origin.x, r.origin.y, r.width, r.height, r.maxX, r.maxY].allSatisfy { $0.isFinite }
            && r.size.width >= minimum && r.size.height >= minimum
    }
    static func globalWindow(_ quartz: CGRect, primaryTop: CGFloat) -> CGRect? {
        guard primaryTop.isFinite, usable(quartz) else { return nil }
        let r = CGRect(x: quartz.minX, y: primaryTop - quartz.maxY, width: quartz.width, height: quartz.height)
        return usable(r) ? r : nil
    }
    static func tile(_ window: CGRect, display: CGRect) -> CGRect? {
        guard usable(window), usable(display) else { return nil }
        let clipped = window.intersection(display)
        return usable(clipped) ? clipped : nil
    }
    // Only an intentional start within this visible tile is admitted. Never select an invisible
    // desktop gap or other monitor when dragging out of the initiating tile.
    static func dragged(from: CGPoint, to: CGPoint, in tile: CGRect) -> CGRect? {
        guard usable(tile), [from.x, from.y, to.x, to.y].allSatisfy({ $0.isFinite }),
              from.x >= tile.minX, from.x <= tile.maxX, from.y >= tile.minY, from.y <= tile.maxY else { return nil }
        let x = min(tile.maxX, max(tile.minX, to.x)), y = min(tile.maxY, max(tile.minY, to.y))
        return CGRect(x: min(from.x, x), y: min(from.y, y), width: abs(x - from.x), height: abs(y - from.y))
    }
    static func windowLocal(_ drag: CGRect, window: CGRect) -> CGRect? {
        guard usable(drag), usable(window), window.contains(drag) else { return nil }
        return CGRect(x: drag.minX - window.minX, y: window.maxY - drag.maxY,
                      width: drag.width, height: drag.height)
    }
}
