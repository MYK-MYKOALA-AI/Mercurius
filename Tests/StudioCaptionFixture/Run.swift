// File-only synthetic command-line fixture. No device, network, ASR or user input.
// Usage is restricted to the private output directory created by run.sh.
import Foundation
@preconcurrency import AVFoundation
import CryptoKit
enum Failure:Error{case refused(String)}
func insist(_ ok:Bool,_ detail:String)throws {if !ok{throw Failure.refused(detail)}}
func payload(_ sample:CMSampleBuffer)throws->Data{
    guard let block=CMSampleBufferGetDataBuffer(sample) else{throw Failure.refused("missing bytes")}
    let n=CMBlockBufferGetDataLength(block);var b=Data(count:n)
    guard n>0,n<4_000_000,b.withUnsafeMutableBytes({CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:n,destination:$0.baseAddress!)})==noErr else{throw Failure.refused("payload")}
    return b
}
struct Lane {let src:AVAssetReaderTrackOutput,dst:AVAssetWriterInput;var done=false}
func packets(_ asset:AVURLAsset,_ type:AVMediaType) async throws->[(Data,CMTime,CMTime)]{
    let tracks=try await asset.loadTracks(withMediaType:type);try insist(tracks.count==1,"count "+type.rawValue)
    let r=try AVAssetReader(asset:asset),o=AVAssetReaderTrackOutput(track:tracks[0],outputSettings:nil)
    r.add(o);try insist(r.startReading(),"read")
    var list:[(Data,CMTime,CMTime)]=[]
    while let s=o.copyNextSampleBuffer() {
        if s.numSamples==0 || s.totalSampleSize==0 {continue}
        for n in 0..<s.numSamples {
            try insist(list.count<1000,"fixture sample limit")
            // AVAssetReader may regroup AAC packets differently in two equivalent containers.
            var one:CMSampleBuffer?
            let rc=CMSampleBufferCopySampleBufferForRange(allocator:kCFAllocatorDefault,sampleBuffer:s,
                 sampleRange:CFRange(location:n,length:1),sampleBufferOut:&one)
            guard rc==noErr,let one else{throw Failure.refused("individual packet")}
            list.append((try payload(one),one.presentationTimeStamp,one.duration))
        }
    }
    try insist(r.status == .completed,"read failed");return list
}
@main struct Probe {
 static func main() async throws {
    let fm=FileManager.default
    guard CommandLine.arguments.count==2 else{throw Failure.refused("fixture arguments")}
    let dir=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
    guard dir.deletingLastPathComponent().path=="/private/tmp",dir.lastPathComponent.hasPrefix("mercurius-captions-"),
          dir.lastPathComponent.dropFirst("mercurius-captions-".count).allSatisfy({$0.isLetter || $0.isNumber}) else {throw Failure.refused("synthetic directory only")}
    let source=dir.appendingPathComponent("generated-input.mp4"),out=dir.appendingPathComponent("master.mp4")
    let opt=[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue]
    try insist(!fm.fileExists(atPath:out.path),"no overwrite")
    let asset=AVURLAsset(url:source,options:opt), reader=try AVAssetReader(asset:asset), writer=try AVAssetWriter(outputURL:out,fileType:.mp4)
    let origin=CMTime(value:100000,timescale:1000)
    let cs=[try StudioTranscriptCue(hostStart:CMTime(value:100100,timescale:1000),hostEnd:CMTime(value:100550,timescale:1000),
              firstScreenHostPTS:origin,text:"Synthetic line A"),
            try StudioTranscriptCue(startMS:800,endMS:1300,text:"Koa 🐨 — café"),
            try StudioTranscriptCue(startMS:1500,endMS:1950,text:"Cut to B-roll.")]
    let caption=try StudioTimedTextTrack(cues:cs,durationMS:2000,language:"eng")
    var lanes:[Lane]=[]
    for kind:AVMediaType in [.video,.audio] {
        let tracks=try await asset.loadTracks(withMediaType:kind);try insist(tracks.count==1,"input tracks")
        let track=tracks[0],descs=try await track.load(.formatDescriptions)
        let o=AVAssetReaderTrackOutput(track:track,outputSettings:nil),i=AVAssetWriterInput(mediaType:kind,outputSettings:nil,sourceFormatHint:descs.first)
        if kind == .video {i.mediaTimeScale=try await track.load(.naturalTimeScale)}
        if kind == .video{i.transform=try await track.load(.preferredTransform)}
        try insist(reader.canAdd(o) && writer.canAdd(i),"add av");reader.add(o);writer.add(i);lanes.append(.init(src:o,dst:i))
    }
    try caption.attach(to:writer)
    try insist(writer.startWriting(),"start writer");writer.startSession(atSourceTime:.zero);try insist(reader.startReading(),"start reader")
    var k=0,textDone=false,remaining=lanes.count
    let until=ContinuousClock.now + .seconds(10)
    while remaining != 0 || !textDone {
        try insist(ContinuousClock.now<until && writer.status == .writing,"writer deadline or refusal: "+String(describing:writer.error))
        var progress=false
        for j in lanes.indices where !lanes[j].done && lanes[j].dst.isReadyForMoreMediaData {
            if let sample=lanes[j].src.copyNextSampleBuffer() {
                try insist(lanes[j].dst.append(sample),"append av: "+String(describing:writer.error))
            }else{lanes[j].dst.markAsFinished();lanes[j].done=true;remaining-=1};progress=true
        }
        if !textDone && caption.input.isReadyForMoreMediaData {
            if k<caption.events.count{try insist(caption.input.append(try caption.sample(at:k)),"append timed text");k+=1}
            else{caption.input.markAsFinished();textDone=true};progress=true
        }
        if !progress {try await Task.sleep(for:.milliseconds(3))}
    }
    try insist(reader.status == .completed,"input reader completed")
    writer.endSession(atSourceTime:CMTime(value:2000,timescale:1000));await writer.finishWriting()
    try insist(writer.status == .completed,"native mux "+String(describing:writer.error))
    let master=AVURLAsset(url:out,options:opt);try insist(try await master.load(.isPlayable),"master playable")
    let tracks=try await master.load(.tracks);try insist(tracks.count==3,"only three tracks")
    for kind:AVMediaType in [.video,.audio] {
        let before=try await packets(asset,kind),after=try await packets(master,kind)
        try insist(!before.isEmpty && before.count==after.count,"packet count "+kind.rawValue+" "+String(before.count)+"/"+String(after.count))
        for (n,m) in zip(before,after) {
            try insist(n.0==m.0,"sample bytes changed "+kind.rawValue)
            try insist(abs(n.1.seconds-m.1.seconds)<0.001 && abs(n.2.seconds-m.2.seconds)<0.001,"sample timing changed "+kind.rawValue)
        }
        print("PASS lossless passthrough",kind.rawValue,before.count,"packets and original timestamps")
    }
    let outCues=try await packets(master,.subtitle)
    var got:[StudioTranscriptCue]=[]
    for (bytes,start,duration) in outCues {
        try insist(bytes.count>=2,"subtitle packet header");let n=Int(bytes[0])*256+Int(bytes[1]);try insist(bytes.count>=2+n,"subtitle packet")
        if n>0{let txt=String(decoding:bytes[2..<(n+2)],as:UTF8.self)
            got.append(try .init(startMS:Int64((start.seconds*1000).rounded()),endMS:Int64(((start+duration).seconds*1000).rounded()),text:txt))}
    }
    try insist(got==cs,"cue text/PTS/duration round trip: "+String(describing:got))
    let group=try await master.loadMediaSelectionGroup(for:.legible)
    guard let option=group?.options.first(where:{$0.isPlayable && $0.mediaType == .subtitle && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)}) else{throw Failure.refused("selectable legible track")}
    print("PASS separately selectable non-forced subtitle option",option.mediaSubTypes,"language",option.extendedLanguageTag ?? "n/a")
    let first=try await AVAssetImageGenerator(asset:master).image(at:.zero);try insist(first.image.width>0,"decodable first image")
    try insist((try? StudioTranscriptCue(startMS:-1,endMS:100,text:"bad"))==nil,"reject negative cue")
    try insist((try? StudioTimedTextTrack(cues:[cs[1],cs[0]],durationMS:2000))==nil,"reject overlap/out-of-order")
    try insist((try? StudioTimedTextTrack(cues:cs,durationMS:1000))==nil,"reject out of range")
    print("PASS",got.count,"UTF-8 cues including emoji; exact gaps and ms timeline; negative fixtures rejected")
 }
}
