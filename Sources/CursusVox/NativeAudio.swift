import AVFoundation
import Foundation
import Speech
import CursusCore

// This lock protects the byte ledger across the audio callback and main actor.
// Leases account PCM capacity before allocation, including conversion scratch.
final class AudioBudget: @unchecked Sendable {
    // Whole source, SDK-held live buffers, conversion or WAV, plus scratch.
    static let limit = 5 * Policy.audioLimit + 2 * 1024 * 1024
    private let lock = NSLock()
    private var used = 0
    private var peak = 0
    var highWater: Int { lock.withLock { peak } }
    var allocatedBytes: Int { lock.withLock { used } }
    func reserve(_ bytes: Int) throws -> AudioLease {
        try lock.withLock {
            guard bytes > 0, bytes <= Self.limit - used else { throw AudioFailure.limit }
            used += bytes
            peak = max(peak, used)
            return AudioLease(budget: self, bytes: bytes)
        }
    }
    fileprivate func release(_ bytes: Int) { lock.withLock { used -= bytes } }
}

final class AudioLease: Sendable {
    private let budget: AudioBudget
    let bytes: Int
    fileprivate init(budget: AudioBudget, bytes: Int) {
        self.budget = budget
        self.bytes = bytes
    }
    deinit { budget.release(bytes) }
}

enum AudioFailure: Error {
    case limit, format, conversion, overflow, device, empty
}

struct AudioBatch: Sendable {
    let input: AnalyzerInput
    let lease: AudioLease
    let budget: AudioBudget
    var durationLimitReached = false
    var checkpoint: RecordingSpool? = nil
    var frames: Int { Int(input.buffer.frameLength) }
}

