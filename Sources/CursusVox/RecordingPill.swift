import AppKit
import CursusCore
import QuartzCore
import os

// Text-free popup trace: `log stream --predicate 'subsystem == "au.com.mykoala.mercurius" AND category == "pill"'`.
enum PillTrace { static let log = Logger(subsystem: "au.com.mykoala.mercurius", category: "pill") }
extension NSWindow {
    // A live panel can lose .canJoinAllSpaces in WindowServer and stay pinned to one desktop while AppKit
    // still calls it visible (seen 2026-11-09: Space [3] while on Space 31). Ordering it in again never
    // brings it back; clearing the behaviour and restoring it on a later main-queue turn does (restoring
    // in the same turn does nothing). Takes the behaviour as a value: a second call during the turn would
    // otherwise read the cleared one.
    func orderInOnActiveSpace(behavior: NSWindow.CollectionBehavior) {
        orderFrontRegardless()
        guard !isOnActiveSpace else { return }
        PillTrace.log.notice("window off the active Space, rejoining all Spaces")
        collectionBehavior = []
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            collectionBehavior = behavior
            if isVisible { orderFrontRegardless() }
        }
    }
}
struct PillVisibility: Equatable, CustomStringConvertible {
    let isVisible, onActiveSpace, onScreen, occlusionVisible: Bool
    let frame: CGRect
    let alpha: CGFloat
    let above: [String]
    var description: String {
        "visible=\(isVisible) space=\(onActiveSpace) onScreen=\(onScreen) occlusionVisible=\(occlusionVisible) "
            + "frame=\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height)) "
            + "alpha=\(String(format: "%.2f", alpha)) above=\(above)"
    }
}

