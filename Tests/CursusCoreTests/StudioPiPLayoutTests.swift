import Foundation
import CoreGraphics
import XCTest
@testable import CursusCore

final class StudioPiPLayoutTests: XCTestCase {
    func testCornersAndDragRoundTripStayInOutputForWideAndVertical() throws {
        for sz in [CGSize(width:1920,height:1080), CGSize(width:1080,height:1920),
                   CGSize(width:853,height:479),CGSize(width:640,height:640)] {
            let bounds=CGRect(x:27,y:42,width:617,height:309)
            let stage=try XCTUnwrap(StudioPiPLayout.previewCanvas(canvas:sz,in:bounds))
            for x in [0.0,0.25,0.5,1] { for y in [0.0,0.32,0.5,1] {
                let p=StudioPiPPlacement(x:x,y:y)
                let r=try XCTUnwrap(StudioPiPLayout.overlayRect(placement:p,canvas:sz))
                let q=try XCTUnwrap(StudioPiPLayout.previewOverlay(placement:p,canvas:sz,in:bounds))
                XCTAssertTrue(CGRect(origin:.zero,size:sz).contains(r));XCTAssertTrue(stage.contains(q))
                XCTAssertEqual(r.width/r.height,4.0/3.0,accuracy:1e-8)
                XCTAssertLessThanOrEqual(r.width,sz.width*0.28+1e-8)
                XCTAssertLessThanOrEqual(r.height,sz.height*0.36+1e-8)
                let flip=StudioPiPLayout.bottomLeftRect(r,height:sz.height)
                XCTAssertEqual(flip.minY,sz.height-r.maxY,accuracy:1e-8)
                let back=StudioPiPLayout.bottomLeftRect(flip,height:sz.height)
                XCTAssertEqual(back.minX,r.minX,accuracy:1e-8);XCTAssertEqual(back.minY,r.minY,accuracy:1e-8)
                for a: CGFloat in [0,0.5,1] {
                    let grab=CGPoint(x:a,y:1-a)
                    let hit=CGPoint(x:q.minX+q.width*grab.x,y:q.minY+q.height*grab.y)
                    let result=try XCTUnwrap(StudioPiPLayout.dragged(pointer:hit,grab:grab,canvas:sz,in:bounds))
                    XCTAssertEqual(result.x,x,accuracy:1e-8); XCTAssertEqual(result.y,y,accuracy:1e-8)
                }
            } }
        }
    }
    func testAspectFitKeepsWholeScreenAndOnlyCameraIsCropped() throws {
        let src=CGSize(width:1920,height:1080)
        let portrait=CGRect(origin:.zero,size:CGSize(width:1080,height:1920))
        let fit=try XCTUnwrap(StudioPiPLayout.screenMapping(source:src,into:portrait))
        XCTAssertEqual(fit.sourceRect,CGRect(origin:.zero,size:src))
        XCTAssertEqual(fit.destinationRect.width,1080,accuracy:0.01)
        XCTAssertEqual(fit.destinationRect.height,607.5,accuracy:0.01)
        XCTAssertEqual(fit.destinationRect.midY,960,accuracy:0.01)
        let wide=CGRect(origin:.zero,size:CGSize(width:1920,height:1080))
        let vertical=try XCTUnwrap(StudioPiPLayout.screenMapping(source:portrait.size,into:wide))
        XCTAssertEqual(vertical.sourceRect,portrait)
        XCTAssertEqual(vertical.destinationRect.width,607.5,accuracy:0.01)
        XCTAssertEqual(vertical.destinationRect.midX,960,accuracy:0.01)
        let crop=try XCTUnwrap(StudioPiPLayout.centerCrop(source:src,into:CGSize(width:400,height:300)))
        XCTAssertEqual(crop,CGRect(x:240,y:0,width:1440,height:1080))
    }
    func testDragOutsideClampsAndInvalidLayoutNeverMutatesPosition() throws {
        let sz=CGSize(width:1920,height:1080);let b=CGRect(x:3,y:11,width:300,height:500)
        XCTAssertEqual(StudioPiPLayout.dragged(pointer:.init(x:-1000,y:6000),grab:.zero,canvas:sz,in:b),.corner(.bottomLeft))
        XCTAssertNil(StudioPiPLayout.dragged(pointer:.init(x:CGFloat.nan,y:0),grab:.zero,canvas:sz,in:b))
        XCTAssertNil(StudioPiPLayout.overlayRect(placement:.corner(.topLeft),canvas:.zero))
        XCTAssertNil(StudioPiPLayout.centerCrop(source:sz,into:CGSize(width:7,height:0)))
        XCTAssertNil(StudioPiPLayout.previewCanvas(canvas:sz,in:.null))
    }
}
