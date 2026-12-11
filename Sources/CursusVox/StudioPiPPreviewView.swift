import AppKit
import CursusCore

/// In-window editor only. It owns no device, event monitor, timer, desktop window or writer.
/// Provide display-oriented frames (no implied mirror); identical geometry is used by export.
@MainActor final class StudioPiPPreviewView: NSView {
    var onChange: ((StudioPiPPlacement) -> Bool)?
    private(set) var placement: StudioPiPPlacement = .corner(.bottomRight)
    private var sessionID: UUID?
    private var sourceSize: CGSize?
    private var canvas = CGSize.zero
    private var placementEditable = false
    private var reflectIntentImmediately = true
    private var cameraEnabled = false
    private var cameraFrame: CGImage?, screenFrame: CGImage?
    private var grab: CGPoint?, dragOrigin: StudioPiPPlacement?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { placementEditable && cameraEnabled }
    override var intrinsicContentSize: NSSize { NSSize(width:NSView.noIntrinsicMetric,height:160) }

    override init(frame: NSRect) {
        super.init(frame:frame)
        setAccessibilityElement(true);setAccessibilityRole(.group)
        setAccessibilityLabel("Camera placement preview")
        setAccessibilityHelp("Drag the camera inside the recorded frame. Arrow keys move 1 percent; Shift moves 10 percent. The corner buttons provide the same four presets.")
    }
    required init?(coder: NSCoder) { nil }
    /// Start a new selection with a fresh token; don't reuse a token across source changes.
    func configure(sessionID id: UUID, canvas: CGSize, cameraEnabled: Bool, placement: StudioPiPPlacement, editable: Bool, sourceSize: CGSize? = nil,
                   reflectIntentImmediately: Bool = true) {
        if sessionID != id { clear(); sessionID=id }
        let previous=Self.describe(self.placement,cameraEnabled:self.cameraEnabled)
        self.sourceSize=sourceSize;self.canvas=canvas;self.placement=placement;self.cameraEnabled=cameraEnabled
        self.reflectIntentImmediately=reflectIntentImmediately
        placementEditable=editable
        if !editable || !cameraEnabled { grab=nil;dragOrigin=nil }
        if !cameraEnabled { cameraFrame=nil }
        updateDescription();needsDisplay=true
        if !reflectIntentImmediately,previous != Self.describe(placement,cameraEnabled:cameraEnabled) {
            NSAccessibility.post(element:self,notification:.valueChanged)
        }
    }
    func setScreenFrame(_ frame: CGImage?, sessionID id: UUID) {
        guard id==sessionID else { return };screenFrame=frame;needsDisplay=true
    }
    func setCameraFrame(_ frame: CGImage?, sessionID id: UUID) {
        guard id==sessionID && cameraEnabled else { return };cameraFrame=frame;needsDisplay=true
    }
    func clear() {
        cameraFrame=nil;screenFrame=nil;sessionID=nil;grab=nil;dragOrigin=nil
        cameraEnabled=false;placementEditable=false;canvas = .zero;sourceSize=nil
        updateDescription();needsDisplay=true
    }
    private static func describe(_ placement:StudioPiPPlacement,cameraEnabled:Bool)->String {
        cameraEnabled ? "\(Int((placement.x*100).rounded())) percent from left, \(Int((placement.y*100).rounded())) percent from top" : "Camera off"
    }
    private func updateDescription() {
        setAccessibilityValue(Self.describe(placement,cameraEnabled:cameraEnabled))
    }
    @discardableResult private func move(_ to: StudioPiPPlacement) -> Bool {
        guard placementEditable, cameraEnabled, let onChange, onChange(to) else { return false }
        if reflectIntentImmediately {
            placement=to;updateDescription();needsDisplay=true
            NSAccessibility.post(element:self,notification:.valueChanged)
        }
        return true
    }
    /// Use these standard buttons in the setup window. No precision dragging is required.
    func cornerButtons() -> [NSButton] {
        ["Top left","Top right","Bottom left","Bottom right"].enumerated().map { i,name in
            let b=NSButton(title:name,target:self,action:#selector(moveToCorner(_:)))
            b.tag=i;b.setAccessibilityLabel("Place camera at "+name.lowercased());return b
        }
    }
    @objc private func moveToCorner(_ b: NSButton) {
        let corners: [StudioPiPPlacement.Corner] = [.topLeft,.topRight,.bottomLeft,.bottomRight]
        guard corners.indices.contains(b.tag) else { return };move(.corner(corners[b.tag]))
    }
    override func keyDown(with event: NSEvent) {
        guard cameraEnabled,placementEditable else { super.keyDown(with:event);return }
        if event.keyCode==53, let origin=dragOrigin { grab=nil;dragOrigin=nil;move(origin);return }
        let dx: Double,dy: Double
        switch event.keyCode {
        case 123:(dx,dy)=(-1,0);case 124:(dx,dy)=(1,0)
        case 125:(dx,dy)=(0,1);case 126:(dx,dy)=(0,-1)
        default:super.keyDown(with:event);return
        }
        let step=event.modifierFlags.contains(.shift) ? 0.1 : 0.01
        move(.init(x:placement.x+dx*step,y:placement.y+dy*step))
    }
    override func mouseDown(with event: NSEvent) {
        let p=convert(event.locationInWindow,from:nil)
        guard cameraEnabled,placementEditable,
              let tile=StudioPiPLayout.previewOverlay(placement:placement,canvas:canvas,in:bounds),
              tile.contains(p) else { super.mouseDown(with:event);return }
        window?.makeFirstResponder(self);dragOrigin=placement
        grab=CGPoint(x:(p.x-tile.minX)/tile.width,y:(p.y-tile.minY)/tile.height)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let grab,let pos=StudioPiPLayout.dragged(pointer:convert(event.locationInWindow,from:nil),grab:grab,canvas:canvas,in:bounds) else {return}
        move(pos)
    }
    override func mouseUp(with event: NSEvent) { grab=nil;dragOrigin=nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill();bounds.fill()
        guard let stage=StudioPiPLayout.previewCanvas(canvas:canvas,in:bounds) else {return}
        NSColor.black.setFill();stage.fill()
        func render(_ cg: CGImage, in dest: CGRect, source: CGRect? = nil) {
            let size=CGSize(width:CGFloat(cg.width),height:CGFloat(cg.height))
            let full=CGRect(origin:.zero,size:size)
            let src=source ?? full
            NSImage(cgImage:cg,size:size).draw(in:dest,from:src,operation:.sourceOver,fraction:1,
                                                 respectFlipped:true,hints:nil)
        }
        if let screenFrame, let mapping=StudioPiPLayout.screenMapping(
            source:CGSize(width:CGFloat(screenFrame.width),height:CGFloat(screenFrame.height)),
            into:stage) {
            render(screenFrame,in:mapping.destinationRect,source:mapping.sourceRect)
        } else if let sourceSize, let mapping=StudioPiPLayout.screenMapping(source:sourceSize,into:stage) {
            // Schematic only, based on the admitted source dimensions. It is never recorded.
            let area=mapping.destinationRect
            NSColor.darkGray.setFill();area.fill()
            let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:11),.foregroundColor:NSColor.white]
            let label: NSString="Source area · no live frame"
            let size=label.size(withAttributes:attrs)
            if area.width>=size.width+8 && area.height>=size.height+8 {
                label.draw(at:CGPoint(x:area.midX-size.width/2,y:area.midY-size.height/2),withAttributes:attrs)
            }
        }
        guard cameraEnabled,let tile=StudioPiPLayout.previewOverlay(placement:placement,canvas:canvas,in:bounds) else{return}
        if let cameraFrame, let crop=StudioPiPLayout.centerCrop(
            source:CGSize(width:CGFloat(cameraFrame.width),height:CGFloat(cameraFrame.height)),into:tile.size) {
            render(cameraFrame,in:tile,source:crop)
        }
        else {
            NSColor.darkGray.setFill();tile.fill()
            let text: NSString="Camera"
            let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:10),.foregroundColor:NSColor.white]
            if tile.width>50 && tile.height>18 {let size=text.size(withAttributes:attrs);text.draw(at:CGPoint(x:tile.midX-size.width/2,y:tile.midY-size.height/2),withAttributes:attrs)}
        }
        // The selection ring belongs only to this editor; it is never burned into the movie.
        if window?.firstResponder === self {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let ring=NSBezierPath(rect:tile.insetBy(dx:1,dy:1));ring.lineWidth=2;ring.stroke()
        }
    }
}
