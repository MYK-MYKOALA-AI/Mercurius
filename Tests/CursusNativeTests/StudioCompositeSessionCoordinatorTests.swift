import Foundation
import CursusCore
@preconcurrency import AVFoundation
import Testing
@testable import CursusVox

@MainActor private class CoordinatorFixtureDriver: StudioSessionScreenDriver {
    var starts=0,stops=0,activations=0,waitForStart=false,holdStop=false
    var startReply:CheckedContinuation<Void,Never>?,stopReply:CheckedContinuation<Void,Never>?
    var validID:UUID?, firstPTS=CMTime(seconds:100,preferredTimescale:600)
    func start(inputs:StudioCompositeInputs,sink:StudioCompositeSessionCoordinator) async throws {
        starts+=1;validID=inputs.sessionID
        if waitForStart {await withCheckedContinuation {startReply=$0}}
    }
    func firstFrameHostPTS(sessionID:UUID)->CMTime? {validID==sessionID ? firstPTS:nil}
    func activate(sessionID:UUID,hostOrigin:CMTime)throws {
        guard validID==sessionID,hostOrigin==firstPTS else{throw StudioCompositeSessionCoordinator.Failure.stale}
        activations+=1
    }
    func stop(sessionID:UUID) async throws {
        guard validID==sessionID else{throw StudioCompositeSessionCoordinator.Failure.stale}
        stops+=1
        if holdStop {await withCheckedContinuation {stopReply=$0}}
    }
    func allowStart(){let c=startReply;startReply=nil;c?.resume()}
    func allowStop(){let c=stopReply;stopReply=nil;c?.resume()}
}
@MainActor private final class CoordinatorFixtureCamera: CoordinatorFixtureDriver, StudioSessionCameraDriver {
    var image: CVPixelBuffer?
    func latest(sessionID:UUID,at t:CMTime)->StudioCompositeFrame? {
        guard validID==sessionID,let image else{return nil}
        return .init(sessionID:sessionID,source:.camera("cam"),buffer:image,acquiredAt:t)
    }
}
@MainActor private final class StudioFixtureClock {var seconds=100.0;var host:CMTime{CMTime(seconds:seconds,preferredTimescale:600)}}
@Suite(.serialized) @MainActor struct StudioCompositeSessionCoordinatorTests {
    private func setup() throws->(URL,StudioCompositePlan,CoordinatorFixtureDriver,StudioFixtureClock) {
        let id=UUID(),folder=FileManager.default.temporaryDirectory.appendingPathComponent("mercurius-coordinator-"+id.uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        var p=StudioCompositePlan(sessionID:id);p.chooseSource(.window(42))
        return(folder.appendingPathComponent("verified.mp4"),p,CoordinatorFixtureDriver(),StudioFixtureClock())
    }
    private func waitUntil(_ yes:()->Bool) async throws {
        for _ in 0..<400 {if yes(){return};try await Task.sleep(for:.milliseconds(10))}
        throw StudioCompositeSessionCoordinator.Failure.busy
    }
    /// These tests generate half a second of media in a tight loop, not from a 30 Hz hardware
    /// clock. Exercise actual native codecs/verification/publication, but as a file encoder.
    private var fixtureWriter:StudioCompositeSessionCoordinator.Factory {
        {try StudioCompositeWriter(syntheticInputs:$0,staging:$1,sourceWidth:$2,sourceHeight:$3)}
    }
    private func pixels()throws->CVPixelBuffer {
        var image:CVPixelBuffer?
        let ok=CVPixelBufferCreate(kCFAllocatorDefault,64,64,kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey:[:] as [String:Any]] as CFDictionary,&image)
        try #require(ok==kCVReturnSuccess)
        let pixel=try #require(image);CVPixelBufferLockBaseAddress(pixel,[]);defer{CVPixelBufferUnlockBaseAddress(pixel,[])}
        let data=try #require(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to:UInt8.self)
        for y in 0..<64 {for x in 0..<64 {let i=y*CVPixelBufferGetBytesPerRow(pixel)+4*x
            data[i]=90;data[i+1]=0;data[i+2]=200;data[i+3]=255}}
        return pixel
    }
    @Test(arguments:[false,true],[false,true]) func holdsFileUntilEveryDriverAcknowledgesStopAndVerifiedBytesArePublishedOnce(audio:Bool,portable:Bool) async throws {
        let (dest,seed,screen,clock)=try setup();defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        var p=seed;if audio{p.chooseMicrophone("mic")}
        let lane=CoordinatorFixtureDriver()
        let coordinator=StudioCompositeSessionCoordinator(screen:screen,mixedAudio:audio ? lane:nil,
            availability:{.init(sources:[.window(42)],microphones:["mic"])},visibleStop:{true},hostClock:{clock.host},writerFactory:fixtureWriter)
        var phases:[StudioCompositeSessionCoordinator.Status]=[];coordinator.onStatus={phases.append($0)}
        let chosen=try #require(StudioRecordingDestination.ChosenFolder(dest.deletingLastPathComponent()))
        try await coordinator.start(plan:p,destination:dest,sourceWidth:64,sourceHeight:64,takeDestination:portable ? .chosen(chosen):nil)
        #expect(coordinator.status == .recording && screen.starts==1 && screen.activations==1)
        let pix=try pixels();var audioFrame:Int64=0
        for n in 0..<15 {
            let t=CMTime(value:Int64(n),timescale:30);clock.seconds=100+t.seconds
            let s=StudioCompositeFrame(sessionID:p.sessionID,source:.screen(.window(42)),buffer:pix,acquiredAt:t)
            let delivery=await coordinator.video(sessionID:p.sessionID,at:t,screen:s,changed:n==0)
            try #require(delivery == .appended,"Frame \(n)/15; state: \(coordinator.status)")
            if audio {while audioFrame<Int64((n+1)*1600){
                let len=min(480,Int(Int64((n+1)*1600)-audioFrame))
                let res=await coordinator.audio(sessionID:p.sessionID,firstFrame:audioFrame,stereo:Array(repeating:0.05,count:len*2))
                try #require(res == .appended,"PCM frame \(audioFrame); state: \(coordinator.status)");audioFrame+=Int64(len)
            }}
        }
        clock.seconds=100.5;screen.holdStop=true
        coordinator.stopAndSave();coordinator.stopAndSave()
        try await waitUntil{screen.stopReply != nil}
        #expect(coordinator.status == .stopping && coordinator.mayBeCapturing && !FileManager.default.fileExists(atPath:dest.path))
        screen.allowStop()
        try await waitUntil{if case .saved=coordinator.status{return true};if case .needsAttention=coordinator.status{return true};return false}
        let expected = portable ? dest.deletingLastPathComponent().appendingPathComponent("Take-"+p.sessionID.uuidString,isDirectory:true):dest
        guard case .saved(let saved) = coordinator.status else { Issue.record("No verified file or take");return }
        #expect(saved.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path)
        #expect(!coordinator.mayBeCapturing && screen.stops==1 && phases.contains(.verifying))
        if audio {#expect(lane.stops==1 && lane.activations==1)}
        if portable {
            #expect(try Set(FileManager.default.contentsOfDirectory(atPath:saved.path)) == ["Recording.mp4","Edits"])
            #expect(try FileManager.default.contentsOfDirectory(atPath:saved.appendingPathComponent("Edits").path).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath:dest.deletingLastPathComponent().path) == [saved.lastPathComponent])
            #expect(!FileManager.default.fileExists(atPath:dest.path))
        } else {#expect(FileManager.default.fileExists(atPath:dest.path))}
    }
    @Test func viewRequestsCommitAfterEncodedFrameAndStopOnce() async throws {
        let (dest,seed,screen,clock)=try setup()
        defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        var plan=seed
        plan.chooseCamera("cam")
        let cam=CoordinatorFixtureCamera()
        cam.image=try pixels()
        let c=StudioCompositeSessionCoordinator(screen:screen,camera:cam,
            availability:{.init(sources:[.window(42)],cameras:["cam"])},visibleStop:{true},hostClock:{clock.host},writerFactory:fixtureWriter)
        let id=plan.sessionID,pix=try pixels()
        try await c.start(plan:plan,destination:dest,sourceWidth:64,sourceHeight:64,initialView:.cameraOnly)
        #expect(c.viewState?.active == nil && c.viewState?.changing == true)
        #expect(!c.requestView(sessionID:UUID(),.screenOnly))
        for n in 0..<15 {
            let t=CMTime(value:Int64(n),timescale:30);clock.seconds=100+t.seconds
            if n == 4 {
                #expect(c.requestView(sessionID:id,.screenAndCamera))
                #expect(c.viewState?.active == .cameraOnly && c.viewState?.changing == true)
            }
            if n == 8 {
                #expect(c.requestView(sessionID:id,.screenOnly))
                #expect(c.viewState?.active == .screenAndCamera && c.viewState?.changing == true)
            }
            if n == 9 {
                cam.image=nil
                #expect(c.requestView(sessionID:id,.cameraOnly))
            }
            if n == 10 { cam.image=pix }
            let frame=StudioCompositeFrame(sessionID:id,source:.screen(.window(42)),buffer:pix,acquiredAt:t)
            #expect(await c.video(sessionID:id,at:t,screen:frame,changed:n==0) == .appended)
            #expect(c.viewState?.active == (n<4 ? .cameraOnly : n<8 ? .screenAndCamera : n<10 ? .screenOnly : .cameraOnly))
            #expect(c.viewState?.changing == (n == 9))
        }
        clock.seconds=100.5;c.stopAndSave()
        #expect(!c.requestView(sessionID:id,.cameraOnly) && c.viewState == nil)
        try await waitUntil{if case .saved=c.status{return true};if case .needsAttention=c.status{return true};return false}
        #expect(c.status == .saved(dest))
        #expect(screen.starts==1 && screen.stops==1 && cam.starts==1 && cam.stops==1)
    }
    @Test func waitingForFirstFrameDoesNotTriggerAFalseSizeFailure() async throws {
        let (dest, plan, screen, clock) = try setup()
        defer { try? FileManager.default.removeItem(at: dest.deletingLastPathComponent()) }
        screen.waitForStart = true
        let c = StudioCompositeSessionCoordinator(screen: screen, availability: { .init(sources: [.window(42)]) },
            visibleStop: { true }, hostClock: { clock.host },
            budget: .init(available: { _ in 2_000_000_000 }), writerFactory: fixtureWriter)
        let request = Task { try await c.start(plan: plan, destination: dest, sourceWidth: 64, sourceHeight: 64) }
        try await waitUntil { screen.startReply != nil }
        // Let two watcher ticks inspect the actual tiny writer before its first frame.
        try await Task.sleep(for: .milliseconds(475))
        #expect(c.status == .starting && screen.stops == 0 && screen.activations == 0)
        screen.allowStart()
        try await request.value
        #expect(c.status == .recording)
        c.cancel()
        try await waitUntil { c.status == .cancelled }
        #expect(screen.stops == 1 && !c.mayBeCapturing && !FileManager.default.fileExists(atPath: dest.path))
    }
    @Test func elapsedLimitRequestsOneStopAndWaitsForAcknowledgement() async throws {
        let (dest, plan, screen, clock) = try setup()
        defer { try? FileManager.default.removeItem(at: dest.deletingLastPathComponent()) }
        let c = StudioCompositeSessionCoordinator(screen: screen, availability: { .init(sources: [.window(42)]) },
            visibleStop: { true }, hostClock: { clock.host },
            budget: .init(available: { _ in 6_000_000_000 }, encoded: { _ in 8 }), writerFactory: fixtureWriter)
        screen.holdStop = true
        try await c.start(plan: plan, destination: dest, sourceWidth: 64, sourceHeight: 64)
        clock.seconds = 100 + 1_800
        // The monitor ticks every 200 ms. Only the host clock advances by half an hour.
        for _ in 0..<100 where screen.stopReply == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(screen.stops == 1 && c.status == .stopping)
        #expect(c.mayBeCapturing && !FileManager.default.fileExists(atPath: dest.path))
        c.cancel()
        try await waitUntil { screen.stopReply != nil }
        screen.allowStop()
        try await waitUntil { !c.mayBeCapturing }
        #expect(screen.stops == 1)
    }
    private final class SpaceFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var free: Int64?
        init(_ initial: Int64?) { free = initial }
        func set(_ value: Int64?) { lock.withLock { free = value } }
        func read() -> Int64? { lock.withLock { free } }
    }
    @Test func capacityIsRequiredBeforeAnyDriverOrStagingDirectory() async throws {
        let (dest, plan, screen, clock) = try setup()
        defer { try? FileManager.default.removeItem(at: dest.deletingLastPathComponent()) }
        for available: Int64? in [nil, -1, 0, 512 * 1_048_576] {
            let c = StudioCompositeSessionCoordinator(screen: screen, availability: { .init(sources: [.window(42)]) },
                visibleStop: { true }, hostClock: { clock.host },
                budget: .init(available: { _ in available }, encoded: { _ in 0 }), writerFactory: fixtureWriter)
            await #expect(throws: StudioCompositeSessionCoordinator.Failure.self) {
                try await c.start(plan: plan, destination: dest, sourceWidth: 64, sourceHeight: 64)
            }
            #expect(screen.starts == 0 && !c.mayBeCapturing)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path).isEmpty)
        }
        #expect(StudioRecordingBudget.canStart(512 * 1_048_576 + 1))
    }
    @Test func exactResourceBoundariesAndInvalidMeasurements() {
        let m = StudioRecordingBudget.mib
        #expect(StudioRecordingBudget.canContinue(elapsed: 1_799.99, encoded: 2_048*m-1, free: 256*m, folder: false))
        #expect(!StudioRecordingBudget.canContinue(elapsed: 1_800, encoded: 1, free: 512*m, folder: false))
        #expect(!StudioRecordingBudget.canContinue(elapsed: 1, encoded: 2_048*m, free: 512*m, folder: false))
        #expect(!StudioRecordingBudget.canContinue(elapsed: 1, encoded: 1, free: 256*m-1, folder: false))
        #expect(StudioRecordingBudget.canContinue(elapsed: 1, encoded: 128*m, free: 400*m, folder: true))
        #expect(!StudioRecordingBudget.canContinue(elapsed: 1, encoded: 128*m, free: 400*m-1, folder: true))
        #expect(!StudioRecordingBudget.canContinue(elapsed: .infinity, encoded: 1, free: 512*m, folder: false))
        #expect(!StudioRecordingBudget.canContinue(elapsed: 1, encoded: -1, free: 512*m, folder: false))
        #expect(!StudioRecordingBudget.canCopy(.max, free: .max))
        #expect(!StudioRecordingBudget.canCopy(1, free: nil))
    }
    @Test(arguments: ["full", "space", "copy", "missingCapacity", "missingSize"])
    func pressureStopsAllLanesAndWaitsForAcknowledgement(reason: String) async throws {
        let (dest, seed, screen, clock) = try setup()
        defer { try? FileManager.default.removeItem(at: dest.deletingLastPathComponent()) }
        var plan = seed
        plan.chooseMicrophone("mic")
        let m = StudioRecordingBudget.mib
        let space = SpaceFixture(4_096 * m)
        let lane = CoordinatorFixtureDriver()
        let chosen = try #require(StudioRecordingDestination.ChosenFolder(dest.deletingLastPathComponent()))
        let c = StudioCompositeSessionCoordinator(screen: screen, mixedAudio: lane,
            availability: { .init(sources: [.window(42)], microphones: ["mic"]) },
            visibleStop: { true }, hostClock: { clock.host },
            budget: .init(available: { _ in space.read() }, encoded: { _ in
                reason == "missingSize" ? nil : (reason == "full" ? 2_048*m : 128*m)
            }), writerFactory: fixtureWriter)
        screen.holdStop = true
        try await c.start(plan: plan, destination: dest, sourceWidth: 64, sourceHeight: 64,
                          takeDestination: reason == "copy" ? .chosen(chosen) : nil)
        clock.seconds = 100.5
        if reason == "space" { space.set(256*m-1) }
        if reason == "copy" { space.set(390*m) }
        if reason == "missingCapacity" { space.set(nil) }
        try await waitUntil { screen.stopReply != nil && lane.stops == 1 }
        #expect(screen.stops == 1 && c.mayBeCapturing && c.status == .stopping)
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        c.cancel(); screen.allowStop()
        try await waitUntil { !c.mayBeCapturing }
        #expect(screen.stops == 1 && lane.stops == 1)
    }
    @Test func verifiedFolderCannotBeCopiedWhenFinalCapacityShrinks() async throws {
        let (dest, plan, screen, clock) = try setup()
        let parent = dest.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let space = SpaceFixture(1_024 * StudioRecordingBudget.mib)
        let chosen = try #require(StudioRecordingDestination.ChosenFolder(parent))
        let c = StudioCompositeSessionCoordinator(screen: screen, availability: { .init(sources: [.window(42)]) },
            visibleStop: { true }, hostClock: { clock.host },
            budget: .init(available: { _ in space.read() }, encoded: { _ in 8 }), writerFactory: fixtureWriter)
        var reachedVerifier = false
        c.onStatus = { phase in
            if phase == .verifying { reachedVerifier = true; space.set(StudioRecordingBudget.reserve) }
        }
        try await c.start(plan: plan, destination: dest, sourceWidth: 64, sourceHeight: 64, takeDestination: .chosen(chosen))
        let pix = try pixels()
        for n in 0..<15 {
            let time = CMTime(value: Int64(n), timescale: 30)
            clock.seconds = 100 + time.seconds
            let frame = StudioCompositeFrame(sessionID: plan.sessionID, source: .screen(.window(42)),
                                             buffer: pix, acquiredAt: time)
            try #require(await c.video(sessionID: plan.sessionID, at: time, screen: frame, changed: n == 0) == .appended)
        }
        clock.seconds = 100.5; c.stopAndSave()
        try await waitUntil { if case .needsAttention = c.status { return true }; return false }
        #expect(reachedVerifier && !c.mayBeCapturing && screen.stops == 1)
        let staged = ".mercurius-recording-" + plan.sessionID.uuidString
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == [staged])
        let movie = parent.appendingPathComponent(staged).appendingPathComponent("capture.mp4")
        #expect(try movie.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 > 0)
    }
    @Test func destinationWatcherRefusesBeforeArmingAndRevokesWhenStorageMoves() async throws {
        let (dest,plan,screen,clock)=try setup()
        defer {try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        var authorized=false
        let c=StudioCompositeSessionCoordinator(screen:screen,availability:{.init(sources:[.window(42)])},
            visibleStop:{true},hostClock:{clock.host},destinationAvailable:{authorized})
        do {
            try await c.start(plan:plan,destination:dest,sourceWidth:64,sourceHeight:64)
            Issue.record("A missing destination armed recording.")
        } catch {}
        #expect(screen.starts==0)
        authorized=true
        try await c.start(plan:plan,destination:dest,sourceWidth:64,sourceHeight:64)
        #expect(screen.starts==1)
        authorized=false
        try await waitUntil{if case .needsAttention=c.status{return true};return false}
        #expect(screen.stops==1 && !c.mayBeCapturing)
        #expect(!FileManager.default.fileExists(atPath:dest.path))
    }
    @Test func cameraOnlyWithoutChosenCameraIsRefusedBeforeArming() async throws {
        let (dest,p,screen,clock)=try setup()
        defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let c=StudioCompositeSessionCoordinator(screen:screen,availability:{.init(sources:[.window(42)])},
            visibleStop:{true},hostClock:{clock.host})
        do {
            try await c.start(plan:p,destination:dest,sourceWidth:64,sourceHeight:64,initialView:.cameraOnly)
            Issue.record("An unadmitted camera view armed the take.")
        } catch { }
        #expect(screen.starts==0 && c.viewState==nil && c.status == .idle)
    }
    @Test func cancelDuringArmingRequiresSecondConfirmedStopAndCannotPublish() async throws {
        let (dest,p,screen,clock)=try setup();defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        screen.waitForStart=true
        let c=StudioCompositeSessionCoordinator(screen:screen,availability:{.init(sources:[.window(42)])},visibleStop:{true},hostClock:{clock.host})
        let request=Task{try await c.start(plan:p,destination:dest,sourceWidth:64,sourceHeight:64)}
        try await waitUntil{screen.startReply != nil};c.cancel()
        try await waitUntil{screen.stops==1};#expect(c.mayBeCapturing)
        screen.holdStop=true;screen.allowStart()
        do {try await request.value;Issue.record("Late startup was accepted.")}catch{}
        try await waitUntil{screen.stopReply != nil}
        #expect(screen.activations==0 && c.mayBeCapturing && c.status != .cancelled)
        screen.allowStop();try await waitUntil{c.status == .cancelled}
        #expect(screen.stops==2 && !FileManager.default.fileExists(atPath:dest.path))
    }
    @Test func invisibleStopRefusesBeforeAnyAcquisitionAndWrongGenerationCannotRevoke() async throws {
        let (dest,p,screen,clock)=try setup();defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        var visible=false
        let c=StudioCompositeSessionCoordinator(screen:screen,availability:{.init(sources:[.window(42)])},visibleStop:{visible},hostClock:{clock.host})
        do {try await c.start(plan:p,destination:dest,sourceWidth:64,sourceHeight:64);Issue.record("Hidden stop admitted.")}catch{}
        #expect(screen.starts==0 && c.status == .idle)
        visible=true;try await c.start(plan:p,destination:dest,sourceWidth:64,sourceHeight:64)
        c.revoke(sessionID:UUID());#expect(c.status == .recording)
        visible=false;try await waitUntil{if case .needsAttention=c.status{return true};return false}
        #expect(!FileManager.default.fileExists(atPath:dest.path) && !c.mayBeCapturing)
    }
}
