import Foundation
import Darwin
@preconcurrency import AVFoundation
import CursusCore

/// Driver contract: start arms only the explicit input on the frozen plan, within a user Record
/// gesture. Do not emit media until activate. Stop is idempotent and acknowledges actual cessation,
/// not just a stop request. A positive start delivered after Stop requires a fresh stop acknowledgement.
@MainActor protocol StudioSessionInputDriver: AnyObject {
    func start(inputs:StudioCompositeInputs, sink:StudioCompositeSessionCoordinator) async throws
    func activate(sessionID:UUID, hostOrigin:CMTime) throws
    func stop(sessionID:UUID) async throws
}
@MainActor protocol StudioSessionScreenDriver: StudioSessionInputDriver {
    /// Host-PTS of the first retained, complete, user-selected screen frame in THIS armed run.
    func firstFrameHostPTS(sessionID:UUID) -> CMTime?
}
@MainActor protocol StudioSessionCameraDriver: StudioSessionInputDriver {
    func latest(sessionID:UUID, at relativeTime:CMTime) -> StudioCompositeFrame?
}

/// One linearization point just before an exclusive take-folder rename. Cancellation wins
/// during copy/verification. Once commit is admitted its real result wins, never a false cancel.
final class StudioTakeCommitGate: @unchecked Sendable {
    private let lock=NSLock()
    private enum State {case open, cancelled, committing}
    private var state:State = .open
    func mayCopy() -> Bool {lock.withLock {state == .open}}
    func cancel() -> Bool {lock.withLock {
        guard state != .committing else {return false}
        state = .cancelled;return true
    }}
    func beginCommit() -> Bool {lock.withLock {
        guard state == .open else {return false}
        state = .committing;return true
    }}
}

/// Measure the pinned volume and writer inode, not a user-supplied pathname.
/// The additional 16 MiB lets the encoder flush its tail before the copy is rechecked.
struct StudioRecordingBudget {
    static let mib: Int64 = 1_048_576
    static let reserve = 256 * mib
    var available: @Sendable (Int32) -> Int64? = freeBytes
    var encoded: (StudioStaging) -> Int64? = stagedBytes

    static func freeBytes(_ fd: Int32) -> Int64? {
        var v = statfs()
        guard fstatfs(fd, &v) == 0, let blocks = Int64(exactly: v.f_bavail), blocks >= 0,
              let size = Int64(exactly: v.f_bsize), size > 0 else { return nil }
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: size)
        return overflow ? nil : bytes
    }
    static func stagedBytes(_ stage: StudioStaging) -> Int64? {
        var info = stat()
        guard (try? stage.pinIfPresent()) == true, fstat(stage.movieFD, &info) == 0 else { return nil }
        return info.st_size
    }
    static func canStart(_ free: Int64?) -> Bool {
        guard let free else { return false }
        return free > 512 * mib
    }
    static func canCopy(_ remaining: Int64, free: Int64?) -> Bool {
        guard let free, free >= reserve, remaining >= 0 else { return false }
        return remaining <= free - reserve
    }
    static func canContinue(elapsed: Double, encoded: Int64, free: Int64, folder: Bool) -> Bool {
        guard elapsed.isFinite, elapsed >= 0, elapsed < 1_800, encoded >= 0,
              encoded < 2_048 * mib, free >= reserve else { return false }
        return !folder || canCopy(encoded + 16 * mib, free: free)
    }
}

