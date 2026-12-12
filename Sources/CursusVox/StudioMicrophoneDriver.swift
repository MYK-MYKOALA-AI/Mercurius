@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import CursusCore

/// Only the *same selected screen stream* may own this relay. Never creates an input device,
/// capture session, new stream or system-audio tap. Delivery crosses queues as owned PCM only.
final class StudioMicrophoneRelay: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private weak var attached: SCStream?
    private let inputs: StudioCompositeInputs, selectedID: String
    private let captureGate: StudioMicCaptureGate
    private var origin: CMTime?, closed = false, queued = 0
    let queue = DispatchQueue(label: "Mercurius.Studio.selected-mic", qos: .userInitiated)
    let available: @Sendable (String) -> Bool
    let deliver: @MainActor @Sendable ([StudioAudioMix.Block]) -> Void
    let failed: @MainActor @Sendable () -> Void
    init(stream: SCStream, inputs: StudioCompositeInputs, id: String, gate: StudioMicCaptureGate, available: @escaping @Sendable (String) -> Bool,
         deliver: @escaping @MainActor @Sendable ([StudioAudioMix.Block]) -> Void,
         failed: @escaping @MainActor @Sendable () -> Void) {
        attached = stream; captureGate = gate; self.inputs = inputs; selectedID = id; self.available = available
        self.deliver = deliver; self.failed = failed
    }
    func enable(_ t: CMTime) { lock.withLock { if !closed { origin = t } } }
    func close() { lock.withLock { closed = true; origin = nil } }
    private func fail() {
        let notify = lock.withLock { if closed { return false }; closed = true; origin = nil; return true }
        if notify { Task { @MainActor in self.failed() } }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let t = lock.withLock({ closed ? nil : origin }) else { return }
        guard stream === attached, type == .microphone, available(selectedID),
              let clock = stream.synchronizationClock else { fail(); return }
        let stamp = CMSampleBufferGetPresentationTimeStamp(sample)
        let host = CMSyncConvertTime(stamp, from: clock, to: CMClockGetHostTimeClock())
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        guard stamp.isNumeric, host.isNumeric, host.epoch == t.epoch,
              host <= now + CMTime(value: 1, timescale: 20), (now - host).seconds <= 0.5 else { fail(); return }
        let offset = CMTimeConvertScale(host - t, timescale: 48_000, method: .roundHalfAwayFromZero)
        guard offset.isNumeric, offset.value > -48_000, offset.value <= Int64.max - 4_800 else { fail(); return }
        do {
            // Source timestamps are on the SCStream's synchronization clock, not necessarily
            // the video host clock. Decode relative to the sample then map its start explicitly.
            let adapter = try StudioAudioSampleAdapter(stream: stream, inputs: inputs, commonClockOrigin: stamp) { [self] in
                guard !lock.withLock({closed}), available(selectedID) else { return nil }
                return .init(sessionID: inputs.sessionID, source: inputs.source, permittedMicrophoneID: selectedID,
                             provenSystemAudioSource: nil)
            }
            let relative = try adapter.packets(from: stream, output: type, sampleBuffer: sample)
            let mapped = relative.compactMap { Self.map($0, offset: offset.value) }
                .map { captureGate.redactForQueue($0, at: now) }
            guard !mapped.isEmpty else { return }
            let state = lock.withLock { () -> Int in
                guard !closed else { return 0 }
                guard queued < 2 else { return -1 }
                queued += 1; return 1
            }
            if state < 0 { fail(); return }; guard state > 0 else { return }
            DispatchQueue.main.async {
                let open = self.lock.withLock { self.queued -= 1; return !self.closed }
                if open { self.deliver(mapped) }
            }
        } catch { fail() }
    }

    /// Keep only post-origin samples if the first native callback straddles the first video frame.
    static func map(_ b: StudioAudioMix.Block, offset: Int64) -> StudioAudioMix.Block? {
        let start = b.firstFrame + offset, count = b.samples.count / b.channels
        guard start + Int64(count) > 0 else { return nil }
        let trim = start < 0 ? Int(-start) : 0
        return .init(sessionID: b.sessionID, source: b.source, sampleRate: b.sampleRate, firstFrame: max(0, start),
                     channels: b.channels, samples: Array(b.samples.dropFirst(trim * b.channels)))
    }
}

/// One deliberate Record/run per instance. The screen driver uses configure(), attach() and
/// confirmScreenStopped() on its own native stream. Removing an output alone is not a stop ACK.
@MainActor final class StudioMicrophoneDriver: StudioSessionInputDriver {
    enum Failure: Error { case refused, cancelled, notStopped, stale }
    typealias Request = @MainActor () async -> Bool
    typealias Available = @Sendable (String) -> Bool
    private let request: Request, available: Available
    private var inputs: StudioCompositeInputs?, epoch = UUID(), closed = false, used = false
    private weak var sink: StudioCompositeSessionCoordinator?
    private var relay: StudioMicrophoneRelay?, attached: SCStream?, configured: SCStreamConfiguration?
    private var ceased = false, activated = false
    private var join: StudioAudioRendezvous?, pending = [(firstFrame:Int64, stereo:[Float])](), activePump = false
    private var captureGate: StudioMicCaptureGate?
    private static let silence = StudioAudioMix.Fader(gain:0,muted:true)!

    init(request: @escaping Request = {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }, available: @escaping Available = { id in
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
        AVCaptureDevice(uniqueID: id).map { $0.isConnected && $0.hasMediaType(.audio) } == true
    }) { self.request = request; self.available = available }

