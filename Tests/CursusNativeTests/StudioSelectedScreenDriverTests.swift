import Testing
import Foundation
import CoreMedia
import CoreVideo
import CursusCore
@testable import CursusVox

@MainActor private final class ScreenFake: StudioScreenStreamControl {
    var launch:(@Sendable(Bool)->Void)?,stops=[@Sendable(Bool)->Void]()
    var proofs=[StudioScreenCessation]()
    func confirmCessation(_ proof: StudioScreenCessation){proofs.append(proof)}
    func start(_ completion:@escaping @Sendable(Bool)->Void){launch=completion}
    func stop(_ completion:@escaping @Sendable(Bool)->Void){stops.append(completion)}
}
@MainActor private final class ScreenProbe {
    let id=UUID(),control=ScreenFake()
    var box:StudioScreenInbox!,revokes=0,used=0,microphoneID:String?
    var video=[(CMTime,CMTime,Bool)](),videoBusy=0,maxBusy=0
    var inputs:StudioCompositeInputs {
        var plan=StudioCompositePlan(sessionID:id);_=plan.chooseSource(.window(23))
        _=plan.chooseMicrophone(microphoneID)
        return plan.begin(sessionID:id,available:.init(sources:[.window(23)],microphones:["fixture-mic"]),visibleStop:true)!
    }
    lazy var d=StudioSelectedScreenDriver(source:.window(23),width:4,height:4,startBudget:.seconds(2),stopBudget:.milliseconds(120),allowsMicrophone:microphoneID != nil,
        make:{[unowned self] _,box in self.used+=1;self.box=box;return self.control})
    var now:CMTime {CMClockGetTime(CMClockGetHostTimeClock())}
    func pixels()->CVPixelBuffer {
        var p:CVPixelBuffer?;let code=CVPixelBufferCreate(nil,4,4,kCVPixelFormatType_32BGRA,nil,&p)
        precondition(code==kCVReturnSuccess);return p!
    }
    func complete(_ stamp:CMTime) {box.receive(buffer:pixels(),hostPTS:stamp,now:now,idle:false)}
    func start()->Task<Void,Error>{
        Task { @MainActor [self] in try await d.arm(inputs:inputs,send:{[weak self] _,t,f,changed in
            guard let self else{return .stopped};self.videoBusy+=1;self.maxBusy=max(self.videoBusy,self.maxBusy)
            defer {self.videoBusy-=1};self.video.append((t,f.acquiredAt,changed))
            try? await Task.sleep(for:.milliseconds(4));return .appended
        },revoke:{[weak self] _ in self?.revokes+=1}) }
    }
    func until(_ check:()->Bool) async throws {
        let end=ContinuousClock.now + .seconds(2)
        while !check(){if ContinuousClock.now>=end{throw StudioScreenInputError.invalidFrame};try await Task.sleep(for:.milliseconds(2))}
    }
    func ready() async throws -> CMTime {
        let task=start();try await until{control.launch != nil};control.launch?(true)
        let first=now;complete(first);try await task.value;return first
    }
    func confirmedStop() async throws {
        let previous=control.stops.count
        let stopper=Task { @MainActor in try await d.stop(sessionID:id) }
        try await until {control.stops.count>previous}
        control.stops.last?(true);try await stopper.value
    }
}

