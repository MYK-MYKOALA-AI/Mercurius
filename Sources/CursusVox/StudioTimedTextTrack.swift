import Foundation
@preconcurrency import AVFoundation

/// Input cues are final, bounded timestamps for the deliberately transcribed track. Relative
/// zero is the first accepted screen frame, NOT application launch, render completion, or ASR reply.
struct StudioTranscriptCue: Equatable, Sendable {
    let startMS:Int64, endMS:Int64, text:String
    enum Invalid:Error {case time,text,order,limits}
    init(startMS:Int64,endMS:Int64,text:String) throws {
        guard startMS>=0,endMS>startMS,endMS<=14_400_000 else{throw Invalid.time}
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              text.utf8.count<=4096,!text.unicodeScalars.contains(where:{($0.value<32 && $0.value != 10 && $0.value != 9) || $0.value==127})
              else{throw Invalid.text}
        self.startMS=startMS;self.endMS=endMS;self.text=text
    }
    /// Bring absolute timestamps from the confirmed common host clock onto the recording timeline.
    /// Reject out-of-bounds/negative times; never invent word times or slide a cue into the movie.
    init(hostStart:CMTime,hostEnd:CMTime,firstScreenHostPTS origin:CMTime,text:String)throws {
        guard origin.isNumeric,hostStart.isNumeric,hostEnd.isNumeric,origin.epoch==hostStart.epoch,
              hostStart.epoch==hostEnd.epoch,hostStart>=origin,hostEnd>hostStart else{throw Invalid.time}
        let start=CMTimeConvertScale(hostStart-origin,timescale:1000,method:.roundHalfAwayFromZero)
        let end=CMTimeConvertScale(hostEnd-origin,timescale:1000,method:.roundHalfAwayFromZero)
        try self.init(startMS:start.value,endMS:end.value,text:text)
    }
}

/// An optional, independently demuxable ISO 3GPP timed text track (tx3g), not pixel overlays,
/// source transcription logic, captions inferred from silence, or a separate distributed sidecar.
final class StudioTimedTextTrack {
    struct Event:Equatable,Sendable{let startMS:Int64,durationMS:Int64,text:String}
    enum Failure:Error {case invalidDescription,invalidSample,refused}
    let format:CMTextFormatDescription, input:AVAssetWriterInput, events:[Event]
    init(cues:[StudioTranscriptCue],durationMS:Int64,language:String="und")throws {
        guard !cues.isEmpty,cues.count<=25_000,(1...14_400_000).contains(durationMS),
              language.utf8.count==3,language.utf8.allSatisfy({(97...122).contains($0)})
              else{throw StudioTranscriptCue.Invalid.limits}
        var list:[Event]=[],boundary:Int64=0,byteCount=0
        for cue in cues {
            guard cue.startMS>=boundary,cue.endMS<=durationMS else{throw StudioTranscriptCue.Invalid.order}
            byteCount+=cue.text.utf8.count;guard byteCount<=4*1024*1024 else{throw StudioTranscriptCue.Invalid.limits}
            if cue.startMS>boundary {list.append(.init(startMS:boundary,durationMS:cue.startMS-boundary,text:""))}
            list.append(.init(startMS:cue.startMS,durationMS:cue.endMS-cue.startMS,text:cue.text));boundary=cue.endMS
        }
        if boundary<durationMS {list.append(.init(startMS:boundary,durationMS:durationMS-boundary,text:""))}
        // ISO tx3g SampleEntry, transparent background, white 16pt Arial. No font binary or media URL.
        // 8B sample header + 8B reserved/index + 30B tx3g record + 18B local font table.
        let entry:[UInt8]=[0,0,0,64, 116,120,51,103, 0,0,0,0,0,0,0,1,
            0,0,0,0, 1,255, 0,0,0,0, 0,0,0,0,0,0,0,0,
            0,0,0,0,0,1,0,16,255,255,255,255,
            0,0,0,18,102,116,97,98,0,1,0,1,5,65,114,105,97,108]
        var desc:CMTextFormatDescription?
        guard CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(allocator:nil,bigEndianTextDescriptionData:entry,
            size:entry.count,flavor:nil,mediaType:kCMMediaType_Subtitle,formatDescriptionOut:&desc)==noErr,let desc else{throw Failure.invalidDescription}
        format=desc;events=list
        input=AVAssetWriterInput(mediaType:.subtitle,outputSettings:nil,sourceFormatHint:desc)
        input.languageCode=language;input.mediaTimeScale=1000
        input.marksOutputTrackAsEnabled=false // captions are available, not forced into playback
    }
    /// Attach before startWriting. Respect the writer's readiness and bound offline completion.
    func attach(to writer:AVAssetWriter)throws {
        guard writer.status == .unknown, writer.canAdd(input) else{throw Failure.refused};writer.add(input)
        let group=AVAssetWriterInputGroup(inputs:[input],defaultInput:nil)
        guard writer.canAdd(group) else{throw Failure.refused};writer.add(group)
    }
    func sample(at index:Int)throws->CMSampleBuffer {
        guard events.indices.contains(index) else{throw Failure.invalidSample}
        let e=events[index],txt=Array(e.text.utf8),n=txt.count
        let payload:[UInt8]=[UInt8(n>>8),UInt8(n&255)]+txt
        var block:CMBlockBuffer?,sample:CMSampleBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:payload.count,
              blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:payload.count,flags:0,blockBufferOut:&block)==noErr,
              let block else{throw Failure.invalidSample}
        let copy=payload.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with:$0.baseAddress!,blockBuffer:block,offsetIntoDestination:0,dataLength:payload.count) }
        var time=CMSampleTimingInfo(duration:CMTime(value:e.durationMS,timescale:1000),
            presentationTimeStamp:CMTime(value:e.startMS,timescale:1000),decodeTimeStamp:.invalid),size=payload.count
        guard copy==noErr, CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:format,sampleCount:1,
            sampleTimingEntryCount:1,sampleTimingArray:&time,sampleSizeEntryCount:1,sampleSizeArray:&size,sampleBufferOut:&sample)==noErr,
              let sample else{throw Failure.invalidSample}
        return sample
    }
}
