// Render both optical sizes from a single source SVG. At small sizes replace
// the fine curls and collar with three open locks and a solid neck.
import AppKit

let source = try String(contentsOfFile: "Design/Brand/mercury-icon.svg", encoding: .utf8)
let full = source.replacingOccurrences(of: "#000000", with: "#FFF1E2")
let small = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="512" height="512">
<g fill="#FFF1E2">
<path d="M1 8 Q15 10 34 5 Q47 2 46 13 Q45 21 54 21 Q48 18 50 12 Q52 7 48 5 Q68 -2 80 12 L62 18 Q94 10 99 17 Q101 22 88 29 Q97 19 90 19 Q68 18 7 54 Q12 46 19 40 L22 32 L27 34 L43 26 Q35 21 34 12 Q4 22 1 8Z"/>
<path d="M8 21 L32 16 L34 20 Q14 29 8 21 M16 28 L35 23 L38 26 Q21 35 16 28"/>
<path d="M82 26 L93 50 L86 52 Q89 56 84 58 L87 62 L85 64 Q90 76 70 71 L55 65 Q58 72 68 76 Q62 85 64 100 H12 Q17 88 31 82 Q39 76 40 61 Q33 65 31 73 Q23 68 30 58 Q23 59 18 66 Q14 55 29 49 Q43 47 49 39 Q57 34 66 34 Q74 34 82 26Z"/>
</g><path d="M69 41 L81 37 L79 44 L75 42Z M41 52 Q44 43 55 44 Q47 49 51 56 Q45 56 45 51Z M57 42 Q60 37 68 37 Q61 40 63 46Z" fill="#953E26"/>
</svg>
"""
for (index, svg) in [full, small].enumerated() {
    guard let image = NSImage(data: Data(svg.utf8)) else { fatalError("Invalid icon") }
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185).addClip()
    NSColor(srgbRed: 149/255, green: 62/255, blue: 38/255, alpha: 1).setFill()
    tile.fill()
    image.draw(in: tile)
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[index+1]))
}