/// One object per deliberate recording. No production capture API or observer is constructed here.
/// The screen driver owns the single user-selected SCStream. The optional audio driver is its
/// approved mixer/rendezvous (not a second screen stream). All drivers use one host time origin.
@MainActor final class StudioCompositeSessionCoordinator {
    enum Status:Equatable {case idle, starting, recording, stopping, stopUnconfirmed, finalizing, verifying, saved(URL), cancelled, needsAttention(String)}
    struct ViewState: Equatable {
        let requested: StudioRecordingView
        let active: StudioRecordingView?
        let changing: Bool
    }
    enum Delivery {case appended, dropped, stopped}
    enum Failure:Error {case refused,stale,busy,pressure}
    typealias Verify = @Sendable (URL,StudioCompositeInputs,Double,StudioFrameEvidence) async throws -> Bool
    typealias Factory = (StudioCompositeInputs, StudioCompositeTarget, Int, Int) throws -> StudioCompositeWriter
    private(set) var status:Status = .idle {didSet {onStatus?(status)}}
    var onStatus:((Status)->Void)?
    var onViewState:((ViewState?) -> Void)?
    var viewState: ViewState? {
        guard let policy=run?.viewPolicy,!policy.stopped else{return nil}
        return .init(requested:policy.requested,active:policy.committed?.view,changing:policy.changePending)
    }
    private let selectedScreen:any StudioSessionScreenDriver
    private let camera:(any StudioSessionCameraDriver)?
    private let mixedAudio:(any StudioSessionInputDriver)?
    private let available:()->StudioCompositeAvailability, visibleStop:()->Bool, clock:()->CMTime
    private let verify:Verify, makeWriter:Factory
    private let destinationAvailable: () -> Bool
    private let budget: StudioRecordingBudget
    private var run:Run?
    private var monitor:Task<Void,Never>?, stopWatch:Task<Void,Never>?, verifyWatch:Task<Void,Never>?, verification:Task<Void,Never>?
    private final class Run {
        let inputs:StudioCompositeInputs, output:URL, storage:StudioStaging, writer:StudioCompositeWriter
        let volume: SafeFolder
        let takeDestination:StudioTakeFolder.Destination?, gate=StudioTakeCommitGate()
        var plan:StudioCompositePlan, drivers:[any StudioSessionInputDriver]=[], pendingStart:Set<Int>=[]
        var stopTickets:[Int:UUID]=[:], confirmed:Set<Int>=[]
        var origin:CMTime?, stopAt:CMTime?, wantSave=false,stopping=false,closing=false,aborted=false
        var videoBusy=false,audioBusy=false, frames=StudioFrameEvidence(),tail:CMTime?
        var viewPolicy: StudioRecordingViewPolicy?
        var outputFrame: Int64 = 0
        init(_ i:StudioCompositeInputs,_ p:StudioCompositePlan,_ dest:URL,_ s:StudioStaging,_ w:StudioCompositeWriter,_ take:StudioTakeFolder.Destination?, volume: SafeFolder){
            self.volume = volume
            inputs=i;plan=p;output=dest;storage=s;writer=w;takeDestination=take
        }
    }
    init(screen:any StudioSessionScreenDriver,camera:(any StudioSessionCameraDriver)?=nil,
         mixedAudio:(any StudioSessionInputDriver)?=nil,availability:@escaping()->StudioCompositeAvailability,
         visibleStop:@escaping()->Bool, hostClock:@escaping()->CMTime={CMClockGetTime(CMClockGetHostTimeClock())},
         destinationAvailable:@escaping()->Bool={true},
         budget: StudioRecordingBudget = .init(),
         verify:@escaping Verify=StudioCompositeFileVerification.check,
         writerFactory:@escaping Factory={ try StudioCompositeWriter(inputs:$0,staging:$1,sourceWidth:$2,sourceHeight:$3) }) {
        self.selectedScreen=screen;self.camera=camera;self.mixedAudio=mixedAudio
        self.available=availability;self.visibleStop=visibleStop;clock=hostClock
        self.budget=budget;self.destinationAvailable=destinationAvailable;self.verify=verify;makeWriter=writerFactory
    }
    var mayBeCapturing:Bool {
        guard let r=run else{return false}
        return !r.drivers.isEmpty && (!r.pendingStart.isEmpty || r.confirmed.count != r.drivers.count)
    }
    /// One-shot. A fresh plan, source confirmation and user gesture are required for another run.
    func start(plan requested:StudioCompositePlan,destination:URL,sourceWidth:Int,sourceHeight:Int,expectedParent:SafeFolder?=nil,
               takeDestination:StudioTakeFolder.Destination?=nil, initialView:StudioRecordingView?=nil) async throws {
        guard status == .idle,run==nil else {throw Failure.busy}
        var plan=requested
        guard destinationAvailable(),
              let inputs=plan.begin(sessionID:requested.sessionID,available:available(),visibleStop:visibleStop()),
              inputs.cameraID == nil || camera != nil, !(inputs.microphoneID != nil || inputs.systemAudio) || mixedAudio != nil
              else {throw Failure.refused}
        // No scene routing unless an explicit starting view was supplied by the recorder.
        var viewPolicy:StudioRecordingViewPolicy?
        if let initialView {
            var policy=StudioRecordingViewPolicy(inputs:inputs)
            guard policy.request(initialView,sessionID:inputs.sessionID) else{throw Failure.refused}
            viewPolicy=policy
        }
        var parent=expectedParent
        if let takeDestination {
            guard let pinned=takeDestination.pin(),let id=pinned.identity,
                  parent == nil || parent?.identity == id else {throw Failure.refused}
            parent=pinned
        }
        guard destination.isFileURL,
              let volume = try? SafeFolder.open(destination.deletingLastPathComponent(), followLink: false, create: false),
              let identity = volume.identity, parent == nil || parent?.identity == identity,
              StudioRecordingBudget.canStart(budget.available(volume.fd)) else { throw Failure.refused }
        let s=try StudioStaging(destination:destination,id:inputs.sessionID,expectedParent:volume)
        let w:StudioCompositeWriter
        do {w=try makeWriter(inputs,.init(staging:s,sessionID:inputs.sessionID),sourceWidth,sourceHeight)}
        catch {s.removeEmptyDirectory();throw error}
        let r=Run(inputs,plan,destination,s,w,takeDestination,volume:volume)
        r.viewPolicy=viewPolicy;run=r;status = .starting
        if viewPolicy != nil {onViewState?(viewState)}
        armMonitor(r)
        // Arm optional lanes first. The selected screen is the only producer allowed to supply video ticks.
        var list:[any StudioSessionInputDriver]=[]
        if inputs.cameraID != nil,let camera {list.append(camera)}
        if inputs.microphoneID != nil || inputs.systemAudio,let mixedAudio {list.append(mixedAudio)}
        list.append(selectedScreen)
        for driver in list {
            guard run === r,!r.stopping,live(r) else {beginStop(r,save:false,failed:true);throw Failure.refused}
            let k=r.drivers.count;r.drivers.append(driver);r.pendingStart.insert(k)
            do {try await driver.start(inputs:inputs,sink:self)}
            catch {
                r.pendingStart.remove(k);r.confirmed.remove(k)
                beginStop(r,save:false,failed:true);requestStop(r,k,force:true);throw error
            }
            r.pendingStart.remove(k)
            guard run === r,!r.stopping,live(r) else {
                // Early stop attempt cannot clear a late successful start.
                r.confirmed.remove(k);beginStop(r,save:false,failed:false);requestStop(r,k,force:true);throw Failure.stale
            }
        }
        guard let origin=selectedScreen.firstFrameHostPTS(sessionID:inputs.sessionID),
              origin.isNumeric,origin.epoch==0,clock()>=origin,(clock()-origin).seconds<=1 else {beginStop(r,save:false,failed:true);throw Failure.refused}
        r.origin=origin
        do {for driver in r.drivers {
            guard !r.stopping,live(r) else {throw Failure.refused}
            try driver.activate(sessionID:inputs.sessionID,hostOrigin:origin)
        }}
        catch {beginStop(r,save:false,failed:true);throw error}
        guard !r.stopping,live(r),r.plan.didStart(sessionID:inputs.sessionID) else {beginStop(r,save:false,failed:true);throw Failure.stale}
        status = .recording
    }
    private func live(_ r:Run)->Bool {
        // Do not change the canonical plan merely by checking it.
        var copy=r.plan
        return !copy.reconcile(sessionID:r.inputs.sessionID,available:available(),visibleStop:visibleStop())
    }
    private func armMonitor(_ r:Run) {
        monitor=Task { [weak self,weak r] in
            let until=ContinuousClock.now + .seconds(12)
            while !Task.isCancelled {
                try? await Task.sleep(for:.milliseconds(200))
                guard !Task.isCancelled,let self,let r,self.run===r,!r.stopping else{return}
                // Check path authorization on the watcher, not on each frame/audio retry.
                // The writer holds a pinned staging target and publication separately reattests.
                if !self.live(r) || !self.destinationAvailable() || (self.status == .starting && ContinuousClock.now>=until) {
                    self.beginStop(r,save:false,failed:true);return
                }
                let elapsed = r.origin.map { (self.clock() - $0).seconds } ?? 0
                guard let free = self.budget.available(r.volume.fd), free >= 0,
                      let bytes = self.budget.encoded(r.storage), bytes >= 0,
                      elapsed.isFinite, elapsed >= 0 else {
                    self.beginStop(r, save: false, failed: true); return
                }
                if self.status == .starting && !StudioRecordingBudget.canStart(free) {
                    self.beginStop(r, save: false, failed: true); return
                }
                if !StudioRecordingBudget.canContinue(elapsed: elapsed, encoded: bytes,
                                                       free: free, folder: r.takeDestination != nil) {
                    // Same acknowledged stop path as the visible control. Never forge an ACK.
                    self.beginStop(r, save: r.origin != nil, failed: r.origin == nil); return
                }
            }
        }
    }
    func revoke(sessionID:UUID) {
        guard let r=run,r.inputs.sessionID==sessionID else{return}
        beginStop(r,save:false,failed:true)
    }
    func updatePlacement(sessionID:UUID,_ value:StudioPiPPlacement) async -> Bool {
        guard let r=run,r.inputs.sessionID==sessionID,!r.stopping,status == .recording,live(r) else{return false}
        var updated=r.plan
        guard updated.setPlacement(value,sessionID:sessionID),
              await r.writer.setPlacement(sessionID:sessionID,value),run===r,!r.stopping else{return false}
        r.plan=updated
        return true
    }
    @discardableResult
    func requestView(sessionID:UUID,_ view:StudioRecordingView)->Bool {
        guard let r=run,r.inputs.sessionID==sessionID,status == .recording,!r.stopping,live(r) else{return false}
        let before=viewState
        guard r.viewPolicy?.request(view,sessionID:sessionID) == true else{return false}
        if before != viewState {onViewState?(viewState)}
        return true
    }
    /// At most one in-flight sample per lane. Caller must await delivery before submitting the
    /// next tick. A dropped concurrent video tick is visible; lost PCM is never silently skipped.
    func video(sessionID:UUID,at t:CMTime,screen frame:StudioCompositeFrame,changed:Bool=true) async -> Delivery {
        guard let r=run,r.inputs.sessionID==sessionID,frame.sessionID==sessionID,status == .recording,!r.stopping else{return .stopped}
        guard live(r) else {revoke(sessionID:sessionID);return .stopped}
        guard !r.videoBusy else{return .dropped}
        r.videoBusy=true;defer{r.videoBusy=false;driveFinish(r)}
        let end=ContinuousClock.now + r.writer.deliveryMode.offerBudget
        do {
            while !r.stopping && live(r) {
                let requested=r.viewPolicy?.requested
                let needsCamera=requested?.includesCamera ?? (r.inputs.cameraID != nil)
                // Poll only the already opted-in camera, even when its pixels are hidden. Keep
                // the nearest pre-tick sample in the driver, never send a hidden frame to writer.
                let offered=r.inputs.cameraID == nil ? nil : camera?.latest(sessionID:sessionID,at:t)
                let cam=needsCamera ? offered : nil
                // If the returning camera is not yet eligible at this tick, keep encoding the
                // exact previously committed screen-only view. The cut remains visibly pending,
                // not retimed or shown as if it succeeded. Native source revoke still ends the take.
                let deferCameraCut=needsCamera && cam == nil && r.viewPolicy?.committed?.view == .screenOnly
                if requested != nil && needsCamera && cam == nil && !deferCameraCut {
                    if ContinuousClock.now>=end {throw Failure.pressure}
                    try await Task.sleep(for:.milliseconds(8))
                    continue
                }
                let candidate=deferCameraCut ? nil : r.viewPolicy?.candidate(sessionID:sessionID,frameIndex:r.outputFrame)
                if r.viewPolicy != nil && candidate == nil && !deferCameraCut {throw Failure.stale}
                let rendered:StudioRecordingView?=deferCameraCut ? .screenOnly : candidate?.view
                if try await r.writer.videoTick(sessionID:sessionID,at:t,screen:frame,camera:cam,view:rendered) == .appended {
                    let before=viewState
                    if let candidate,!r.stopping,
                       r.viewPolicy?.didAppend(candidate,sessionID:sessionID) != true {throw Failure.stale}
                    r.outputFrame += 1
                    // A scene cut is an encoded change even if the selected window is static.
                    r.frames.note(pts:t.seconds,changed:changed || r.tail==nil || before?.active != viewState?.active)
                    r.tail=t
                    if before != viewState {onViewState?(viewState)}
                    return .appended
                }
                if let candidate,!r.stopping,
                   r.viewPolicy?.didNotAppend(candidate,sessionID:sessionID) != true {throw Failure.stale}
                if ContinuousClock.now>=end {throw Failure.pressure}
                try await Task.sleep(for:.milliseconds(8))
            }
        } catch {beginStop(r,save:false,failed:true);return .stopped}
        if !r.stopping {revoke(sessionID:sessionID)};return .stopped
    }
    func audio(sessionID:UUID,firstFrame:Int64,stereo:[Float]) async -> Delivery {
        guard let r=run,r.inputs.sessionID==sessionID,status == .recording,!r.stopping,
              r.inputs.microphoneID != nil || r.inputs.systemAudio else{return .stopped}
        guard live(r), !r.audioBusy else {revoke(sessionID:sessionID);return .stopped}
        r.audioBusy=true;defer{r.audioBusy=false;driveFinish(r)}
        let end=ContinuousClock.now + r.writer.deliveryMode.offerBudget
        do {
            while !r.stopping && live(r) {
                if try await r.writer.audioBlock(sessionID:sessionID,firstFrame:firstFrame,interleavedStereo:stereo) == .appended{return .appended}
                if ContinuousClock.now>=end {throw Failure.pressure}
                try await Task.sleep(for:.milliseconds(8))
            }
        } catch {beginStop(r,save:false,failed:true);return .stopped}
        if !r.stopping {revoke(sessionID:sessionID)};return .stopped
    }
    func stopAndSave(){guard let r=run,status == .starting || status == .recording else{return};beginStop(r,save:status == .recording,failed:false)}
    func cancel(){guard let r=run else{return};beginStop(r,save:false,failed:false)}
    func retryStop(){guard let r=run,r.stopping,!r.closing else{return};for k in r.drivers.indices where !r.confirmed.contains(k) {requestStop(r,k,force:true)};armStopWatch(r)}
    private func beginStop(_ r:Run,save:Bool,failed:Bool) {
        guard run === r else{return}
        if !save && r.takeDestination != nil && !r.gate.cancel() {return}
        if failed {r.aborted=true}
        if !save {r.wantSave=false}
        if r.closing {return}
        if r.stopping {driveFinish(r);return}
        r.wantSave=save && !r.aborted && r.origin != nil;r.stopping=true
        if let origin=r.origin {r.stopAt=clock()-origin}
        let wasViewing=r.viewPolicy != nil
        _=r.viewPolicy?.stop(sessionID:r.inputs.sessionID)
        _=r.plan.requestStop(sessionID:r.inputs.sessionID);monitor?.cancel();status = .stopping
        if wasViewing {onViewState?(nil)}
        for k in r.drivers.indices {requestStop(r,k,force:false)}
        armStopWatch(r);driveFinish(r)
    }
    private func requestStop(_ r:Run,_ k:Int,force:Bool) {
        guard run===r,r.stopping,!r.closing,!r.confirmed.contains(k),force || r.stopTickets[k]==nil else{return}
        let ticket=UUID(),driver=r.drivers[k],id=r.inputs.sessionID;r.stopTickets[k]=ticket
        Task { [weak self,weak r] in
            let ok:Bool
            do {try await driver.stop(sessionID:id);ok=true}catch{ok=false}
            guard let self,let r,self.run===r,r.stopTickets[k]==ticket,!r.closing else{return}
            r.stopTickets[k]=nil
            if ok && !r.pendingStart.contains(k) {r.confirmed.insert(k)}
            else if !ok {self.status = .stopUnconfirmed}
            self.driveFinish(r)
        }
    }
    private func armStopWatch(_ r:Run){
        stopWatch?.cancel();stopWatch=Task { [weak self,weak r] in
            try? await Task.sleep(for:.seconds(4))
            guard !Task.isCancelled,let self,let r,self.run===r,!r.closing else{return}
            self.status = .stopUnconfirmed // keep stop control and run alive; not proof of shutdown
        }
    }
    private func driveFinish(_ r:Run) {
        guard run===r,r.stopping,!r.closing,r.pendingStart.isEmpty,r.confirmed.count==r.drivers.count,
              !r.audioBusy,!r.videoBusy else{return}
        r.closing=true;stopWatch?.cancel();_=r.plan.didStop(sessionID:r.inputs.sessionID)
        if !r.wantSave || r.aborted {
            Task {await r.writer.interrupt(sessionID:r.inputs.sessionID);guard run===r else{return}
                complete(r,r.aborted ? .needsAttention("Recording stopped. No verified file was saved.") : .cancelled)}
            return
        }
        guard let stop=r.stopAt,stop.isNumeric,stop.seconds>0 else{complete(r,.needsAttention("No verified recording duration."));return}
        status = .finalizing
        verification=Task { [weak self,weak r] in
            guard let self,let r else{return}
            do {
                try await r.writer.finish(sessionID:r.inputs.sessionID,afterSourcesStoppedAt:stop,allSourcesStopped:true)
                guard self.run===r,!Task.isCancelled,r.wantSave,!r.aborted else{throw Failure.stale}
                let (url,version)=try r.storage.verificationInput();self.status = .verifying
                let allowed=try await self.verify(url,r.inputs,stop.seconds,r.frames)
                guard self.run===r,!Task.isCancelled,r.wantSave,!r.aborted,allowed else{throw Failure.refused}
                let result:URL
                if let destination=r.takeDestination {
                    let media=try r.storage.pinVerifiedRecording(sessionID:r.inputs.sessionID,version:version)
                    let gate=r.gate, id=r.inputs.sessionID, available=self.budget.available
                    // Only a verified master and empty Edits/. No captions, source stems, or second
                    // flat export are fabricated. File copies/checks are chunked away from MainActor.
                    result=try await Task.detached(priority:.utility) {
                        try StudioTakeFolder.publish(sessionID:id,to:destination,recording:media,available:available,
                            beginCommit:{gate.beginCommit()},shouldContinue:{gate.mayCopy()}).directory
                    }.value
                } else {
                    try r.storage.publish(version);result=r.output
                }
                guard self.run===r else{return}
                r.storage.cleanKnownOutput();self.complete(r,.saved(result))
            } catch {
                if self.run === r { self.complete(r, .needsAttention(Self.saveIssue(.failed, hasStagedFile: r.storage.recoveryDirectory != nil))) }
            }
        }
        verifyWatch=Task { [weak self,weak r] in
            try? await Task.sleep(for:.seconds(min(180,max(15,15+stop.seconds/80))))
            guard !Task.isCancelled,let self,let r,self.run===r else{return}
            // An already-admitted atomic rename must report its actual outcome. Never report
            // "not saved" while an irrevocable commit is in flight. Capture already stopped.
            if r.takeDestination != nil && !r.gate.cancel() {
                // The filesystem may be stuck after admitting rename. Release the UI without a
                // success/failure claim. The detached worker owns its descriptors until it returns;
                // its late reply cannot mark a different run saved or remove the recovery source.
                self.complete(r,.needsAttention(Self.saveIssue(.commitUnknown, hasStagedFile: r.storage.recoveryDirectory != nil)))
                return
            }
            r.wantSave=false;self.verification?.cancel()
            self.complete(r,.needsAttention(Self.saveIssue(.timedOut, hasStagedFile: r.storage.recoveryDirectory != nil)))
        }
    }
    enum SaveIssue { case failed, timedOut, commitUnknown }
    static func saveIssue(_ issue: SaveIssue, hasStagedFile: Bool) -> String {
        let reason: String
        switch issue {
        case .failed: reason = "Recording stopped. Save could not be confirmed."
        case .timedOut: reason = "Recording stopped. Verifying the save timed out."
        case .commitUnknown: reason = "Recording stopped. The folder may still finish saving."
        }
        let next = "Check the chosen folder before trying again."
        let recovery = hasStagedFile ? " A private partial file was kept; it may not be playable." : ""
        return "\(reason) \(next)\(recovery)"
    }
    private func complete(_ r:Run,_ terminal:Status) {
        guard run===r else{return}
        monitor?.cancel();stopWatch?.cancel();verifyWatch?.cancel()
        run=nil;status=terminal
    }
}
