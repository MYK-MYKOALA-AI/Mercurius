import Foundation
import CoreMedia
import CoreVideo
import CursusCore

/// Built with the SAME source the explicit camera picker listed. No discovery, fallback,
/// recording, network or microphone path here. Only the screen driver produces output ticks.
@MainActor final class StudioSelectedCameraDriver: StudioSessionCameraDriver {
    private final class Run {
        let session: UUID, camera: String
        var origin: CMTime?, newestTick: CMTime?, stopping = false
        // Up to five historical samples ~65ms apart, plus the newest sample. This bridges
        // screen scheduling jitter at time zero without retiming or inventing a camera frame.
        var history = [StudioCameraFrame](), newest: StudioCameraFrame?, usable: StudioCameraFrame?
        var armingPump: Task<Void,Never>?
        init(_ session: UUID, _ camera: String) { self.session=session; self.camera=camera }
        func clear() { stopping=true; armingPump?.cancel(); armingPump=nil; history.removeAll(); newest=nil; usable=nil }
    }
    private let source: StudioCameraSource
    private var current: Run?
    init(source: StudioCameraSource) { self.source=source }

    func start(inputs: StudioCompositeInputs, sink: StudioCompositeSessionCoordinator) async throws {
        try await arm(inputs: inputs) { [weak sink] in sink?.revoke(sessionID: $0) }
    }
    // Internal seam: test the actual source/driver lifecycle with a synthetic input instead
    // of creating a recording coordinator, recording destination or capture device.
    func arm(inputs: StudioCompositeInputs, revoked: @escaping @MainActor (UUID)->Void) async throws {
        guard current == nil else { throw StudioCameraFailure.busy }
        guard let selected=inputs.cameraID,!selected.isEmpty else { throw StudioCameraFailure.noExplicitChoice }
        let r=Run(inputs.sessionID,selected); current=r
        do {
            try Task.checkCancellation()
            try await source.startFromUserAction(sessionID:r.session, selectedID:r.camera) { [weak self,weak r] _ in
                guard let self,let r,self.current === r,!r.stopping else { return }
                r.clear(); revoked(r.session)
            }
            // Refuse a camera that opened but has not actually produced usable video.
            let deadline=ContinuousClock.now + .seconds(3)
            while true {
                try Task.checkCancellation()
                guard current === r,!r.stopping,source.admitsFrames(for:r.session) else { throw StudioCameraFailure.cancelled }
                ingest(r)
                if r.newest != nil { break }
                guard ContinuousClock.now < deadline else { throw StudioCameraFailure.stalled }
                try await Task.sleep(for:.milliseconds(12))
            }
            r.armingPump=Task { [weak self, weak r] in
                while !Task.isCancelled {
                    try? await Task.sleep(for:.milliseconds(16))
                    guard !Task.isCancelled,let self,let r,self.current === r,!r.stopping,r.origin==nil else {return}
                    self.ingest(r)
                }
            }
        } catch {
            r.clear()
            // Stop is idempotent; a late failed start cannot tear down a replacement.
            if current === r { await source.stop(); if current === r { current=nil } }
            throw error
        }
    }
    private func ingest(_ r: Run, at host: CMTime?=nil) {
        guard source.admitsFrames(for:r.session),
              let f=source.takeLatestFrame(for:r.session),f.sessionID==r.session,
              f.presentationTime.isNumeric,f.presentationTime.epoch==0,
              f.presentationTime.seconds.isFinite,
              r.newest.map({f.presentationTime>$0.presentationTime}) ?? true else {return}
        // The writer may retry the same output tick. If both samples are still ahead of
        // that tick, preserve the first lookahead: a later sample cannot serve it sooner.
        // During recording hold only the last usable frame and this one lookahead frame.
        if let host,let prior=r.newest,prior.presentationTime>host { return }
        // A screen tick can lag the camera by one frame for the whole run. Keep the
        // previous sample when it has just become usable instead of perpetually skipping it.
        if let host,let prior=r.newest,prior.presentationTime<=host,
           r.usable.map({prior.presentationTime>$0.presentationTime}) ?? true {r.usable=prior}
        if r.origin==nil, let prior=r.newest, r.history.last.map({(prior.presentationTime-$0.presentationTime).seconds>=0.065}) ?? true {
            if r.history.count==5 {r.history.removeFirst()}
            if let owned=Self.copyForArming(prior) { r.history.append(owned) }
        }
        r.newest=f
    }
    // AVCapture may stall if clients hold its capture-pool buffers. The short pre-roll owns
    // its five history buffers; during recording only the latest source frame and last usable
    // frame are retained, without a continuous history copy. Never copy padding or metadata.
    private static func copyForArming(_ frame: StudioCameraFrame)->StudioCameraFrame? {
        let p=frame.pixels,w=CVPixelBufferGetWidth(p),h=CVPixelBufferGetHeight(p)
        guard CVPixelBufferGetPixelFormatType(p)==kCVPixelFormatType_32BGRA,
              (1...1280).contains(w),(1...1280).contains(h) else {return nil}
        var dest:CVPixelBuffer?
        guard CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,nil,&dest)==kCVReturnSuccess,let dest,
              CVPixelBufferLockBaseAddress(p,.readOnly)==kCVReturnSuccess else {return nil}
        defer {CVPixelBufferUnlockBaseAddress(p,.readOnly)}
        guard CVPixelBufferLockBaseAddress(dest,[])==kCVReturnSuccess else {return nil}
        defer {CVPixelBufferUnlockBaseAddress(dest,[])}
        guard let s=CVPixelBufferGetBaseAddress(p),let d=CVPixelBufferGetBaseAddress(dest) else {return nil}
        let sb=CVPixelBufferGetBytesPerRow(p),db=CVPixelBufferGetBytesPerRow(dest),n=w*4
        guard sb>=n,db>=n else {return nil}
        for y in 0..<h {d.advanced(by:y*db).copyMemory(from:s.advanced(by:y*sb),byteCount:n)}
        return .init(sessionID:frame.sessionID,pixels:dest,presentationTime:frame.presentationTime)
    }
    func activate(sessionID:UUID,hostOrigin:CMTime) throws {
        guard let r=current,r.session==sessionID,!r.stopping,r.origin==nil,
              hostOrigin.isNumeric,hostOrigin.epoch==0,hostOrigin.seconds.isFinite,
              source.admitsFrames(for:sessionID) else {throw StudioCameraFailure.cancelled}
        ingest(r)
        guard let first=frame(in:r,at:hostOrigin) else {throw StudioCameraFailure.invalidFrames}
        r.usable=first; r.history.removeAll()
        r.armingPump?.cancel(); r.armingPump=nil; r.origin=hostOrigin
    }
    private func frame(in r:Run,at host:CMTime)->StudioCameraFrame? {
        let f:StudioCameraFrame?
        if let newest=r.newest,newest.presentationTime<=host {f=newest}
        else {f=r.usable ?? r.history.last(where:{$0.presentationTime<=host})}
        guard let f,f.presentationTime<=host,(host-f.presentationTime).seconds<=0.35 else {return nil}
        return f
    }
    func latest(sessionID:UUID,at relativeTime:CMTime)->StudioCompositeFrame? {
        guard let r=current,r.session==sessionID,!r.stopping,let origin=r.origin,
              relativeTime.isNumeric,relativeTime.epoch==0,relativeTime.seconds.isFinite,relativeTime >= .zero,
              r.newestTick.map({relativeTime >= $0}) ?? true else {return nil}
        guard source.admitsFrames(for:sessionID) else {r.history.removeAll();r.newest=nil;r.usable=nil;return nil}
        ingest(r,at:origin+relativeTime);r.newestTick=relativeTime
        guard let f=frame(in:r,at:origin+relativeTime),
              source.admitsFrames(for:sessionID) else {return nil}
        r.usable=f
        return .init(sessionID:sessionID,source:.camera(r.camera),buffer:f.pixels,acquiredAt:f.presentationTime-origin)
    }
    func stop(sessionID:UUID) async throws {
        guard let r=current,r.session==sessionID else {return}
        r.clear();await source.stop();if current === r {current=nil}
    }
}
