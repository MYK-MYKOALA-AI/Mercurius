import Foundation
import CursusCore
@preconcurrency import AVFoundation

/// The silent and audio paths share strict video verification. A composite may contain precisely one
/// H.264 video and, only when one or both audio lanes were deliberately admitted, one stereo AAC.
/// Gate runs on the pinned staging file, off the UI actor; no source selection or recording.
enum StudioCompositeFileVerification {
    static func check(_ url:URL,_ inputs:StudioCompositeInputs,_ elapsed:Double,_ frames:StudioFrameEvidence) async throws -> Bool {
        guard url.isFileURL,elapsed.isFinite,elapsed>0,elapsed<=4*3600,frames.changes>0 else{return false}
        let file=try FileHandle(forReadingFrom:url);defer{try? file.close()}
        guard let h=try file.read(upToCount:12),h.count==12,h[4..<8].elementsEqual("ftyp".utf8) else{return false}
        let asset=AVURLAsset(url:url,options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
        guard try await asset.load(.isPlayable) else{return false}
        let tracks=try await asset.load(.tracks), videos=try await asset.loadTracks(withMediaType:.video)
        let audios=try await asset.loadTracks(withMediaType:.audio), expectsAudio=inputs.microphoneID != nil || inputs.systemAudio
        guard videos.count==1,let v=videos.first,audios.count == (expectsAudio ? 1:0),tracks.count==1+audios.count else{return false}
        let vd=try await v.load(.formatDescriptions), size=try await v.load(.naturalSize)
        guard vd.count==1,let videoDesc=vd.first,CMFormatDescriptionGetMediaSubType(videoDesc)==kCMVideoCodecType_H264,
              size.width>=2,size.height>=2,size.width<=1920,size.height<=1920,size.width*size.height<=1920*1080 else{return false}
        if let shape=inputs.format.presetPixels,
           (Int(size.width) != shape.width || Int(size.height) != shape.height) {return false}
        if !expectsAudio {return try await StudioScreenEngine.assess(url,elapsed:elapsed,frames:frames).phase == .verified}
        let duration=try await asset.load(.duration).seconds
        guard duration.isFinite,abs(duration-elapsed)<=0.25,let a=audios.first else{return false}
        let ad=try await a.load(.formatDescriptions)
        guard ad.count==1,let audioDesc=ad.first,CMFormatDescriptionGetMediaSubType(audioDesc)==kAudioFormatMPEG4AAC,
              let format=CMAudioFormatDescriptionGetStreamBasicDescription(audioDesc)?.pointee,
              format.mSampleRate==48000,format.mChannelsPerFrame==2 else{return false}
        let audioRange = try await a.load(.timeRange)
        guard StudioMediaCoverage.covers(elapsed: elapsed, start: audioRange.start.seconds,
                                         duration: audioRange.duration.seconds) else { return false }
        let video = try await StudioScreenEngine.assessVideo(asset, track: v, seconds: duration,
                                                            elapsed: elapsed, frames: frames)
        guard video.phase == .verified else { return false }
        let checkpoints=Set([0.0,elapsed/2,elapsed]+frames.checkpoints.map{min(elapsed,max(0,$0))})
        for t in checkpoints.sorted() {
            try Task.checkCancellation()
            // Read both real encoded video data and decoded PCM at bounded points, including the tail.
            guard try backed(asset,v,t,elapsed:elapsed,pcm:false),try backed(asset,a,t,elapsed:elapsed,pcm:true) else{return false}
        }
        let gen=AVAssetImageGenerator(asset:asset);gen.maximumSize=CGSize(width:64,height:64)
        let tolerance=CMTime(seconds:0.1,preferredTimescale:600)
        gen.requestedTimeToleranceBefore=tolerance;gen.requestedTimeToleranceAfter=tolerance
        // The strict first and final probes are shared with the silent path above.
        // Keep the composite's additional interior playback check.
        try Task.checkCancellation()
        let middle = try await gen.image(at: CMTime(seconds: elapsed/2, preferredTimescale: 600))
        return middle.image.width > 0 && middle.image.height > 0 && abs(middle.actualTime.seconds - elapsed/2) <= 0.11
    }
    private static func backed(_ asset:AVURLAsset,_ track:AVAssetTrack,_ position:Double,elapsed:Double,pcm:Bool)throws->Bool {
        let lo=max(0,position-0.25), hi=min(elapsed+0.25,position+0.25)
        let r=try AVAssetReader(asset:asset)
        r.timeRange=CMTimeRange(start:CMTime(seconds:lo,preferredTimescale:600),duration:CMTime(seconds:hi-lo,preferredTimescale:600))
        let settings:[String:Any]?=pcm ? [AVFormatIDKey:kAudioFormatLinearPCM,AVLinearPCMBitDepthKey:16,
            AVLinearPCMIsFloatKey:false,AVLinearPCMIsNonInterleaved:false,AVLinearPCMIsBigEndianKey:false] : nil
        let o=AVAssetReaderTrackOutput(track:track,outputSettings:settings);o.alwaysCopiesSampleData=false
        guard r.canAdd(o) else{return false};r.add(o);guard r.startReading() else{return false}
        defer{if r.status == .reading {r.cancelReading()}}
        var n=0,hit=false
        while let s=o.copyNextSampleBuffer() {
            n+=1;try Task.checkCancellation();guard n<=600 else{return false}
            let t=s.outputPresentationTimeStamp.seconds,d=s.outputDuration.seconds
            guard s.numSamples>0,s.totalSampleSize>0,t.isFinite,d.isFinite,d>=0 else{continue}
            if t<=position+0.1 && t+d>=position-0.1 {hit=true}
        }
        return r.status == .completed && hit
    }
}
