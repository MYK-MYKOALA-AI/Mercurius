import AppKit

// Small native presets share the same rendered Koa clips. No new assets or renderer.
struct PillStyle {
    enum Theme: String, CaseIterable {
        case amber, ocean, mint
        var title: String { rawValue.capitalized }
        var color: NSColor {
            switch self {
            case .amber: NSColor(srgbRed: 1, green: 0.616, blue: 0.404, alpha: 1)
            case .ocean: NSColor(srgbRed: 0.478, green: 0.749, blue: 1, alpha: 1)
            case .mint: NSColor(srgbRed: 0.514, green: 0.878, blue: 0.686, alpha: 1)
            }
        }
        // Opaque surfaces keep words readable over any window.
        var surface: NSColor {
            switch self {
            case .amber: NSColor(srgbRed: 0.133, green: 0.125, blue: 0.122, alpha: 1)
            case .ocean: NSColor(srgbRed: 0.106, green: 0.133, blue: 0.169, alpha: 1)
            case .mint: NSColor(srgbRed: 0.106, green: 0.141, blue: 0.129, alpha: 1)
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
            case .mint: NSColor(srgbRed: 0.651, green: 0.918, blue: 0.780, alpha: 1)
            }
        }
    }
    enum Motion: String, CaseIterable {
        case gentle, expressive, still
        var title: String { rawValue.capitalized }
        var amount: CGFloat { self == .still ? 0 : self == .gentle ? 0.55 : 1 }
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
