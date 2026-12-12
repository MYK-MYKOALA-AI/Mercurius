@preconcurrency import ScreenCaptureKit
import CoreGraphics
import CoreMedia
import CoreVideo
import CursusCore
import Foundation

enum StudioScreenInputError: Error, Equatable { case busy, mismatchedSource, stale, invalidFrame, unconfirmed }
struct StudioScreenPixel: @unchecked Sendable {
    let buffer: CVPixelBuffer, hostPTS: CMTime, sequence: UInt64
}
// One most-recent frame; the first frame is pinned separately ONLY for the t=0 handshake.
// No history or unbounded queue. Stop synchronously discards both references.
final class StudioScreenInbox: @unchecked Sendable {
    enum Event: Sendable { case activity, invalid, stoppedSample, streamEnded }
    let width: Int, height: Int
    private let lock = NSLock(), signal: @Sendable (Event) -> Void
    private var accepting=true, seenActivity=false, reportedInvalid=false, reportedEnd=false
    private var first:StudioScreenPixel?,latest:StudioScreenPixel?,sequence:UInt64=0
    private var heartbeat: CMTime?
    init(width:Int,height:Int,signal:@escaping @Sendable(Event)->Void) { self.width=width;self.height=height;self.signal=signal }
    private static func usable(_ t:CMTime)->Bool { t.isNumeric && t.epoch == 0 && t.seconds.isFinite && t.seconds >= 0 }
    func receive(buffer:CVPixelBuffer?, hostPTS:CMTime, now:CMTime, idle:Bool) {
        guard Self.usable(hostPTS),Self.usable(now),hostPTS <= now,(now-hostPTS).seconds <= 0.6 else {revoke();return}
        if !idle {
            guard let buffer,CVPixelBufferGetWidth(buffer)==width,CVPixelBufferGetHeight(buffer)==height,
                  CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_32BGRA else {revoke();return}
        }
        let event:Event? = lock.withLock {
            let announce = !seenActivity; seenActivity=true
            guard accepting else { return announce ? .activity:nil }
            if let heartbeat,hostPTS < heartbeat {return announce ? .activity:nil} // stale queued sample
            heartbeat=hostPTS
            if !idle,let buffer {
                sequence &+= 1
                let item=StudioScreenPixel(buffer:buffer,hostPTS:hostPTS,sequence:sequence)
                if sequence==1 {first=item}; latest=item
            }
            return announce ? .activity:nil
        }
        if let event { signal(event) }
    }
    func revoke(ended:Bool=false,stoppedSample:Bool=false) {
        let fire=lock.withLock {
            accepting=false;first=nil;latest=nil;heartbeat=nil
            if ended {if reportedEnd {return false};reportedEnd=true}
            else {if reportedInvalid {return false};reportedInvalid=true}
            return true
        }
        if fire {signal(ended ? .streamEnded:(stoppedSample ? .stoppedSample:.invalid))}
    }
    func close() { lock.withLock {accepting=false;first=nil;latest=nil;heartbeat=nil} }
    func firstPTS()->CMTime? {lock.withLock {accepting ? first?.hostPTS:nil}}
    func current(firstTick:Bool, now:CMTime)->StudioScreenPixel? {
        lock.withLock {
            guard accepting,let heartbeat,Self.usable(now),now>=heartbeat,(now-heartbeat).seconds<=0.9 else{return nil}
            return firstTick ? first:latest
        }
    }
    func sentFirst(){lock.withLock {first=nil}}
    var hasActivity:Bool {lock.withLock {seenActivity}}
}

enum StudioScreenCessation: Equatable { case neverStarted, nativeStopped }
@MainActor protocol StudioScreenStreamControl: AnyObject {
    func start(_ completion:@escaping @Sendable(Bool)->Void)
    func stop(_ completion:@escaping @Sendable(Bool)->Void)
    func confirmCessation(_ proof: StudioScreenCessation)
}
extension StudioScreenStreamControl {
    func confirmCessation(_ proof: StudioScreenCessation) {} // ordinary silent screen has no dependent audio
}

