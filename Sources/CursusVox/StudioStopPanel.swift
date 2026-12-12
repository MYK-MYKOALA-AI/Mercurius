import AppKit

/// An explicit, nonactivating Stop button for a single admitted Studio take.
/// It does not expand the capture filter or authorize hidden capture.
@MainActor final class StudioStopPanel: NSObject {
    private var panel: NSPanel?
    private var button: NSButton?
    private var stop: (() -> Void)?
    private let reachability = StudioStopTarget()
    private final class StopButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    var reachable:Bool {
        guard let button,stop != nil else{return false}
        return reachability.isReachable(button)
    }

    func show(on host:NSScreen?,onStop:@escaping()->Void) {
        guard let host,panel == nil else{return}
        let area=host.visibleFrame,size=NSSize(width:176,height:50)
        guard area.width>=size.width+24,area.height>=size.height+24 else{return}
        let rect=NSRect(x:area.maxX-size.width-12,y:area.maxY-size.height-12,width:size.width,height:size.height)
        let p=NSPanel(contentRect:rect,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        p.isReleasedWhenClosed=false
        p.isFloatingPanel=true
        p.hidesOnDeactivate=false
        p.level = .floating
        p.collectionBehavior=[.canJoinAllSpaces,.canJoinAllApplications,.fullScreenAuxiliary,.stationary,.ignoresCycle]
        p.setAccessibilityLabel("Mercurius recording controls")
        let content=NSView(frame:NSRect(origin:.zero,size:size))
        content.wantsLayer=true
        content.layer?.cornerRadius=13
        content.layer?.backgroundColor=NSColor.windowBackgroundColor.cgColor
        let b=StopButton(title:"Cancel start",target:self,action:#selector(pressStop))
        b.bezelStyle = .rounded
        b.controlSize = .large
        b.frame=content.bounds.insetBy(dx:5,dy:5)
        b.setAccessibilityHelp("Stop or cancel this recording without changing the selected inputs.")
        content.addSubview(b);p.contentView=content
        panel=p;button=b;stop=onStop
        // No makeKey/orderFront calls, no keyboard-monitor entitlement.
        p.orderFrontRegardless()
    }

    func updateLabel(_ title:String) { button?.title=title }

    func hide() {
        stop=nil;button=nil;reachability.invalidate()
        panel?.orderOut(nil);panel=nil
    }

    @objc private func pressStop() { stop?() }
}

/// Checks the actual control, not merely a visible sliver of its enclosing window.
@MainActor final class StudioStopTarget {
    private var lastHit: (instant:ContinuousClock.Instant,bounds:NSRect,window:Int,frontmost:Bool)?

    static func geometryAllows(ordered:Bool,onActiveSpace:Bool,visible:Bool,
                               actionable:Bool,control:NSRect,safeFrame:NSRect)->Bool {
        ordered && onActiveSpace && visible && actionable &&
        !control.isEmpty && !safeFrame.isEmpty && safeFrame.contains(control)
    }
    static func matchesHit(window:Int,hit:Int)->Bool {window>0 && window==hit}

    func invalidate() {lastHit=nil}
    func isReachable(_ button:NSButton)->Bool {
        guard let window=button.window,let host=window.screen else {invalidate();return false}
        let control=window.convertToScreen(button.convert(button.bounds,to:nil))
        let center=NSPoint(x:button.bounds.midX,y:button.bounds.midY)
        let actionable=button.isEnabled && !button.isHiddenOrHasHiddenAncestor && button.visibleRect.contains(center)
        guard Self.geometryAllows(ordered:window.isVisible && !window.isMiniaturized,onActiveSpace:window.isOnActiveSpace,
            visible:window.occlusionState.contains(.visible),actionable:actionable,
            control:control,safeFrame:host.visibleFrame) else {invalidate();return false}
        let now=ContinuousClock.now,nativeWindow=window.windowNumber
        if let lastHit,lastHit.window==nativeWindow,lastHit.bounds==control,
           lastHit.instant.duration(to:now) < .milliseconds(80) {return lastHit.frontmost}
        // Query only the window that owns this button center, no window list or pixels.
        let coordinate=NSPoint(x:control.midX,y:control.midY)
        let front=Self.matchesHit(window:nativeWindow,
            hit:NSWindow.windowNumber(at:coordinate,belowWindowWithWindowNumber:0))
        lastHit=(now,control,nativeWindow,front)
        return front
    }
}