@Suite @MainActor struct StudioSelectedScreenDriverTests {
    @Test func firstTrueHostFrameIsZeroThenOnlyLatestIsUsedAtSerialTicks() async throws{
        let p=ScreenProbe(),start=p.start();try await p.until{p.control.launch != nil}
        p.control.launch?(true);let idle=p.now;p.box.receive(buffer:nil,hostPTS:idle,now:p.now,idle:true)
        #expect(p.d.firstFrameHostPTS(sessionID:p.id)==nil)
        let first=p.now;p.complete(first);try await start.value
        #expect(p.d.firstFrameHostPTS(sessionID:p.id)==first)
        for _ in 0..<15 {p.complete(p.now)} // bounded inbox; no per-frame delivery tasks
        #expect(p.video.isEmpty)
        try p.d.activate(sessionID:p.id,hostOrigin:first)
        try await p.until{p.video.count>=3}
        #expect(p.video[0].0 == .zero && p.video[0].1 == .zero && p.video[0].2)
        #expect(p.video[1].0>p.video[0].0 && p.video[1].1 > .zero && p.video[1].2)
        #expect(!p.video[2].2 && p.video[2].1==p.video[1].1 && p.maxBusy==1)
        try await p.confirmedStop()
        #expect(p.d.firstFrameHostPTS(sessionID:p.id)==nil)
        try await p.d.stop(sessionID:p.id)
    }
    @Test func mismatchedSourceNeverAllocatesOrFallsBackToDisplay() async throws{
        let p=ScreenProbe();var plan=StudioCompositePlan(sessionID:p.id);_=plan.chooseSource(.display(23))
        let result=plan.begin(sessionID:p.id,available:.init(sources:[.display(23)]),visibleStop:true)
        let input=try #require(result)
        await #expect(throws:StudioScreenInputError.mismatchedSource) {
            try await p.d.arm(inputs:input,send:{_,_,_,_ in .appended},revoke:{_ in})
        }
        #expect(p.used==0);try await p.d.stop(sessionID:p.id) // proven never started
    }
    @Test func speculativeSuccessfulStopCannotClearLateStreamStart() async throws{
        let p=ScreenProbe(),start=p.start();try await p.until{p.control.launch != nil}
        let stop=Task { @MainActor in try await p.d.stop(sessionID:p.id) }
        try await p.until{p.control.stops.count>=1};p.control.stops[0](true)
        await #expect(throws:StudioScreenInputError.unconfirmed) {try await stop.value}
        _=try? await start.value
        p.control.launch?(true);try await p.until{p.control.stops.count>=2}
        p.control.stops.last?(true);await Task.yield()
        try await p.d.stop(sessionID:p.id)
        #expect(p.video.isEmpty)
    }
    @Test func firstMediaBeforeStartAckRequiresPostActivityStopAndNoVideo() async throws{
        let p=ScreenProbe(),start=p.start();try await p.until{p.control.launch != nil}
        p.complete(p.now);#expect(p.d.firstFrameHostPTS(sessionID:p.id)==nil)
        try await p.confirmedStop();p.control.launch?(true);_=try? await start.value
        #expect(p.video.isEmpty)
    }
    @Test func nativeInterruptionRevokesAndConfirmsActualEnd() async throws{
        let p=ScreenProbe();_=try await p.ready();p.box.revoke(ended:true)
        try await p.until{p.revokes>0};#expect(p.d.firstFrameHostPTS(sessionID:p.id)==nil)
        try await p.d.stop(sessionID:p.id);#expect(p.control.stops.isEmpty)
    }
    @Test func failedStopRequiresExplicitSuccessfulRetry() async throws {
        let p=ScreenProbe();_=try await p.ready()
        let stop=Task { @MainActor in try await p.d.stop(sessionID:p.id)}
        try await p.until{p.control.stops.count==1};p.control.stops[0](false)
        await #expect(throws:StudioScreenInputError.unconfirmed){try await stop.value}
        try await p.confirmedStop()
    }
    @Test func generatedPixelsTraverseRealCoordinatorAndSaveOnlyAfterAcknowledgedStop() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer{try? FileManager.default.removeItem(at:folder)}
        let url=folder.appendingPathComponent("synthetic.mp4"),control=ScreenFake(),p=ScreenProbe()
        var box:StudioScreenInbox?
        let driver=StudioSelectedScreenDriver(source:.window(23),width:64,height:64,make:{_,inbox in box=inbox;return control})
        let coordinator=StudioCompositeSessionCoordinator(screen:driver,availability:{.init(sources:[.window(23)])},visibleStop:{true})
        var plan=StudioCompositePlan(sessionID:UUID());_=plan.chooseSource(.window(23))
        let start=Task { @MainActor in try await coordinator.start(plan:plan,destination:url,sourceWidth:64,sourceHeight:64) }
        try await p.until{control.launch != nil};let inbox=try #require(box)
        var generated:CVPixelBuffer?
        let status=CVPixelBufferCreate(nil,64,64,kCVPixelFormatType_32BGRA,nil,&generated)
        #expect(status == kCVReturnSuccess);let pixel=try #require(generated)
        CVPixelBufferLockBaseAddress(pixel,[]);let base=try #require(CVPixelBufferGetBaseAddress(pixel))
        memset(base,0xA5,CVPixelBufferGetBytesPerRow(pixel)*64);CVPixelBufferUnlockBaseAddress(pixel,[])
        let first=p.now;inbox.receive(buffer:pixel,hostPTS:first,now:p.now,idle:false);control.launch?(true)
        try await start.value
        for _ in 0..<7 {try await Task.sleep(for:.milliseconds(85));let now=p.now;inbox.receive(buffer:nil,hostPTS:now,now:p.now,idle:true)}
        coordinator.stopAndSave();try await p.until{!control.stops.isEmpty}
        #expect(!FileManager.default.fileExists(atPath:url.path));control.stops.last?(true)
        try await p.until {switch coordinator.status {case .saved,.needsAttention:return true;default:return false}}
        #expect(coordinator.status == .saved(url));#expect(!coordinator.mayBeCapturing)
    }
    @Test func cancelledBeforeArmingCannotIssueANativeStart() async throws {
        let p=ScreenProbe(),start=p.start();start.cancel()
        await #expect(throws:CancellationError.self) {try await start.value}
        #expect(p.used==0 && p.control.launch==nil);try await p.d.stop(sessionID:p.id)
    }
    @Test func receiverAlreadyStoppingIsNotANewSourceRevocation() async throws {
        let p=ScreenProbe()
        let arm=Task { @MainActor in try await p.d.arm(inputs:p.inputs,send:{_,_,_,_ in .stopped},revoke:{_ in p.revokes+=1}) }
        try await p.until{p.control.launch != nil};p.control.launch?(true);let origin=p.now;p.complete(origin)
        try await arm.value;try p.d.activate(sessionID:p.id,hostOrigin:origin)
        try await p.until{p.control.stops.count==1};#expect(p.revokes==0)
        p.control.stops[0](true);try await p.d.stop(sessionID:p.id);#expect(p.revokes==0)
    }
    @Test func staleIdleBlankAndClosedMailboxesDoNotManufactureFrames(){
        let p=ScreenProbe(),box=StudioScreenInbox(width:4,height:4,signal:{_ in})
        let t=CMTime(value:10,timescale:1);box.receive(buffer:p.pixels(),hostPTS:t,now:t,idle:false)
        #expect(box.current(firstTick:true,now:t)?.hostPTS==t)
        #expect(box.current(firstTick:false,now:CMTime(value:11,timescale:1))==nil)
        let idle=CMTime(value:105,timescale:10);box.receive(buffer:nil,hostPTS:idle,now:idle,idle:true)
        #expect(box.current(firstTick:false,now:idle)?.hostPTS==t) // PTS wasn't rewritten
        box.revoke();#expect(box.current(firstTick:false,now:idle)==nil)
        box.receive(buffer:p.pixels(),hostPTS:idle,now:idle,idle:false)
        #expect(box.firstPTS()==nil)
    }
}