private final class StudioScreenRelay: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    let inbox:StudioScreenInbox
    init(_ inbox:StudioScreenInbox){self.inbox=inbox}
    func stream(_ stream:SCStream,didStopWithError error:any Error){inbox.revoke(ended:true)}
    func stream(_ stream:SCStream,didOutputSampleBuffer sample:CMSampleBuffer,of type:SCStreamOutputType){
        guard type == .screen else {inbox.revoke();return}
        guard let rows=CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]],
              let row=rows.first,let raw=row[.status] as? NSNumber,let status=SCFrameStatus(rawValue:raw.intValue)
        else {inbox.revoke();return}
        switch status {
        case .started:return // transition only; never claim first-frame readiness
        case .complete,.idle:break
        case .stopped:inbox.revoke(stoppedSample:true);return
        default:inbox.revoke();return // blank, suspended, stopped or unknown is never a reusable frame
        }
        let host=CMClockGetHostTimeClock(),stamp:CMTime
        if let units=row[.displayTime] as? NSNumber,units.uint64Value>0 {
            // SCK declares displayTime to be the window-server event's mach_absolute_time.
            stamp=CMClockMakeHostTimeFromSystemUnits(units.uint64Value)
        }else if let clock=stream.synchronizationClock,sample.presentationTimeStamp.isNumeric {
            stamp=CMSyncConvertTime(sample.presentationTimeStamp,from:clock,to:host)
        }else{inbox.revoke();return}
        if status == .complete,!CMSampleBufferDataIsReady(sample){inbox.revoke();return}
        inbox.receive(buffer:status == .complete ? CMSampleBufferGetImageBuffer(sample):nil,
                      hostPTS:stamp,now:CMClockGetTime(host),idle:status == .idle)
    }
}
@MainActor private final class StudioSystemScreenControl:StudioScreenStreamControl {
    let stream:SCStream,relay:StudioScreenRelay
    let id: UUID
    private let microphone: StudioMicrophoneDriver?
    private var startInvoked = false
    init(binding:StudioSelectedScreenBinding,inputs:StudioCompositeInputs,inbox:StudioScreenInbox,
         microphone:StudioMicrophoneDriver?)throws{
        id = inputs.sessionID
        self.microphone = inputs.microphoneID == nil ? nil : microphone
        let config = try binding.configuration(for: inputs, microphone: self.microphone)
        relay=StudioScreenRelay(inbox)
        stream=SCStream(filter:binding.filter,configuration:config,delegate:relay)
        try stream.addStreamOutput(relay,type:.screen,sampleHandlerQueue:DispatchQueue(label:"Mercurius.Studio.selected-screen",qos:.userInitiated))
        // Last fallible setup step. No native start is attempted in this initializer.
        try self.microphone?.attach(to:stream,configuration:config,inputs:inputs)
    }
    func confirmCessation(_ proof: StudioScreenCessation) {
        guard proof == .nativeStopped ? startInvoked : !startInvoked else { return }
        microphone?.confirmScreenStopped(stream:stream,sessionID:id)
    }
    func start(_ completion:@escaping @Sendable(Bool)->Void){startInvoked=true;stream.startCapture {completion($0 == nil)}}
    func stop(_ completion:@escaping @Sendable(Bool)->Void){stream.stopCapture {completion($0 == nil)}}
}

