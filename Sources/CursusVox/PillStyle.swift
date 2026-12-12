import AppKit

// Small native presets share the same rendered Koa clips. No new assets or renderer.
struct PillStyle {
    enum Theme: String, CaseIterable {
        case amber, ocean, mint
        var title: String {
            switch self { case .amber: "Flux"; case .ocean: "Alloy"; case .mint: "Matrix" }
        }
        var color: NSColor {
            switch self {
            case .amber: NSColor(srgbRed: 1, green: 0.616, blue: 0.404, alpha: 1)
            case .ocean: NSColor(srgbRed: 0.478, green: 0.749, blue: 1, alpha: 1)
            case .mint: NSColor(srgbRed: 0.22, green: 0.94, blue: 0.52, alpha: 1)
            }
        }
        // Opaque surfaces keep words readable over any window.
        var surface: NSColor {
            switch self {
            case .amber: NSColor(srgbRed: 0.133, green: 0.125, blue: 0.122, alpha: 1)
            case .ocean: NSColor(srgbRed: 0.106, green: 0.133, blue: 0.169, alpha: 1)
            case .mint: NSColor(srgbRed: 0.075, green: 0.125, blue: 0.096, alpha: 1)
            }
        }
        var foreground: NSColor {
            switch self {
            case .amber: NSColor(srgbRed: 0.984, green: 0.973, blue: 0.949, alpha: 1)
            case .ocean: NSColor(srgbRed: 0.937, green: 0.965, blue: 1, alpha: 1)
            case .mint: NSColor(srgbRed: 0.945, green: 0.980, blue: 0.965, alpha: 1)
            }
        }
        var tentative: NSColor {
            switch self {
            case .amber: NSColor(srgbRed: 1, green: 0.741, blue: 0.573, alpha: 1)
            case .ocean: NSColor(srgbRed: 0.647, green: 0.831, blue: 1, alpha: 1)
            case .mint: NSColor(srgbRed: 0.60, green: 0.96, blue: 0.73, alpha: 1)
            }
        }
    }
    enum Motion: String, CaseIterable {
        case gentle, expressive, still
        var title: String { rawValue.capitalized }
        var amount: CGFloat { self == .still ? 0 : self == .gentle ? 0.55 : 1 }
    }
    /// Tentative words emerge with a quiet, theme-coloured halo and settle to
    /// the normal foreground. No underline, artificial keystroke delay or blur
    /// of the glyph itself. A still preset keeps the static accent without glow.
    func tentativeAttributes(font: NSFont) -> [NSAttributedString.Key: Any] {
        // A small weight distinction is readable without depending on colour or animation.
        let provisionalFont = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        var attributes: [NSAttributedString.Key: Any] = [.font: provisionalFont, .foregroundColor: theme.tentative]
        if motion != .still {
            let glow = NSShadow()
            glow.shadowColor = theme.color.withAlphaComponent(0.38)
            glow.shadowBlurRadius = 2.5
            glow.shadowOffset = .zero
            attributes[.shadow] = glow
        }
        return attributes
    }
    let theme: Theme
    let motion: Motion
    init(theme: String?, motion: String?) {
        self.theme = Theme(rawValue: theme ?? "") ?? .amber
        self.motion = Motion(rawValue: motion ?? "") ?? .gentle
    }
    static var current: PillStyle {
        PillStyle(theme: UserDefaults.standard.string(forKey: "pillTheme"),
                  motion: UserDefaults.standard.string(forKey: "pillMotion"))
    }
}

/// Static, cached artwork behind Koa. The audio meter and Koa supply the motion.
/// The same view is used in the real popup and the appearance sample.
@MainActor final class KoaStage: NSView {
    private let centreX: CGFloat
    var theme = PillStyle.Theme.amber {
        didSet { if theme != oldValue { needsDisplay = true } }
    }

    init(centreX: CGFloat) {
        self.centreX = centreX
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("KoaStage")
        autoresizingMask = [.width, .height]
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext, bounds.height > 0 else { return }
        let centre = CGPoint(x: centreX, y: bounds.midY)
        let radius = centreX - 10
        let accent = theme.color
        let secondary: NSColor = switch theme {
        case .amber: NSColor(srgbRed: 1, green: 0.23, blue: 0.38, alpha: 1)
        case .ocean: NSColor(srgbRed: 0.49, green: 0.36, blue: 1, alpha: 1)
        case .mint: NSColor(srgbRed: 0.02, green: 0.72, blue: 0.83, alpha: 1)
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func glow(_ at: CGPoint, _ color: NSColor, radius: CGFloat, strength: CGFloat) {
            let colors = [color.withAlphaComponent(strength).cgColor, color.withAlphaComponent(0).cgColor]
            guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) else { return }
            c.drawRadialGradient(gradient, startCenter: at, startRadius: 0, endCenter: at,
                                 endRadius: radius, options: [])
        }
        glow(CGPoint(x: 0, y: 0), secondary, radius: 144, strength: 0.48)
        glow(centre, accent, radius: 78, strength: 0.38)
        glow(CGPoint(x: bounds.maxX - 22, y: bounds.maxY + 25), accent, radius: 131, strength: 0.19)
        // Concentric engraving stays entirely to the left of the transcript.
        for i in 0..<3 {
            let r = radius + CGFloat(i) * 3
            c.setStrokeColor(accent.withAlphaComponent([0.65, 0.24, 0.12][i]).cgColor)
            c.setLineWidth(i == 0 ? 1 : 0.5)
            c.strokeEllipse(in: CGRect(x: centre.x - r, y: centre.y - r, width: 2 * r, height: 2 * r))
        }
        for angle in [0.89, 3.81] {
            let x = centre.x + (radius + 3) * cos(angle)
            let y = centre.y + (radius + 3) * sin(angle)
            glow(CGPoint(x: x, y: y), accent, radius: 7, strength: 0.75)
            c.setFillColor(theme.foreground.cgColor)
            c.fillEllipse(in: CGRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4))
        }
    }
}
