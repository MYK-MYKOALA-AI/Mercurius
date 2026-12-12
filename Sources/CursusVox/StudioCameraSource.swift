import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo

struct StudioCameraChoice: Equatable, Sendable {
    let id: String
    let name: String
    let isContinuity: Bool
}
enum StudioCameraFailure: Error, Equatable, Sendable {
    case unavailable, noExplicitChoice, busy, permissionDenied, missingUsageDescription
    case cancelled, disconnected, interrupted, invalidFrames, stalled
}
// The source never writes to a delivered buffer. The consumer holds it only for this run
// and must re-check its session fence before compositing. Do not log, export or persist it.
struct StudioCameraFrame: @unchecked Sendable {
    let sessionID: UUID
    let pixels: CVPixelBuffer
    let presentationTime: CMTime
}
final class StudioCameraMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: UUID?, token: UUID?, frame: StudioCameraFrame?
    private var lastArrival: ContinuousClock.Instant?
    func arm(session: UUID, token: UUID) {
        lock.withLock { self.session = session; self.token = token; frame = nil; lastArrival = nil }
    }
    @discardableResult func revoke(_ token: UUID) -> Bool {
        lock.withLock {
            guard self.token == token else { return false }
            self.token = nil; session = nil; frame = nil; lastArrival = nil; return true
        }
    }
    func active(_ token: UUID) -> Bool { lock.withLock { self.token == token } }
    func admits(sessionID: UUID) -> Bool { lock.withLock { session == sessionID && token != nil } }
    func lastTick(_ token: UUID) -> ContinuousClock.Instant? {
        lock.withLock { self.token == token ? lastArrival : nil }
    }
    @discardableResult func offer(_ pixels: CVPixelBuffer, pts: CMTime, token: UUID) -> Bool {
        guard pts.isNumeric, pts.seconds.isFinite, CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              (1...1280).contains(CVPixelBufferGetWidth(pixels)), (1...1280).contains(CVPixelBufferGetHeight(pixels)) else { return false }
        return lock.withLock {
            guard self.token == token, let session else { return false }
            lastArrival = .now; frame = StudioCameraFrame(sessionID: session, pixels: pixels, presentationTime: pts); return true
        }
    }
    func takeLatest(for sessionID: UUID) -> StudioCameraFrame? {
        lock.withLock {
            guard session == sessionID else { return nil }
            defer { frame = nil }
            guard let lastArrival, lastArrival.duration(to: .now) < .seconds(1) else { return nil }
            return frame
        }
    }
}
protocol StudioCameraDriver: Sendable {
    func choices() async -> [StudioCameraChoice]
    func authorizeAfterUserAction() async throws
    func open(id: String, token: UUID, mailbox: StudioCameraMailbox,
              failed: @escaping @Sendable (StudioCameraFailure) -> Void) async throws
    func stop(token: UUID) async
}