// The dictation indicator at the bottom of the screen: a compact dark capsule with
// Koa (Koa.swift), who listens, thinks and then says the result, the voice as bars,
// and above it, only once words are heard, a small chat bubble with the live words.
// It never takes focus, so text still lands in the app you were typing in.
@MainActor final class PillPanel: NSPanel {
    var clicked: (() -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func mouseDown(with event: NSEvent) { clicked?() }
}

// The voice as thin bars that enter on the right and scroll left, fading out at both
// edges. Levels arrive 20 times a second and each bar eases to its own, so the motion
// stays smooth. While the text is made the bars melt into a slow rolling wave.
// Adapted from ElevenLabs UI LiveWaveform (MIT).
@MainActor final class Waveform: NSView {
    private var target: [CGFloat] = []
    private var shown: [CGFloat] = []
    private var time: CGFloat = 0
    nonisolated static let columns = 19
    var thinking = false {
        didSet { if thinking != oldValue { time = 0; needsDisplay = true } }
    }
    var theme = PillStyle.Theme.amber { didSet { needsDisplay = true } }
    var color: NSColor { theme.color }
    var motionReduced = false { didSet { needsDisplay = true } }
    var matrixHistory: [CGFloat] { shown } // ordinary rendering tests
    nonisolated static func level(_ rms: Float) -> CGFloat {
        min(1, max(0.05, sqrt(CGFloat(max(0, rms))) * 1.8))
    }
    func push(_ level: Float) {
        target.append(Self.level(level)); shown.append(shown.last ?? 0.05)
        let extra = target.count - Self.columns
        if extra > 0 { target.removeFirst(extra); shown.removeFirst(extra) }
    }
    func frame() {
        if thinking { time += 0.06 }
        for index in shown.indices { shown[index] += (target[index] - shown[index]) * 0.32 }
        needsDisplay = true
    }
    func settle() { shown = target; needsDisplay = true }
    func reset() { target = []; shown = []; time = 0; needsDisplay = true }
    // 19 × 7 cells share one slot across all themes. Listening represents the
    // existing audio-level history; processing is activity, never progress.
    nonisolated static func matrixCells(history: [CGFloat], thinking: Bool, time: CGFloat,
                                        reduced: Bool) -> [[CGFloat]] {
        let columns = 19, rows = 7
        let order = [3, 2, 4, 1, 5, 0, 6]
        return (0..<columns).map { column in
            (0..<rows).map { row in
                if reduced { return row == 3 && column % 4 == 0 ? 0.44 : 0.11 }
                if thinking {
                    let pulse = 9 + 8.6 * sin(time * 1.15 - .pi / 2)
                    let centre = 3 + 0.7 * sin(CGFloat(column) * 0.55 - time)
                    return 0.11 + 0.66 * exp(-abs(CGFloat(column) - pulse) * 0.22)
                        * exp(-abs(CGFloat(row) - centre) * 1.05)
                }
                let offset = max(0, columns - history.count), index = column - offset
                guard index >= 0, !history.isEmpty else { return 0.11 }
                let actual = history.count > columns ? min(history.count - 1, column * (history.count - 1) / (columns - 1)) : min(history.count - 1, index)
                let level = max(0, min(1, history[actual]))
                let count = Int(level * CGFloat(rows))
                let rank = order.firstIndex(of: row) ?? rows
                return rank < count ? max(0.35, 1 - CGFloat(rank) * 0.11) : 0.11
            }
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        let cells = Self.matrixCells(history: shown, thinking: thinking, time: time, reduced: motionReduced)
        let dx = bounds.width / 19, dy = bounds.height / 7
        let gap = min(1.3, dx * 0.28, dy * 0.28)
        for (column, values) in cells.enumerated() {
            if theme != .mint && !motionReduced && !thinking {
                let index = column - (Self.columns - shown.count)
                let amplitude = shown.indices.contains(index) ? shown[index] : 0
                let h = max(2, amplitude * bounds.height)
                let width = theme == .amber ? dx * 0.69 : dx * 0.46
                let bar = CGRect(x: (CGFloat(column) + 0.5) * dx - width / 2,
                                 y: bounds.midY - h / 2, width: width, height: h)
                color.withAlphaComponent(0.32 + 0.68 * amplitude).setFill()
                NSBezierPath(roundedRect: bar, xRadius: width / 2, yRadius: width / 2).fill()
                continue
            }
            for (row, alpha) in values.enumerated() {
                let rect = NSRect(x: CGFloat(column) * dx + gap / 2, y: CGFloat(row) * dy + gap / 2,
                                  width: max(0, dx - gap), height: max(0, dy - gap))
                color.withAlphaComponent(alpha).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 0.75, yRadius: 0.75).fill()
            }
        }
    }
}

// Koa's thought while the text is made: two small puffs rising from his head and a cloud
// with three accent dots that bounce in turn. Still under Reduce Motion.
@MainActor final class ThinkingCloud: NSView {
    static let size = NSSize(width: 80, height: 42)
    private let dots = (0..<3).map { _ in CALayer() }
    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        let fill = NSColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 0.92).cgColor
        let edge = NSColor.white.withAlphaComponent(0.14).cgColor
        for (rect, radius) in [(CGRect(x: 2, y: 2, width: 6, height: 6), 3.0), (CGRect(x: 10, y: 9, width: 9, height: 9), 4.5),
                               (CGRect(x: 18, y: 15, width: 60, height: 26), 13.0)] {
            let puff = CALayer()
            puff.frame = rect; puff.cornerRadius = radius; puff.cornerCurve = .continuous
            puff.backgroundColor = fill; puff.borderWidth = 0.5; puff.borderColor = edge
            layer?.addSublayer(puff)
        }
        for (index, dot) in dots.enumerated() {
            dot.frame = CGRect(x: 48 - 3.5 + CGFloat(index - 1) * 13, y: 28 - 3.5, width: 7, height: 7)
            dot.cornerRadius = 3.5
            layer?.addSublayer(dot)
        }
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    var color = RecordingPill.accent { didSet { for dot in dots { dot.backgroundColor = color.cgColor } } }
    func start(moving: Bool) {
        for dot in dots { dot.backgroundColor = color.cgColor; dot.removeAllAnimations() }
        guard moving else { return }
        let now = CACurrentMediaTime()
        for (index, dot) in dots.enumerated() {
            let bounce = CAKeyframeAnimation(keyPath: "transform.translation.y")
            bounce.values = [0, 4, 0, 0]; bounce.keyTimes = [0, 0.2, 0.4, 1]
            bounce.duration = 1.1; bounce.repeatCount = .infinity
            bounce.beginTime = now + Double(index) * 0.16
            bounce.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.add(bounce, forKey: "bounce")
        }
        let entry = CABasicAnimation(keyPath: "opacity")
        entry.fromValue = 0; entry.toValue = 1; entry.duration = 0.22
        layer?.add(entry, forKey: "entry")
    }
    func stop() { layer?.removeAllAnimations(); for dot in dots { dot.removeAllAnimations() } }
    var isMoving: Bool { dots.contains { $0.animation(forKey: "bounce") != nil } }   // tests
}

