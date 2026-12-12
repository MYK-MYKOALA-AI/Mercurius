import Foundation
import Darwin
import CryptoKit

/// Storage only. Invoke off the UI actor, after sources stop and the media verifier passes.
/// It does not record, transcribe, request permissions or remove prior recordings.
enum StudioTakeFolder {
    enum Failure: Error { case unauthorized, changed, occupied, storage, interrupted, invalid }
    enum Destination {
        case standard(StudioRecordingDestination.Location)
        case chosen(StudioRecordingDestination.ChosenFolder)
        func pin() -> SafeFolder? {
            switch self {case .standard(let location):location.reattestedStorage();case .chosen(let selection):selection.reattest()}
        }
    }
    struct Receipt {
        let directory: URL
        let relativeFiles: [String]
    }
    fileprivate struct Stamp: Equatable {
        let dev:dev_t, inode:ino_t, bytes:off_t, modified:Int, mns:Int, changed:Int, cns:Int
        init(_ s:stat) {
            dev=s.st_dev;inode=s.st_ino;bytes=s.st_size;modified=s.st_mtimespec.tv_sec;mns=s.st_mtimespec.tv_nsec
            changed=s.st_ctimespec.tv_sec;cns=s.st_ctimespec.tv_nsec
        }
        static func read(_ fd:Int32) throws -> Self {
            var s=stat()
            guard fstat(fd,&s)==0,s.st_mode & S_IFMT==S_IFREG,s.st_uid==geteuid(),s.st_nlink==1,s.st_size>0
                else {throw Failure.invalid}
            return .init(s)
        }
    }
    /// Holds the exact bytes' file descriptor for the duration of the export. The supplied
    /// verifier owns validation of media, identity, and matching run. No arbitrary URL or
    /// user/display-derived filename can enter the publisher.
    final class VerifiedMedia: @unchecked Sendable { // immutable owned fd; publisher uses pread, never a shared seek position
        enum Role {case recording, voice}
        let sessionID:UUID, role:Role
        fileprivate let fd:Int32, stamp:Stamp
        private init(_ sessionID:UUID, _ role:Role, _ fd:Int32, _ stamp:Stamp) {
            self.sessionID=sessionID;self.role=role;self.fd=fd;self.stamp=stamp
        }
        deinit {close(fd)}
        static func pin(sessionID:UUID,role:Role,descriptor:Int32,
                        verify:(Int32)throws->Bool) throws -> VerifiedMedia {
            let fd=fcntl(descriptor,F_DUPFD_CLOEXEC,0)
            guard fd>=0 else {throw Failure.invalid}
            do {
                let stamp=try Stamp.read(fd)
                guard try verify(fd),try Stamp.read(fd)==stamp else {throw Failure.changed}
                return .init(sessionID,role,fd,stamp)
            } catch {close(fd);throw error}
        }
    }
    enum Voice {case omit, includeExplicitly(VerifiedMedia)}
    private struct Output {
        let dir:SafeFolder, name:String, fd:Int32
        func sameEntry() -> Bool {
            var a=stat(),b=stat()
            return fstat(fd,&a)==0 && fstatat(dir.fd,name,&b,AT_SYMLINK_NOFOLLOW)==0 &&
                a.st_dev==b.st_dev && a.st_ino==b.st_ino && a.st_nlink==1 && a.st_mode & S_IFMT==S_IFREG &&
                a.st_uid==geteuid() && a.st_mode & 0o7777==0o600
        }
    }
    /// Counts payload bytes only. Split oversized buffers (including optional
    /// captions) so a write cannot jump over a capacity checkpoint.
    struct CopyMeter {
        private static let stride = 4 * 1_048_576
        private(set) var remaining: Int64 = 0
        private var untilCheck = stride
        init(_ lengths: [Int64]) throws {
            for count in lengths {
                let (sum, overflow) = remaining.addingReportingOverflow(count)
                guard count >= 0, !overflow else { throw Failure.storage }
                remaining = sum
            }
        }
        func nextWrite(_ requested: Int) -> Int { min(requested, untilCheck) }
        mutating func account(_ count: Int) throws -> Bool {
            guard count > 0, count <= untilCheck, Int64(count) <= remaining else { throw Failure.storage }
            remaining -= Int64(count)
            untilCheck -= count
            guard untilCheck == 0 else { return false }
            untilCheck = Self.stride
            return true
        }
    }

