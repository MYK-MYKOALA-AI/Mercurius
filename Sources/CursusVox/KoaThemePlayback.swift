import AppKit
import ImageIO
import UniformTypeIdentifiers

// Studio gestures are decoration, not delivery status. Never celebrate an uncertain paste.
enum KoaThemeArt: String, CaseIterable, Sendable {
    case still, walk, think, jump, settle
    var count: Int {
        switch self { case .still: 1; case .walk: 24; case .think: 48; case .jump, .settle: 36 }
    }
}

struct KoaThemeCue: Equatable, Sendable {
    let art: KoaThemeArt
    let index: Int
    static let resting = KoaThemeCue(art: .still, index: 0)
    static func select(mood: KoaDirector.Mood, expressive: Bool, reduced: Bool, elapsed: Double) -> Self {
        guard !reduced, elapsed.isFinite, elapsed >= 0 else { return .resting }
        let art: KoaThemeArt, duration: Double
        switch mood {
        case .listening: art = expressive ? .walk : .settle; duration = expressive ? 1 : 1.3
        case .thinking: art = .think; duration = 2
        // A confirmed paste is normally shown for one second. Always land before it disappears.
        case .happy: art = expressive ? .jump : .settle; duration = expressive ? 0.82 : 0.92
        case .oops, .shrug: return .resting
        }
        guard elapsed < duration else { return .resting }
        return Self(art: art, index: min(art.count - 1, Int(elapsed / duration * Double(art.count))))
    }
}

// One horizontal, 144-pixel strip. Cropping only on integral x boundaries avoids
// cross-frame interpolation and doesn't depend on a CALayer or flipped AppKit coordinate space.
struct KoaThemeStrip: @unchecked Sendable {
    private let image: CGImage
    let count: Int
    init?(image: CGImage, art: KoaThemeArt) {
        guard image.width == 144 * art.count, image.height == 144,
              [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo) else { return nil }
        self.image = image; count = art.count
    }
    func frame(_ index: Int) -> CGImage? {
        guard (0..<count).contains(index) else { return nil }
        return image.cropping(to: CGRect(x: CGFloat(144 * index), y: 0, width: 144, height: 144))
    }
}

// A single actor serializes expensive ImageIO work even during rapid theme/OS-setting changes.
actor KoaThemeDecoder {
    static let shared = KoaThemeDecoder()
    func read(root: URL, theme: String, art: KoaThemeArt) -> KoaThemeStrip? {
        guard !Task.isCancelled, ["amber","ocean","mint"].contains(theme) else { return nil }
        let url = root.appendingPathComponent(theme).appendingPathComponent(art.rawValue + ".png")
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let bytes = info.fileSize, (1...6_000_000).contains(bytes),
              let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(src), CFEqual(type, UTType.png.identifier as CFString), CGImageSourceGetCount(src) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString:Any],
              (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == 144 * art.count,
              (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == 144,
              !Task.isCancelled,
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              !Task.isCancelled else { return nil }
        return KoaThemeStrip(image: img, art: art)
    }
}

@MainActor final class KoaThemeShelf {
    typealias Load = @Sendable (URL, String, KoaThemeArt) async -> KoaThemeStrip?
    private let root: URL?
    private let load: Load
    private var theme: String?
    private var generation = 0
    private var stillTask: Task<Void,Never>?, clipTask: Task<Void,Never>?
    private var stillImage: CGImage?, sheet: KoaThemeStrip?, currentImage: CGImage?
    private var attemptedStill = false, requested: KoaThemeArt?, currentIndex: Int?
    init(root: URL? = Bundle.main.resourceURL?.appendingPathComponent("Koa/ThemeSets",isDirectory:true),
         load: Load? = nil) {
        self.root = root; self.load = load ?? { root, theme, art in await KoaThemeDecoder.shared.read(root:root,theme:theme,art:art) }
    }
    func reset() {
        generation &+= 1
        stillTask?.cancel(); clipTask?.cancel(); stillTask=nil; clipTask=nil
        theme=nil; attemptedStill=false; requested=nil; sheet=nil; currentIndex=nil; currentImage=nil; stillImage=nil
    }
    func image(theme selected: String, cue: KoaThemeCue) -> CGImage? {
        guard let root else { return nil }
        if theme != selected { reset(); theme=selected }
        let token = generation, loader = load
        if !attemptedStill {
            attemptedStill = true
            stillTask = Task { [weak self] in
                let value=await loader(root,selected,.still)
                guard !Task.isCancelled, let self, self.generation==token else { return }
                self.stillImage=value?.frame(0); self.stillTask=nil
            }
        }
        if requested != cue.art {
            clipTask?.cancel(); clipTask=nil; sheet=nil; currentImage=nil; currentIndex=nil
            requested=cue.art
            if cue.art != .still {
                let art=cue.art
                clipTask=Task { [weak self] in
                    let value=await loader(root,selected,art)
                    guard !Task.isCancelled, let self, self.generation==token, self.requested==art else { return }
                    self.sheet=value; self.clipTask=nil
                }
            }
        }
        guard cue.art != .still else { return stillImage }
        guard let sheet else { return clipTask == nil ? nil : stillImage }
        if currentIndex != cue.index { currentIndex=cue.index; currentImage=sheet.frame(cue.index) }
        return currentImage ?? stillImage
    }
}
