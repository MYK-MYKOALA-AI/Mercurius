import Foundation

/// Single-owner, run-scoped PCM rendezvous. At most 100 ms of queued PCM per source.
/// No dead-air filling following a dropout. A short leading offset from the actual first
/// video PTS is represented as silence only once a real first audio sample has arrived.
public struct StudioAudioRendezvous: Sendable {
    public enum Failure: Error { case source, clock, pressure, ended, format }
    private struct Lane: Sendable {
        var pending = [StudioAudioMix.Block]()
        var front = 0
        var end: Int64 = 0
        var seen = false
    }
    private var mic = Lane(), system = Lane()
    private var closed = false
    private var mix: StudioAudioMix
    public init(mix: StudioAudioMix) { self.mix = mix }

    public mutating func finish() { closed = true; mic = Lane(); system = Lane(); mix.end() }

    public mutating func push(_ block: StudioAudioMix.Block, microphoneFader: StudioAudioMix.Fader = .unity,
                              systemFader: StudioAudioMix.Fader = .unity) throws -> [StudioAudioMix.Output] {
        guard !closed else { throw Failure.ended }
        do { return try append(block, micFader: microphoneFader, sysFader: systemFader) }
        catch { finish(); throw error }
    }

    private mutating func append(_ block: StudioAudioMix.Block, micFader: StudioAudioMix.Fader,
                                 sysFader: StudioAudioMix.Fader) throws -> [StudioAudioMix.Output] {
        guard block.sessionID == mix.sessionID, block.sampleRate == StudioAudioMix.sampleRate,
              block.channels == 1 || block.channels == 2, !block.samples.isEmpty,
              block.samples.count <= StudioAudioMix.maxFrames * block.channels,
              block.samples.count % block.channels == 0, block.samples.allSatisfy({ $0.isFinite }) else { throw Failure.format }
        let isMic: Bool
        switch block.source {
        case .microphone(let id): guard mix.microphoneID == id else { throw Failure.source }; isMic = true
        case .system: guard mix.systemAudioEnabled else { throw Failure.source }; isMic = false
        }
        var lane = isMic ? mic : system
        let frames = block.samples.count / block.channels
        guard block.firstFrame >= 0, block.firstFrame <= Int64.max - Int64(frames),
              (!lane.seen && block.firstFrame <= 4_800) || block.firstFrame == lane.end else { throw Failure.clock }
        let end = block.firstFrame + Int64(frames)
        // Include the current quantum when bounding lookahead and pending array overhead.
        guard end >= mix.nextFrame, end - mix.nextFrame <= 5_280, lane.pending.count < 32 else { throw Failure.pressure }
        if !lane.seen {
            var at: Int64 = 0
            while at < block.firstFrame {
                let count = min(StudioAudioMix.maxFrames, Int(block.firstFrame - at))
                lane.pending.append(.init(sessionID: block.sessionID, source: block.source, sampleRate: block.sampleRate,
                                          firstFrame: at, channels: 1, samples: .init(repeating: 0, count: count)))
                at += Int64(count)
            }
        }
        lane.pending.append(block); lane.end = end; lane.seen = true
        if isMic { mic = lane } else { system = lane }
        var output = [StudioAudioMix.Output]()
        while true {
            let m = mix.microphoneID == nil ? Int.max : Self.available(mic)
            let s = mix.systemAudioEnabled ? Self.available(system) : Int.max
            let n = min(m, s)
            guard n > 0, n <= StudioAudioMix.maxFrames else { break }
            let t = mix.nextFrame
            let mb = mix.microphoneID == nil ? nil : Self.take(&mic, frames: n, at: t)
            let sb = mix.systemAudioEnabled ? Self.take(&system, frames: n, at: t) : nil
            if let value = try mix.render(sessionID: block.sessionID, firstFrame: t, frames: n,
                                          microphone: mb, system: sb, microphoneFader: micFader, systemFader: sysFader) {
                output.append(value)
            }
        }
        return output
    }
    private static func available(_ lane: Lane) -> Int {
        guard let first = lane.pending.first else { return 0 }
        return first.samples.count / first.channels - lane.front
    }
    private static func take(_ lane: inout Lane, frames: Int, at: Int64) -> StudioAudioMix.Block {
        let b = lane.pending[0], low = lane.front * b.channels
        let samples = Array(b.samples[low..<(low + frames * b.channels)])
        lane.front += frames
        if lane.front == b.samples.count / b.channels { lane.pending.removeFirst(); lane.front = 0 }
        return .init(sessionID: b.sessionID, source: b.source, sampleRate: b.sampleRate, firstFrame: at,
                     channels: b.channels, samples: samples)
    }
}
