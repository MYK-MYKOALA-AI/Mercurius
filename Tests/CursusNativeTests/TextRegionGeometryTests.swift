import Foundation
import Testing
@testable import CursusVox

@Test func regionOnOffsetDisplayUsesPrimaryCoordinates() throws {
    let g = TextRegionGeometry.self
    let window = try #require(g.globalWindow(CGRect(x: -500, y: -150, width: 400, height: 300), primaryTop: 900))
    #expect(window == CGRect(x: -500, y: 750, width: 400, height: 300))
    let drag = try #require(g.dragged(from: CGPoint(x: -150, y: 990), to: CGPoint(x: -350, y: 810), in: window))
    #expect(g.windowLocal(drag, window: window) == CGRect(x: 150, y: 60, width: 200, height: 180))
}

@Test func regionNeverWidensToHiddenWindowOrNeighboringDisplay() throws {
    let g = TextRegionGeometry.self, w = CGRect(x: -100, y: 12, width: 600, height: 400)
    let tile = try #require(g.tile(w, display: CGRect(x: 0, y: 0, width: 300, height: 200)))
    let s = try #require(g.dragged(from: CGPoint(x: 90, y: 45), to: CGPoint(x: -9999, y: 5000), in: tile))
    #expect(s == CGRect(x: 0, y: 45, width: 90, height: 155))
    #expect(g.windowLocal(s, window: w) == CGRect(x: 100, y: 212, width: 90, height: 155))
    #expect(g.dragged(from: CGPoint(x: -1, y: 60), to: .zero, in: tile) == nil)
    #expect(g.windowLocal(CGRect(x: -101, y: 30, width: 80, height: 80), window: w) == nil)
}

@Test func regionFailsClosedOnTinyOrInvalidSelection() {
    let g = TextRegionGeometry.self, w = CGRect(x: 0, y: 0, width: 100, height: 100)
    #expect(g.globalWindow(.null, primaryTop: 100) == nil && g.globalWindow(.infinite, primaryTop: 100) == nil)
    #expect(g.globalWindow(w, primaryTop: .nan) == nil)
    #expect(g.tile(w, display: CGRect(x: 200, y: 200, width: 80, height: 80)) == nil)
    #expect(g.windowLocal(CGRect(x: 1, y: 1, width: 3, height: 20), window: w) == nil)
    #expect(g.dragged(from: .zero, to: CGPoint(x: CGFloat.infinity, y: 2), in: w) == nil)
}