@MainActor final class RecordingPill {
    var clicked: (() -> Void)? { didSet { panel.clicked = clicked } }
    // Which engine makes the final text; shown as the capsule's tooltip, not on screen.
    var engine = "" { didSet { capsule.toolTip = engine.isEmpty ? nil : "Mercurius · \(engine)" } }
    let panel: PillPanel
    private let root = NSView()
    private let capsule = NSView()
    private let stage = KoaStage(centreX: 45)
    private let bubble = NSView()
    private let koa = KoaView()
    private let wave = Waveform()
    private let cloud = ThinkingCloud()
    // A soft accent light that runs along the capsule's edge while the text is made.
    private let shimmer = CAGradientLayer()
    let celebration = Celebration()
    private let result = NSTextField(wrappingLabelWithString: "")
    private let stateLabel = NSTextField(labelWithString: "")
    private var style = PillStyle.current
    private let words = NSTextField(wrappingLabelWithString: "")
    private var animator: Timer?
    private var hideAt: TimeInterval?
    private var fading = false
    static let spaces: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    private var stillMotion = false
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var motionReduced: Bool { stillMotion || reduceMotion() }
    private var successCelebrated = false
    private var bubbleShown = false
    private(set) var isAnimating = false
    var bubbleFrame: NSRect { bubble.frame }
    var capsuleFrame: NSRect { capsule.frame }
    private var targetFrame: NSRect?
    private(set) var placementAvailable = true
    private var presented = false
    private var waitingForStableFrame = false
    private var firstSafeFrame: (anchor: PillPlacement, size: CGSize, expiry: ContinuousClock.Instant)?
    // The empty room left of the capsule that balances the bubble on its right.
    private var overhang: CGFloat = 0
    // A nil sample suppresses the visual until a fresh answer. A successful,
    // empty sample means that only the mouse and visible screen are known.
    var placementTarget: () -> Destination? = { nil }
    private var sampledTarget: Destination?
    var placementSource: (@MainActor () async -> PillPlacement?)?
    var orderPanel: (NSPanel) -> Void = { $0.orderInOnActiveSpace(behavior: RecordingPill.spaces) }
    var visibleAreas: () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) }
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }
    private var initialPointer = CGPoint.zero
    private var placementTask: Task<Void, Never>?
    private var sampleAfter: TimeInterval = 0
    var placementClock: () -> ContinuousClock.Instant = { .now }
    private var sampleExpiry: ContinuousClock.Instant?
    private var sampleCurrent: Bool {
        placementSource == nil || sampleExpiry.map { placementClock() < $0 } == true
    }
    private(set) var placement: PillPlacement? = PillPlacement()
    private(set) var content: PillContent?
    var thinkingCloudVisible: Bool { !cloud.isHidden }   // tests
    var thinkingCloudMoving: Bool { cloud.isMoving }     // tests
    var shimmering: Bool { shimmer.animation(forKey: "run") != nil }   // tests
    var mascotVisible: Bool { !capsule.isHidden && !koa.isHidden }   // tests
    var waveformVisible: Bool { !capsule.isHidden && !wave.isHidden }
    var matrixProcessing: Bool { waveformVisible && wave.thinking }
    var mascotFrame: NSRect { koa.frame }
    // The live words while listening; they leave the screen at release.
    private var spoken: (settled: String, volatile: String) = ("", "")
    // A failure too long for the capsule: the capsule says so briefly and this wraps in the bubble above.
    private var detail = ""
    private var previewNotice = ""
    var shownPreview: String { words.stringValue }
    // Koa says the result: it types out at about 60 characters a second.
    private var said = ""
    private var saidFrom: TimeInterval = 0

    static private(set) var accent = PillStyle.current.theme.color
    static let accentDeep = NSColor(srgbRed: 0.49, green: 0.88, blue: 0.80, alpha: 1)  // teal, used by the clip card
    static let capsuleHeight: CGFloat = 108
    // Koa sits on the pill: its head rises above the capsule's top edge.
    static let koaSize: CGFloat = 72
    static let koaOverflow: CGFloat = 0
    static let listeningWidth: CGFloat = 416
    static let bubbleMaxWidth: CGFloat = 306
    static let bubblePadding = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    static let gap: CGFloat = 8
    // Where the bubble starts, measured from the capsule's left edge: just past Koa's head.
    static let koaBeside: CGFloat = 92
    // Room the thought cloud needs above Koa's head.
    static let cloudRise: CGFloat = 26
    // The tallest the popup gets: the capsule plus the thought cloud (132) or a three-line bubble beside Koa (~131).
    // Below the caret the capsule sits this far down, so the popup grows upward without ever reaching the line.
    nonisolated static let tallest: CGFloat = 148
    static let maxLines = 3
    static let terminalMaxLines = 5
    static let textFont = NSFont.systemFont(ofSize: 15.5, weight: .medium)
    static var textWidth: CGFloat { bubbleMaxWidth - bubblePadding.left - bubblePadding.right }
    static let previewWidth = bubbleMaxWidth

    init() {
        panel = PillPanel(contentRect: NSRect(x: 0, y: 0, width: Self.listeningWidth, height: Self.capsuleHeight),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        // Joining Spaces alone does not opt a floating overlay into other apps'
        // full-screen and Stage Manager groups.
        panel.collectionBehavior = Self.spaces
        panel.contentView = root
        root.wantsLayer = true

        // Capsule: solid near-black, a hairline border and a soft shadow.
        capsule.wantsLayer = true
        capsule.layer?.backgroundColor = NSColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 0.96).cgColor
        capsule.layer?.cornerRadius = 20; capsule.layer?.cornerCurve = .continuous
        capsule.layer?.borderWidth = 0.5; capsule.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        capsule.layer?.shadowColor = NSColor.black.cgColor; capsule.layer?.shadowOpacity = 0.35
        capsule.layer?.shadowRadius = 10; capsule.layer?.shadowOffset = CGSize(width: 0, height: -3)
        result.font = Self.textFont; result.textColor = .white
        result.lineBreakMode = .byWordWrapping; result.maximumNumberOfLines = Self.maxLines
        stateLabel.font = .systemFont(ofSize: 12, weight: .bold)
        stateLabel.lineBreakMode = .byTruncatingTail
        for view in [stage, koa, wave, result, stateLabel] { capsule.addSubview(view) }
        capsule.clipsToBounds = true

        // Bubble: near-opaque dark above the capsule, live words wrapping to three lines.
        // Blurred glass let busy windows show through and made the words hard to read.
        bubble.wantsLayer = true
        bubble.layer?.backgroundColor = NSColor.clear.cgColor
        bubble.layer?.cornerRadius = 14; bubble.layer?.cornerCurve = .continuous
        bubble.layer?.masksToBounds = true
        bubble.layer?.borderWidth = 0
        words.font = Self.textFont; words.maximumNumberOfLines = Self.maxLines
        words.lineBreakMode = .byWordWrapping; words.preferredMaxLayoutWidth = Self.textWidth
        bubble.addSubview(words)
        capsule.addSubview(bubble); root.addSubview(capsule); root.addSubview(cloud)
        bubble.isHidden = true; cloud.isHidden = true
        let edge = CAShapeLayer()
        edge.fillColor = nil; edge.strokeColor = NSColor.black.cgColor; edge.lineWidth = 1.5
        shimmer.mask = edge
        shimmer.startPoint = CGPoint(x: 0, y: 0.5); shimmer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmer.locations = [-0.3, -0.15, 0]
        shimmer.isHidden = true
        capsule.layer?.insertSublayer(shimmer, at: 0)
        koa.reduceMotion = { [weak self] in self?.motionReduced ?? true }
        celebration.reduceMotion = { [weak self] in self?.motionReduced ?? true }
        capsule.setAccessibilityElement(true); capsule.setAccessibilityLabel("Mercurius dictation status")
        applyAppearance()
    }

    func applyAppearance(_ selected: PillStyle = .current) {
        style = selected
        Self.accent = style.theme.color
        capsule.layer?.backgroundColor = style.theme.surface.cgColor
        stage.theme = style.theme
        capsule.layer?.borderColor = style.theme.color.withAlphaComponent(0.43).cgColor
        result.textColor = style.theme.foreground
        stateLabel.textColor = style.theme.tentative
        stillMotion = style.motion == .still
        wave.motionReduced = motionReduced
        wave.theme = style.theme
        cloud.color = style.theme.color
        koa.motionAmount = style.motion.amount
        koa.reduceMotion = { [weak self] in self?.motionReduced ?? true }
        celebration.reduceMotion = { [weak self] in self?.motionReduced ?? true }
        if motionReduced { stopEffects() }
        koa.advance(now: ProcessInfo.processInfo.systemUptime)
        if content != nil { layout() }
    }

    // Shows a state. Results disappear on their own; active states stay until
    // the controller moves on.
    func show(_ value: PillContent, now: TimeInterval) {
        let changed = content != value
        let fresh = content == nil || (changed && value == .starting)
        if fresh {
            invalidatePlacement()
        } else if changed && value.isTerminal {
            // Recheck now, without blanking a still-current frame for the same
            // foreground field. resize checks the new size and original expiry.
            if let sampledTarget, placementTarget()?.sameIdentity(as: sampledTarget) == true {
                sampleAfter = 0
            } else { invalidatePlacement() }
        }
        if fresh || value != .transcribing {
            waitingForStableFrame = false
            firstSafeFrame = nil
        }
        if fresh {
            presented = false
            initialPointer = pointer()
        }
        if changed {
            if content == nil || (!value.isTerminal && content?.isTerminal == true) || value == .starting {
                successCelebrated = false
                celebration.stop()
            }
            if value == .starting || content == nil { koa.begin(now: now) }
            content = value
            apply(value)
            koa.set(Self.mood(value), now: now)
            saidFrom = now
            // Keep reactions in the authored Koa stage. No separate confetti window or shake.
            celebration.stop()
        }
        if changed {
            switch value {
            case let .done(text): hideAt = now + max(2.2, Double(text.count) / 60 + 1.5)
            // A paste is a quick "✓ Inserted" and gone; a note to act on stays long enough to read.
            case let .delivered(status, _):
                let label = Self.insertedLabel(status)
                hideAt = now + (label.needsReading ? max(2.2, Double(label.text.count) / 15) : 1.0)
            // Long enough to read: about 15 characters a second, 3.5 to 9 seconds.
            case .blockedDelivery: hideAt = now + 9
            case let .failed(text): hideAt = now + min(9, max(3.5, Double(text.count) / 15))
            default: hideAt = nil
            }
        }
        if !changed { resize(capsule.frame.size) }
        samplePlacement(now: now)
        present(fresh: fresh)
    }

    private func present(fresh: Bool) {
        // After sleep, wake or a Space change AppKit can still call the panel visible
        // while WindowServer has dropped it, so every new session orders it in again.
        guard placementAvailable else { panel.orderOut(nil); stopAnimating(); stopEffects(); return }
        if !panel.isVisible || fresh || !panel.isOnActiveSpace {
            if !panel.isVisible { panel.alphaValue = presented ? 1 : 0 }
            presented = true
            orderPanel(panel)
        }
        if fresh { confirmOnScreen() }
        // Also cancels a fade-out still running from the last result.
        if fading {
            // An animated fade-in does not replace the fade-out still running, which then
            // finishes at 0, so a stopped fade jumps straight back to full opacity.
            fading = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0; panel.animator().alphaValue = 1
            }
            panel.alphaValue = 1
        } else if panel.alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = motionReduced ? 0 : 0.16; panel.animator().alphaValue = 1
            }
        }
        startAnimating()
    }
    // Confetti from behind Koa for a result; a grey puff and a small shake for a failure.
    private func celebrate(_ kind: Celebration.Kind) {
        let frame = targetFrame ?? panel.frame
        let center = NSPoint(x: frame.minX + capsule.frame.minX + koa.frame.midX, y: frame.minY + capsule.frame.minY + koa.frame.midY)
        guard celebration.play(kind, koa: center), kind == .failure else { return }
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, -6, 6, -4, 4, -2, 0]
        shake.duration = 0.4
        capsule.layer?.add(shake, forKey: "shake")
    }
    func level(_ value: Float) {
        guard content == .listening || content == .starting else { return }
        wave.push(value); koa.hear(value, now: ProcessInfo.processInfo.systemUptime)
    }
    // Koa's words so far, at about 60 characters a second. A late or skipped frame jumps ahead,
    // and once enough time has passed the whole text shows, never a stuck prefix.
    nonisolated static func typed(_ text: String, elapsed: TimeInterval) -> String {
        let count = Int(max(0, elapsed) * 60)
        return count >= text.count ? text : String(text.prefix(count))
    }
    // What Koa does for each state. Nothing heard is a shrug; anything else that failed is an oops.
    nonisolated static func mood(_ content: PillContent) -> KoaDirector.Mood {
        switch content {
        case .starting, .listening: return .listening
        case .transcribing, .busy: return .thinking
        case let .done(text): return unconfirmedDelivery(text) ? .shrug : .happy
        case let .delivered(status, _): return confirmedInsertion(status) ? .happy : .shrug
        case .blockedDelivery: return .oops
        case let .failed(text):
            let lowered = text.lowercased()
            return ["too short", "no speech", "nothing", "didn't hear", "silence"].contains(where: lowered.contains) ? .shrug : .oops
        }
    }
    // Focus can change while the recording state stays the same. Updating only
    // this row keeps the live words, animation and timers intact.
    func updatePasteFocus(_ focus: PasteFocus?) {
        let state: String
        switch content {
        case .starting: state = "Starting"
        case .listening: state = "Listening"
        case .transcribing: state = "Processing"
        default: return
        }
        let title = focus.map { state + " · Auto-Paste: " + $0.name } ?? state
        guard stateLabel.stringValue != title else { return }
        stateLabel.stringValue = title
        capsule.setAccessibilityValue(title)
    }

    // Words heard so far: settled ones bright, ones still changing dimmer.
    func preview(settled: String, volatile: String, unavailable: LivePreview.Unavailable? = nil) {
        guard content == .listening || content == .starting else { return }
        // The preview ending (on release) sends nothing new; the words leave when the text is made (apply(.transcribing)).
        if settled.isEmpty && volatile.isEmpty && unavailable == nil { return }
        spoken = (settled, volatile)
        previewNotice = unavailable?.message ?? ""
        // A partial result changes only the words inside the fixed recording panel.
        if !sampleCurrent { updatePosition() }
        layoutPreview(listening: true)
    }
    func tick(now: TimeInterval) {
        guard content != nil else { return }
        if let hideAt, now >= hideAt { hide(); return }
        samplePlacement(now: now)
        // A hidden panel has no animation loop. Retry geometry only for an
        // active message so a previously obstructed panel can reappear.
        if !placementAvailable { updatePosition() }
    }

    func invalidatePlacement() {
        guard placementSource != nil else { return }
        placementTask?.cancel(); placementTask = nil
        sampleAfter = 0; sampleExpiry = nil; sampledTarget = nil
        placement = nil; targetFrame = nil
        if content != nil { resize(capsule.frame.size) }
    }

    private func samplePlacement(now: TimeInterval) {
        guard let placementSource else { return }
        if placement != nil && !sampleCurrent {
            placement = nil; resize(capsule.frame.size)
        }
        guard now >= sampleAfter, placementTask == nil else { return }
        sampleAfter = now + 0.15
        let deadline = placementClock().advanced(by: .milliseconds(300))
        placementTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let target = self?.placementTarget()
            let value = await placementSource()
            guard !Task.isCancelled, let self, self.content != nil else { return }
            self.placementTask = nil
            self.sampledTarget = value == nil ? nil : target
            self.sampleExpiry = deadline
            self.placement = self.sampleCurrent ? value : nil
            self.updatePosition()
        }
    }

    private func updatePosition() {
        let wasAvailable = placementAvailable
        resize(capsule.frame.size)
        if !wasAvailable && placementAvailable { present(fresh: true) }
    }

    func hide(caller: StaticString = #fileID, line: Int = #line) {
        // Only a hide that removes something: Secure Input calls this on every poll while a screen is locked.
        if content != nil { PillTrace.log.notice("hide from \(caller, privacy: .public):\(line, privacy: .public)") }
        hideAt = nil; content = nil; spoken = ("", ""); said = ""; detail = ""; previewNotice = ""
        invalidatePlacement()
        placement = placementSource == nil ? PillPlacement() : nil
        targetFrame = nil
        onScreenCheck?.cancel(); onScreenCheck = nil
        // Dictated text leaves the screen and the accessibility tree with the card.
        stateLabel.stringValue = ""
        words.stringValue = ""; result.stringValue = ""; capsule.setAccessibilityValue(nil); bubble.setAccessibilityValue(nil)
        stopAnimating()
        // The confetti finishes on its own (about a second) after a quick result has gone.
        stopEffects(keepConfetti: true)
        bubbleShown = false
        bubble.isHidden = true; cloud.isHidden = true
        if placementSource != nil {
            // A fading shell can still cover a field after placement checks stop.
            panel.orderOut(nil); panel.alphaValue = 0; wave.reset(); return
        }
        guard panel.isVisible else { wave.reset(); return }
        fading = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = motionReduced ? 0 : 0.2; panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.content == nil, self.fading else { return }
                self.fading = false; self.panel.orderOut(nil); self.wave.reset()
            }
        })
    }
    // After wake, a display change or a Space switch: an idle panel leaves the window list
    // so the next show orders it in from scratch; an active one is laid out and ordered in again.
    func reattach() {
        guard content != nil else {
            fading = false; panel.orderOut(nil); panel.alphaValue = 0; wave.reset()
            return
        }
        invalidatePlacement()
        layout()
        if placementAvailable { orderPanel(panel) } else { panel.orderOut(nil) }
    }
    func visibilityReport() -> PillVisibility {
        PillVisibility(isVisible: panel.isVisible, onActiveSpace: panel.isOnActiveSpace, onScreen: Self.isOnScreen(panel),
                       occlusionVisible: panel.occlusionState.contains(.visible), frame: panel.frame,
                       alpha: panel.alphaValue, above: Self.windowsAbove(panel))
    }
    // Owner and layer of on-screen windows in front of the panel and overlapping it. Names of apps only, never titles.
    private static func windowsAbove(_ panel: NSWindow) -> [String] {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        guard let index = windows.firstIndex(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == panel.windowNumber }) else { return [] }
        let top = (NSScreen.screens.first?.frame.height ?? 0) - panel.frame.maxY
        let mine = CGRect(x: panel.frame.minX, y: top, width: panel.frame.width, height: panel.frame.height)
        return windows[..<index].compactMap { window in
            guard let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.intersects(mine) else { return nil }
            return "\(window[kCGWindowOwnerName as String] as? String ?? "?")@\((window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1)"
        }
    }
    // Whether WindowServer lists the panel on screen; AppKit's isVisible can disagree.
    static func isOnScreen(_ panel: NSWindow) -> Bool {
        guard panel.windowNumber > 0 else { return false }
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains {
            ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == panel.windowNumber
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ProcessInfo.processInfo.processIdentifier
        }
    }
    // Shortly after a session starts, checks the panel really reached the screen and orders it in once more if not.
    private var onScreenCheck: Task<Void, Never>?
    private func confirmOnScreen() {
        onScreenCheck?.cancel()
        onScreenCheck = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, self.content != nil, self.placementAvailable, !self.fading, !Self.isOnScreen(self.panel) else { return }
            self.updatePosition()
            guard self.placementAvailable else { return }
            self.panel.orderOut(nil)
            self.orderPanel(self.panel)
        }
    }
    // Draws the final frame without waiting for animation (offscreen renders).
    func settleForSnapshot() {
        wave.settle(); layout(); koa.advance(now: saidFrom + 10)
        if let targetFrame { panel.setFrame(targetFrame, display: true) }
    }

    private func apply(_ value: PillContent) {
        detail = ""
        if value != .listening && value != .starting {
            spoken = ("", ""); previewNotice = ""; words.stringValue = ""; bubble.setAccessibilityValue(nil)
        }
        switch value {
        case .starting, .listening:
            if value == .starting { spoken = ("", ""); previewNotice = ""; wave.reset() }
            wave.thinking = false
            stateLabel.stringValue = value == .starting ? "Starting" : "Listening"
            result.stringValue = value == .starting ? "Getting ready…" : "Say something…"
            capsule.setAccessibilityValue(stateLabel.stringValue)
        case .transcribing:
            wave.thinking = true
            stateLabel.stringValue = "Processing"
            result.stringValue = "Processing…"
            capsule.setAccessibilityValue("Processing")
        case let .done(text):
            stateLabel.stringValue = Self.unconfirmedDelivery(text) ? "Check editor" : "Result"; result.stringValue = text
            capsule.setAccessibilityValue(text)
        case let .delivered(status, _):
            let label = Self.insertedLabel(status).text
            stateLabel.stringValue = Self.confirmedInsertion(status) ? "Inserted" : "Check editor"
            result.stringValue = label; capsule.setAccessibilityValue(label)
        case let .busy(text):
            stateLabel.stringValue = "Processing"; result.stringValue = text
            capsule.setAccessibilityValue(text)
        case let .failed(text):
            stateLabel.stringValue = "Needs attention"; result.stringValue = text
            capsule.setAccessibilityValue(text)
        case .blockedDelivery:
            stateLabel.stringValue = "Review in Activity"; result.stringValue = PillDisplay.blockedMessage
            capsule.setAccessibilityValue(PillDisplay.blockedMessage)
        }
        said = result.stringValue
        layout()
    }

    nonisolated static let inserted = "✓ Inserted"
    nonisolated static func unconfirmedDelivery(_ status: String) -> Bool {
        status.hasPrefix("Paste sent") || status.hasPrefix("Insertion sent")
    }
    nonisolated static func confirmedInsertion(_ status: String) -> Bool {
        status.components(separatedBy: " · ").first == "Inserted"
    }
    nonisolated static func insertedLabel(_ status: String) -> (text: String, needsReading: Bool) {
        let parts = status.components(separatedBy: " · ")
        let confirmed = confirmedInsertion(status)
        let base: String
        switch parts.first {
        case "Inserted": base = inserted
        case "Paste sent": base = "Paste sent · check editor"
        case "Insertion sent": base = "Insertion sent · check editor"
        default: return (status, true)
        }
        let notes = parts.dropFirst().filter { $0.hasPrefix("not cleaned") || $0.contains("Grok is off") }
        return (([base] + notes).joined(separator: " · "), !confirmed || !notes.isEmpty)
    }

    // One stable shell for all themes and states. The transcript and Koa are
    // always inside the measured panel, with a dedicated status/audio row.
    private func layout() {
        let listening = content == .starting || content == .listening
        let processing = content == .transcribing
        // The active ribbon is fixed. Longer terminal warnings may grow within
        // a finite bound so capture/recovery warnings never lose their priority.
        let terminal = !listening && !processing
        result.maximumNumberOfLines = terminal ? Self.terminalMaxLines : Self.maxLines
        let fittedResult = terminal ? Self.firstLines(NSAttributedString(string: said,
            attributes: [.font: Self.textFont, .foregroundColor: style.theme.foreground])) : NSAttributedString()
        let height = terminal ? min(Self.tallest, max(Self.capsuleHeight, 43 + Self.measure(fittedResult).height)) : Self.capsuleHeight
        if terminal { result.attributedStringValue = fittedResult }
        capsule.frame = NSRect(x: 0, y: 0, width: Self.listeningWidth, height: height)
        stage.frame = capsule.bounds
        koa.frame = NSRect(x: 9, y: (height - Self.koaSize) / 2,
                           width: Self.koaSize, height: Self.koaSize)
        stateLabel.frame = NSRect(x: Self.koaBeside, y: height - 27,
                                  width: Self.textWidth - 92, height: 17)
        wave.frame = NSRect(x: Self.listeningWidth - 90, y: height - 28, width: 76, height: 21)
        wave.isHidden = !listening && !processing
        wave.motionReduced = motionReduced
        cloud.stop(); cloud.isHidden = true; updateShimmer(on: false, width: Self.listeningWidth)
        layoutPreview(listening: listening)
        result.frame = NSRect(x: Self.koaBeside, y: 9, width: Self.textWidth, height: height - 43)
        resize(NSSize(width: Self.listeningWidth, height: height))
    }

    private func layoutPreview(listening: Bool) {
        let text = spokenText()
        let preview = listening && text.length == 0 && !previewNotice.isEmpty
            ? NSAttributedString(string: previewNotice, attributes: [.foregroundColor: style.theme.foreground, .font: Self.textFont]) : text
        let fitted = listening && preview.length > 0 ? Self.lastLines(preview) : NSAttributedString()
        let visible = listening && fitted.length > 0
        bubble.isHidden = !visible
        bubbleShown = visible
        result.isHidden = visible
        if visible {
            words.attributedStringValue = fitted
            let space: CGFloat = Self.capsuleHeight - 43
            bubble.frame = NSRect(x: Self.koaBeside, y: 9, width: Self.textWidth, height: space)
            let height = min(space, Self.measure(fitted).height)
            words.frame = NSRect(x: 0, y: space - height, width: Self.textWidth, height: height)
            bubble.setAccessibilityValue(fitted.string)
        } else {
            bubble.frame = .zero; words.stringValue = ""; bubble.setAccessibilityValue(nil)
        }
    }
    private func spokenText() -> NSAttributedString {
        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: spoken.settled, attributes:
            [.foregroundColor: style.theme.foreground, .font: Self.textFont]))
        if !spoken.volatile.isEmpty {
            text.append(NSAttributedString(string: (spoken.settled.isEmpty ? "" : " ") + spoken.volatile, attributes:
                style.tentativeAttributes(font: Self.textFont)))
        }
        return text
    }
    private func updateShimmer(on: Bool, width: CGFloat) {
        guard on else { shimmer.removeAllAnimations(); shimmer.isHidden = true; return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shimmer.frame = CGRect(x: 0, y: 0, width: width, height: Self.capsuleHeight)
        (shimmer.mask as? CAShapeLayer)?.path = CGPath(roundedRect: shimmer.bounds.insetBy(dx: 0.75, dy: 0.75),
                                                        cornerWidth: 14.25, cornerHeight: 14.25, transform: nil)
        shimmer.colors = [NSColor.clear.cgColor, Self.accent.withAlphaComponent(0.9).cgColor, NSColor.clear.cgColor]
        shimmer.isHidden = false
        CATransaction.commit()
        guard shimmer.animation(forKey: "run") == nil else { return }
        let run = CABasicAnimation(keyPath: "locations")
        run.fromValue = [-0.3, -0.15, 0]; run.toValue = [1, 1.15, 1.3]
        run.duration = 1.4; run.repeatCount = .infinity
        shimmer.add(run, forKey: "run")
    }

    // The tail of the text that fits in three lines, starting at a word.
    static func lastLines(_ text: NSAttributedString) -> NSAttributedString {
        var start = 0
        let string = text.string as NSString
        let limit = lineHeight * CGFloat(maxLines) + 1
        while start < string.length, measure(text.attributedSubstring(from: NSRange(location: start,
                length: string.length - start))).height > limit {
            let next = string.range(of: " ", range: NSRange(location: start, length: string.length - start))
            // No space left (unspaced scripts, one long token): step by whole characters instead.
            // Always moves forward, even past a long cluster of combining marks.
            start = next.location == NSNotFound
                ? max(start + 1, NSMaxRange(string.rangeOfComposedCharacterSequence(at: min(start + 8, string.length - 1))))
                : next.location + 1
            if next.location == NSNotFound && start >= string.length - 1 { break }
        }
        let tail = text.attributedSubstring(from: NSRange(location: start, length: string.length - start))
        guard start > 0, tail.length > 0 else { return tail }
        let shown = NSMutableAttributedString(string: "… ", attributes: tail.attributes(at: 0, effectiveRange: nil))
        shown.append(tail)
        return measure(shown).height > limit ? tail : shown
    }
    // Terminal action/warning details keep more lines than the live transcript.
    static func firstLines(_ text: NSAttributedString) -> NSAttributedString {
        let limit = min(tallest - 43, lineHeight * CGFloat(terminalMaxLines)) + 1
        guard measure(text).height > limit else { return text }
        let attributes = text.attributes(at: 0, effectiveRange: nil)
        var words = text.string.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        while words.count > 1 {
            words.removeLast()
            let shown = NSAttributedString(string: words.joined(separator: " ") + "…", attributes: attributes)
            if measure(shown).height <= limit { return shown }
        }
        return NSAttributedString(string: String(text.string.prefix(80)) + "…", attributes: attributes)
    }
    // Measured the way the label lays text out, so "fits in three lines" agrees with what shows.
    private static let measurer: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = textFont; field.lineBreakMode = .byWordWrapping
        return field
    }()
    static var lineHeight: CGFloat { measure(NSAttributedString(string: "Ag", attributes: [.font: textFont])).height }
    // The text's size when wrapped to the bubble: as narrow as a short line needs, three lines at most.
    static func measure(_ text: NSAttributedString) -> NSSize {
        measurer.attributedStringValue = text
        let size = measurer.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: 10_000)) ?? .zero
        measurer.stringValue = ""   // no copy of the dictation stays behind
        return NSSize(width: min(textWidth, ceil(size.width)), height: ceil(size.height))
    }

    // Reposition atomically; never animate a path through the editor.
    private func resize(_ size: NSSize) {
        if !sampleCurrent { placement = nil }
        guard let placement, let frame = placement.frame(size: size, areas: visibleAreas(),
                                                         pointer: initialPointer, previous: targetFrame) else {
            firstSafeFrame = nil
            if placementAvailable {
                if presented && content == .transcribing { waitingForStableFrame = true }
                panel.orderOut(nil); stopAnimating(); stopEffects()
            }
            placementAvailable = false; targetFrame = nil
            return
        }
        // An editor can briefly disappear between AX observations. Hide at
        // once, but don't flash back on a single good answer. Repeated layout
        // passes over one sample are not independent evidence.
        if waitingForStableFrame, let expiry = sampleExpiry {
            guard let first = firstSafeFrame, first.anchor == placement, first.size == size, first.expiry != expiry else {
                firstSafeFrame = (placement, size, expiry)
                return
            }
            waitingForStableFrame = false
            firstSafeFrame = nil
        }
        placementAvailable = true
        targetFrame = frame
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    // 30 updates per second while visible; the source clips contain 24 frames per second.
    private func startAnimating() {
        guard animator == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.content != nil else { return }
                guard self.panel.isVisible else { self.stopAnimating(); self.stopEffects(); return }
                self.animationFrame(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        animator = timer
        isAnimating = true
    }
    private func stopAnimating() { animator?.invalidate(); animator = nil; isAnimating = false }
    private func stopEffects(keepConfetti: Bool = false) {
        if !keepConfetti { celebration.stop() }
        capsule.layer?.removeAllAnimations()
        bubble.layer?.removeAllAnimations()
        cloud.stop(); shimmer.removeAllAnimations(); shimmer.isHidden = true
    }
    // One frame: the bars or dots, Koa, and Koa saying the result a few characters at a time.
    func animationFrame(now: TimeInterval) {
        guard content != nil, panel.isVisible else { stopAnimating(); stopEffects(); return }
        updatePosition()
        guard placementAvailable else { return }
        wave.motionReduced = motionReduced
        if motionReduced { stopEffects(); wave.settle() } else { wave.frame() }
        koa.advance(now: now)
    }
    var shownState: String { stateLabel.stringValue }
    var shownResult: String { result.stringValue }   // what Koa has said so far (tests)
    var resultWidth: CGFloat { result.frame.width }   // tests
}