    /// Coordinator calls this only in response to a user Record gesture. A late permission
    /// grant after stop cannot configure or attach anything. Never retries a denied prompt.
    func start(inputs i: StudioCompositeInputs, sink: StudioCompositeSessionCoordinator) async throws {
        try await arm(i)
        self.sink = sink
    }
    @MainActor private final class PermissionReply { var result: Bool? }
    /// Separately testable with a synthetic permission decision; never registers a stream.
    func arm(_ i: StudioCompositeInputs) async throws {
        guard !used, !closed, !i.systemAudio, let id = i.microphoneID, !id.isEmpty,
              let mixer = StudioAudioMix(sessionID: i.sessionID, microphoneID: id) else { throw Failure.refused }
        used = true; inputs = i
        let e = epoch, reply = PermissionReply(), deadline = ContinuousClock.now + .seconds(10)
        let prompt = Task { @MainActor [request, weak reply] in
            guard !Task.isCancelled else { return }
            let result = await request()
            guard !Task.isCancelled else { return }
            reply?.result = result
        }
        defer { prompt.cancel() }
        while reply.result == nil {
            guard epoch == e, !closed, !Task.isCancelled, ContinuousClock.now < deadline else { throw Failure.cancelled }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard reply.result == true, epoch == e, !closed, !Task.isCancelled, available(id) else { throw Failure.refused }
        captureGate = StudioMicCaptureGate(sessionID:i.sessionID,deviceID:id)
        join = StudioAudioRendezvous(mix: mixer)
    }
    func configure(_ config: SCStreamConfiguration, inputs i: StudioCompositeInputs) throws {
        guard !closed, !activated, configured == nil, attached == nil, inputs == i, join != nil, !i.systemAudio,
              let id = i.microphoneID, available(id) else { throw Failure.refused }
        config.capturesAudio = false
        config.microphoneCaptureDeviceID = id
        config.captureMicrophone = true
        configured = config
    }
    func attach(to stream: SCStream, configuration: SCStreamConfiguration, inputs i: StudioCompositeInputs) throws {
        guard inputs == i, !closed, !activated, configured === configuration, attached == nil, join != nil, !i.systemAudio,
              let id = i.microphoneID, available(id), configuration.captureMicrophone, !configuration.capturesAudio,
              configuration.microphoneCaptureDeviceID == id else { throw Failure.refused }
        guard let gate = captureGate else { throw Failure.refused }
        let output = StudioMicrophoneRelay(stream: stream, inputs: i, id: id, gate: gate, available: available,
            deliver: { [weak self] in self?.ingest($0) }, failed: { [weak self] in self?.fail() })
        try stream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: output.queue)
        attached = stream; relay = output
    }
    func activate(sessionID: UUID, hostOrigin: CMTime) throws {
        guard !closed, !activated, inputs?.sessionID == sessionID, let id = inputs?.microphoneID,
              available(id), let relay, attached != nil, hostOrigin.isNumeric, hostOrigin.epoch == 0 else { throw Failure.stale }
        captureGate?.activate(origin:hostOrigin)
        activated = true; relay.enable(hostOrigin)
    }
    func setFader(_ value: StudioAudioMix.Fader, sessionID: UUID) {
        guard inputs?.sessionID == sessionID, !closed else { return }
        guard captureGate?.set(value,sessionID:sessionID,at:CMClockGetTime(CMClockGetHostTimeClock())) == true else { return }
        // The writer may be suspended. A new interval must never revive previously queued PCM.
        for index in pending.indices { pending[index].stereo = Array(repeating:0,count:pending[index].stereo.count) }
    }
    private func ingest(_ blocks: [StudioAudioMix.Block]) {
        guard !closed, activated, let id = inputs?.microphoneID else { return }
        guard available(id) else { fail(); return }
        do {
            for b in blocks {
                guard !closed, var j = join else { return }
                let sourceFader = captureGate?.faderFor(b,at:CMClockGetTime(CMClockGetHostTimeClock())) ?? Self.silence
                let packets = try j.push(b, microphoneFader: sourceFader)
                join = j
                guard pending.count + packets.count <= 20 else { throw Failure.refused }
                pending.append(contentsOf: packets.map { ($0.firstFrame,$0.interleavedStereo) })
            }
            if !activePump {
                activePump = true
                Task { @MainActor [weak self] in await self?.pump() }
            }
        } catch { fail() }
    }
    private func pump() async {
        defer { activePump = false }
        while !closed, !pending.isEmpty, let i = inputs, let sink {
            guard let mic = i.microphoneID, available(mic) else { fail(); return }
            let value = pending.removeFirst()
            switch await sink.audio(sessionID: i.sessionID, firstFrame: value.firstFrame, stereo: value.stereo) {
            case .appended: continue
            case .stopped: invalidate(); return
            case .dropped: fail(); return
            }
        }
    }
    private func invalidate() {
        closed = true; epoch = UUID(); captureGate?.end(); relay?.close(); pending.removeAll(); join?.finish()
    }
    private func fail() { guard !closed else { return }; invalidate(); if let i = inputs { sink?.revoke(sessionID: i.sessionID) } }

    /// Screen owner calls ONLY after its definitive native stop acknowledgement (or proof that
    /// this attached stream was never started). A provisional pre-start stop does not qualify.
    func confirmScreenStopped(stream: SCStream, sessionID: UUID) {
        guard inputs?.sessionID == sessionID, stream === attached else { return }; ceased = true
    }
    func stop(sessionID: UUID) async throws {
        guard inputs == nil || inputs?.sessionID == sessionID else { throw Failure.stale }
        invalidate()
        let deadline = ContinuousClock.now + .seconds(3)
        while (attached != nil && !ceased) || activePump {
            guard ContinuousClock.now < deadline else { throw Failure.notStopped }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Remove output only after definitive stream cessation; retained relay rejects stale data.
        if let attached, let relay { try attached.removeStreamOutput(relay, type: .microphone) }
        self.attached = nil; relay = nil; configured = nil
    }
}
