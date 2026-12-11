import Foundation
import CoreMedia
import CursusCore

/// One run and one microphone only. Every gain/mute transition closes the old audible interval.
/// A delayed callback is never classified by its delivery state alone; uncertain frames become
/// silence at the same PTS. No toggle history or PCM is retained here.
final class StudioMicCaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private let sessionID: UUID, deviceID: String
    private var origin: CMTime?, changedAt: CMTime?, fader: StudioAudioMix.Fader?, closed = false
    init(sessionID: UUID, deviceID: String) { self.sessionID = sessionID; self.deviceID = deviceID }
    private func valid(_ t: CMTime) -> Bool { t.isNumeric && t.timescale > 0 && t.epoch == 0 && t >= .zero }
    func activate(origin t: CMTime) {
        lock.withLock {
            guard !closed, origin == nil, valid(t) else { closed = true; return }
            origin = t
        }
    }
    func end() { lock.withLock { closed = true; fader = nil } }
    /// Returns true when previously queued output must be silenced.
    func set(_ value: StudioAudioMix.Fader, sessionID: UUID, at t: CMTime) -> Bool {
        lock.withLock {
            guard !closed, sessionID == self.sessionID else { return false }
            guard valid(t), changedAt.map({ t >= $0 }) ?? true else { closed = true; fader = nil; return true }
            guard fader != value else { return false }
            changedAt = t; fader = value; return true
        }
    }
    func faderFor(_ b: StudioAudioMix.Block, at now: CMTime) -> StudioAudioMix.Fader? {
        lock.withLock {
            guard !closed, let origin, let change = changedAt, let fader, !fader.muted, fader.gain > 0,
                  b.sessionID == sessionID, b.source == .microphone(deviceID: deviceID),
                  b.sampleRate == 48_000, b.channels == 1 || b.channels == 2,
                  b.samples.count % b.channels == 0 else { return nil }
            let n = b.samples.count / b.channels
            guard (1...480).contains(n), b.firstFrame >= 0, b.firstFrame < Int64.max - Int64(n),
                  valid(now), now >= change else { return nil }
            // Sample mapping rounds to the nearest 48 kHz frame. Expand both edges by one
            // frame: never unmute a fractional boundary or approve samples not yet captured.
            let lo = origin + CMTime(value: b.firstFrame - 1, timescale: 48_000)
            let hi = origin + CMTime(value: b.firstFrame + Int64(n) + 1, timescale: 48_000)
            guard lo.isNumeric, hi.isNumeric, lo >= change, hi <= now else { return nil }
            return fader
        }
    }
    func redactForQueue(_ b: StudioAudioMix.Block, at now: CMTime) -> StudioAudioMix.Block {
        guard faderFor(b, at: now) == nil else { return b }
        return .init(sessionID:b.sessionID, source:b.source, sampleRate:b.sampleRate, firstFrame:b.firstFrame,
                     channels:b.channels, samples:Array(repeating:0,count:b.samples.count))
    }
}