@MainActor final class StudioSelectedScreenDriver: StudioSessionScreenDriver {
    typealias Make = @MainActor (StudioCompositeInputs,StudioScreenInbox)throws->any StudioScreenStreamControl
    typealias SendFrame = @MainActor (UUID,CMTime,StudioCompositeFrame,Bool)async->StudioCompositeSessionCoordinator.Delivery
    @MainActor private final class Run {
        let id:UUID, source:StudioCompositeSource, epoch=UUID(), send:SendFrame, revoke:@MainActor (UUID)->Void
        var inbox:StudioScreenInbox!, control:(any StudioScreenStreamControl)?, gate=StudioStopDriver()
        var ack:Bool?, origin:CMTime?, closing=false, ended=false, failed=false, stoppingFailed=false, activated=false
        let hasMic:Bool
        var microphoneStop: (id: UUID, deadline: ContinuousClock.Instant)?
        var nativeTerminalBeforeAck = false
        var sentSpeculativeStop=false
        var pump:Task<Void,Never>?
        init(_ i:StudioCompositeInputs, send:@escaping SendFrame, revoke:@escaping @MainActor (UUID)->Void){
            hasMic=i.microphoneID != nil;id=i.sessionID;source=i.source;self.send=send;self.revoke=revoke
        }
    }
    private let source:StudioCompositeSource,width:Int,height:Int, allowsMicrophone:Bool, make:Make
    private let clock:@Sendable()->CMTime
    private var run:Run?, lastSafe:UUID?, used=false
    private let startBudget:Duration,stopBudget:Duration
    convenience init(binding:StudioSelectedScreenBinding,microphone:StudioMicrophoneDriver?=nil){
        self.init(source:binding.geometry.source,width:binding.geometry.width,height:binding.geometry.height,
                  allowsMicrophone:microphone != nil,make:{try StudioSystemScreenControl(binding:binding,inputs:$0,inbox:$1,microphone:microphone)})
    }
    init(source:StudioCompositeSource,width:Int,height:Int,startBudget:Duration = .seconds(6),stopBudget:Duration = .seconds(3),
         clock:@escaping @Sendable()->CMTime={CMClockGetTime(CMClockGetHostTimeClock())},allowsMicrophone:Bool=false,make:@escaping Make) {
        self.source=source;self.width=width;self.height=height;self.startBudget=startBudget;self.stopBudget=stopBudget
        self.clock=clock;self.allowsMicrophone=allowsMicrophone;self.make=make
    }
    func start(inputs:StudioCompositeInputs,sink:StudioCompositeSessionCoordinator) async throws {
        try await arm(inputs:inputs,send:{[weak sink] id,t,f,changed in
            guard let sink else{return .stopped};return await sink.video(sessionID:id,at:t,screen:f,changed:changed)
        },revoke:{[weak sink] in sink?.revoke(sessionID:$0)})
    }
    func arm(inputs:StudioCompositeInputs,send:@escaping SendFrame,revoke:@escaping @MainActor (UUID)->Void) async throws {
        guard !used, run==nil else {throw StudioScreenInputError.busy}
        used=true;lastSafe=inputs.sessionID // no capture has been started yet
        try Task.checkCancellation()
        guard source == inputs.source, inputs.microphoneID == nil || allowsMicrophone, !inputs.systemAudio else {throw StudioScreenInputError.mismatchedSource}
        let r=Run(inputs,send:send,revoke:revoke)
        let box=StudioScreenInbox(width:width,height:height){[weak self,weak r] event in
            Task { @MainActor in guard let self,let r,self.run===r else{return};self.event(event,r) }
        }
        r.inbox=box;r.control=try make(inputs,box)
        do {try Task.checkCancellation()} catch {r.control?.confirmCessation(.neverStarted);throw error}
        run=r;lastSafe=nil
        r.control!.start { [weak self,weak r] success in
            Task { @MainActor in guard let self,let r,self.run===r else{return}
                r.ack=success
                if success {r.gate.streamStarted=true;if r.closing{self.askStop(r)}}
                else if r.hasMic {
                    // Audio may have started even if no screen pixel was observed.
                    if r.nativeTerminalBeforeAck {self.confirmEnded(r)}
                    self.fail(r)
                }
                else if !r.inbox.hasActivity && !r.gate.hasActivity {
                    r.ended=true;r.inbox.close();self.fail(r)
                }else{self.fail(r)}
            }
        }
        let deadline=ContinuousClock.now + startBudget
        do {
            while ContinuousClock.now<deadline {
                try Task.checkCancellation()
                guard run===r,!r.failed,!r.closing else {throw StudioScreenInputError.stale}
                if r.ack == true,let first=box.firstPTS(){r.origin=first;return}
                try await Task.sleep(for:.milliseconds(5))
            }
            throw StudioScreenInputError.invalidFrame
        }catch {fail(r);throw error}
    }
    func firstFrameHostPTS(sessionID:UUID)->CMTime?{
        guard let r=run,r.id==sessionID,!r.closing,!r.failed else{return nil};return r.origin
    }
    func activate(sessionID:UUID,hostOrigin:CMTime)throws{
        guard let r=run,r.id==sessionID,let origin=r.origin,hostOrigin==origin,!r.activated,!r.closing,!r.failed,
              let first=r.inbox.current(firstTick:true,now:clock()),first.hostPTS==origin else{throw StudioScreenInputError.stale}
        r.activated=true
        r.pump=Task { @MainActor [weak self,weak r] in
            guard let self,let r else{return};await self.deliver(r,origin:origin)
        }
    }
    private func deliver(_ r:Run,origin:CMTime)async{
        var first=true,last:UInt64=0,previous:CMTime?
        while !Task.isCancelled,run===r,!r.closing,!r.failed{
            let now=clock(),t=first ? CMTime.zero:now-origin
            guard t.isNumeric,t.epoch==0,t.seconds>=0, previous.map({t>$0 && (t-$0).seconds<=0.5}) ?? true,
                  let pixel=r.inbox.current(firstTick:first,now:now),pixel.hostPTS>=origin,pixel.hostPTS<=now else{fail(r);return}
            let acquisition=pixel.hostPTS-origin
            guard acquisition<=t else {fail(r);return}
            let frame=StudioCompositeFrame(sessionID:r.id,source:.screen(r.source),buffer:pixel.buffer,acquiredAt:acquisition)
            let result=await r.send(r.id,t,frame,first || pixel.sequence != last)
            guard run===r,!r.closing,!r.failed,!Task.isCancelled else{return}
            switch result {
            case .appended:previous=t;last=pixel.sequence;if first {r.inbox.sentFirst();first=false}
            case .stopped:
                // The receiver may already be in a normal Stop-and-save while its
                // driver-stop task is queued. Stop locally without converting that Save into an abort.
                r.closing=true;r.inbox.close();askStop(r);return
            case .dropped:fail(r);return // this driver is the single owner of the video lane
            }
            do{try await Task.sleep(for:.nanoseconds(33_333_334))}catch{return}
        }
    }
    private func event(_ event:StudioScreenInbox.Event,_ r:Run){
        switch event {
        case .activity:r.gate.writerStarted=true;if r.closing{askStop(r)}
        case .invalid:fail(r)
        case .stoppedSample:if !r.closing{fail(r)}
        case .streamEnded:
            if r.hasMic && r.ack == nil {r.nativeTerminalBeforeAck=true} else {confirmEnded(r)}
            fail(r) // unexpected native terminal event; never allow saving
        }
    }
    private func fail(_ r:Run){
        guard run===r else{return}
        let first = !r.failed
        r.failed=true;r.closing=true;r.inbox.close();r.pump?.cancel()
        if first {r.revoke(r.id)}
        askStop(r)
    }
    private func confirmEnded(_ r:Run) {
        guard run===r,!r.ended else{return}
        r.ended=true;r.control?.confirmCessation(.nativeStopped)
    }
    private func askMicrophoneStop(_ r: Run, _ control: any StudioScreenStreamControl) {
        // Stop immediately when asked, even mid-start. Only a new positive stop callback
        // issued after the definitive start callback can acknowledge this attached mic.
        if r.ack == nil {
            guard !r.sentSpeculativeStop else{return}
            r.sentSpeculativeStop=true;control.stop { _ in };return
        }
        guard r.microphoneStop == nil else { return }
        let id = UUID()
        r.microphoneStop = (id, ContinuousClock.now + stopBudget)
        r.stoppingFailed = false
        control.stop { [weak self, weak r] ok in
            Task { @MainActor in
                guard let self, let r, self.run === r, !r.ended,
                      r.microphoneStop?.id == id else { return }
                r.microphoneStop = nil
                if ok { self.confirmEnded(r) } else { r.stoppingFailed = true }
            }
        }
    }
    private func askStop(_ r:Run) {
        guard run===r,!r.ended,let control=r.control else{return}
        if r.hasMic {askMicrophoneStop(r,control);return}
        if r.inbox.hasActivity {r.gate.writerStarted=true}
        guard r.gate.hasActivity || !r.sentSpeculativeStop,let attempt=r.gate.next(stopped:r.ended) else{return}
        if !attempt.afterActivity {r.sentSpeculativeStop=true}
        r.stoppingFailed=false
        control.stop { [weak self,weak r] ok in
            Task { @MainActor in guard let self,let r,self.run===r else{return}
                switch r.gate.complete(attempt,success:ok) {
                case .confirmed:r.ended=true
                case .unconfirmed:r.stoppingFailed=true
                case .awaitingStartup,.ignore:break
                }
            }
        }
    }
    func stop(sessionID:UUID) async throws{
        guard let r=run,r.id==sessionID else{
            if lastSafe==sessionID {return};throw StudioScreenInputError.stale
        }
        r.closing=true;r.inbox.close();r.pump?.cancel()
        // Keep a late acknowledgement valid until a deliberate retry supersedes it.
        // A second waiter cannot clear a newer attempt when its own budget expires.
        if let pending = r.microphoneStop, ContinuousClock.now >= pending.deadline {
            r.microphoneStop = nil
        }
        askStop(r)
        let end=ContinuousClock.now + stopBudget
        while !r.ended {
            if r.stoppingFailed || ContinuousClock.now>=end {
                if !r.hasMic { r.gate.timedOut() }
                throw StudioScreenInputError.unconfirmed
            }
            try await Task.sleep(for:.milliseconds(8))
        }
        // A negative start acknowledgment with no media, a terminal stream delegate, or a
        // successful stop attempt issued AFTER activity is proof. An early stop alone isn't.
        if run===r{lastSafe=r.id;run=nil}
    }
}
