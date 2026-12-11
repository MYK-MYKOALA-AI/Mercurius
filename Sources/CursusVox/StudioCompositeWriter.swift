import Foundation
import CursusCore
@preconcurrency import AVFoundation
import CoreImage
import Darwin

/// Only the #17 staging transaction can nominate the private temporary output. The caller
/// keeps that transaction alive. This type does not publish, remove, rename, or open a final URL.
struct StudioCompositeTarget: Sendable {
    fileprivate let url: URL, folder: SafeFolder
    init(staging: StudioStaging, sessionID: UUID) throws {
        guard let url = staging.movieURL, url.lastPathComponent == "capture.mp4",
              url.deletingLastPathComponent().lastPathComponent == ".mercurius-recording-" + sessionID.uuidString
              else { throw StudioCompositeWriter.Failure.storage }
        let folder = try SafeFolder.open(url.deletingLastPathComponent(), followLink:false, create:false)
        var s = stat()
        guard fstat(folder.fd,&s) == 0, s.st_uid == geteuid(), s.st_mode & 0o7777 == 0o700,
              s.st_mode & S_IFMT == S_IFDIR, folder.missing("capture.mp4") else { throw StudioCompositeWriter.Failure.storage }
        self.url = url; self.folder = folder
    }
    fileprivate func namedParentMatches() -> Bool {
        guard let expected = folder.identity, let fresh = try? SafeFolder.open(url.deletingLastPathComponent(), followLink:false,create:false) else {return false}
        return fresh.identity == expected
    }
}

/// The producer retains read-only ownership after handoff (as with SC/AV sample buffers).
/// Camera samples carry a source identity and a session-relative acquisition tick, not arrival time.
struct StudioCompositeFrame: @unchecked Sendable {
    enum Source: Sendable { case screen(StudioCompositeSource), camera(String) }
    let sessionID: UUID, source: Source, buffer: CVPixelBuffer, acquiredAt: CMTime
}

