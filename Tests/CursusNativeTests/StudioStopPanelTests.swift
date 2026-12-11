import AppKit
import Testing
@testable import CursusVox

@MainActor @Suite struct StudioStopPanelTests {
    @Test func missingOrOffSpaceStopAffordanceIsNotReachable() {
        let screen=NSRect(x:100,y:100,width:600,height:400)
        let button=NSRect(x:530,y:430,width:142,height:35)
        sa(ordered:true,space:true,occluded:false,enabled:true,button:button,screen:screen,expected:true)
        sa(ordered:false,space:true,occluded:false,enabled:true,button:button,screen:screen,expected:false)
        sa(ordered:true,space:false,occluded:false,enabled:true,button:button,screen:screen,expected:false)
        sa(ordered:true,space:true,occluded:true,enabled:true,button:button,screen:screen,expected:false)
        sa(ordered:true,space:true,occluded:false,enabled:false,button:button,screen:screen,expected:false)
        sa(ordered:true,space:true,occluded:false,enabled:true,button:button.offsetBy(dx:40,dy:0),screen:screen,expected:false)
    }
    @Test func onlyOurWindowMayOwnTheStopCenter() {
        #expect(StudioStopTarget.matchesHit(window:31,hit:31))
        #expect(!StudioStopTarget.matchesHit(window:31,hit:0))
        #expect(!StudioStopTarget.matchesHit(window:31,hit:32))
        #expect(!StudioStopTarget.matchesHit(window:0,hit:0))
    }
    private func sa(ordered:Bool,space:Bool,occluded:Bool,enabled:Bool,button:NSRect,screen:NSRect,expected:Bool) {
        #expect(StudioStopTarget.geometryAllows(ordered:ordered,onActiveSpace:space,visible:!occluded,
            actionable:enabled,control:button,safeFrame:screen)==expected)
    }
}
