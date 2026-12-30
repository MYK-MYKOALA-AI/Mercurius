import SwiftUI

struct PixelKoa: View {
    enum Mood { case listen, blink, happy, think, oops }
    var mood: Mood
    private static let half = [
        ".......HHHHH","..FFF.HHFFFF",".FFFFFHFFFFF","FFEEFCCFFFFF",
        "FEEEFCCFFFFF","FEEEFCCFFFFF","FFEEFCCFKFFF",".FFFFCCFKFNN",
        "..FFFCCFFFNN","....F.FFFFNN","......FFFWNN",".......FWWWW",
        "........FWWM",".........FFF"
    ]
    private static let palette: [Character: Color] = [
        "F": Color(hex: 0xE2936F), "E": Color(hex: 0xFFF1E2), "N": Color(hex: 0x2A130C),
        "K": Color(hex: 0x2A130C), "M": Color(hex: 0x7A3420), "W": Color(hex: 0xFFE3CF),
        "H": .cream, "C": .clay
    ]
    var grid: [[Character]] {
        var g = Self.half.map { Array($0) + Array($0.reversed()) }
        for y in 6...7 { for x in [8,15] { g[y][x] = "F" } }
        let eyes: [(Int, Int)] = switch mood {
        case .listen: [(6,8),(7,8),(6,15),(7,15)]
        case .blink: [(7,7),(7,8),(7,15),(7,16)]
        case .happy: [(7,7),(6,8),(7,9),(7,14),(6,15),(7,16)]
        case .think: [(5,9),(6,9),(5,16),(6,16)]
        case .oops: [(6,7),(7,8),(6,9),(6,14),(7,15),(6,16)]
        }
        for (y,x) in eyes { g[y][x] = "K" }
        if mood == .oops || mood == .happy { g[12][10] = "M"; g[12][13] = "M" }
        if mood == .oops { g[12][11] = "W"; g[12][12] = "W" }
        for (y,x) in [(9,18),(10,18),(11,17),(12,16),(12,15)] { g[y][x] = "H" }
        return g
    }
    var body: some View {
        Canvas { context, size in
            // One extra point on each side keeps the outer edge inside the canvas.
            var silhouette = Path()
            var pixels: [(CGRect, Color)] = []
            for (y,row) in grid.enumerated() {
                for (x,cell) in row.enumerated() {
                    guard let color = Self.palette[cell] else { continue }
                    let left = (CGFloat(x)*(size.width-2)/24).rounded()
                    let top = (CGFloat(y)*(size.height-2)/14).rounded()
                    let box = CGRect(x: left+1, y: top+1,
                        width: (CGFloat(x+1)*(size.width-2)/24).rounded()-left,
                        height: (CGFloat(y+1)*(size.height-2)/14).rounded()-top)
                    silhouette.addRect(box.insetBy(dx: -1, dy: -1))
                    pixels.append((box, color))
                }
            }
            context.fill(silhouette, with: .color(.espresso))
            for (box,color) in pixels { context.fill(Path(box), with: .color(color)) }
        }.frame(width: 46, height: 28).accessibilityHidden(true)
    }
}
