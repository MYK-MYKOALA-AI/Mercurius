import Foundation
import CursusCore
@preconcurrency import AVFoundation
import Testing
@testable import CursusVox

@Suite(.serialized) struct StudioCompositeWriterTests {
    @Test func audioDoesNotExcuseAMissingFinalVideoPicture() async throws {
        // Generated 1 s magenta 32x24 H.264 at 30 fps, silent AAC 48 kHz stereo.
        // No live capture or real microphone. The last picture spans 29/30 through 1 s.
        let fixture = try #require(Data(base64Encoded: """
            AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAABLttZGF0IRAAAAAcAAACbgYF//9q3EXpvebZSLeW
            LNgg2SPu73gyNjQgLSBjb3JlIDE2NSByMzIyMiBiMzU2MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0
            IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTAgcmVmPTMg
            ZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MToweDExMSBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1p
            eGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MCBjcW09MCBkZWFkem9uZT0yMSwx
            MSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRf
            dGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJh
            PTAgYmZyYW1lcz0wIHdlaWdodHA9MCBrZXlpbnQ9MzAga2V5aW50X21pbj0zIHNjZW5lY3V0PTAgaW50cmFfcmVmcmVzaD0w
            IHJjX2xvb2thaGVhZD0zMCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFw
            c3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAWZYiEC/EYoAAh8xwABIqjgACWVJ114CEQAAAAHCEQAAAAHAAA
            AAZBmjgX5YAhEAAAABwhEAAAABwAAAAGQZpUBflgIRAAAAAcAAAABUGaYC/LIRAAAAAcIRAAAAAcAAAABUGagC/LIRAAAAAc
            AAAABUGaoC/LIRAAAAAcIRAAAAAcAAAABUGawC/LIRAAAAAcAAAABUGa4C/LIRAAAAAcIRAAAAAcAAAABUGbAC/LIRAAAAAc
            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
            AAhpbHN0
            """, options: .ignoreUnknownCharacters))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = folder.appendingPathComponent("valid.mp4")
        let bad = folder.appendingPathComponent("filler.mp4")
        try fixture.write(to: good)
        var damaged = fixture
        let last = Data([0,0,0,5,0x41,0x9b,0xa0,0x27,0xcb])
        let range = try #require(damaged.range(of: last, options: .backwards))
        damaged.replaceSubrange(range, with: [0,0,0,5,0x0c,0xff,0xff,0xff,0x80])
        try damaged.write(to: bad)
        let id = UUID()
        var plan = StudioCompositePlan(sessionID: id)
        plan.chooseSource(.window(42)); plan.chooseMicrophone("fixture-mic")
        let admitted = plan.begin(sessionID: id, available: .init(sources: [.window(42)], microphones: ["fixture-mic"]),
                                  visibleStop: true)
        let input = try #require(admitted)
        var frames = StudioFrameEvidence()
        frames.note(pts: 0, changed: true)
        frames.note(pts: 1, changed: false)
        #expect(try await StudioCompositeFileVerification.check(good, input, 1, frames))
        let result = try? await StudioCompositeFileVerification.check(bad, input, 1, frames)
        #expect(result != true)
    }

    private func setup(camera:Bool,audio:Bool,format:StudioCanvasPreset = .wide16x9) throws -> (StudioCompositeInputs,URL,StudioStaging,StudioCompositeWriter) {
        let id=UUID();var p=StudioCompositePlan(sessionID:id)
        p.chooseFormat(format);p.chooseSource(.window(42));if camera {p.chooseCamera("cam")};if audio {p.chooseMicrophone("mic")}
        let admitted=p.begin(sessionID:id,available:.init(sources:[.window(42)],cameras:["cam"],microphones:["mic"]),visibleStop:true)
        let inputs=try #require(admitted)
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("mercurius-synthetic-"+id.uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let destination=folder.appendingPathComponent("not-published.mp4")
        let staging=try StudioStaging(destination:destination,id:id)
        let writer=try StudioCompositeWriter(syntheticInputs:inputs,staging:.init(staging:staging,sessionID:id))
        return(inputs,destination,staging,writer)
    }
    private func pixels(_ b:UInt8,_ g:UInt8,_ r:UInt8,width:Int=320,height:Int=180) throws -> CVPixelBuffer {
        var image:CVPixelBuffer?
        let ok=CVPixelBufferCreate(kCFAllocatorDefault,width,height,kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey:[:] as [String:Any]] as CFDictionary,&image)
        try #require(ok==kCVReturnSuccess)
        let result=try #require(image)
        CVPixelBufferLockBaseAddress(result,[]);defer{CVPixelBufferUnlockBaseAddress(result,[])}
        let data=try #require(CVPixelBufferGetBaseAddress(result)).assumingMemoryBound(to:UInt8.self)
        for y in 0..<height {for x in 0..<width {let i=y*CVPixelBufferGetBytesPerRow(result)+x*4
            data[i]=b;data[i+1]=g;data[i+2]=r;data[i+3]=255}}
        return result
    }
    private enum FixtureFailure:Error {case encoderNotReady}
    /// Await real writer readiness, retaining only one pending offer. Do not convert a timeout
    /// to success; one monotonic deadline bounds the whole attempt independently of scheduler speed.
    private func retry(budget:Duration=StudioCompositeWriter.DeliveryMode.offlineFixture.offerBudget,
                       _ offer:() async throws -> StudioCompositeWriter.Offer) async throws {
        let deadline=ContinuousClock.now+budget
        repeat {
            try Task.checkCancellation()
            if try await offer() == .appended {return}
            try await Task.sleep(for:.milliseconds(8))
        } while ContinuousClock.now < deadline
        throw FixtureFailure.encoderNotReady
    }

    @Test func offlineReadinessMayArriveAfterLiveDeadlineButNeverReadyFails() async throws {
        let live=StudioCompositeWriter.DeliveryMode.live, offline=StudioCompositeWriter.DeliveryMode.offlineFixture
        #expect(live.realTime && live.offerBudget == .milliseconds(350) && live.stallBudget == .milliseconds(500))
        #expect(!offline.realTime && offline.offerBudget < offline.stallBudget)
        let readyAt=ContinuousClock.now + .milliseconds(600)
        var appended=0
        try await retry {
            guard ContinuousClock.now>=readyAt else {return .backpressure}
            appended+=1;return .appended
        }
        #expect(appended==1)
        await #expect(throws:FixtureFailure.encoderNotReady) {
            try await retry(budget:.milliseconds(35)) {.backpressure}
        }
    }

    @Test func originalAndPresetResolutionAreExplicitWithoutSilentCrop() {
        let o=StudioCompositeWriter.encodedSize(format:.original,sourceWidth:640,sourceHeight:480)
        let hd=StudioCompositeWriter.encodedSize(format:.wide16x9,sourceWidth:640,sourceHeight:480)
        let vertical=StudioCompositeWriter.encodedSize(format:.portrait9x16,sourceWidth:640,sourceHeight:480)
        #expect(o?.width==640 && o?.height==480)
        #expect(hd?.width==1920 && hd?.height==1080)
        #expect(vertical?.width==1080 && vertical?.height==1920)
        #expect(StudioCompositeWriter.encodedSize(format:.original,sourceWidth:0,sourceHeight:480)==nil)
    }

    @Test(arguments:[false,true]) func syntheticMP4ContainsOnlyAdmittedTracksAndRealChangingPiP(audio:Bool) async throws {
        let (input,dest,storage,w)=try setup(camera:true,audio:audio)
        defer {try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let screen=try pixels(200,0,0),c1=try pixels(0,220,0),c2=try pixels(0,0,230)
        var sample:Int64=0
        for i in 0..<30 {
            let t=CMTime(value:Int64(i),timescale:30)
            let screenFrame=StudioCompositeFrame(sessionID:input.sessionID,source:.screen(.window(42)),buffer:screen,acquiredAt:t)
            let cameraFrame=StudioCompositeFrame(sessionID:input.sessionID,source:.camera("cam"),buffer:i<15 ? c1:c2,acquiredAt:t)
            try await retry {try await w.videoTick(sessionID:input.sessionID,at:t,screen:screenFrame,camera:cameraFrame)}
            if audio {
                while sample<Int64((i+1)*1600) {
                    let start=sample,count=min(480,Int(Int64((i+1)*1600)-sample))
                    let stereo=(0..<count).flatMap { j -> [Float] in let v=Float(sin(Double(start+Int64(j))*2*Double.pi*440/48000))*0.1;return [v,v] }
                    try await retry {try await w.audioBlock(sessionID:input.sessionID,firstFrame:start,interleavedStereo:stereo)}
                    sample+=Int64(count)
                }
            }
        }
        try await w.finish(sessionID:input.sessionID,afterSourcesStoppedAt:CMTime(value:1,timescale:1),allSourcesStopped:true)
        let phase=await w.phase
        #expect(phase == .staged)
        #expect(!FileManager.default.fileExists(atPath:dest.path))
        let (media,_) = try storage.verificationInput()
        let asset=AVURLAsset(url:media,options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
        let videos=try await asset.loadTracks(withMediaType:.video),audios=try await asset.loadTracks(withMediaType:.audio)
        #expect(videos.count==1); #expect(audios.count == (audio ? 1:0))
        let duration=try await asset.load(.duration);#expect(abs(duration.seconds-1)<0.12)
        let reader=try AVAssetReader(asset:asset)
        let track=try #require(videos.first)
        let out=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        reader.add(out);try #require(reader.startReading())
        let pip=try #require(StudioPiPLayout.overlayRect(placement:input.placement,canvas:CGSize(width:320,height:180)))
        var green=false,red=false,background=false,count=0
        while let sample=out.copyNextSampleBuffer() {
            let pix=try #require(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(pix,.readOnly);defer {CVPixelBufferUnlockBaseAddress(pix,.readOnly)}
            let bytes=try #require(CVPixelBufferGetBaseAddress(pix)).assumingMemoryBound(to:UInt8.self)
            let p=Int(pip.midY)*CVPixelBufferGetBytesPerRow(pix)+Int(pip.midX)*4
            green = green || bytes[p+1]>150 && bytes[p+2]<100
            red = red || bytes[p+2]>150 && bytes[p+1]<100
            // Corner opposite the overlay is always selected screen, never a leaked camera region.
            let bx = pip.midX>160 ? 4 : 315
            let outside=90*CVPixelBufferGetBytesPerRow(pix)+bx*4
            background = background || bytes[outside]>150 && bytes[outside+1]<100
            count+=1
        }
        #expect(reader.status == .completed && count==30 && green && red && background)
        if let track=audios.first {
            let ar=try AVAssetReader(asset:asset), ao=AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false])
            ar.add(ao);try #require(ar.startReading());var energy=false, decoded=0
            while let s=ao.copyNextSampleBuffer() {
                decoded+=CMSampleBufferGetNumSamples(s)
                if let block=CMSampleBufferGetDataBuffer(s) {
                    let size=CMBlockBufferGetDataLength(block);var values=[Int16](repeating:0,count:size/2)
                    if size>0 && size.isMultiple(of:2) {
                        let status=values.withUnsafeMutableBytes{ CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:size,destination:$0.baseAddress!) }
                        if status == noErr {energy = energy || values.contains{abs(Int($0))>100}}
                    }
                }
            }
            #expect(ar.status == .completed && decoded>=47000 && energy)
        }
    }

    @Test func portraitKeepsWideSourceEdgesAndPadsUnusedCanvasWithoutGeneratingASecondFile() async throws {
        let (i,dest,storage,w)=try setup(camera:false,audio:false,format:.portrait9x16)
        defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let img=try pixels(200,120,20)
        // Distinct red and green edge bands; both must survive a 16:9 source into a 9:16 file.
        CVPixelBufferLockBaseAddress(img,[])
        if let base=CVPixelBufferGetBaseAddress(img) {
            let raw=base.assumingMemoryBound(to:UInt8.self)
            for y in 0..<180 {for x in 0..<320 where x<32 || x>=288 {
                let off=y*CVPixelBufferGetBytesPerRow(img)+x*4; raw[off]=0
                raw[off+1]=x<32 ? 0:220;raw[off+2]=x<32 ? 230:0
            }}
        }
        CVPixelBufferUnlockBaseAddress(img,[])
        for n in 0..<6 {let t=CMTime(value:Int64(n),timescale:30)
            let screen=StudioCompositeFrame(sessionID:i.sessionID,source:.screen(.window(42)),buffer:img,acquiredAt:t)
            try await retry {try await w.videoTick(sessionID:i.sessionID,at:t,screen:screen,camera:nil)} }
        try await w.finish(sessionID:i.sessionID,afterSourcesStoppedAt:CMTime(value:6,timescale:30),allSourcesStopped:true)
        let (media,_) = try storage.verificationInput()
        let asset=AVURLAsset(url:media,options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
        let tracks=try await asset.loadTracks(withMediaType:.video),track=try #require(tracks.first)
        let size=try await track.load(.naturalSize);#expect(size==CGSize(width:180,height:320))
        let rr=try AVAssetReader(asset:asset),o=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        rr.add(o);try #require(rr.startReading());let sample=try #require(o.copyNextSampleBuffer())
        let pix=try #require(CMSampleBufferGetImageBuffer(sample));CVPixelBufferLockBaseAddress(pix,.readOnly)
        defer {CVPixelBufferUnlockBaseAddress(pix,.readOnly)}
        let bytes=try #require(CVPixelBufferGetBaseAddress(pix)).assumingMemoryBound(to:UInt8.self),row=CVPixelBufferGetBytesPerRow(pix)
        let top=10*row+90*4,bottom=310*row+90*4,left=160*row+5*4,right=160*row+175*4
        #expect((0..<3).allSatisfy{bytes[top+$0]<35 && bytes[bottom+$0]<35})
        #expect(bytes[left+2]>150 && bytes[left+1]<70 && bytes[right+1]>150 && bytes[right+2]<70)
        let items=try FileManager.default.contentsOfDirectory(atPath:dest.deletingLastPathComponent().path)
        #expect(items.count==1 && !FileManager.default.fileExists(atPath:dest.path))
    }

    @Test func foreignSessionWrongSourceAndDisabledAudioCannotAppend() async throws {
        let (i,dest,_,w)=try setup(camera:false,audio:false);defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let image=try pixels(1,2,3)
        let wrong=StudioCompositeFrame(sessionID:i.sessionID,source:.screen(.display(777)),buffer:image,acquiredAt:.zero)
        await #expect(throws:StudioCompositeWriter.Failure.admission) {try await w.videoTick(sessionID:i.sessionID,at:.zero,screen:wrong,camera:nil)}
        await #expect(throws:StudioCompositeWriter.Failure.admission) {try await w.audioBlock(sessionID:i.sessionID,firstFrame:0,interleavedStereo:[0,0])}
        await #expect(throws:StudioCompositeWriter.Failure.admission) {try await w.videoTick(sessionID:UUID(),at:.zero,screen:wrong,camera:nil)}
        await #expect(throws:StudioCompositeWriter.Failure.interrupted) {try await w.finish(sessionID:i.sessionID,afterSourcesStoppedAt:.zero,allSourcesStopped:false)}
        await w.interrupt(sessionID:i.sessionID)
        let phase=await w.phase;#expect(phase == .recovery && !FileManager.default.fileExists(atPath:dest.path))
    }

    @Test(arguments:[StudioCanvasPreset.original,.wide16x9,.portrait9x16])
    func decodedCutsKeepOneClockOneVoiceAndNeverLeakScreenIntoCameraOnly(format:StudioCanvasPreset) async throws {
        let (i,dest,storage,w)=try setup(camera:true,audio:true,format:format)
        defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let screen=try pixels(220,0,0),cam=try pixels(0,215,0,width:160,height:120)
        // A red left edge on the full camera catches a silent center crop.
        CVPixelBufferLockBaseAddress(cam,[])
        if let base=CVPixelBufferGetBaseAddress(cam) {
            let raw=base.assumingMemoryBound(to:UInt8.self)
            for y in 0..<120 {for x in 0..<16 {
                let j=y*CVPixelBufferGetBytesPerRow(cam)+x*4;raw[j+1]=0;raw[j+2]=225
            }}
        }
        CVPixelBufferUnlockBaseAddress(cam,[])
        let views:[StudioRecordingView]=[.screenOnly,.screenAndCamera,.cameraOnly,.screenOnly,.cameraOnly,.screenAndCamera]
        var af:Int64=0
        for n in 0..<30 {
            let t=CMTime(value:Int64(n),timescale:30),view=views[n/5]
            let sf=StudioCompositeFrame(sessionID:i.sessionID,source:.screen(i.source),buffer:screen,acquiredAt:t)
            let cf=StudioCompositeFrame(sessionID:i.sessionID,source:.camera("cam"),buffer:cam,acquiredAt:t)
            try await retry {try await w.videoTick(sessionID:i.sessionID,at:t,screen:sf,camera:view == .screenOnly ? nil:cf,view:view)}
            while af<Int64((n+1)*1600) {
                let start=af,len=min(480,Int(Int64((n+1)*1600)-start))
                let pcm=(0..<len).flatMap {j->[Float] in let s=Float(sin(2*Double.pi*440*Double(start+Int64(j))/48000))*0.12;return [s,s]}
                try await retry {try await w.audioBlock(sessionID:i.sessionID,firstFrame:start,interleavedStereo:pcm)}
                af+=Int64(len)
            }
        }
        try await w.finish(sessionID:i.sessionID,afterSourcesStoppedAt:CMTime(value:1,timescale:1),allSourcesStopped:true)
        let (url,_) = try storage.verificationInput()
        let asset=AVURLAsset(url:url,options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
        let tracks=try await asset.load(.tracks)
        #expect(tracks.count==2)
        let v=try #require(tracks.first{$0.mediaType == .video}),a=try #require(tracks.first{$0.mediaType == .audio})
        let videoReader=try AVAssetReader(asset:asset),vp=AVAssetReaderTrackOutput(track:v,outputSettings:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        videoReader.add(vp);try #require(videoReader.startReading())
        var n=0
        while let s=vp.copyNextSampleBuffer() {
            try #require(n<30)
            #expect(abs(s.presentationTimeStamp.seconds-Double(n)/30)<0.001)
            let view=views[n/5],p=try #require(s.imageBuffer),width=CVPixelBufferGetWidth(p),height=CVPixelBufferGetHeight(p)
            let expected=CGSize(width:format == .portrait9x16 ? 180:320,height:format == .portrait9x16 ? 320:180)
            #expect(CGSize(width:width,height:height)==expected)
            CVPixelBufferLockBaseAddress(p,.readOnly);defer{CVPixelBufferUnlockBaseAddress(p,.readOnly)}
            let bytes=try #require(CVPixelBufferGetBaseAddress(p)).assumingMemoryBound(to:UInt8.self),stride=CVPixelBufferGetBytesPerRow(p)
            var blue=0,green=0,red=0
            // Check the whole decoded frame, not just a single point at the middle.
            for y in 0..<height {for x in 0..<width {
                let j=y*stride+x*4
                if bytes[j]>140 && bytes[j+1]<70 && bytes[j+2]<70 {blue+=1}
                if bytes[j+1]>140 && bytes[j]<70 && bytes[j+2]<70 {green+=1}
                if bytes[j+2]>140 && bytes[j+1]<70 && bytes[j]<70 {red+=1}
            }}
            switch view {
            case .screenOnly: #expect(blue>100 && green==0 && red==0)
            case .screenAndCamera: #expect(blue>100 && green>100)
            case .cameraOnly:
                #expect(blue==0 && green>100 && red>100)
                let matte=(height>width ? 3:height/2)*stride+(height>width ? width/2:3)*4
                #expect((0..<3).allSatisfy{bytes[matte+$0]<35})
            }
            n+=1
        }
        #expect(n==30 && videoReader.status == .completed)
        let audioReader=try AVAssetReader(asset:asset),ap=AVAssetReaderTrackOutput(track:a,outputSettings:[
            AVFormatIDKey:kAudioFormatLinearPCM,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,
            AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false])
        audioReader.add(ap);try #require(audioReader.startReading())
        var next=0.0,heard=Set<Int>()
        while let s=ap.copyNextSampleBuffer() {
            let start=s.presentationTimeStamp.seconds
            // The sample clock must not jump at a cut, even if the picture is now camera-only.
            #expect(abs(start-next)<0.001)
            let frames=CMSampleBufferGetNumSamples(s);next=start+Double(frames)/48000
            let block=try #require(CMSampleBufferGetDataBuffer(s)),size=CMBlockBufferGetDataLength(block)
            var values=[Int16](repeating:0,count:size/2)
            let result=values.withUnsafeMutableBytes{CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:size,destination:$0.baseAddress!)}
            try #require(result==noErr)
            if values.contains(where:{abs(Int($0))>100}) {heard.insert(min(5,max(0,Int(floor(start*6)))))}
        }
        #expect(audioReader.status == .completed && abs(next-1)<0.025 && heard==Set(0..<6))
        #expect(!FileManager.default.fileExists(atPath:dest.path)) // only one staged master
    }

    @Test(arguments:[false,true]) func cameraOnlyNeverFallsBackOnMissingOrExpiredCamera(stale:Bool) async throws {
        let (i,dest,_,w)=try setup(camera:true,audio:false);defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let image=try pixels(200,0,0)
        let s=StudioCompositeFrame(sessionID:i.sessionID,source:.screen(i.source),buffer:image,acquiredAt:.zero)
        let c=StudioCompositeFrame(sessionID:i.sessionID,source:.camera("cam"),buffer:image,acquiredAt:CMTime(value:-1,timescale:1))
        let expected:StudioCompositeWriter.Failure=stale ? .incomplete:.admission
        await #expect(throws:expected){try await w.videoTick(sessionID:i.sessionID,at:.zero,screen:s,camera:stale ? c:nil,view:.cameraOnly)}
        #expect(await w.phase == .recovery)
    }

    @Test(arguments:[false,true]) func cameraViewCannotGrantOrReplaceADevice(wasAdmitted:Bool) async throws {
        let (i,dest,_,w)=try setup(camera:wasAdmitted,audio:false)
        defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let pix=try pixels(4,2,8)
        let sf=StudioCompositeFrame(sessionID:i.sessionID,source:.screen(i.source),buffer:pix,acquiredAt:.zero)
        let cf=StudioCompositeFrame(sessionID:i.sessionID,source:.camera("different"),buffer:pix,acquiredAt:.zero)
        await #expect(throws:StudioCompositeWriter.Failure.admission){
            try await w.videoTick(sessionID:i.sessionID,at:.zero,screen:sf,camera:cf,view:.cameraOnly)
        }
        await w.interrupt(sessionID:i.sessionID)
        #expect(!FileManager.default.fileExists(atPath:dest.path))
    }

    @Test func cameraLossOrIncompleteStopNeverMarksSaved() async throws {
        let (i,dest,_,w)=try setup(camera:true,audio:false);defer{try? FileManager.default.removeItem(at:dest.deletingLastPathComponent())}
        let image=try pixels(1,2,3),s=StudioCompositeFrame(sessionID:i.sessionID,source:.screen(.window(42)),buffer:image,acquiredAt:.zero)
        await #expect(throws:StudioCompositeWriter.Failure.admission) {try await w.videoTick(sessionID:i.sessionID,at:.zero,screen:s,camera:nil)}
        let state=await w.phase;#expect(state == .recovery)
        #expect(!FileManager.default.fileExists(atPath:dest.path))
    }
}