@MainActor final class StudioCameraSource {
    private let driver: any StudioCameraDriver
    private nonisolated let mailbox = StudioCameraMailbox()
    private var token: UUID?, listed = Set<String>(), listGeneration = UUID()
    private var permissionWaiter: (token: UUID, reply: CheckedContinuation<Void, Error>)?
    private var retiring: (UUID, Task<Void, Never>)?
    init(driver: any StudioCameraDriver = NativeStudioCameraDriver()) { self.driver = driver }
    // Call from an explicit camera-picker action only. No prompt or capture session is created.
    func listChoicesAfterUserRequestsPicker() async -> [StudioCameraChoice] {
        let generation = UUID(); listGeneration = generation; listed = []
        let result = await driver.choices()
        guard listGeneration == generation else { return [] }
        listed = Set(result.map(\.id)); return result
    }
    // A system permission prompt can outlive Stop. Only this waiter controls whether
    // the start path continues; a late OS reply cannot open a device or resume twice.
    private func authorize(_ t: UUID) async throws {
        let driver = self.driver, box = mailbox
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            guard token == t, box.active(t), !Task.isCancelled else {
                reply.resume(throwing: StudioCameraFailure.cancelled)
                return
            }
            permissionWaiter = (t, reply)
            Task { @MainActor [weak self] in
                guard box.active(t) else { return }
                do {
                    try await driver.authorizeAfterUserAction()
                    self?.resolvePermission(t, .success(()))
                } catch {
                    self?.resolvePermission(t, .failure(error))
                }
            }
        }
    }
    private func resolvePermission(_ t: UUID, _ result: Result<Void, Error>) {
        guard let waiter = permissionWaiter, waiter.token == t else { return }
        permissionWaiter = nil
        waiter.reply.resume(with: result)
    }
    // Caller must already admit the same optional camera ID in its immutable capture plan.
    // No camera is selected by default, even if the list contains a single device.
    func startFromUserAction(sessionID: UUID, selectedID: String,
                             onFailure: @escaping @MainActor @Sendable (StudioCameraFailure) -> Void) async throws {
        guard token == nil else { throw StudioCameraFailure.busy }
        guard !selectedID.isEmpty, listed.contains(selectedID) else { throw StudioCameraFailure.noExplicitChoice }
        listed.removeAll(); listGeneration = UUID()
        let t = UUID(); token = t; mailbox.arm(session: sessionID, token: t)
        let driver = self.driver, box = mailbox
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation(); try await authorize(t)
                guard token == t, box.active(t), !Task.isCancelled else { throw StudioCameraFailure.cancelled }
                try await driver.open(id: selectedID, token: t, mailbox: box) { [weak self] reason in
                    // Never wait for the main actor to invalidate frame delivery after a failure.
                    guard box.revoke(t) else { return }
                    Task { @MainActor in
                        guard let self, self.token == t else { return }
                        onFailure(reason); await self.retire(t)
                    }
                }
                guard token == t, box.active(t), !Task.isCancelled else { throw StudioCameraFailure.cancelled }
            } onCancel: {
                _ = box.revoke(t); Task { await self.retire(t) }
            }
        } catch {
            _ = box.revoke(t); await retire(t); throw error
        }
    }
    nonisolated func takeLatestFrame(for sessionID: UUID) -> StudioCameraFrame? { mailbox.takeLatest(for: sessionID) }
    // An already handed-off frame must never be reused after synchronous input revocation.
    nonisolated func admitsFrames(for id: UUID) -> Bool { mailbox.admits(sessionID: id) }
    private func retire(_ t: UUID) async {
        guard token == t else { return }
        _ = mailbox.revoke(t)
        resolvePermission(t, .failure(StudioCameraFailure.cancelled))
        if let (other, task) = retiring, other == t { await task.value; return }
        let driver = self.driver
        let task = Task { await driver.stop(token: t) }
        if token == t { retiring = (t,task) }
        await task.value
        if token == t { token = nil; retiring = nil }
    }
    // Source owner must await this on teardown; a stale stop cannot affect a replacement run.
    func stop() async {
        listed.removeAll(); listGeneration = UUID()
        guard let t = token else { return }
        await retire(t)
    }
    deinit {
        if let t = token { let d = driver; _ = mailbox.revoke(t); Task { await d.stop(token: t) } }
    }
}

