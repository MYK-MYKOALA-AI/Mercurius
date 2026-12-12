import Foundation
import Testing
import CoreMedia
import CoreVideo
@testable import CursusVox

private actor CameraDouble: StudioCameraDriver {
    struct Use: Sendable { let id: String, t: UUID, box: StudioCameraMailbox, fail: @Sendable (StudioCameraFailure) -> Void }
    let delayGrant: Bool, grant: Bool
    var discovered = true, events = [String](), uses = [Use]()
    private var grantWait: CheckedContinuation<Void, Never>?, promptWait: CheckedContinuation<Void, Never>?
    private var stoppedWait: CheckedContinuation<Void, Never>?
    init(delayGrant: Bool = false, grant: Bool = true) { self.delayGrant=delayGrant;self.grant=grant }
    func choices() async -> [StudioCameraChoice] {
        events.append("list")
        return [.init(id:"fixture-A",name:"Synthetic A",isContinuity:false),
                .init(id:"fixture-B",name:"Synthetic Phone",isContinuity:true)]
    }
    func authorizeAfterUserAction() async throws {
        events.append("authorize")
        if delayGrant { await withCheckedContinuation { grantWait=$0; promptWait?.resume(); promptWait=nil } }
        if !grant { throw StudioCameraFailure.permissionDenied }
    }
    func waitUntilPrompt() async {
        if grantWait != nil { return }; await withCheckedContinuation { promptWait=$0 }
    }
    func releaseGrant() { grantWait?.resume(); grantWait=nil }
    func setMissing() { discovered=false }
    func open(id:String,token:UUID,mailbox:StudioCameraMailbox,failed:@escaping @Sendable(StudioCameraFailure)->Void) async throws {
        events.append("open:"+id); guard discovered else { throw StudioCameraFailure.disconnected }
        uses.append(.init(id:id,t:token,box:mailbox,fail:failed))
    }
    func stop(token: UUID) async { events.append("stop"); stoppedWait?.resume(); stoppedWait=nil }
    func waitForStop() async {
        if events.contains("stop") { return }; await withCheckedContinuation { stoppedWait=$0 }
    }
    func offer(_ index:Int,_ tick:Int64) -> Bool {
        var p: CVPixelBuffer?
        guard CVPixelBufferCreate(nil,4,4,kCVPixelFormatType_32BGRA,nil,&p)==kCVReturnSuccess, let p else { return false }
        let u=uses[index];return u.box.offer(p,pts:.init(value:tick,timescale:30),token:u.t)
    }
    func fail(_ index:Int,_ reason:StudioCameraFailure) { uses[index].fail(reason) }
}

@Suite @MainActor struct StudioCameraSourceTests {
    @Test func constructionAndPickerCannotPromptOrStart() async throws {
        let d=CameraDouble(), s=StudioCameraSource(driver:d)
        #expect(await d.events.isEmpty)
        let choices=await s.listChoicesAfterUserRequestsPicker()
        #expect(choices.map(\.id)==["fixture-A","fixture-B"]);#expect(choices[1].isContinuity)
        #expect(await d.events==["list"])
        await #expect(throws:StudioCameraFailure.noExplicitChoice) {
            try await s.startFromUserAction(sessionID:UUID(),selectedID:"unlisted"){ _ in Issue.record("unlisted failure callback") }
        }
        #expect(await d.events==["list"])
    }
    @Test func denialNeverOpensADevice() async {
        let d=CameraDouble(grant:false),s=StudioCameraSource(driver:d)
        _=await s.listChoicesAfterUserRequestsPicker()
        await #expect(throws:StudioCameraFailure.permissionDenied) {
            try await s.startFromUserAction(sessionID:UUID(),selectedID:"fixture-B"){_ in}
        }
        #expect(await d.events==["list","authorize","stop"])
    }
    @Test func vanishedSelectionNeverSubstitutesTheOtherCamera() async {
        let d=CameraDouble(),s=StudioCameraSource(driver:d)
        _=await s.listChoicesAfterUserRequestsPicker(); await d.setMissing()
        await #expect(throws:StudioCameraFailure.disconnected) {
            try await s.startFromUserAction(sessionID:UUID(),selectedID:"fixture-B"){_ in}
        }
        #expect(await d.events==["list","authorize","open:fixture-B","stop"])
    }
    @Test func stopSettlesStartWithoutWaitingForCameraPermission() async throws {
        let d = CameraDouble(delayGrant: true), s = StudioCameraSource(driver: d)
        _ = await s.listChoicesAfterUserRequestsPicker()
        let id = UUID()
        var settled = false
        let start = Task { @MainActor in
            defer { settled = true }
            try await s.startFromUserAction(sessionID: id, selectedID: "fixture-B") { _ in }
        }
        await d.waitUntilPrompt()
        await s.stop()
        // Bound the regression check, then always release the fake OS prompt.
        for _ in 0..<100 where !settled { try? await Task.sleep(for: .milliseconds(10)) }
        let settledBeforeGrant = settled
        await d.releaseGrant()
        await #expect(throws: StudioCameraFailure.cancelled) { try await start.value }
        #expect(settledBeforeGrant)
        #expect(!s.admitsFrames(for: id))
        #expect(await d.uses.isEmpty)
    }
    @Test func latePermissionGrantCannotOpenAfterStop() async {
        let d=CameraDouble(delayGrant:true),s=StudioCameraSource(driver:d)
        _=await s.listChoicesAfterUserRequestsPicker()
        let start = Task { @MainActor in try await s.startFromUserAction(sessionID:UUID(),selectedID:"fixture-B"){_ in} }
        await d.waitUntilPrompt();await s.stop();await d.releaseGrant()
        await #expect(throws:StudioCameraFailure.cancelled) { try await start.value }
        #expect(await d.uses.isEmpty)
    }
    @Test func explicitStreamIsOneFrameOnlyAndGenerationBoundEvenWithSameSessionID() async throws {
        let d=CameraDouble(),s=StudioCameraSource(driver:d),id=UUID()
        _=await s.listChoicesAfterUserRequestsPicker()
        try await s.startFromUserAction(sessionID:id,selectedID:"fixture-B"){_ in}
        #expect(await d.offer(0,1));#expect(await d.offer(0,2))
        #expect(s.takeLatestFrame(for:UUID()) == nil)
        #expect(s.takeLatestFrame(for:id)?.presentationTime.value==2);#expect(s.takeLatestFrame(for:id)==nil)
        #expect(await d.offer(0,3));await s.stop();#expect(s.takeLatestFrame(for:id)==nil)
        _=await s.listChoicesAfterUserRequestsPicker()
        try await s.startFromUserAction(sessionID:id,selectedID:"fixture-A"){_ in Issue.record("stale failure leaked")}
        #expect(await d.offer(0,4)==false);await d.fail(0,.disconnected)
        #expect(await d.offer(1,5));#expect(s.takeLatestFrame(for:id)?.presentationTime.value==5)
        await s.stop()
    }
    @Test func revokeImmediatelyDropsPendingFramesAndNotifiesOnce() async throws {
        let d=CameraDouble(),s=StudioCameraSource(driver:d),id=UUID()
        var reasons=[StudioCameraFailure]()
        _=await s.listChoicesAfterUserRequestsPicker()
        try await s.startFromUserAction(sessionID:id,selectedID:"fixture-B"){reasons.append($0)}
        #expect(await d.offer(0,1));await d.fail(0,.permissionDenied);await d.fail(0,.disconnected)
        #expect(s.takeLatestFrame(for:id)==nil);#expect(await d.offer(0,2)==false)
        await d.waitForStop();#expect(reasons == [.permissionDenied])
    }
}
