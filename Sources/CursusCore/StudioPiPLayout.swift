import Foundation
import CoreGraphics

public struct StudioFrameMapping: Equatable, Sendable {
    public let sourceRect: CGRect
    public let destinationRect: CGRect
}

/// All rectangles here use a top-left origin, with the camera already oriented
/// for display. Coordinates refer to encoded pixels unless a preview is named.
public enum StudioPiPLayout {
    static func valid(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }
    /// One 4:3 tile: 28% of width, capped at 36% of height, 2% short-edge inset.
    /// x,y each span [0,1] across the remaining travel, not the canvas itself.
    public static func overlayRect(placement: StudioPiPPlacement, canvas: CGSize) -> CGRect? {
        guard valid(canvas) else { return nil }
        let pad = min(canvas.width, canvas.height) * 0.02
        let w = min(canvas.width * 0.28, canvas.height * 0.48), h = w * 0.75
        return CGRect(x: pad + (canvas.width - 2 * pad - w) * CGFloat(placement.x),
                      y: pad + (canvas.height - 2 * pad - h) * CGFloat(placement.y),
                      width: w, height: h)
    }
    /// For Core Image or another bottom-left coordinate system. Apply only once.
    public static func bottomLeftRect(_ topLeft: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: topLeft.minX, y: height - topLeft.maxY, width: topLeft.width, height: topLeft.height)
    }
    public static func centerCrop(source: CGSize, into destination: CGSize) -> CGRect? {
        guard valid(source), valid(destination) else { return nil }
        let ratio = destination.width / destination.height
        let width = min(source.width, source.height * ratio), height = width / ratio
        return CGRect(x: (source.width-width)/2, y: (source.height-height)/2, width: width, height: height)
    }
    /// Actual letterboxed content inside the preview. Black bars never enter the output.
    public static func previewCanvas(canvas: CGSize, in bounds: CGRect) -> CGRect? {
        guard valid(canvas), valid(bounds.size), bounds.origin.x.isFinite, bounds.origin.y.isFinite else { return nil }
        let scale = min(bounds.width/canvas.width, bounds.height/canvas.height)
        let w=canvas.width*scale, h=canvas.height*scale
        return CGRect(x: bounds.midX-w/2, y: bounds.midY-h/2, width:w, height:h)
    }
    public static func previewOverlay(placement: StudioPiPPlacement, canvas: CGSize, in bounds: CGRect) -> CGRect? {
        guard let stage = previewCanvas(canvas:canvas,in:bounds),
              let tile = overlayRect(placement:placement,canvas:canvas) else { return nil }
        let sx = stage.width/canvas.width, sy = stage.height/canvas.height
        return CGRect(x:stage.minX+tile.minX*sx, y:stage.minY+tile.minY*sy,
                      width:tile.width*sx, height:tile.height*sy)
    }
    /// Maps the whole display-oriented screen into the canvas without crop or stretch.
    /// The caller paints any uncovered region opaque black, even in portrait.
    public static func screenMapping(source: CGSize, into canvas: CGRect) -> StudioFrameMapping? {
        guard let dest=previewCanvas(canvas:source,in:canvas) else { return nil }
        return .init(sourceRect:CGRect(origin:.zero,size:source),destinationRect:dest)
    }
    /// Keep the original grab point inside the tile while dragging, including after resize.
    public static func dragged(pointer: CGPoint, grab: CGPoint, canvas: CGSize, in bounds: CGRect) -> StudioPiPPlacement? {
        guard [pointer.x,pointer.y,grab.x,grab.y].allSatisfy({ $0.isFinite }),
              let first = previewOverlay(placement:.corner(.topLeft),canvas:canvas,in:bounds),
              let last = previewOverlay(placement:.corner(.bottomRight),canvas:canvas,in:bounds),
              last.minX > first.minX, last.minY > first.minY else { return nil }
        let x=(pointer.x - min(1,max(0,grab.x))*first.width - first.minX)/(last.minX-first.minX)
        let y=(pointer.y - min(1,max(0,grab.y))*first.height - first.minY)/(last.minY-first.minY)
        return StudioPiPPlacement(x: Double(x), y: Double(y))
    }
}