final class NativeStudioCameraDriver: @unchecked Sendable, StudioCameraDriver {
    // Audio inputs/outputs and implicit device switching have no path in this adapter.
    private let q = DispatchQueue(label: "au.com.mykoala.mercurius.studio.camera", qos: .userInitiated)
    // Only q accesses hardware lifecycle, observer tokens, and the current native session.
    private var running: Live?
    private final class Live {
        let token: UUID, session: AVCaptureSession, output: AVCaptureVideoDataOutput, sink: Sink
        var observers = [NSObjectProtocol](), timer: DispatchSourceTimer?
        init(_ t: UUID, _ s: AVCaptureSession, _ o: AVCaptureVideoDataOutput, _ sink: Sink) {
            token = t; session = s; output = o; self.sink = sink
        }
    }
    private final class Sink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        weak var session: AVCaptureSession?
        let token: UUID, box: StudioCameraMailbox, failed: @Sendable (StudioCameraFailure) -> Void
        init(_ t: UUID, _ box: StudioCameraMailbox, _ failed: @escaping @Sendable (StudioCameraFailure) -> Void) {
            token=t; self.box=box; self.failed=failed
        }
        func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard box.active(token) else { return }
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { failed(.permissionDenied); return }
            guard CMSampleBufferDataIsReady(sample), let pixels = CMSampleBufferGetImageBuffer(sample),
                  let clock = session?.synchronizationClock,
                  box.offer(pixels, pts: CMSyncConvertTime(sample.presentationTimeStamp, from: clock, to: CMClockGetHostTimeClock()), token: token) else { failed(.invalidFrames); return }
        }
    }
    private static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices.filter(\.isConnected)
    }
    func choices() async -> [StudioCameraChoice] {
        await withCheckedContinuation { reply in q.async {
            reply.resume(returning: Self.devices().map { .init(id:$0.uniqueID,name:$0.localizedName,isContinuity:$0.deviceType == .continuityCamera) })
        }}
    }
    func authorizeAfterUserAction() async throws {
        guard let usage = Bundle.main.object(forInfoDictionaryKey:"NSCameraUsageDescription") as? String,
              !usage.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw StudioCameraFailure.missingUsageDescription }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for:.video) else { throw StudioCameraFailure.permissionDenied }
        default: throw StudioCameraFailure.permissionDenied
        }
    }
    func open(id: String, token: UUID, mailbox: StudioCameraMailbox,
              failed: @escaping @Sendable (StudioCameraFailure) -> Void) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in q.async { [self] in
            do {
                guard self.running == nil else { throw StudioCameraFailure.busy }
                guard mailbox.active(token) else { throw StudioCameraFailure.cancelled }
                guard AVCaptureDevice.authorizationStatus(for:.video) == .authorized else { throw StudioCameraFailure.permissionDenied }
                let matches = Self.devices().filter { $0.uniqueID == id }
                guard matches.count == 1, let device = matches.first else { throw StudioCameraFailure.disconnected }
                let session = AVCaptureSession(), output = AVCaptureVideoDataOutput()
                let sink = Sink(token,mailbox,failed)
                sink.session = session
                try self.configure(session, device:device, output:output)
                output.setSampleBufferDelegate(sink, queue:self.q)
                let live = Live(token,session,output,sink); self.running = live
                let center = NotificationCenter.default
                for (name,obj,reason): (Notification.Name,AnyObject,StudioCameraFailure) in [
                    (AVCaptureDevice.wasDisconnectedNotification,device,.disconnected),
                    (AVCaptureSession.runtimeErrorNotification,session,.interrupted),
                    (AVCaptureSession.didStopRunningNotification,session,.interrupted)
                ] {
                    live.observers.append(center.addObserver(forName:name,object:obj,queue:nil) { _ in failed(reason) })
                }
                guard mailbox.active(token), device.isConnected else { throw StudioCameraFailure.cancelled }
                session.startRunning()
                guard mailbox.active(token), session.isRunning else { throw StudioCameraFailure.interrupted }
                let start = ContinuousClock.now
                let timer = DispatchSource.makeTimerSource(queue:self.q); live.timer=timer
                timer.schedule(deadline:.now()+1,repeating:1)
                timer.setEventHandler { [weak self] in
                    guard let self, self.running?.token == token, mailbox.active(token) else { return }
                    if AVCaptureDevice.authorizationStatus(for:.video) != .authorized { failed(.permissionDenied); return }
                    if let seen = mailbox.lastTick(token) {
                        if seen.duration(to:.now) >= .seconds(3) { failed(.stalled) }
                    } else if start.duration(to:.now) >= .seconds(8) { failed(.stalled) }
                }; timer.resume()
                reply.resume()
            } catch {
                self.cleanup(token); reply.resume(throwing:error)
            }
        }}
    }
    private func configure(_ s: AVCaptureSession, device: AVCaptureDevice, output: AVCaptureVideoDataOutput) throws {
        s.beginConfiguration(); defer { s.commitConfiguration() }
        let preset: AVCaptureSession.Preset = s.canSetSessionPreset(.vga640x480) ? .vga640x480 : .hd1280x720
        guard s.canSetSessionPreset(preset) else { throw StudioCameraFailure.unavailable }; s.sessionPreset=preset
        let input = try AVCaptureDeviceInput(device:device)
        guard s.canAddInput(input) else { throw StudioCameraFailure.unavailable }
        s.addInputWithNoConnections(input)
        guard s.canAddOutput(output) else { throw StudioCameraFailure.unavailable }
        output.alwaysDiscardsLateVideoFrames = true
        s.addOutputWithNoConnections(output)
        let ports = input.ports.filter { $0.mediaType == .video }
        guard ports.count == 1 else { throw StudioCameraFailure.unavailable }
        let link = AVCaptureConnection(inputPorts:ports,output:output)
        guard s.canAddConnection(link) else { throw StudioCameraFailure.unavailable }; s.addConnection(link)
        guard output.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_32BGRA) else { throw StudioCameraFailure.unavailable }
        output.videoSettings=[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA]
    }
    func stop(token: UUID) async {
        await withCheckedContinuation { reply in q.async { self.cleanup(token); reply.resume() } }
    }
    private func cleanup(_ token: UUID) {
        guard let r=running, r.token == token else { return }
        running=nil; r.timer?.cancel(); r.observers.forEach(NotificationCenter.default.removeObserver)
        r.output.setSampleBufferDelegate(nil,queue:nil); if r.session.isRunning { r.session.stopRunning() }
    }
}
