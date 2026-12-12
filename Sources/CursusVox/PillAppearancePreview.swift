import AppKit

/// Two native independent selectors retain the existing persisted IDs and
/// App target/action. The small swatch is supplemental to the segment label.
@MainActor final class PillStylePicker: NSSegmentedControl {
    var numberOfItems: Int { segmentCount }
    func selectItem(at index: Int) { selectedSegment = index }
    func addItems(withTitles titles: [String]) {
        segmentCount = titles.count
        trackingMode = .selectOne
        segmentStyle = .rounded
        segmentDistribution = .fillEqually
        for (index, title) in titles.enumerated() { setLabel(title, forSegment: index) }
        if !titles.isEmpty { selectedSegment = 0 }
    }
    func setSwatches(_ themes: [PillStyle.Theme]) {
        guard themes.count == segmentCount else { return }
        for (index, theme) in themes.enumerated() {
            let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
                theme.color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
                return true
            }
            image.isTemplate = false
            setImage(image, forSegment: index)
        }
    }
}

/// A bounded, explicitly started synthetic sample. It never uses the mic,
/// clipboard, Accessibility capture, network, preferences or actual dictation.
@MainActor final class PillAppearancePreview: NSView {
    private let koa = KoaView()
    private let wave = Waveform()
    private let status = NSTextField(labelWithString: "Listening · sample")
    private let words = NSTextField(wrappingLabelWithString: "Move the review to Thursday morning.")
    private var style = PillStyle(theme: nil, motion: nil)
    private var timer: Timer?
    private var playing = false
    var isPlaying: Bool { playing }
    private var started: TimeInterval = 0
    private var processing = false
    private var reduced: Bool { style.motion == .still || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 15; layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5; clipsToBounds = true
        status.font = .systemFont(ofSize: 10.5, weight: .semibold)
        words.font = .systemFont(ofSize: 14, weight: .medium)
        words.maximumNumberOfLines = 3; words.lineBreakMode = .byWordWrapping
        for v in [koa, wave, status, words] { addSubview(v) }
        heightAnchor.constraint(equalToConstant: 100).isActive = true
        setAccessibilityElement(true); setAccessibilityLabel("Popup appearance, simulated sample")
        update(style: .current)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let textX: CGFloat = 80
        koa.frame = NSRect(x: 8, y: (bounds.height - 62) / 2, width: 62, height: 62)
        status.frame = NSRect(x: textX, y: bounds.height - 25, width: max(0, bounds.width - textX - 86), height: 16)
        wave.frame = NSRect(x: max(textX, bounds.width - 75), y: bounds.height - 26, width: 64, height: 18)
        words.frame = NSRect(x: textX, y: 8, width: max(0, bounds.width - textX - 12), height: 62)
    }

    func update(style: PillStyle) {
        self.style = style
        layer?.backgroundColor = style.theme.surface.cgColor
        layer?.borderColor = style.theme.color.withAlphaComponent(0.28).cgColor
        status.textColor = style.theme.foreground.withAlphaComponent(0.8)
        words.textColor = style.theme.foreground
        wave.color = style.theme.color
        koa.motionAmount = style.motion.amount
        stop()
    }

    private func staticSample() {
        koa.reduceMotion = { true }
        koa.begin(now: 0); koa.advance(now: 1)
        wave.reset(); wave.thinking = false; wave.motionReduced = true
        status.stringValue = "Listening · sample"
        let font = NSFont.systemFont(ofSize: 14, weight: .medium)
        let caption = NSMutableAttributedString(string: "Move the review ",
            attributes: [.font: font, .foregroundColor: style.theme.foreground])
        caption.append(NSAttributedString(string: "to Thursday morning.",
            attributes: style.tentativeAttributes(font: font)))
        words.attributedStringValue = caption
        setAccessibilityValue("Illustrative listening, no speech recorded")
    }

    func stop() {
        timer?.invalidate(); timer = nil; playing = false; processing = false
        staticSample()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() }
    }
    override func viewDidHide() {
        super.viewDidHide()
        // Stop synchronously when settings hides this sample; a delayed run-loop timer
        // must not be the only path that tears down animations for an offscreen preview.
        if playing { stop() }
    }

    func play() {
        stop()
        guard window?.isVisible == true, !isHiddenOrHasHiddenAncestor else { return }
        playing = true; processing = false; started = ProcessInfo.processInfo.systemUptime
        koa.reduceMotion = { [weak self] in self?.reduced ?? true }
        koa.begin(now: started); wave.reset(); wave.motionReduced = reduced
        let sample = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard self.playing, self.window?.isVisible == true, !self.isHiddenOrHasHiddenAncestor else {
                    self.stop(); return
                }
                self.tick(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        timer = sample; RunLoop.main.add(sample, forMode: .common)
    }

    private func tick(now: TimeInterval) {
        let elapsed = now - started
        if elapsed >= 4 { stop(); return }
        wave.motionReduced = reduced
        if elapsed >= 2.4 {
            if !processing {
                processing = true; wave.thinking = true; koa.set(.thinking, now: now)
                status.stringValue = "Processing · sample"; words.stringValue = "Transcribing…"
                setAccessibilityValue("Illustrative processing, no speech recorded")
            }
        } else {
            let rms: Float = elapsed < 0.35 ? 0 : Float(0.04 + 0.20 * pow(sin(elapsed * 4), 2))
            wave.push(rms); koa.hear(rms, now: now)
        }
        if reduced { wave.settle() } else { wave.frame() }
        koa.advance(now: now)
    }
}
