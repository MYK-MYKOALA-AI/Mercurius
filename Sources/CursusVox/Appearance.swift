import SwiftUI
import CoreText

extension Color {
    init(hex: Int) {
        self.init(.sRGB, red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
    static let secondaryText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.76, alpha: 1) : NSColor(white: 0.38, alpha: 1)
    })
    static let espresso = Color(hex: 0x1A100C)
    static let cream = Color(hex: 0xFFF4E7)
    static let peach = Color(hex: 0xE9A283)
    static let clay = Color(hex: 0x953E26)
    static let live = Color(hex: 0xFF5B18)
    static let mercury = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 233/255, green: 162/255, blue: 131/255, alpha: 1)
            : NSColor(srgbRed: 149/255, green: 62/255, blue: 38/255, alpha: 1)
    })
}

@MainActor enum Artwork {
    static var root = Bundle.main.resourceURL
    static func headline() -> Font {
        guard let url = root?.appendingPathComponent("PixelifySans.ttf"),
              let data = CGDataProvider(url: url as CFURL), let font = CGFont(data) else {
            return .system(size: 31, weight: .medium, design: .monospaced)
        }
        return Font(CTFontCreateWithGraphicsFont(font, 31, nil, nil))
    }
    static func koa(_ mood: String) -> NSImage? {
        root.flatMap { NSImage(contentsOf: $0.appendingPathComponent("Koa/koa-\(mood)-512.png")) }
    }
    // Two open feather gaps remain legible at menu-bar scale.
    static func helmet() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 13), flipped: true) { _ in
            NSColor.black.setFill()
            let path = NSBezierPath()
            path.move(to: .init(x: 0, y: 0))
            path.curve(to: .init(x: 8, y: 3), controlPoint1: .init(x: 4, y: 2), controlPoint2: .init(x: 8, y: 0))
            path.line(to: .init(x: 8, y: 4))
            path.line(to: .init(x: 10, y: 5))
            path.curve(to: .init(x: 6, y: 3), controlPoint1: .init(x: 6, y: 6), controlPoint2: .init(x: 7, y: 4))
            path.curve(to: .zero, controlPoint1: .init(x: 2, y: 3), controlPoint2: .init(x: 0, y: 2))
            path.fill()
            func polygon(_ pts: [CGPoint]) {
                let p = NSBezierPath()
                p.move(to: pts[0])
                for point in pts.dropFirst() { p.line(to: point) }
                p.close(); p.fill()
            }
            polygon([.init(x:1,y:3.6), .init(x:5.8,y:4), .init(x:6,y:5), .init(x:2.5,y:5.2)])
            polygon([.init(x:2.5,y:6.2), .init(x:6.5,y:5.7), .init(x:7.2,y:6.5), .init(x:4,y:7.7)])
            let brim = NSBezierPath()
            brim.move(to: .init(x: 1, y: 13))
            brim.curve(to: .init(x: 17.9, y: 5), controlPoint1: .init(x: 5, y: 7), controlPoint2: .init(x: 17, y: 1))
            brim.curve(to: .init(x: 1, y: 13), controlPoint1: .init(x: 14, y: 4), controlPoint2: .init(x: 6, y: 13))
            brim.fill()
            polygon([.init(x: 7.8,y:0.8), .init(x:11,y:0.3), .init(x:14,y:2), .init(x:9.4,y:4)])
            return true
        }
        image.isTemplate = true
        return image
    }
}

struct KeyCaps: View {
    let keys: [String]
    var lit = false
    var body: some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { key in
                Text(key).font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(lit ? Color.clay : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
            }
        }.accessibilityElement(children: .combine)
    }
}

struct AccentAction: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(scheme == .dark ? Color.peach : Color.clay)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
