import Foundation

/// A run-scoped, sample-clock mixer. This type cannot open a capture source. A serial writer
/// supplies already time-aligned blocks; its capture adapter owns resampling, clock conversion,
/// and permission/source-loss handling. There is no file, audio-device or network access here.
public struct StudioAudioMix: Sendable {
    public enum Source: Equatable, Sendable {
        case microphone(deviceID: String)
        case system
    }

    public struct Fader: Equatable, Sendable {
        public let gain: Float
        public let muted: Bool

        /// Linear amplitude, not decibels. Reject invalid settings rather than silently unmuting.
        public init?(gain: Float, muted: Bool = false) {
            guard gain.isFinite, (0...2).contains(gain) else { return nil }
            self.gain = gain
            self.muted = muted
        }

        public static let unity = Fader(unity: ())
        private init(unity: Void) { gain = 1; muted = false }
    }

    public struct Block: Sendable {
        public let sessionID: UUID
        public let source: Source
        public let sampleRate: Int
        public let firstFrame: Int64
        public let channels: Int
        /// Float32 PCM. Stereo is interleaved left/right; mono is duplicated to both channels.
        public let samples: [Float]

        public init(sessionID: UUID, source: Source, sampleRate: Int, firstFrame: Int64,
                    channels: Int, samples: [Float]) {
            self.sessionID = sessionID
            self.source = source
            self.sampleRate = sampleRate
            self.firstFrame = firstFrame
            self.channels = channels
            self.samples = samples
        }
    }

    public struct Output: Sendable {
        public let firstFrame: Int64
        public let interleavedStereo: [Float]
        /// Post-fader source peaks (0...2) and final output peak (0...1).
        public let microphonePeak: Float
        public let systemPeak: Float
        public let outputPeak: Float
        /// Number of channel samples, not frames, hard-limited at the final stereo bus.
        public let limitedSamples: Int
    }

    public enum Failure: Error, Equatable {
        case ended, staleSession, sourceMismatch, missingSource, invalidFormat, invalidClock
    }

    public static let sampleRate = 48_000
    public static let maxFrames = 480
    public let sessionID: UUID
    public let microphoneID: String?
    public let systemAudioEnabled: Bool
    public private(set) var nextFrame: Int64 = 0
    private var ended = false

    /// Construct from the immutable, admitted run plan only. Nil mic and false system audio
    /// mean NO audio track. Muting a fader is a monitoring/output setting, not consent.
    public init?(sessionID: UUID, microphoneID: String? = nil, systemAudioEnabled: Bool = false) {
        if let microphoneID {
            guard !microphoneID.isEmpty, microphoneID.utf8.prefix(513).count <= 512,
                  !microphoneID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        self.sessionID = sessionID
        self.microphoneID = microphoneID
        self.systemAudioEnabled = systemAudioEnabled
    }

    /// Call on any stop/revocation; dispose of the capture taps/encoder separately.
    public mutating func end() { ended = true }

    /// Emit exactly one contiguous 1–480-frame interval; never fill in stale, late or missing
    /// active inputs with a different source. Explicitly muted inputs may omit their block.
    /// No samples are queued or retained, and failures do not advance the clock.
    public mutating func render(sessionID: UUID, firstFrame: Int64, frames: Int,
                                microphone: Block? = nil, system: Block? = nil,
                                microphoneFader: Fader = .unity, systemFader: Fader = .unity) throws -> Output? {
        guard !ended else { throw Failure.ended }
        guard sessionID == self.sessionID else { throw Failure.staleSession }
        guard (1...Self.maxFrames).contains(frames), firstFrame == nextFrame,
              firstFrame <= Int64.max - Int64(frames) else { throw Failure.invalidClock }
        let micSource = microphoneID.map { Source.microphone(deviceID: $0) }
        try validate(microphone, admitted: micSource, fader: microphoneFader, frames: frames)
        try validate(system, admitted: systemAudioEnabled ? .system : nil, fader: systemFader, frames: frames)
        guard micSource != nil || systemAudioEnabled else {
            nextFrame += Int64(frames)
            return nil
        }

        var stereo = [Float]()
        stereo.reserveCapacity(frames * 2)
        var micPeak: Float = 0, sysPeak: Float = 0, outputPeak: Float = 0
        var limited = 0
        for frame in 0..<frames {
            for channel in 0..<2 {
                let mic = amplitude(microphone, fader: microphoneFader, frame: frame, channel: channel)
                let sys = amplitude(system, fader: systemFader, frame: frame, channel: channel)
                let sum = mic + sys
                let value = min(1, max(-1, sum))
                if sum != value { limited += 1 }
                micPeak = max(micPeak, abs(mic))
                sysPeak = max(sysPeak, abs(sys))
                outputPeak = max(outputPeak, abs(value))
                stereo.append(value)
            }
        }
        nextFrame += Int64(frames)
        return Output(firstFrame: firstFrame, interleavedStereo: stereo, microphonePeak: micPeak,
                      systemPeak: sysPeak, outputPeak: outputPeak, limitedSamples: limited)
    }

    private func validate(_ block: Block?, admitted: Source?, fader: Fader, frames: Int) throws {
        guard let block else {
            if admitted != nil && !fader.muted { throw Failure.missingSource }
            return
        }
        guard let admitted, block.source == admitted else { throw Failure.sourceMismatch }
        guard block.sessionID == sessionID else { throw Failure.staleSession }
        guard block.firstFrame == nextFrame else { throw Failure.invalidClock }
        guard block.sampleRate == Self.sampleRate, block.channels == 1 || block.channels == 2,
              block.samples.count == frames * block.channels else { throw Failure.invalidFormat }
        if !fader.muted && !block.samples.allSatisfy({ $0.isFinite }) { throw Failure.invalidFormat }
    }

    private func amplitude(_ block: Block?, fader: Fader, frame: Int, channel: Int) -> Float {
        guard !fader.muted, let block else { return 0 }
        let index = frame * block.channels + (block.channels == 1 ? 0 : channel)
        // Bound even finite, over-range input before multiplication to avoid numeric overflow.
        return max(-1, min(1, block.samples[index])) * fader.gain
    }
}