    /// All files are immutable copies, verified before one exclusive rename. The caller's
    /// verified files remain in place on success, collision, cancellation or storage failure.
    static func publish(sessionID:UUID,to destination:Destination,recording:VerifiedMedia,
                        voice:Voice = .omit,captions:Data? = nil,
                        available: (Int32) -> Int64? = StudioRecordingBudget.freeBytes,
                        beginCommit:()->Bool = {!Task.isCancelled},
                        shouldContinue:()->Bool = {!Task.isCancelled}) throws -> Receipt {
        func checkpoint() throws {guard shouldContinue() else {throw Failure.interrupted}}
        try checkpoint()
        guard recording.role == .recording,recording.sessionID==sessionID else {throw Failure.invalid}
        let wav:VerifiedMedia?
        switch voice {
        case .omit:wav=nil
        case .includeExplicitly(let item):
            guard item.role == .voice,item.sessionID==sessionID,item.stamp.dev != recording.stamp.dev ||
                  item.stamp.inode != recording.stamp.inode else {throw Failure.invalid};wav=item
        }
        // A transcript that is unavailable, blank, invalid UTF-8 or outside this bound is
        // treated as absent. Nothing fabricates captions or makes a valid take depend on them.
        let srt:Data?=captions.flatMap { data in
            guard !data.isEmpty,data.count<=8*1024*1024,!data.contains(0),
                  let text=String(data:data,encoding:.utf8),
                  !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {return nil}
            return data
        }
        guard let parent=destination.pin(),let parentID=parent.identity else {throw Failure.unauthorized}
        let final="Take-"+sessionID.uuidString, hidden=".mercurius-take-"+UUID().uuidString
        guard parent.missing(final) else {throw Failure.occupied}
        // All media are copied. Reserve the remaining payload, not just the destination
        // directory, and keep the source untouched if space changes after verification.
        var meter = try CopyMeter([recording.stamp.bytes, wav?.stamp.bytes ?? 0, Int64(srt?.count ?? 0)])
        func checkSpace() throws {
            guard StudioRecordingBudget.canCopy(meter.remaining, free: available(parent.fd)) else { throw Failure.storage }
        }
        try checkSpace()
        func newDirectory(_ name:String,in p:SafeFolder)throws->SafeFolder {
            guard mkdirat(p.fd,name,0o700)==0 else {throw Failure.storage}
            let d=try p.folder(name,create:false);var s=stat()
            guard fstat(d.fd,&s)==0,s.st_uid==geteuid(),s.st_mode & 0o7777==0o700 else {throw Failure.changed}
            return d
        }
        func same(_ name:String,in p:SafeFolder,_ d:SafeFolder)->Bool {
            guard let here=try? p.folder(name,create:false),let id=d.identity else {return false}
            var s=stat()
            return here.identity==id && fstat(here.fd,&s)==0 && s.st_uid==geteuid() && s.st_mode & 0o7777==0o700
        }
        let stage=try newDirectory(hidden,in:parent)
        var edits:SafeFolder?,sources:SafeFolder?,items=[Output](),sealed=[Int32:Stamp](),published=false
        defer {
            if !published,same(hidden,in:parent,stage) {
                // Never recursive: never remove anything other than this operation's pinned entries.
                for item in items.reversed() where item.sameEntry() {_=unlinkat(item.dir.fd,item.name,0)}
                if let sources,same("Sources",in:stage,sources) {_=unlinkat(stage.fd,"Sources",AT_REMOVEDIR)}
                if let edits,same("Edits",in:stage,edits) {_=unlinkat(stage.fd,"Edits",AT_REMOVEDIR)}
                _=unlinkat(parent.fd,hidden,AT_REMOVEDIR)
            }
            for item in items {close(item.fd)}
        }
        func output(_ dir:SafeFolder,_ name:String)throws->Output {
            let fd=openat(dir.fd,name,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            guard fd>=0 else {throw Failure.storage}
            let item=Output(dir:dir,name:name,fd:fd);items.append(item)
            guard item.sameEntry() else {throw Failure.changed}
            return item
        }
        func write(_ item:Output, _ bytes:UnsafeRawBufferPointer)throws {
            var i=0
            while i<bytes.count {
                let n=Darwin.write(item.fd,bytes.baseAddress!.advanced(by:i),meter.nextWrite(bytes.count-i))
                if n<0 && errno==EINTR {continue}
                if try meter.account(n) { try checkSpace() }
                i += n
            }
        }
        // Never load a recording into RAM. pread leaves the verifier's shared open-file
        // position unchanged. The fresh file receives payload bytes only, not xattrs/ACLs.
        func readChunks(_ fd:Int32,size:off_t,_ use:(UnsafeRawBufferPointer)throws->Void)throws {
            var buf=[UInt8](repeating:0,count:128*1024),offset:off_t=0
            while offset<size {
                try checkpoint()
                let amount=Int(min(size-offset,off_t(buf.count)))
                let n=buf.withUnsafeMutableBytes {pread(fd,$0.baseAddress,amount,offset)}
                if n<0 && errno==EINTR {continue}
                guard n>0 else {throw Failure.changed}
                try buf.withUnsafeBytes {try use(.init(rebasing:$0[..<n]))};offset+=off_t(n)
            }
        }
        func copy(_ media:VerifiedMedia,to item:Output)throws {
            guard try Stamp.read(media.fd)==media.stamp else {throw Failure.changed}
            var input=SHA256(),copied=SHA256()
            try readChunks(media.fd,size:media.stamp.bytes) { chunk in input.update(bufferPointer:chunk);try write(item,chunk) }
            guard fsync(item.fd)==0,try Stamp.read(media.fd)==media.stamp,
                  try Stamp.read(item.fd).bytes==media.stamp.bytes,item.sameEntry() else {throw Failure.changed}
            try readChunks(item.fd,size:media.stamp.bytes) {copied.update(bufferPointer:$0)}
            guard input.finalize()==copied.finalize() else {throw Failure.changed}
            sealed[item.fd]=try Stamp.read(item.fd)
        }
        edits=try newDirectory("Edits",in:stage)
        try copy(recording,to:output(stage,"Recording.mp4"))
        var paths=["Recording.mp4"]
        if let wav {
            let d=try newDirectory("Sources",in:stage);sources=d
            try copy(wav,to:output(d,"Voice.wav"));paths.append("Sources/Voice.wav")
        }
        if let srt {
            let item=try output(stage,"Captions.srt");try srt.withUnsafeBytes {try write(item,$0)}
            guard fsync(item.fd)==0,item.sameEntry(),SafeFolder.read(item.fd,from:0,limit:srt.count)==srt else {throw Failure.changed}
            sealed[item.fd]=try Stamp.read(item.fd);paths.append("Captions.srt")
        }
        func intact(_ name:String)->Bool {
            var expected:Set<String>=["Recording.mp4","Edits"]
            if wav != nil {expected.insert("Sources")};if srt != nil {expected.insert("Captions.srt")}
            guard destination.pin()?.identity==parentID,same(name,in:parent,stage),stage.names(limit:5)==expected,
                  let edits,same("Edits",in:stage,edits),edits.names(limit:1).isEmpty,
                  items.allSatisfy({ $0.sameEntry() && sealed[$0.fd] != nil && sealed[$0.fd] == (try? Stamp.read($0.fd)) }) else {return false}
            if let sources {return same("Sources",in:stage,sources) && sources.names(limit:2)==["Voice.wav"]}
            return true
        }
        try checkpoint()
        guard meter.remaining == 0, intact(hidden) else { throw Failure.changed }
        try checkSpace()
        // The final admission handshake linearizes cancellation without blocking the UI on disk I/O.
        guard beginCommit() else {throw Failure.interrupted}
        guard parent.rename(hidden,to:final) else {throw parent.missing(final) ? Failure.storage : Failure.occupied}
        published=true
        guard intact(final),let url=stage.path else {throw Failure.changed}
        return .init(directory:url,relativeFiles:paths)
    }
}