// Only this object crosses into the tap. All access to its converter, PCM buffer,
// counters and lifecycle is serialized by the lock. Borrowed tap buffers never
// escape append(). The sealed buffer is immutable until its batch is released.
final class AudioAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let budget: AudioBudget
    private let lease: AudioLease
    private let pcm: AVAudioPCMBuffer
    private let spool: RecordingSpool
    private var buffered: AVAudioFrameCount = 0
    private static let maximum = AVAudioFrameCount(RecordingTime.limit * 16_000)
    private var converter: AVAudioConverter
    private var sourceFormat: AVAudioFormat
    private let format: AVAudioFormat
    private var accepting = true
    private var failure: AudioFailure?
    private var durationLimited = false
    private var length: AVAudioFrameCount = 0
    private var latestLevel: Float = 0
    // Gets each converted 16 kHz chunk too, for the live preview.
    // Each copy carries a lease on the recording's budget, held until the preview lets go.
    private var tap: (@Sendable (AVAudioPCMBuffer, AudioLease) -> Void)?
    func setTap(_ value: (@Sendable (AVAudioPCMBuffer, AudioLease) -> Void)?) { lock.withLock { tap = value } }

    init(source: AVAudioFormat, budget: AudioBudget, spool: RecordingSpool = RecordingSpool()) throws {
        self.spool = spool
        guard source.sampleRate > 0, source.channelCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                  sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: format) else {
            throw AudioFailure.format
        }
        let lease = try budget.reserve(RecordingSpool.blockBytes)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(RecordingSpool.blockFrames)) else {
            throw AudioFailure.limit
        }
        self.budget = budget
        self.lease = lease
        self.pcm = pcm
        self.converter = converter
        self.sourceFormat = source
        self.format = format
    }
    var error: AudioFailure? { lock.withLock { failure } }
    var durationLimitReached: Bool { lock.withLock { durationLimited } }
    // Peak-normalised loudness of the latest buffer, 0...1, for the level meter.
    var level: Float { lock.withLock { latestLevel } }
    func append(_ borrowed: AVAudioPCMBuffer) {
        let level = Self.rms(borrowed)
        lock.withLock {
            latestLevel = level
            guard accepting, failure == nil else { return }
            do {
                guard borrowed.format == sourceFormat else { throw AudioFailure.device }
                try convert(borrowed, ending: false)
            } catch {
                failure = error as? AudioFailure ?? .conversion
                accepting = false
            }
        }
    }
    private func convert(_ source: AVAudioPCMBuffer?, ending: Bool) throws {
        let inputFrames = Double(source?.frameLength ?? 0)
        let capacity = ceil(inputFrames * 16_000 / sourceFormat.sampleRate) + 4096
        guard capacity.isFinite, capacity > 0,
              capacity <= Double(AudioBudget.limit / 2) else { throw AudioFailure.limit }
        let frames = AVAudioFrameCount(capacity)
        let scratchLease = try budget.reserve(Int(frames) * 2)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw AudioFailure.limit
        }
        let feed = ConverterFeed(source, ending: ending)
        // A bounded drain rejects unexpected converter behaviour instead of silently
        // discarding output. The same scratch allocation is reused throughout.
        for _ in 0..<8 {
            output.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                feed.next(inputStatus)
            }
            guard status != .error, conversionError == nil else { throw AudioFailure.conversion }
            try retainOutput(output)
            if durationLimited {
                withExtendedLifetime(scratchLease) {}
                return
            }
            if status == .inputRanDry || status == .endOfStream {
                withExtendedLifetime(scratchLease) {}
                return
            }
            if status == .haveData && output.frameLength == 0 { throw AudioFailure.conversion }
        }
        throw AudioFailure.conversion
    }
    private func retainOutput(_ output: AVAudioPCMBuffer) throws {
        let remaining = Self.maximum - length
        let retained = min(output.frameLength, remaining)
        guard let source = output.int16ChannelData?[0], let target = pcm.int16ChannelData?[0] else {
            throw AudioFailure.format
        }
        var copied: AVAudioFrameCount = 0
        while copied < retained {
            let count = min(pcm.frameCapacity - buffered, retained - copied)
            memcpy(target.advanced(by: Int(buffered)), source.advanced(by: Int(copied)), Int(count) * 2)
            buffered += count
            length += count
            copied += count
            if buffered == pcm.frameCapacity {
                let bytes = Int(buffered) * 2
                let held = try budget.reserve(bytes)
                spool.append(Data(bytes: target, count: bytes), lease: held, offset: Int(length - buffered) * 2)
                buffered = 0
            }
        }
        // The preview gets its own exact-size copy: the converter's buffer may be reused.
        if retained > 0, let tap, let lease = try? budget.reserve(Int(retained) * 2),
           let copy = AVAudioPCMBuffer(pcmFormat: output.format, frameCapacity: retained),
           let to = copy.int16ChannelData?[0] {
            memcpy(to, source, Int(retained) * 2); copy.frameLength = retained
            tap(copy, lease)
        }
        if output.frameLength >= remaining {
            durationLimited = true
            accepting = false
        }
    }
    func installTap(using current: AVAudioFormat, install: (AVAudioFormat) -> Void) throws {
        // The engine notification can arrive after start. Pass the exact
        // checked format to AVFoundation without querying the input again.
        guard current.sampleRate.isFinite, current.sampleRate > 0, current.channelCount > 0,
              lock.withLock({ current == sourceFormat && failure == nil }) else { throw AudioFailure.device }
        install(current)
    }
    var inputFormat: AVAudioFormat { lock.withLock { sourceFormat } }
    // The same recording carries on from a microphone in a new format. Call this
    // only while no tap is installed.
    func switchInput(to current: AVAudioFormat) throws {
        try lock.withLock {
            guard accepting, failure == nil, current.sampleRate.isFinite, current.sampleRate > 0, current.channelCount > 0,
                  let next = AVAudioConverter(from: current, to: format) else { throw AudioFailure.device }
            // The old converter still holds the last few samples it was given.
            try convert(nil, ending: true)
            converter = next
            sourceFormat = current
        }
    }
    func inputChanged() {
        lock.withLock {
            guard accepting else { return }
            accepting = false
            failure = .device
        }
    }
    func seal() throws -> AudioBatch {
        var sealed = false
        defer { if !sealed { spool.releaseForRecovery() } }
        return try lock.withLock {
            accepting = false
            // A changed input was never fed to the original converter. Its
            // buffered tail and the samples already converted are still valid.
            if let failure, failure != .device { throw failure }
            if !durationLimited { try convert(nil, ending: true) }
            guard length > 0 else { throw AudioFailure.empty }
            let complete: AVAudioPCMBuffer
            let owner: AudioLease
            if length == buffered {
                complete = pcm
                owner = lease
            } else {
                owner = try budget.reserve(Int(length) * 2)
                guard let joined = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
                      let to = joined.int16ChannelData?[0], let tail = pcm.int16ChannelData?[0] else {
                    throw AudioFailure.limit
                }
                let prefix = Int(length - buffered)
                try spool.restore(into: to, bytes: prefix * 2)
                memcpy(to.advanced(by: prefix), tail, Int(buffered) * 2)
                complete = joined
            }
            complete.frameLength = length
            sealed = true
            return AudioBatch(input: AnalyzerInput(buffer: complete), lease: owner, budget: budget,
                              durationLimitReached: durationLimited, checkpoint: spool.checkpoint())
        }
    }
    func cancel() {
        lock.withLock { accepting = false; failure = .empty; latestLevel = 0; tap = nil }
        spool.discard()
    }
    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
        // Speech RMS sits around 0.01-0.2; a square root curve spreads it across the meter.
        return min(1, (sum / Float(buffer.frameLength)).squareRoot() * 6).squareRoot()
    }
}

