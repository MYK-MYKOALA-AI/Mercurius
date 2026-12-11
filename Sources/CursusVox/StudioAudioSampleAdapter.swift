import AVFAudio
import CoreMedia
import ScreenCaptureKit
import CursusCore

/// Serial, run-owned callback adapter. Does not implement SCStreamOutput, create/register an
/// output, change a stream, enumerate devices, request permissions or write a recording.
/// The owner must retain and re-attest its actual selected stream/filter and immutable plan.
/// Do not claim a window-scoped soundtrack when SCK may include other windows of that app.
final class StudioAudioSampleAdapter {
    struct LiveScope {
        let sessionID: UUID
        let source: StudioCompositeSource
        /// Exact device configured on the existing stream, currently permitted; never "default".
        let permittedMicrophoneID: String?
        /// Return a source ONLY when the backend independently establishes this audio scope
        /// and the user accepted that scope. A plan checkbox or same stream alone is not proof.
        /// In particular, app-wide/Mac-wide audio is NOT a single window/display soundtrack.
        let provenSystemAudioSource: StudioCompositeSource?
    }

    enum Failure: Error, Equatable {
        case inactive, wrongStream, notAdmitted, changedScope, format, timestamp
    }

    private weak var stream: SCStream?
    private let inputs: StudioCompositeInputs
    private let origin: CMTime
    private let scope: () -> LiveScope?
    private var active = true

    init(stream: SCStream, inputs: StudioCompositeInputs, commonClockOrigin: CMTime,
         liveScope: @escaping () -> LiveScope?) throws {
        guard commonClockOrigin.isNumeric, commonClockOrigin.timescale > 0 else { throw Failure.timestamp }
        self.stream = stream
        self.inputs = inputs
        origin = commonClockOrigin
        scope = liveScope
    }

    func end() { active = false }

    /// CF media buffers have no session/microphone-device/window audio provenance of their own.
    /// Reject an unauthorised callback BEFORE touching the buffer, and recheck after conversion.
    /// Caller serializes this adapter, closes capture on error/revocation, and uses a bounded
    /// common-clock rendezvous for independently arriving mic/system packets before mixing.
    func packets(from sender: SCStream, output type: SCStreamOutputType,
                 sampleBuffer: CMSampleBuffer) throws -> [StudioAudioMix.Block] {
        guard active else { throw Failure.inactive }
        guard let stream, sender === stream else { throw Failure.wrongStream }
        let source = try Self.admit(type, inputs: inputs, live: scope())
        let blocks = try Self.normalizedPCM(sampleBuffer, session: inputs.sessionID, source: source, origin: origin)
        guard active, sender === self.stream else { throw Failure.inactive }
        guard try Self.admit(type, inputs: inputs, live: scope()) == source else { throw Failure.changedScope }
        return blocks
    }

    static func admit(_ type: SCStreamOutputType, inputs: StudioCompositeInputs,
                      live: LiveScope?) throws -> StudioAudioMix.Source {
        guard let live, live.sessionID == inputs.sessionID, live.source == inputs.source else {
            throw Failure.changedScope
        }
        switch type {
        case .microphone:
            guard let id = inputs.microphoneID, !id.isEmpty, live.permittedMicrophoneID == id else {
                throw Failure.notAdmitted
            }
            return .microphone(deviceID: id)
        case .audio:
            guard inputs.systemAudio, live.provenSystemAudioSource == inputs.source else { throw Failure.notAdmitted }
            return .system
        default:
            throw Failure.notAdmitted
        }
    }

    /// Only supported LPCM is copied; never reinterpret another sample rate as 48 kHz.
    /// Device-native 44.1/96 kHz currently needs a separately tested streaming resampler.
    /// At most 100 ms of input and ten 10 ms packets per callback, with no retained PCM.
    static func normalizedPCM(_ buffer: CMSampleBuffer, session: UUID, source: StudioAudioMix.Source,
                              origin: CMTime) throws -> [StudioAudioMix.Block] {
        let count = CMSampleBufferGetNumSamples(buffer)
        guard CMSampleBufferIsValid(buffer), CMSampleBufferDataIsReady(buffer), (1...4800).contains(count),
              let desc = CMSampleBufferGetFormatDescription(buffer), CMFormatDescriptionGetMediaType(desc) == kCMMediaType_Audio,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { throw Failure.format }
        let a = asbd.pointee
        guard a.mFormatID == kAudioFormatLinearPCM, a.mSampleRate == Double(StudioAudioMix.sampleRate),
              a.mChannelsPerFrame == 1 || a.mChannelsPerFrame == 2, a.mFramesPerPacket == 1 else { throw Failure.format }
        let flags = a.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let signedInt = (flags & kAudioFormatFlagIsSignedInteger) != 0
        let planar = (flags & kAudioFormatFlagIsNonInterleaved) != 0
        let allowed = kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked |
                      kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsNonMixable
        guard flags & ~allowed == 0, flags & kAudioFormatFlagIsPacked != 0, isFloat != signedInt,
              a.mBitsPerChannel == (isFloat ? 32 : 16),
              a.mBytesPerFrame == a.mBitsPerChannel / 8 * (planar ? 1 : a.mChannelsPerFrame),
              a.mBytesPerPacket == a.mBytesPerFrame else { throw Failure.format }

        var entries = 0
        let stamp = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil,
                                                      entriesNeededOut: &entries) == noErr, entries == 1,
              origin.isNumeric, stamp.isNumeric, origin.epoch == stamp.epoch,
              CMTimeCompare(stamp, origin) >= 0 else { throw Failure.timestamp }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(buffer, at: 0, timingInfoOut: &timing) == noErr,
              timing.duration.isNumeric, CMTimeCompare(timing.duration, CMTime(value: 1, timescale: 48_000)) == 0
        else { throw Failure.timestamp }
        let converted = CMTimeConvertScale(CMTimeSubtract(stamp, origin), timescale: 48_000, method: .roundHalfAwayFromZero)
        guard converted.isNumeric, converted.value >= 0, converted.value <= Int64.max - Int64(count) else {
            throw Failure.timestamp
        }

        guard let format = AVAudioFormat(streamDescription: asbd),
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            throw Failure.format
        }
        copy.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(count),
                                                           into: copy.mutableAudioBufferList) == noErr else {
            throw Failure.format
        }
        let floats = isFloat ? copy.floatChannelData : nil
        let ints = isFloat ? nil : copy.int16ChannelData
        guard floats != nil || ints != nil else { throw Failure.format }
        let channels = Int(a.mChannelsPerFrame)
        var result = [StudioAudioMix.Block]()
        for start in stride(from: 0, to: count, by: StudioAudioMix.maxFrames) {
            let end = min(start + StudioAudioMix.maxFrames, count)
            var interleaved = [Float]()
            interleaved.reserveCapacity((end - start) * channels)
            for frame in start..<end {
                for ch in 0..<channels {
                    let plane = planar ? ch : 0
                    let index = planar ? frame : frame * channels + ch
                    let value: Float
                    if let floats { value = floats[plane][index] }
                    else if let ints { value = Float(ints[plane][index]) / 32_768 }
                    else { throw Failure.format }
                    guard value.isFinite else { throw Failure.format }
                    interleaved.append(value)
                }
            }
            result.append(.init(sessionID: session, source: source, sampleRate: StudioAudioMix.sampleRate,
                                firstFrame: converted.value + Int64(start), channels: channels, samples: interleaved))
        }
        return result
    }
}