/// One actor per admitted session. Producers await each offer; no unbounded dispatch queue.
/// Output timeline is relative to the same admitted origin for screen tick, camera observation,
/// mixed 48k PCM firstFrame and confirmed stop. No capture API, network, credentials, or microphone.
actor StudioCompositeWriter {
    enum Failure: Error, Equatable { case storage, format, admission, sequence, pressure, encoder, incomplete, interrupted, deadline }
    enum Offer: Equatable { case appended, backpressure }
    enum Phase: Equatable { case writing, finishing, staged, recovery }
    /// Live capture cannot queue unbounded media or wait indefinitely for an encoder. Generated
    /// file fixtures have no capture clock to keep up with; a slower software encoder is valid.
    enum DeliveryMode: Sendable {
        case live
        #if DEBUG
        case offlineFixture
        #endif
        var realTime:Bool {
            switch self {
            case .live: true
            #if DEBUG
            case .offlineFixture: false
            #endif
            }
        }
        var offerBudget:Duration { realTime ? .milliseconds(350) : .seconds(6) }
        var stallBudget:Duration { realTime ? .milliseconds(500) : .seconds(8) }
    }
    nonisolated let deliveryMode:DeliveryMode
    private(set) var phase: Phase = .writing
    private let inputs:StudioCompositeInputs, target:StudioCompositeTarget
    private let writer:AVAssetWriter, video:AVAssetWriterInput, adaptor:AVAssetWriterInputPixelBufferAdaptor
    private let audio:AVAssetWriterInput?, pcm:CMAudioFormatDescription?
    private var activePlacement:StudioPiPPlacement
    private let sourceSize:CGSize
    private let canvas:CGSize, ci = CIContext(options:[.cacheIntermediates:false])
    private let colour = CGColorSpaceCreateDeviceRGB()
    private var lastVideo:CMTime?, nextAudio:Int64 = 0, frames=0
    private var videoStall:ContinuousClock.Instant?, audioStall:ContinuousClock.Instant?
    private var finishReply: CheckedContinuation<Void, any Error>?, watchdog:Task<Void,Never>?

    /// Original preserves the picker-provided source aspect (rounded only to even H.264 pixels).
    /// Wide/portrait use the explicit preset size; display changes require a new admission.
    init(inputs:StudioCompositeInputs, staging:StudioCompositeTarget, sourceWidth:Int, sourceHeight:Int) throws {
        try self.init(inputs:inputs, staging:staging, sourceWidth:sourceWidth, sourceHeight:sourceHeight, fixtureDivisor:1, mode:.live)
    }
    #if DEBUG
    init(syntheticInputs inputs:StudioCompositeInputs, staging:StudioCompositeTarget, sourceWidth:Int=320,sourceHeight:Int=180) throws {
        try self.init(inputs:inputs, staging:staging, sourceWidth:sourceWidth,sourceHeight:sourceHeight,fixtureDivisor:6,mode:.offlineFixture)
    }
    #endif
    static func encodedSize(format:StudioCanvasPreset, sourceWidth:Int, sourceHeight:Int) -> (width:Int,height:Int)? {
        guard (2...8192).contains(sourceWidth), (2...8192).contains(sourceHeight),
              sourceWidth*sourceHeight <= 4096*4320 else {return nil}
        if let preset=format.presetPixels {return preset}
        let factor=min(1,1920/Double(max(sourceWidth,sourceHeight)),sqrt(Double(1920*1080)/Double(sourceWidth*sourceHeight)))
        return (max(2,Int(Double(sourceWidth)*factor/2)*2),max(2,Int(Double(sourceHeight)*factor/2)*2))
    }
    private init(inputs:StudioCompositeInputs, staging:StudioCompositeTarget, sourceWidth:Int, sourceHeight:Int, fixtureDivisor:Int, mode:DeliveryMode) throws {
        deliveryMode=mode
        guard let size=Self.encodedSize(format:inputs.format,sourceWidth:sourceWidth,sourceHeight:sourceHeight) else {throw Failure.format}
        // Only DEBUG synthetic presets scale. Original remains source-native at small fixture dimensions.
        let divisor=inputs.format == .original ? 1 : fixtureDivisor
        let width=size.width/divisor,height=size.height/divisor
        guard width>=2,height>=2,width.isMultiple(of:2),height.isMultiple(of:2) else {throw Failure.format}
        guard staging.namedParentMatches(), staging.folder.missing("capture.mp4"),
              staging.url.deletingLastPathComponent().lastPathComponent == ".mercurius-recording-" + inputs.sessionID.uuidString else {throw Failure.storage}
        let w = try AVAssetWriter(outputURL:staging.url,fileType:.mp4)
        let v = AVAssetWriterInput(mediaType:.video,outputSettings:[
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey:width, AVVideoHeightKey:height,
            AVVideoCompressionPropertiesKey: [AVVideoExpectedSourceFrameRateKey:30, AVVideoAllowFrameReorderingKey:false]
        ])
        v.expectsMediaDataInRealTime=mode.realTime
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:v, sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String:width, kCVPixelBufferHeightKey as String:height,
            kCVPixelBufferIOSurfacePropertiesKey as String:[:]
        ])
        guard w.canAdd(v) else {throw Failure.encoder}; w.add(v)
        var ai:AVAssetWriterInput?, desc:CMAudioFormatDescription?
        if inputs.microphoneID != nil || inputs.systemAudio {
            var asbd=AudioStreamBasicDescription(mSampleRate:48000,mFormatID:kAudioFormatLinearPCM,
                mFormatFlags:kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,mBytesPerPacket:8,
                mFramesPerPacket:1,mBytesPerFrame:8,mChannelsPerFrame:2,mBitsPerChannel:32,mReserved:0)
            guard CMAudioFormatDescriptionCreate(allocator:kCFAllocatorDefault,asbd:&asbd,layoutSize:0,layout:nil,
                magicCookieSize:0,magicCookie:nil,extensions:nil,formatDescriptionOut:&desc)==noErr, let desc else {throw Failure.format}
            let input=AVAssetWriterInput(mediaType:.audio,outputSettings:[AVFormatIDKey:kAudioFormatMPEG4AAC,
                 AVSampleRateKey:48000, AVNumberOfChannelsKey:2, AVEncoderBitRateKey:128000],sourceFormatHint:desc)
            input.expectsMediaDataInRealTime=mode.realTime
            guard w.canAdd(input) else {throw Failure.encoder};w.add(input);ai=input
        }
        guard w.startWriting() else {throw Failure.encoder}
        w.startSession(atSourceTime:.zero)
        self.activePlacement=inputs.placement;self.sourceSize=CGSize(width:sourceWidth,height:sourceHeight);self.inputs=inputs;self.target=staging;self.canvas=CGSize(width:width,height:height)
        self.writer=w;self.video=v;self.adaptor=a;self.audio=ai;self.pcm=desc
    }

    /// Applied between frames by this actor; no source, format or camera identity changes.
    func setPlacement(sessionID:UUID,_ value:StudioPiPPlacement)->Bool {
        guard phase == .writing, inputs.sessionID == sessionID, inputs.cameraID != nil else {return false}
        activePlacement=value;return true
    }

    private func fail(_ error:Failure) -> Failure {
        if phase == .writing {phase = .recovery;writer.cancelWriting()}
        return error
    }
    private func check(_ id:UUID) throws {
        guard phase == .writing else {throw Failure.sequence}
        guard id == inputs.sessionID else {throw Failure.admission} // late foreign callback cannot end valid writer
        guard writer.status == .writing else {throw fail(.encoder)}
    }
    private func pressure(audio lane:Bool) throws -> Offer {
        let now=ContinuousClock.now
        let since = lane ? audioStall : videoStall
        if let since, now-since >= deliveryMode.stallBudget {throw fail(.pressure)}
        if lane {audioStall=since ?? now} else {videoStall=since ?? now};return .backpressure
    }
    private static func validTime(_ t:CMTime) -> Bool {t.isNumeric && t.epoch==0 && t.seconds >= 0 && t.seconds <= 4*3600}
    private static func image(_ buffer:CVPixelBuffer) -> CIImage? {
        guard CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_32BGRA,
              (1...8192).contains(CVPixelBufferGetWidth(buffer)),(1...8192).contains(CVPixelBufferGetHeight(buffer)),
              CVPixelBufferGetWidth(buffer)*CVPixelBufferGetHeight(buffer)<=4096*4320 else{return nil}
        return CIImage(cvPixelBuffer:buffer)
    }
    private func place(_ image:CIImage,in rect:CGRect,fill:Bool)->CIImage {
        let x=rect.width/image.extent.width,y=rect.height/image.extent.height,s=fill ? max(x,y) : min(x,y)
        let scaled=image.transformed(by:CGAffineTransform(scaleX:s,y:s))
        return scaled.transformed(by:CGAffineTransform(translationX:rect.midX-scaled.extent.midX,
                 y:rect.midY-scaled.extent.midY)).cropped(to:rect)
    }
    /// A scene is sampled for this output frame only; no stream, canvas, source or clock restarts.
    /// Nominating camera-only still requires the admitted screen's authenticated timing token.
    /// Its pixels never enter the camera-only render graph (including the letterbox matte).
    func videoTick(sessionID:UUID, at t:CMTime, screen:StudioCompositeFrame,
                   camera:StudioCompositeFrame?, view requested:StudioRecordingView? = nil) throws -> Offer {
        try check(sessionID)
        guard screen.sessionID==sessionID, case let .screen(selected)=screen.source, selected==inputs.source
              else {throw Failure.admission}
        guard Self.validTime(t),Self.validTime(screen.acquiredAt),CMTimeCompare(screen.acquiredAt,t)<=0,
              lastVideo.map({CMTimeCompare(t,$0)>0 && (t-$0).seconds<=0.5}) ?? (t.seconds == 0)
              else {throw fail(.sequence)}

        let view = requested ?? (inputs.cameraID == nil ? .screenOnly : .screenAndCamera)
        let rect=CGRect(origin:.zero,size:canvas), matte=CIImage(color:.black).cropped(to:rect)
        if let camera {
            guard let id=inputs.cameraID else {throw fail(.admission)}
            guard camera.sessionID==sessionID, case .camera(let sourceID)=camera.source, sourceID==id
                  else {throw Failure.admission}
        }
        func fitted(_ image:CIImage) throws -> CIImage {
            guard let map=StudioPiPLayout.screenMapping(source:image.extent.size,into:rect) else {throw fail(.format)}
            return place(image,in:StudioPiPLayout.bottomLeftRect(map.destinationRect,height:canvas.height),fill:false)
                .composited(over:matte)
        }
        func screenContent() throws -> CIImage {
            guard let image=Self.image(screen.buffer),image.extent.size==sourceSize else {throw fail(.format)}
            return try fitted(image)
        }
        func cameraImage() throws -> CIImage {
            guard inputs.cameraID != nil, let c=camera else {throw fail(.admission)}
            guard c.acquiredAt.isNumeric,c.acquiredAt.epoch==0,c.acquiredAt.seconds >= -0.35,
                  CMTimeCompare(c.acquiredAt,t)<=0,(t-c.acquiredAt).seconds<=0.35,
                  let image=Self.image(c.buffer) else {throw fail(.incomplete)}
            return image
        }
        let content:CIImage
        switch view {
        case .screenOnly: content=try screenContent()
        case .screenAndCamera:
            let base=try screenContent(),image=try cameraImage()
            guard let tl=StudioPiPLayout.overlayRect(placement:activePlacement,canvas:canvas) else {throw fail(.format)}
            let pip=StudioPiPLayout.bottomLeftRect(tl,height:canvas.height)
            guard !pip.isEmpty,rect.contains(pip) else {throw fail(.format)}
            content=place(image,in:pip,fill:true).composited(over:base)
        case .cameraOnly: content=try fitted(cameraImage())
        }
        guard video.isReadyForMoreMediaData, let pool=adaptor.pixelBufferPool else {return try pressure(audio:false)}
        var output:CVPixelBuffer?
        let result=CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault,pool,
            [kCVPixelBufferPoolAllocationThresholdKey:8] as CFDictionary,&output)
        if result==kCVReturnWouldExceedAllocationThreshold {return try pressure(audio:false)}
        guard result==kCVReturnSuccess, let output else {throw fail(.encoder)}
        ci.render(content,to:output,bounds:rect,colorSpace:colour)
        guard adaptor.append(output,withPresentationTime:t) else {throw fail(.encoder)}
        frames+=1; lastVideo=t;videoStall=nil;return .appended
    }
    /// Only accept the shared admitted mixer's output, never raw mic or system buffers here.
    func audioBlock(sessionID:UUID, firstFrame:Int64, interleavedStereo:[Float]) throws -> Offer {
        try check(sessionID)
        guard let audio, let pcm else {throw Failure.admission}
        let n=interleavedStereo.count/2
        guard (1...480).contains(n),interleavedStereo.count==2*n, firstFrame==nextAudio,
              firstFrame>=0, firstFrame<=48000*4*3600-Int64(n),
              interleavedStereo.allSatisfy({$0.isFinite && abs($0)<=1}) else {throw fail(.sequence)}
        guard audio.isReadyForMoreMediaData else {return try pressure(audio:true)}
        var block:CMBlockBuffer?, sample:CMSampleBuffer?
        let bytes=interleavedStereo.count*MemoryLayout<Float>.size
        guard CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:bytes,
            blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:bytes,flags:0,
            blockBufferOut:&block)==noErr, let block else {throw fail(.encoder)}
        let copied=interleavedStereo.withUnsafeBufferPointer {buf in CMBlockBufferReplaceDataBytes(with:buf.baseAddress!,
            blockBuffer:block,offsetIntoDestination:0,dataLength:bytes)}
        var time=CMSampleTimingInfo(duration:CMTime(value:1,timescale:48000),presentationTimeStamp:CMTime(value:firstFrame,timescale:48000),
                                   decodeTimeStamp:.invalid), stride=8
        guard copied==noErr, CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:pcm,
            sampleCount:n,sampleTimingEntryCount:1,sampleTimingArray:&time,sampleSizeEntryCount:1,sampleSizeArray:&stride,
            sampleBufferOut:&sample)==noErr,let sample,audio.append(sample) else {throw fail(.encoder)}
        nextAudio+=Int64(n);audioStall=nil;return .appended
    }

    /// Call only after *all* admitted producers confirm shutdown. Writer success means staged bytes, NEVER Saved.
    func finish(sessionID:UUID, afterSourcesStoppedAt stop:CMTime, allSourcesStopped:Bool) async throws {
        try check(sessionID)
        guard allSourcesStopped else {throw Failure.interrupted}
        guard frames>=2, let lastVideo,Self.validTime(stop),stop>lastVideo,(stop-lastVideo).seconds<=0.25,
              audio==nil || (nextAudio>0 && abs(Double(nextAudio)/48000-stop.seconds)<=0.1) else {throw fail(.incomplete)}
        phase = .finishing
        writer.endSession(atSourceTime:stop);video.markAsFinished();audio?.markAsFinished()
        try await withCheckedThrowingContinuation { (reply:CheckedContinuation<Void,any Error>) in
            finishReply=reply
            watchdog=Task { [weak self] in
                try? await Task.sleep(for:.seconds(5))
                guard !Task.isCancelled else{return};await self?.didFinish(timedOut:true)
            }
            writer.finishWriting { [weak self] in Task {await self?.didFinish(timedOut:false)} }
        }
    }
    private func didFinish(timedOut:Bool) {
        guard phase == .finishing, let reply=finishReply else{return}
        finishReply=nil;watchdog?.cancel();watchdog=nil
        guard !timedOut,writer.status == .completed,target.namedParentMatches() else {
            phase = .recovery;reply.resume(throwing:timedOut ? Failure.deadline : Failure.encoder);return
        }
        phase = .staged;reply.resume()
    }
    /// Never publishes and never labels a partial Saved. A late writer callback is ignored.
    func interrupt(sessionID:UUID) {
        guard sessionID==inputs.sessionID else{return}
        if phase == .writing {_=fail(.interrupted)}
        else if phase == .finishing { let r=finishReply;finishReply=nil;watchdog?.cancel();watchdog=nil;phase = .recovery;r?.resume(throwing:Failure.interrupted) }
    }
}
