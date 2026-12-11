import Foundation
import Testing
import CoreMedia
import CoreVideo
import CursusCore
@testable import CursusVox

private actor BridgeDevice: StudioCameraDriver {
    private var state: (UUID, StudioCameraMailbox, @Sendable (StudioCameraFailure)->Void)?
    var picks = [String](), authorizations=0, stops=0
    private let delay:Bool, slowStop:Bool
    private var stopEntry:CheckedContinuation<Void,Never>?, stopGate:CheckedContinuation<Void,Never>?
    func untilStopping() async { if stopGate != nil {return};await withCheckedContinuation {stopEntry=$0} }
    func confirmHardwareStopped(){stopGate?.resume();stopGate=nil}
    private var grant:CheckedContinuation<Void,Never>?, pending:CheckedContinuation<Void,Never>?
    init(delay:Bool=false,slowStop:Bool=false){self.delay=delay;self.slowStop=slowStop}
    func choices() async -> [StudioCameraChoice] {[.init(id:"selected",name:"Test only",isContinuity:true)]}
    func authorizeAfterUserAction() async throws {
        authorizations += 1
        if delay {await withCheckedContinuation {grant=$0;pending?.resume();pending=nil}}
    }
    func untilGrant() async { if grant != nil {return};await withCheckedContinuation { pending=$0 } }
    func finishGrant(){grant?.resume();grant=nil}
    func open(id:String,token:UUID,mailbox:StudioCameraMailbox,failed:@escaping @Sendable (StudioCameraFailure)->Void) async throws {
        picks.append(id);state=(token,mailbox,failed);offer(9_950)
    }
    func stop(token:UUID) async {
        stops+=1
        if slowStop {await withCheckedContinuation {stopGate=$0;stopEntry?.resume();stopEntry=nil}}
        if state?.0==token {state=nil}
    }
    func disconnect(){state?.2(.disconnected)}
    func offer(_ ms:Int64) {
        guard let (token,box,_)=state else {return}
        var p: CVPixelBuffer?
        guard CVPixelBufferCreate(nil,4,4,kCVPixelFormatType_32BGRA,nil,&p)==kCVReturnSuccess,let p else {return}
        _=box.offer(p,pts:.init(value:ms,timescale:1000),token:token)
    }
}