// AVAudioConverter can invoke a Sendable input callback. This narrowly scoped
// owner serializes its one-shot cursor. The buffer is immutable for conversion;
// callers retain its PCM lease until the synchronous conversion has returned.
private final class ConverterFeed: @unchecked Sendable {
    private let lock = NSLock()
    private let buffer: AVAudioPCMBuffer?
    private let ending: Bool
    private var sent = false
    init(_ buffer: AVAudioPCMBuffer?, ending: Bool) {
        self.buffer = buffer
        self.ending = ending
    }
    var supplied: Bool { lock.withLock { sent } }
    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        lock.withLock {
            if !sent, let buffer {
                sent = true
                status.pointee = .haveData
                return buffer
            }
            status.pointee = ending ? .endOfStream : .noDataNow
            return nil
        }
    }
}

// AVFoundation invokes this on its audio worker, never the main actor. The
// Sendable function type prevents inference of the caller's actor isolation.
enum AudioTap {
    nonisolated static func callback(for accumulator: AudioAccumulator)
        -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { buffer, _ in accumulator.append(buffer) }
    }
}

@MainActor final class NativeAudio {
    private let outboxDirectory: URL?
    init(outboxDirectory: URL? = nil) { self.outboxDirectory = outboxDirectory }
    private var engine: AVAudioEngine?
    private var accumulator: AudioAccumulator?
    private var configurationObserver: NSObjectProtocol?
    private var tapInstalled = false
    let budget = AudioBudget()
    var failure: AudioFailure? { accumulator?.error }
    var durationLimitReached: Bool { accumulator?.durationLimitReached == true }
    var level: Float { tapInstalled ? accumulator?.level ?? 0 : 0 }

