import AppKit

// Small native presets; their stored identifiers also select the optional recording-pill artwork.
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
