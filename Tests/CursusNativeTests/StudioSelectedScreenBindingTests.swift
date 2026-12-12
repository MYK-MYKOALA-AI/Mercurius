import CoreGraphics
import Testing
@testable import CursusVox

@Suite("Screen Studio picker geometry only")
struct StudioSelectedScreenBindingTests {
    @Test func permitsOnlySingleExplicitSource() {
        let size = CGSize(width: 1440, height: 900)
        let window = StudioSelectedScreenGeometry.validate(style: .window, windowIDs: [42], displayIDs: [],
                                                          size: size, pointPixelScale: 2)
        #expect(window?.source == .window(42))
        let display = StudioSelectedScreenGeometry.validate(style: .display, windowIDs: [], displayIDs: [9],
                                                           size: size, pointPixelScale: 1)
        #expect(display?.source == .display(9))
        for ids: [UInt32] in [[], [0], [1, 2]] {
            #expect(StudioSelectedScreenGeometry.validate(style: .window, windowIDs: ids, displayIDs: [9],
                                                         size: size, pointPixelScale: 1) == nil)
            #expect(StudioSelectedScreenGeometry.validate(style: .display, windowIDs: [42], displayIDs: ids,
                                                         size: size, pointPixelScale: 1) == nil)
        }
        #expect(StudioSelectedScreenGeometry.validate(style: .unsupported, windowIDs: [42], displayIDs: [9],
                                                     size: size, pointPixelScale: 1) == nil)
    }

    @Test func capsBuffersAndPreservesPortraitAspect() throws {
        let result = try #require(StudioSelectedScreenGeometry.validate(style: .window, windowIDs: [5], displayIDs: [],
                                                                       size: CGSize(width: 1080, height: 1920),
                                                                       pointPixelScale: 2))
        #expect(result.width == 1080)
        #expect(result.height == 1920)
        #expect(result.width * result.height <= 1920 * 1080)
        let large = try #require(StudioSelectedScreenGeometry.validate(style: .display, windowIDs: [], displayIDs: [6],
                                                                      size: CGSize(width: 3024, height: 1964),
                                                                      pointPixelScale: 2))
        #expect(large.width * large.height <= 1920 * 1080)
        #expect(large.width.isMultiple(of: 2) && large.height.isMultiple(of: 2))
        #expect(abs(Double(large.width) / Double(large.height) - 3024.0 / 1964.0) < 0.01)
    }

    @Test func invalidGeometryRefusesWithoutFallback() {
        for size in [CGSize.zero, CGSize(width: CGFloat.infinity, height: 10),
                     CGSize(width: 1, height: 1000), CGSize(width: 40000, height: 10)] {
            #expect(StudioSelectedScreenGeometry.validate(style: .window, windowIDs: [5], displayIDs: [],
                                                         size: size, pointPixelScale: 1) == nil)
        }
        #expect(StudioSelectedScreenGeometry.validate(style: .window, windowIDs: [5], displayIDs: [],
                                                     size: CGSize(width: 1000, height: 500),
                                                     pointPixelScale: .nan) == nil)
    }
}