@Suite @MainActor struct StudioSelectedMicrophoneHandoffTests {
    // No microphone is opened. The screen fake owns the only simulated stop callback.
    private final class AudioFixture: StudioSessionInputDriver {
        func start(inputs: StudioCompositeInputs, sink: StudioCompositeSessionCoordinator) async throws {}
        func activate(sessionID: UUID, hostOrigin: CMTime) throws {}
        func stop(sessionID: UUID) async throws {}
    }

    @Test func coordinatorKeepsCaptureUnconfirmedUntilNativeRetrySucceeds() async throws {
        let p = ScreenProbe()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(p.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.mp4")
        let driver = StudioSelectedScreenDriver(source: .window(23), width: 64, height: 64,
            stopBudget: .milliseconds(120), allowsMicrophone: true,
            make: { _, box in p.box = box; return p.control })
        let coordinator = StudioCompositeSessionCoordinator(screen: driver, mixedAudio: AudioFixture(),
            availability: { .init(sources: [.window(23)], microphones: ["fixture-mic"]) }, visibleStop: { true })
        var plan = StudioCompositePlan(sessionID: p.id)
        _ = plan.chooseSource(.window(23))
        _ = plan.chooseMicrophone("fixture-mic")
        let start = Task { @MainActor in
            try await coordinator.start(plan: plan, destination: file, sourceWidth: 64, sourceHeight: 64)
        }
        try await p.until { p.control.launch != nil }
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        let pixel = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixel, [])
        let base = try #require(CVPixelBufferGetBaseAddress(pixel))
        memset(base, 0, CVPixelBufferGetBytesPerRow(pixel) * 64)
        CVPixelBufferUnlockBaseAddress(pixel, [])
        p.box.receive(buffer: pixel, hostPTS: p.now, now: p.now, idle: false)
        p.control.launch?(true)
        try await start.value
        coordinator.cancel()
        try await p.until { coordinator.status == .stopUnconfirmed }
        #expect(coordinator.mayBeCapturing && p.control.proofs.isEmpty)
        try #require(p.control.stops.count == 1)
        coordinator.retryStop()
        try await p.until { p.control.stops.count == 2 }
        #expect(coordinator.mayBeCapturing && p.control.proofs.isEmpty)
        p.control.stops[1](true)
        try await p.until { coordinator.status == .cancelled }
        #expect(!coordinator.mayBeCapturing)
        #expect(p.control.proofs == [.nativeStopped])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test(arguments: [true, false])
    func timedOutMicrophoneStopRetriesAndFencesSupersededReplies(lateSuccess: Bool) async throws {
        let p = ScreenProbe()
        p.microphoneID = "fixture-mic"
        _ = try await p.ready()
        let first = Task { @MainActor in try await p.d.stop(sessionID: p.id) }
        try await p.until { p.control.stops.count == 1 }
        // A second Stop while the native request is live must join it, not issue another.
        await #expect(throws: StudioScreenInputError.unconfirmed) { try await p.d.stop(sessionID: p.id) }
        await #expect(throws: StudioScreenInputError.unconfirmed) { try await first.value }
        try #require(p.control.stops.count == 1)
        #expect(p.control.proofs.isEmpty)
        var retrySettled = false
        let retry = Task { @MainActor in
            defer { retrySettled = true }
            try await p.d.stop(sessionID: p.id)
        }
        defer { retry.cancel() }
        try await p.until { p.control.stops.count == 2 || retrySettled }
        try #require(p.control.stops.count == 2)
        p.control.stops[0](lateSuccess)
        // Give the driver a chance to observe an incorrectly accepted stale failure.
        try await Task.sleep(for: .milliseconds(20))
        #expect(!retrySettled && p.control.proofs.isEmpty)
        p.control.stops[1](true)
        try await retry.value
        #expect(p.control.proofs == [.nativeStopped])
        try await p.d.stop(sessionID: p.id)
        #expect(p.control.stops.count == 2)
    }

    @Test func lateMicrophoneStopSuccessBeforeRetryStillProvesCessation() async throws {
        let p = ScreenProbe()
        p.microphoneID = "fixture-mic"
        _ = try await p.ready()
        await #expect(throws: StudioScreenInputError.unconfirmed) { try await p.d.stop(sessionID: p.id) }
        try #require(p.control.stops.count == 1)
        #expect(p.control.proofs.isEmpty)
        p.control.stops[0](true)
        try await p.until { !p.control.proofs.isEmpty }
        try await p.d.stop(sessionID: p.id)
        #expect(p.control.proofs == [.nativeStopped])
        #expect(p.control.stops.count == 1)
    }

    @Test func speculativeStopCannotConfirmMicEvenIfItCompletesAfterStart() async throws {
        let p=ScreenProbe();p.microphoneID="fixture-mic"
        let arm=p.start();try await p.until{p.control.launch != nil}
        let stop=Task { @MainActor in try await p.d.stop(sessionID:p.id) }
        try await p.until{p.control.stops.count==1};p.control.launch?(true)
        try await p.until{p.control.stops.count==2}
        p.control.stops[0](true)
        await Task.yield();#expect(p.control.proofs.isEmpty)
        p.control.stops[1](true);try await stop.value
        #expect(p.control.proofs == [.nativeStopped])
        await #expect(throws:(any Error).self) {try await arm.value}
    }
    @Test func failedStartWithoutPixelsDoesNotProveMicStopped() async throws {
        let p=ScreenProbe();p.microphoneID="fixture-mic"
        let arm=p.start();try await p.until{p.control.launch != nil}
        p.control.launch?(false)
        try await p.until{!p.control.stops.isEmpty}
        #expect(p.control.proofs.isEmpty)
        p.control.stops[0](true)
        try await p.until{p.control.proofs == [.nativeStopped]}
        await #expect(throws:(any Error).self) {try await arm.value}
        try await p.d.stop(sessionID:p.id)
    }
    @Test func cancellationAfterCreatingControlCanProveNeverInvoked() async throws {
        let p=ScreenProbe();p.microphoneID="fixture-mic"
        let d=StudioSelectedScreenDriver(source:.window(23),width:4,height:4,allowsMicrophone:true,
            make:{_,_ in withUnsafeCurrentTask{$0?.cancel()};return p.control})
        let task=Task {@MainActor in try await d.arm(inputs:p.inputs,send:{_,_,_,_ in .stopped},revoke:{_ in})}
        await #expect(throws:CancellationError.self){try await task.value}
        #expect(p.control.launch==nil && p.control.stops.isEmpty && p.control.proofs == [.neverStarted])
        try await d.stop(sessionID:p.id)
    }
}
