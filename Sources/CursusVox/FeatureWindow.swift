import AppKit

// Native settings pages use a readable heading, aligned rows and explicit actions.
@MainActor final class FeatureWindow: NSObject, NSWindowDelegate {
    var closed: (() -> Void)?
    func windowWillClose(_ notification: Notification) { closed?() }
    let window: NSWindow
    let stack = NSStackView()
    init(title: String) {
        window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 394,height: 160),
                          styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
        super.init(); window.contentMinSize = NSSize(width: 350, height: 120); window.title = title; window.isReleasedWhenClosed = false; window.delegate = self
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.backgroundColor = .textBackgroundColor
        window.contentView = scroll
        let document = FlippedView(); scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(stack)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor,constant: 20),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor,constant: -20),
            stack.topAnchor.constraint(equalTo: document.topAnchor,constant: 20),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor,constant: -20)])
    }
    func clear() { for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() } }
    @discardableResult func text(_ value: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: value); label.isSelectable = true
        label.preferredMaxLayoutWidth = 354; stack.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true; return label
    }
    func fitContent() {
        guard let scroll = window.contentView as? NSScrollView else { return }
        scroll.layoutSubtreeIfNeeded()
        let height = ceil(stack.fittingSize.height) + 40
        let screen = window.screen?.visibleFrame
        let limit = min(540, (screen?.height ?? 720) - 90)
        let oldTop = window.frame.maxY
        window.setContentSize(NSSize(width: scroll.bounds.width, height: max(120, min(limit, height))))
        let top = screen.map { max(oldTop, $0.minY + window.frame.height) } ?? oldTop
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
        scroll.layoutSubtreeIfNeeded()
        scroll.documentView?.scroll(.zero)
    }
    func show() { window.center(); NSApp.activate(); window.makeKeyAndOrderFront(nil) }
}
@MainActor final class FlippedView: NSView { override var isFlipped: Bool { true } }
