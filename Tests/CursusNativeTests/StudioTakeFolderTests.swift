import Foundation
import Darwin
import Testing
@testable import CursusVox

@Suite struct StudioTakeFolderTests {
    typealias Export=StudioTakeFolder
    private final class Fixture {
        let url:URL, folder:SafeFolder, output:URL, selection:StudioRecordingDestination.ChosenFolder
        let run=UUID(), fm=FileManager.default
        init() throws {
            let root=URL(fileURLWithPath:"/private/tmp",isDirectory:true).appendingPathComponent("mercurius-take-test-"+UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            url=root;folder=try SafeFolder.open(root,followLink:false,create:false)
            output=root.appendingPathComponent("export",isDirectory:true)
            _=try folder.folder("export",create:true);selection=try #require(StudioRecordingDestination.ChosenFolder(output))
        }
        deinit {try? fm.removeItem(at:url)}
        func media(_ role:Export.VerifiedMedia.Role,_ data:String,session:UUID?=nil)throws->Export.VerifiedMedia {
            let name=UUID().uuidString;_=try folder.create(name,data:Data(data.utf8))
            let fd=openat(folder.fd,name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
            guard fd>=0 else {throw Export.Failure.storage};defer {close(fd)}
            return try .pin(sessionID:session ?? run,role:role,descriptor:fd) {SafeFolder.read($0,from:0,limit:data.utf8.count)==Data(data.utf8)}
        }
        func checkMode(_ u:URL,_ mode:mode_t)throws {
            var s=stat();#expect(lstat(u.path,&s)==0);#expect(s.st_mode & 0o7777==mode)
        }
        var final:URL {output.appendingPathComponent("Take-"+run.uuidString)}
        func names()throws->[String] {try fm.contentsOfDirectory(atPath:output.path)}
    }
    @Test func copyCheckpointCannotBeSkippedByOneLargeBuffer() throws {
        // Simulate the byte counts only; no actual 4 MiB allocation or disk pressure.
        let stride = 4 * 1_048_576
        var meter = try Export.CopyMeter([Int64(stride - 1), Int64(stride + 2)])
        let early = try meter.account(stride - 1)
        #expect(!early && meter.nextWrite(stride + 2) == 1)
        let first = try meter.account(1)
        #expect(first && meter.remaining == Int64(stride + 1))
        #expect(meter.nextWrite(stride + 1) == stride)
        let second = try meter.account(stride)
        #expect(second && meter.remaining == 1)
        #expect(throws: Export.Failure.self) { try meter.account(2) }
        #expect(throws: Export.Failure.self) { try Export.CopyMeter([.max, 1]) }
    }
    @Test func copyReservesAllSourcesAndRechecksBeforeCommit() throws {
        let f = try Fixture()
        let movie = try f.media(.recording, "abc"), voice = try f.media(.voice, "xy")
        let reserve = StudioRecordingBudget.reserve
        for free: Int64? in [nil, reserve + 4] {
            #expect(throws: Export.Failure.self) {
                try Export.publish(sessionID: f.run, to: .chosen(f.selection), recording: movie,
                                   voice: .includeExplicitly(voice), available: { _ in free })
            }
            #expect(try f.names().isEmpty)
        }
        var checks = 0, admitted = false
        #expect(throws: Export.Failure.self) {
            try Export.publish(sessionID: f.run, to: .chosen(f.selection), recording: movie, available: { _ in
                checks += 1
                return checks == 1 ? reserve + 3 : reserve - 1
            }, beginCommit: { admitted = true; return true })
        }
        #expect(checks == 2 && !admitted)
        #expect(try f.names().isEmpty)
        // Failed copies must not consume the pinned source.
        let done = try Export.publish(sessionID: f.run, to: .chosen(f.selection), recording: movie,
                                      available: { _ in reserve + 3 })
        #expect(try Data(contentsOf: done.directory.appendingPathComponent("Recording.mp4")) == Data("abc".utf8))
    }
    @Test func completePortableTakePrivateFilesAndNoAbsoluteReferences() throws {
        let f=try Fixture(),movie=try f.media(.recording,"verified movie fixture"),voice=try f.media(.voice,"verified voice fixture")
        let srt=Data("1\n00:00:00,000 --> 00:00:01,000\nHello.\n".utf8)
        let r=try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:movie,voice:.includeExplicitly(voice),captions:srt)
        #expect(r.directory.path==f.final.path);#expect(r.relativeFiles==["Recording.mp4","Sources/Voice.wav","Captions.srt"])
        #expect(try Data(contentsOf:r.directory.appendingPathComponent("Captions.srt"))==srt)
        #expect(try String(contentsOf:r.directory.appendingPathComponent("Recording.mp4"),encoding:.utf8)=="verified movie fixture")
        #expect(try String(contentsOf:r.directory.appendingPathComponent("Sources/Voice.wav"),encoding:.utf8)=="verified voice fixture")
        for name in ["","Edits","Sources"] { try f.checkMode(name.isEmpty ? r.directory:r.directory.appendingPathComponent(name),0o700) }
        for name in r.relativeFiles {try f.checkMode(r.directory.appendingPathComponent(name),0o600)}
        #expect(try f.names()==["Take-"+f.run.uuidString])
    }
    @Test func unavailableTranscriptDoesNotLoseVerifiedMediaOrInventCaptions() throws {
        for text:Data? in [nil,Data([0xff]),Data(" \n ".utf8)] {
            let f=try Fixture(),m=try f.media(.recording,"movie"),v=try f.media(.voice,"voice")
            let r=try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,voice:.includeExplicitly(v),captions:text)
            #expect(r.relativeFiles==["Recording.mp4","Sources/Voice.wav"])
        }
        let f=try Fixture(),m=try f.media(.recording,"movie")
        let r=try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m)
        #expect(try Set(f.fm.contentsOfDirectory(atPath:r.directory.path))==["Recording.mp4","Edits"])
    }
    @Test func cancelledCopyLeavesNoVisibleOrPrivatePartialAndCanRetry() throws {
        let f=try Fixture(),m=try f.media(.recording,String(repeating:"m",count:400_000));var n=0
        #expect(throws:Export.Failure.self) {
            try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,shouldContinue:{n+=1;return n<4})
        }
        #expect(try f.names().isEmpty)
        let r=try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m)
        #expect(try Data(contentsOf:r.directory.appendingPathComponent("Recording.mp4")).count==400_000)
        #expect(throws:Export.Failure.self) {try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m)}
    }
    @Test func raceAtRenameAndExistingSymlinkDoNotOverwrite() throws {
        for plantedDuringCopy in [false,true] {
            let f=try Fixture(),m=try f.media(.recording,"movie"),outside=f.url.appendingPathComponent("untouched")
            try Data("sentinel".utf8).write(to:outside);var n=0
            func plant(){_ = symlink(outside.path,f.final.path)}
            if !plantedDuringCopy {plant()}
            #expect(throws:Export.Failure.self) {
                try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,shouldContinue:{
                    n+=1;if plantedDuringCopy && n==3 {plant()};return true
                })
            }
            #expect(try String(contentsOf:outside,encoding:.utf8)=="sentinel")
            #expect(try f.fm.destinationOfSymbolicLink(atPath:f.final.path)==outside.path)
            #expect(try f.names()==["Take-"+f.run.uuidString])
        }
    }
    @Test func changedChosenFolderDoesNotRedirectTheTake() throws {
        let f=try Fixture(),m=try f.media(.recording,"movie"),old=f.url.appendingPathComponent("moved")
        var n=0
        #expect(throws:Export.Failure.self) {
            try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,shouldContinue:{
                n+=1;if n==3 {try? f.fm.moveItem(at:f.output,to:old);_=mkdir(f.output.path,0o700)};return true
            })
        }
        #expect(try f.names().isEmpty);#expect(try f.fm.contentsOfDirectory(atPath:old.path).isEmpty)
    }
    @Test func cancelAtCommitBoundaryLeavesNoTakeAndAdmissionWinsOverLateCancel() throws {
        for cancelBefore in [true,false] {
            let f=try Fixture(),m=try f.media(.recording,"verified fixture"),gate=StudioTakeCommitGate()
            func publish() throws -> Export.Receipt {
                try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,beginCommit:{
                    if cancelBefore {_=gate.cancel()}
                    let admitted=gate.beginCommit()
                    if admitted {#expect(!gate.cancel())}
                    return admitted
                },shouldContinue:{gate.mayCopy()})
            }
            if cancelBefore {
                #expect(throws:Export.Failure.self){try publish()}
                #expect(try f.names().isEmpty)
            } else {
                #expect(try publish().relativeFiles == ["Recording.mp4"])
                #expect(try f.names()==["Take-"+f.run.uuidString])
            }
        }
    }

    @Test func versionPinsOnlyTheSameRunAndVerifiedDescriptor() throws {
        let f=try Fixture(),stage=try StudioStaging(destination:f.url.appendingPathComponent("flat.mp4"),id:f.run)
        let url=try #require(stage.movieURL)
        try Data("first version".utf8).write(to:url)
        let (_,v)=try stage.verificationInput()
        #expect(throws:StudioStaging.Failure.self){try stage.pinVerifiedRecording(sessionID:UUID(),version:v)}
        let pinned=try stage.pinVerifiedRecording(sessionID:f.run,version:v)
        // Keep the inode but alter its contents after verification; old capabilities cannot publish.
        let file=try FileHandle(forWritingTo:url);try file.write(contentsOf:Data("different longer bytes".utf8));try file.close()
        #expect(throws:StudioStaging.Failure.self){try stage.pinVerifiedRecording(sessionID:f.run,version:v)}
        #expect(throws:Export.Failure.self){try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:pinned)}
        #expect(try f.names().isEmpty)
        #expect(stage.recoveryDirectory != nil)
    }

    @Test func replacementOfSealedBytesAndCrossTakeVoiceRejected() throws {
        let f=try Fixture(),m=try f.media(.recording,"movie"),v=try f.media(.voice,"wrong take",session:UUID())
        #expect(throws:Export.Failure.self){try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,voice:.includeExplicitly(v))}
        #expect(throws:Export.Failure.self){try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,voice:.includeExplicitly(m))}
        var n=0
        #expect(throws:Export.Failure.self){
            try Export.publish(sessionID:f.run,to:.chosen(f.selection),recording:m,shouldContinue:{
                n+=1
                if n==4,let hidden=try? f.names().first(where:{$0.hasPrefix(".mercurius-take-")}) {
                    try? Data("altered after copy".utf8).write(to:f.output.appendingPathComponent(hidden).appendingPathComponent("Recording.mp4"))
                };return true
            })
        };#expect(try f.names().isEmpty)
    }
}