    func prepare() throws {
        close()
        let engine = openEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioFailure.device }
        let accumulator = try AudioAccumulator(source: format, budget: budget,
                                               spool: RecordingSpool(outboxDirectory: outboxDirectory))
        self.accumulator = accumulator
        restarts = 0
    }
    private func openEngine() -> AVAudioEngine {
        let engine = AVAudioEngine()
        self.engine = engine
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] note in
            // The engine waits for this handler, and stopping or releasing it here would wait
            // for the engine. Let the handler return first.
            let poster = note.object.map { ObjectIdentifier($0 as AnyObject) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.configurationChanged(from: poster) }
            }
        }
        return engine
    }
    // macOS posts this for harmless changes too, and a Bluetooth headset posts it
    // as its microphone turns on. Only a microphone that can't carry on ends the recording.
    private func configurationChanged(from poster: ObjectIdentifier?) {
        guard let engine, let accumulator, poster == ObjectIdentifier(engine) else { return }
        let recording = tapInstalled
        if recording, engine.isRunning,
           Self.sameSound(engine.inputNode.inputFormat(forBus: 0), accumulator.inputFormat) { return }
        // The old engine keeps the format it started with, and a tap in a stale format
        // is an exception Swift can't catch. A new engine asks the hardware again.
        stopEngine()
        let next = openEngine()
        guard recording else { return }
        restarts += 1
        do {
            guard restarts <= Self.restartLimit else { throw AudioFailure.device }
            try listen(next, accumulator)
        } catch { accumulator.inputChanged() }
    }
    private var restarts = 0
    private static let restartLimit = 5
    static func sameSound(_ hardware: AVAudioFormat, _ recording: AVAudioFormat) -> Bool {
        hardware.sampleRate == recording.sampleRate && hardware.channelCount == recording.channelCount
    }
    func start() throws {
        guard let engine, let accumulator, !tapInstalled else {
            throw AudioFailure.device
        }
        do { try listen(engine, accumulator) }
        catch { close(); throw AudioFailure.device }
    }
    private func listen(_ engine: AVAudioEngine, _ accumulator: AudioAccumulator) throws {
        let input = engine.inputNode
        let current = input.outputFormat(forBus: 0)
        guard Self.sameSound(input.inputFormat(forBus: 0), current) else { throw AudioFailure.device }
        if current != accumulator.inputFormat { try accumulator.switchInput(to: current) }
        try accumulator.installTap(using: current) { format in
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: AudioTap.callback(for: accumulator))
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
    }
    func setPreviewTap(_ tap: (@Sendable (AVAudioPCMBuffer, AudioLease) -> Void)?) { accumulator?.setTap(tap) }
    func finish(allowInterruptedInput: Bool = false) throws -> AudioBatch {
        guard let accumulator else { throw AudioFailure.device }
        // seal() can flush a final resampler chunk. Keep the live consumer
        // attached until the full recording includes that tail.
        defer { accumulator.setTap(nil) }
        stopEngine()
        if !allowInterruptedInput, accumulator.error == .device { close(); throw AudioFailure.device }
        // seal transfers the checkpoint to the batch or unlocks it on error.
        // A later close must not treat either case as an explicit cancellation.
        self.accumulator = nil
        return try accumulator.seal()
    }
    private func stopEngine() {
        engine?.stop()
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0) }
        tapInstalled = false
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine = nil
    }
    func close() {
        accumulator?.cancel()
        stopEngine()
        accumulator = nil
    }

    // One complete bounded batch is converted to the provider-discovered format.
    // Source and destination capacity remain charged through analyzer completion.
    static func compatible(_ batch: AudioBatch, format: AVAudioFormat) throws -> AudioBatch {
        let source = batch.input.buffer
        // The verified SpeechTranscriber formats on this SDK are mono Int16.
        // AnalyzerInput traps for the reproduced planar Float32 input; reject
        // unsupported layouts before entering that nonthrowing initializer.
        guard format.commonFormat == .pcmFormatInt16, format.channelCount == 1 else {
            throw AudioFailure.format
        }
        if source.format == format { return batch }
        guard format.sampleRate > 0, format.channelCount > 0,
              let converter = AVAudioConverter(from: source.format, to: format) else {
            throw AudioFailure.format
        }
        let capacity = ceil(Double(source.frameLength) * format.sampleRate / source.format.sampleRate) + 4096
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
            * (format.isInterleaved ? 1 : Int(format.channelCount))
        guard bytesPerFrame > 0, capacity.isFinite, capacity > 0,
              capacity <= Double(AudioBudget.limit / bytesPerFrame) else { throw AudioFailure.limit }
        let frames = AVAudioFrameCount(capacity)
        let lease = try batch.budget.reserve(Int(frames) * bytesPerFrame)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw AudioFailure.limit
        }
        let feed = ConverterFeed(source, ending: true)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            feed.next(inputStatus)
        }
        guard status != .error, conversionError == nil, feed.supplied, output.frameLength > 0 else {
            throw AudioFailure.conversion
        }
        // Explicitly prove the converter has no remaining samples. Unsupported
        // conversions fail rather than delivering an incomplete batch.
        let tailLease = try batch.budget.reserve(4096 * bytesPerFrame)
        guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw AudioFailure.limit
        }
        let tailStatus = converter.convert(to: tail, error: &conversionError) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        guard tailStatus == .endOfStream, conversionError == nil, tail.frameLength == 0 else {
            throw AudioFailure.conversion
        }
        withExtendedLifetime(tailLease) {}
        return AudioBatch(input: AnalyzerInput(buffer: output), lease: lease, budget: batch.budget)
    }

    static func wav(_ batch: AudioBatch) throws -> (Data, AudioLease) {
        let buffer = batch.input.buffer
        guard buffer.format.commonFormat == .pcmFormatInt16,
              buffer.format.sampleRate == 16_000, buffer.format.channelCount == 1,
              let samples = buffer.int16ChannelData?[0] else { throw AudioFailure.format }
        let byteCount = Int(buffer.frameLength) * 2
        let lease = try batch.budget.reserve(byteCount + 44)
        var data = wavHeader(byteCount: byteCount)
        data.reserveCapacity(byteCount + 44)
        data.append(UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self), count: byteCount)
        return (data, lease)
    }

    nonisolated static func wavHeader(byteCount: Int) -> Data {
        var data = Data(capacity: 44)
        func word<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8)); word(UInt32(byteCount + 36))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); word(UInt32(16))
        word(UInt16(1)); word(UInt16(1)); word(UInt32(16_000)); word(UInt32(32_000))
        word(UInt16(2)); word(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); word(UInt32(byteCount))
        return data
    }
}