@Suite @MainActor struct StudioSelectedCameraDriverTests {
    private func input(_ selected:String?,_ id:UUID=UUID()) throws->StudioCompositeInputs {
        var p=StudioCompositePlan(sessionID:id);_=p.chooseSource(.window(1));_=p.chooseCamera(selected)
        let inputs=p.begin(sessionID:id,available:.init(sources:[.window(1)],cameras:["selected","missing"]),visibleStop:true)
        return try #require(inputs)
    }
    private func t(_ ms:Int64)->CMTime {.init(value:ms,timescale:1000)}
    @Test func noImplicitEnumerationOrFallback() async throws {
        let native=BridgeDevice(),source=StudioCameraSource(driver:native),bridge=StudioSelectedCameraDriver(source:source)
        for name:String? in [nil,"selected"] {
            let i=try input(name)
            await #expect(throws:StudioCameraFailure.noExplicitChoice) { try await bridge.arm(inputs:i){_ in} }
        }
        _=await source.listChoicesAfterUserRequestsPicker()
        let i=try input("missing")
        await #expect(throws:StudioCameraFailure.noExplicitChoice) { try await bridge.arm(inputs:i){_ in} }
        #expect(await native.authorizations==0);#expect(await native.picks.isEmpty)
    }
    @Test func signedRelativeTimeAndFutureFrameNeverRetimedToOutput() async throws {
        let native=BridgeDevice(),source=StudioCameraSource(driver:native),bridge=StudioSelectedCameraDriver(source:source)
        _=await source.listChoicesAfterUserRequestsPicker();let i=try input("selected"),id=i.sessionID
        try await bridge.arm(inputs:i){_ in Issue.record("unexpected revoke")}
        #expect(bridge.latest(sessionID:id,at:.zero)==nil)
        try bridge.activate(sessionID:id,hostOrigin:t(10_000))
        let a=try #require(bridge.latest(sessionID:id,at:.zero))
        #expect(a.acquiredAt==t(-50));if case .camera(let c)=a.source {#expect(c=="selected")}else {Issue.record("wrong kind")}
        await native.offer(10_090)
        #expect(bridge.latest(sessionID:id,at:t(33))?.acquiredAt==t(-50))
        #expect(bridge.latest(sessionID:id,at:t(90))?.acquiredAt==t(90))
        #expect(bridge.latest(sessionID:id,at:t(50))==nil)
        // No unbounded display of a frozen camera or refresh using callback arrival time.
        #expect(bridge.latest(sessionID:id,at:t(441))==nil)
        #expect(bridge.latest(sessionID:UUID(),at:t(450))==nil)
        try await bridge.stop(sessionID:id);#expect(bridge.latest(sessionID:id,at:t(450))==nil)
    }
    @Test func persistentOneFrameLookaheadStillAdvancesOnActualTimes() async throws {
        let d=BridgeDevice(),s=StudioCameraSource(driver:d),b=StudioSelectedCameraDriver(source:s)
        _=await s.listChoicesAfterUserRequestsPicker();let i=try input("selected"),id=i.sessionID
        try await b.arm(inputs:i){_ in};try b.activate(sessionID:id,hostOrigin:t(10_000))
        for tick:Int64 in stride(from:0,through:600,by:30) {
            await d.offer(10_000+tick+10)
            #expect(b.latest(sessionID:id,at:t(tick))?.acquiredAt==t(tick==0 ? -50 : tick-20))
        }
        try await b.stop(sessionID:id)
    }
    @Test func returningAfterLongHiddenRunUsesHonestPreTickFrameThroughRetry() async throws {
        let d=BridgeDevice(),s=StudioCameraSource(driver:d),b=StudioSelectedCameraDriver(source:s)
        _=await s.listChoicesAfterUserRequestsPicker();let i=try input("selected"),id=i.sessionID
        try await b.arm(inputs:i){_ in};try b.activate(sessionID:id,hostOrigin:t(10_000))
        // Screen-only until t=720ms; coordinator polls this opted-in camera but discards
        // the result instead of passing any of its pixels to the writer.
        for tick:Int64 in stride(from:0,through:690,by:30) {
            await d.offer(10_000+tick+33);_=b.latest(sessionID:id,at:t(tick))
            // Backpressure retry: monotonic camera timestamp, same output tick.
            await d.offer(10_000+tick+50);_=b.latest(sessionID:id,at:t(tick))
        }
        // First face-visible frame must select t=693ms, not a future frame or the stale original.
        await d.offer(10_753)
        let shown=try #require(b.latest(sessionID:id,at:t(720)))
        #expect(shown.acquiredAt==t(693))
        #expect(await d.authorizations==1);#expect(await d.picks==["selected"])
        try await b.stop(sessionID:id)
    }
    @Test func unpolledGapWithOnlyFutureSampleCannotInventAPreTickFrame() async throws {
        let d=BridgeDevice(),s=StudioCameraSource(driver:d),b=StudioSelectedCameraDriver(source:s)
        _=await s.listChoicesAfterUserRequestsPicker();let i=try input("selected"),id=i.sessionID
        try await b.arm(inputs:i){_ in};try b.activate(sessionID:id,hostOrigin:t(10_000))
        await d.offer(10_690);await d.offer(10_740)  // latest-only mailbox replaces the earlier one
        #expect(b.latest(sessionID:id,at:t(700))==nil)
        #expect(b.latest(sessionID:id,at:t(740))?.acquiredAt==t(740))
        // 350ms is inclusive; no retiming and no extension of stale camera frames.
        #expect(b.latest(sessionID:id,at:t(1090))?.acquiredAt==t(740))
        #expect(b.latest(sessionID:id,at:t(1091))==nil)
        try await b.stop(sessionID:id)
    }
    @Test func tooOldOrEntirelyFutureAtActivationRefused() async throws {
        for ms:Int64 in [9_940,10_301] {
            let native=BridgeDevice(),source=StudioCameraSource(driver:native),bridge=StudioSelectedCameraDriver(source:source)
            _=await source.listChoicesAfterUserRequestsPicker();let i=try input("selected")
            try await bridge.arm(inputs:i){_ in}
            #expect(throws:StudioCameraFailure.invalidFrames){ try bridge.activate(sessionID:i.sessionID,hostOrigin:t(ms)) }
            try await bridge.stop(sessionID:i.sessionID)
        }
    }
    @Test func invalidationDropsRetainedPixelsAndCallsCoordinatorOnlyOnce() async throws {
        let native=BridgeDevice(),source=StudioCameraSource(driver:native),bridge=StudioSelectedCameraDriver(source:source)
        _=await source.listChoicesAfterUserRequestsPicker();let i=try input("selected");var revoked=[UUID]()
        try await bridge.arm(inputs:i){revoked.append($0)};try bridge.activate(sessionID:i.sessionID,hostOrigin:t(10_000))
        #expect(bridge.latest(sessionID:i.sessionID,at:.zero) != nil)
        await native.disconnect();await native.disconnect()
        #expect(bridge.latest(sessionID:i.sessionID,at:t(33))==nil)
        for _ in 0..<200 where revoked.isEmpty {await Task.yield()}
        #expect(revoked==[i.sessionID])
        try await bridge.stop(sessionID:i.sessionID);#expect(await native.stops>0)
    }
    @Test func stopAfterDisconnectWaitsForActualAcquisitionShutdown() async throws {
        let d=BridgeDevice(slowStop:true),s=StudioCameraSource(driver:d),b=StudioSelectedCameraDriver(source:s)
        _=await s.listChoicesAfterUserRequestsPicker();let i=try input("selected")
        try await b.arm(inputs:i){_ in};try b.activate(sessionID:i.sessionID,hostOrigin:t(10_000))
        await d.disconnect();await d.untilStopping()
        var ended=false
        let join=Task {@MainActor in try await b.stop(sessionID:i.sessionID);ended=true}
        for _ in 0..<8 {await Task.yield()}
        #expect(!ended);#expect(await d.stops==1)
        await d.confirmHardwareStopped();try await join.value;#expect(ended);#expect(await d.stops==1)
    }
    @Test func stopDuringPermissionWaitNeverOpensLateDevice() async throws {
        let native=BridgeDevice(delay:true),source=StudioCameraSource(driver:native),bridge=StudioSelectedCameraDriver(source:source)
        _=await source.listChoicesAfterUserRequestsPicker();let i=try input("selected")
        let a=Task {try await bridge.arm(inputs:i){_ in}}
        await native.untilGrant();try await bridge.stop(sessionID:i.sessionID);await native.finishGrant()
        await #expect(throws:StudioCameraFailure.cancelled){try await a.value}
        #expect(await native.picks.isEmpty);#expect(bridge.latest(sessionID:i.sessionID,at:.zero)==nil)
    }
}
