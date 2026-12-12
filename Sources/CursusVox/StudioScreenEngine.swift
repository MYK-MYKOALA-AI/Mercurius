import AppKit
import AVFoundation
import Darwin
import CoreMedia
import ScreenCaptureKit

// A run owns one new 0700 sibling directory. All mutation is relative to open
// descriptors; never recursively remove a path supplied by the Save panel.
final class StudioStaging {
    enum Failure: Error { case unsafe, changed, exists, unavailable }
    private let parent: SafeFolder, directory: SafeFolder
    private let parentURL: URL, name: String, destinationName: String
    private(set) var movieFD: Int32 = -1
    var directoryURL: URL? { directory.path }
    var movieURL: URL? { directory.path?.appendingPathComponent("capture.mp4") }
    init(destination: URL, id: UUID, expectedParent: SafeFolder? = nil) throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp4",
              SafeFolder.plain(destination.lastPathComponent), !destination.path.utf8.contains(0) else { throw Failure.unsafe }
        parentURL = destination.deletingLastPathComponent()
        let opened = try SafeFolder.open(parentURL, followLink: false, create: false)
        if let expectedParent {
            guard let identity = expectedParent.identity, opened.identity == identity else { throw Failure.changed }
            parent = expectedParent
        } else {
            parent = opened
        }
        destinationName = destination.lastPathComponent
        guard parent.missing(destinationName) else { throw Failure.exists }
        name = ".mercurius-recording-" + id.uuidString
        guard mkdirat(parent.fd, name, 0o700) == 0 else { throw Failure.unavailable }
        directory = try parent.folder(name, create: false)
        var s = stat()
        guard fstat(directory.fd, &s) == 0, s.st_uid == geteuid(),
              s.st_mode & 0o777 == 0o700, validDirectory else { throw Failure.unsafe }
    }
    deinit { if movieFD >= 0 { close(movieFD) } }

    private var validDirectory: Bool {
        guard let openParent = try? SafeFolder.open(parentURL, followLink: false, create: false),
              let expected = parent.identity, openParent.identity == expected,
              let here = try? parent.folder(name, create: false), let held = directory.identity else { return false }
        return here.identity == held
    }
    private func metadata() throws -> stat {
        var held = stat(), named = stat()
        guard movieFD >= 0, validDirectory, fstat(movieFD, &held) == 0,
              fstatat(directory.fd, "capture.mp4", &named, AT_SYMLINK_NOFOLLOW) == 0,
              (held.st_mode & S_IFMT) == S_IFREG, held.st_uid == geteuid(), held.st_nlink == 1,
              named.st_dev == held.st_dev, named.st_ino == held.st_ino else { throw Failure.changed }
        return held
    }
    /// Pin the writer-created inode as soon as it appears; never silently adopt a replacement.
    @discardableResult func pinIfPresent() throws -> Bool {
        guard validDirectory else { throw Failure.changed }
        if movieFD < 0 {
            let fd = openat(directory.fd, "capture.mp4", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0, errno == ENOENT { return false }
            guard fd >= 0 else { throw Failure.unsafe }
            movieFD = fd
        }
        let held = try metadata()
        if held.st_mode & 0o7777 != 0o600, fchmod(movieFD, 0o600) != 0 { throw Failure.unsafe }
        return true
    }
    struct Version: Equatable {
        let device: dev_t, inode: ino_t, size: off_t, seconds: Int, nanos: Int, changedSeconds: Int, changedNanos: Int
        fileprivate init(_ s: stat) {
            device = s.st_dev; inode = s.st_ino; size = s.st_size
            seconds = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
            changedSeconds = s.st_ctimespec.tv_sec; changedNanos = s.st_ctimespec.tv_nsec
        }
    }
    func verificationInput() throws -> (URL, Version) {
        guard try pinIfPresent(), let source = movieURL,
              let reference = (source as NSURL).fileReferenceURL() else { throw Failure.unsafe }
        let info = try metadata()
        guard info.st_size > 0 else { throw Failure.unsafe }
        // AVFoundation needs a URL. A Foundation file-reference URL identifies the inode, not
        // the spelling of the directory entry. Validate its identity before handing it to AV.
        guard let resolved = (reference as NSURL).filePathURL else { throw Failure.changed }
        let check = Darwin.open(resolved.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard check >= 0 else { throw Failure.changed }
        defer { close(check) }
        var actual = stat()
        guard fstat(check, &actual) == 0, Version(actual) == Version(info),
              Version(try metadata()) == Version(info) else { throw Failure.changed }
        return (reference, Version(info))
    }
    /// Called only after the playback/track verifier accepted this version. Reattest both the
    /// writer-owned name and a duplicate of its held descriptor; never reopen an arbitrary URL.
    func pinVerifiedRecording(sessionID: UUID, version: Version) throws -> StudioTakeFolder.VerifiedMedia {
        guard name == ".mercurius-recording-" + sessionID.uuidString,
              Version(try metadata()) == version else { throw Failure.changed }
        return try .pin(sessionID: sessionID, role: .recording, descriptor: movieFD) { duplicate in
            var info = stat()
            return fstat(duplicate, &info) == 0 && Version(info) == version &&
                (try? self.metadata()).map(Version.init) == version
        }
    }
    func publish(_ verified: Version) throws {
        guard Version(try metadata()) == verified else { throw Failure.changed }
        // Descriptor-sourced atomic copy-on-write clone. An existing destination (including a link)
        // fails with EEXIST; there is no time-of-check/replace or pathname-sourced media copy.
        guard fclonefileat(movieFD, parent.fd, destinationName, 0) == 0 else { throw Failure.unavailable }
    }
    /// Only remove this known file, never an unrelated entry, a link, or a nonempty directory.
    func cleanKnownOutput() {
        guard validDirectory else { return }
        if (try? metadata()) != nil {
            Self.removeOwned("capture.mp4", from: directory, matches: movieFD, directory: false)
        }
        removeEmptyDirectory()
    }
    func removeEmptyDirectory() {
        guard validDirectory, directory.names(limit: 1).isEmpty else { return }
        Self.removeOwned(name, from: parent, matches: directory.fd, directory: true)
    }
    private static func removeOwned(_ name: String, from folder: SafeFolder, matches fd: Int32, directory: Bool) {
        // Atomically take the name, then inspect its identity. If another file/directory had
        // replaced it, put it back without clobbering anything. Never recursively delete.
        let holding = ".mercurius-clean-" + UUID().uuidString
        guard renameatx_np(folder.fd, name, folder.fd, holding, UInt32(RENAME_EXCL)) == 0 else { return }
        var open = stat(), held = stat()
        if fstat(fd, &open) == 0, fstatat(folder.fd, holding, &held, AT_SYMLINK_NOFOLLOW) == 0,
           held.st_dev == open.st_dev, held.st_ino == open.st_ino,
           unlinkat(folder.fd, holding, directory ? AT_REMOVEDIR : 0) == 0 { return }
        _ = renameatx_np(folder.fd, holding, folder.fd, name, UInt32(RENAME_EXCL))
    }
    var recoveryDirectory: URL? {
        guard validDirectory, directory.entry("capture.mp4")?.kind == .file else { return nil }
        return directory.path
    }
}

struct StudioStopDecision {
    enum Intent { case none, save, cancel }
    enum Deadline { case stillCapturing, leavePartial }
    var intent: Intent = .none
    var stopped = false, finished = false, writerFailed = false
    var issue: String?
    private var firstStop: CMTime?
    mutating func request(starting: Bool, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        guard intent == .none else { return }
        intent = starting ? .cancel : .save
        // Retrying a stalled native Stop never extends permission to publish footage.
        if !starting { firstStop = time }
    }
    /// Startup callbacks can wait on MainActor. Neither callback time nor a
    /// delayed retry is a media boundary. All three instants use the host clock.
    func interval(submitted: CMTime?, frames: StudioFrameEvidence) -> Double? {
        guard let submitted, let first = frames.firstHost, let firstStop, frames.validHostTimeline,
              [submitted, first, firstStop].allSatisfy({ $0.isNumeric && $0.epoch == 0 && $0.seconds > 0 }),
              submitted <= first, first < firstStop else { return nil }
        let elapsed = (firstStop - first).seconds
        return elapsed.isFinite && elapsed > 0 ? elapsed : nil
    }
    var canPublish: Bool { intent == .save && stopped && finished && !writerFailed && issue == nil }
    var deadline: Deadline { stopped ? .leavePartial : .stillCapturing }
}

// A writer can start before the SCStream startup completion arrives. A stop issued
// after either positive signal is authoritative. A speculative stop *before* both
// signals is worth attempting but cannot prove a pending startup will never run.
struct StudioStopDriver {
    struct Attempt: Equatable, Sendable {
        let id: UUID
        let afterActivity: Bool
    }
    enum Result: Equatable { case confirmed, awaitingStartup, unconfirmed, ignore }
    var streamStarted = false, writerStarted = false
    var hasActivity: Bool { streamStarted || writerStarted }
    private var pending: Attempt?
    mutating func next(stopped: Bool) -> Attempt? {
        guard !stopped else { return nil }
        if let pending, pending.afterActivity || !hasActivity { return nil }
        // Supersede a speculative pre-start stop the moment activity is observed.
        let next = Attempt(id: UUID(), afterActivity: hasActivity)
        pending = next; return next
    }
    mutating func timedOut() { pending = nil } // allow deliberate retry; a late evidenced success still counts
    mutating func complete(_ attempt: Attempt, success: Bool) -> Result {
        if success && attempt.afterActivity { pending = nil; return .confirmed }
        guard pending?.id == attempt.id else { return .ignore }
        pending = nil
        return success ? .awaitingStartup : .unconfirmed
    }
}

/// The only observer is on the same picker-filtered screen stream. Read status and time
/// on a serial queue, never obtain an image buffer or retain a sample. Audio stays off.
struct StudioFrameEvidence: Sendable {
    var changes = 0, idle = 0
    var firstPTS: Double?, lastChange = 0.0, lastSignal = 0.0
    var checkpoints: [Double] = [] // bounded beginning, interior and late screen changes
    private(set) var firstHost: CMTime?
    private(set) var validHostTimeline = true
    mutating func noteHost(_ stamp: CMTime, observed: CMTime, changed: Bool) {
        guard stamp.isNumeric, observed.isNumeric, stamp.epoch == 0, observed.epoch == 0,
              stamp > .zero, stamp <= observed else {
            if changed { validHostTimeline = false }
            return
        }
        if changed && firstHost == nil { firstHost = stamp }
        if changed, let firstHost, stamp < firstHost { validHostTimeline = false; return }
        note(pts: stamp.seconds, changed: changed)
    }
    mutating func note(pts: Double, changed: Bool) {
        guard pts.isFinite else { return }
        if firstPTS == nil { guard changed else { return }; firstPTS = pts }
        guard let firstPTS, pts >= firstPTS else { return }
        let relative = pts - firstPTS
        lastSignal = max(lastSignal, relative)
        if changed {
            changes += 1; lastChange = max(lastChange, relative)
            if checkpoints.isEmpty || relative > (checkpoints.last ?? 0) {
                checkpoints.append(relative)
                if checkpoints.count == 6 {
                    let i = (1..<5).min { lhs, rhs in
                        checkpoints[lhs + 1] - checkpoints[lhs - 1] < checkpoints[rhs + 1] - checkpoints[rhs - 1]
                    } ?? 1
                    checkpoints.remove(at: i)
                }
            }
        } else { idle += 1 }
    }
}
private final class StudioScreenClock: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var evidence = StudioFrameEvidence()
    let queue = DispatchQueue(label: "Mercurius.Studio.frame-clock", qos: .userInitiated)
    var snapshot: StudioFrameEvidence { lock.withLock { evidence } }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let number = array.first?[.status] as? NSNumber,
              let status = SCFrameStatus(rawValue: number.intValue), status == .complete || status == .idle else { return }
        let host = CMClockGetHostTimeClock()
        let stamp: CMTime
        if let clock = stream.synchronizationClock, sample.presentationTimeStamp.isNumeric {
            stamp = CMSyncConvertTime(sample.presentationTimeStamp, from: clock, to: host)
        } else if let units = array.first?[.displayTime] as? NSNumber, units.uint64Value > 0 {
            // ScreenCaptureKit supplies mach_absolute_time, not wall-clock seconds.
            stamp = CMClockMakeHostTimeFromSystemUnits(units.uint64Value)
        } else {
            stamp = .invalid
        }
        lock.withLock { evidence.noteHost(stamp, observed: CMClockGetTime(host), changed: status == .complete) }
    }
}

struct StudioRecordingDiagnostic: Sendable {
    enum Phase: String { case preparing, recording, stopping, finalizing, writerMetrics, fileIdentity, checkingMedia,
        streamEvidence, mediaStructure, shortTrack, pastStop, missingSamples, firstFrame, verified, publishing, saved, publishFailed,
        writerFailed, interrupted }
    var phase: Phase = .preparing
    var elapsed: Double?, writerSeconds: Double?, writerBytes: Int?, trackSeconds: Double?, lastEncodedEnd: Double?
    var frames = StudioFrameEvidence()
}

struct StudioFileAssessment: Sendable {
    let phase: StudioRecordingDiagnostic.Phase
    var seconds: Double?, sampleEnd: Double?
}
/// Reject both truncation and extra footage. Movie metadata alone cannot prove coverage.
enum StudioMediaCoverage {
    // Allow at most three 30 fps frames for output rounding, independent of recording length.
    static func withinStop(elapsed: Double, end: Double) -> Bool {
        elapsed.isFinite && elapsed > 0 && end.isFinite && end <= elapsed + 0.1
    }
    static func matchesDecoded(_ returned: CMTime, requested: CMTime) -> Bool {
        returned.isNumeric && requested.isNumeric && returned.epoch == 0 && requested.epoch == 0
            && requested >= .zero && CMTimeCompare(returned, requested) == 0
    }
    static func covers(elapsed: Double, start: Double, duration: Double) -> Bool {
        guard elapsed.isFinite, elapsed > 0, start.isFinite, duration.isFinite, duration > 0 else { return false }
        let tolerance = min(0.75, max(0.1, elapsed * 0.1))
        let end = start + duration
        return abs(start) <= tolerance && end >= max(0, elapsed - tolerance)
            && withinStop(elapsed: elapsed, end: end) && withinStop(elapsed: elapsed, end: duration)
    }
}

// Evaluate on the main actor immediately before starting, not just when the setup window opens.
struct StudioAdmission {
    var dictating = false, clipping = false, writing = false
    var checkingMicrophone = false, protectedInput = false
    var refusal: String? {
        if protectedInput { return "Leave protected input before recording." }
        if dictating { return "Finish dictation or delivery before recording." }
        if clipping { return "Finish the current clip before recording." }
        if writing { return "Finish opening Writing tools or stop command recording first." }
        if checkingMicrophone { return "Finish the microphone check before recording." }
        return nil
    }
}

@MainActor
final class StudioScreenEngine {
    enum Status: Equatable {
        case idle, choosing, ready, starting, recording, stopping, finalizing, cancelled
        case saved(URL), failed(String), needsAttention(String)
    }
    var isBusy: Bool { run != nil }
    var captureMayBeActive: Bool { run.map { !$0.decision.stopped } ?? false }
    private(set) var status: Status = .idle {
        didSet { onStatus?(status) }
    }
    private(set) var diagnostic = StudioRecordingDiagnostic() // in memory only; no path, pixels or title
    var onStatus: (@MainActor (Status) -> Void)?
    // Generic description only; no app names, window titles or display snapshots.
    var onSourceSelected: (@MainActor (String) -> Void)?
    private var selection: SCContentFilter?
    private var pickerProxy: StudioPickerRelay?
    private var oldPickerConfiguration: SCContentSharingPickerConfiguration?
    private var wasPickerActive = false
    private var currentPickerID: UUID?
    private var run: Run?
    private var watchdog: Task<Void, Never>?
    private var recordingLimit: Task<Void, Never>?
    private var startupTimer: Task<Void, Never>?
    private var verificationTask: Task<Void, Never>?
    private struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private final class Run {
        let id: UUID, outputURL: URL, storage: StudioStaging
        let delegate: StudioRunRelay, stream: SCStream, output: SCRecordingOutput
        let clock = StudioScreenClock()
        var driver = StudioStopDriver()
        var startedStream: Bool { driver.streamStarted }
        var startedWriter: Bool { driver.writerStarted }
        var decision = StudioStopDecision()
        var requestedStop: Bool { decision.intent != .none }
        var recordedBytes = 0, recordedSeconds = 0.0
        var submitted: CMTime?
        var verifying = false
        init(id: UUID, destination: URL, storage: StudioStaging,
             delegate: StudioRunRelay, stream: SCStream, output: SCRecordingOutput) {
            self.id = id; outputURL = destination; self.storage = storage
            self.delegate = delegate; self.stream = stream; self.output = output
        }
    }

    func chooseSource() {
        guard run == nil, status != .choosing else { return }
        releasePicker(); selection = nil
        let picker = SCContentSharingPicker.shared
        let id = UUID()
        let observer = StudioPickerRelay { [weak self] event in
            guard let self, self.currentPickerID == id, self.status == .choosing else { return }
            switch event {
            case .cancelled: self.cancelSetup()
            case .failed:
                self.releasePicker(); self.selection = nil
                self.status = .failed("The system picker could not open.")
            case .selected(let handoff):
                let filter = handoff.value
                guard filter.style == .display || filter.style == .window else {
                    self.cancelSetup(); return
                }
                self.selection = filter; self.status = .ready
                self.onSourceSelected?(filter.style == .window ? "Selected window" : "Selected display")
            }
        }
        // Native picker limits the selection to one source; never expand a missing
        // window into a display. Ownership is generation-scoped as picker callbacks
        // may arrive after cancellation or after a replacement picker is opened.
        let old = picker.defaultConfiguration
        oldPickerConfiguration = old; wasPickerActive = picker.isActive
        var config = old
        config.allowedPickerModes = [.singleWindow, .singleDisplay]
        config.allowsChangingSelectedContent = false
        picker.defaultConfiguration = config
        currentPickerID = id; pickerProxy = observer
        picker.add(observer); picker.isActive = true
        status = .choosing; picker.present()
    }

    func cancelSetup() {
        guard run == nil else { return } // do not silently cancel a recording
        releasePicker(); selection = nil; status = .idle
    }
    private func releasePicker() {
        guard let observer = pickerProxy else { return }
        let picker = SCContentSharingPicker.shared
        currentPickerID = nil; pickerProxy = nil; picker.remove(observer)
        if let old = oldPickerConfiguration { picker.defaultConfiguration = old }
        oldPickerConfiguration = nil
        picker.isActive = wasPickerActive
    }

    func start(destination: URL) {
        guard status == .ready, run == nil, let selection else { return }
        diagnostic = StudioRecordingDiagnostic()
        var createdStaging: StudioStaging?
        do {
            guard destination.isFileURL, destination.pathExtension.lowercased() == "mp4" else {
                throw Problem("Choose a new local MP4 file; existing files are not replaced.")
            }
            let parent = destination.deletingLastPathComponent()
            let volume = try parent.resourceValues(forKeys: [.volumeIsLocalKey, .volumeSupportsFileCloningKey])
            guard volume.volumeIsLocal == true, volume.volumeSupportsFileCloning == true else {
                throw Problem("Choose a local disk that supports safe file cloning, such as APFS.")
            }
            let capacity = try parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            guard (capacity.volumeAvailableCapacityForImportantUsage ?? 0) > 512 * 1024 * 1024 else {
                throw Problem("There is not enough free space to start recording.")
            }
            // No-overwrite publication from an owned private sibling directory;
            // local disks can still contain user-managed sync folders. Use a
            // non-synced local destination for recordings that must stay on-device.
            let id = UUID()
            let width = selection.contentRect.width * CGFloat(selection.pointPixelScale)
            let height = selection.contentRect.height * CGFloat(selection.pointPixelScale)
            guard width.isFinite, height.isFinite, width >= 2, height >= 2 else {
                throw Problem("The selected source is no longer available.")
            }
            // Bound encoder load, even dimensions; preserve aspect ratio.
            let scale = min(1, 1920 / max(width, height))
            let config = SCStreamConfiguration()
            config.width = max(2, Int(width * scale / 2) * 2)
            config.height = max(2, Int(height * scale / 2) * 2)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.queueDepth = 5
            config.capturesAudio = false; config.captureMicrophone = false
            let fileConfig = SCRecordingOutputConfiguration()
            guard fileConfig.availableVideoCodecTypes.contains(.h264),
                  fileConfig.availableOutputFileTypes.contains(.mp4) else {
                throw Problem("H.264 MP4 recording is unavailable.")
            }
            let storage = try StudioStaging(destination: destination, id: id)
            createdStaging = storage
            guard let movie = storage.movieURL else { throw Problem("The recording folder changed.") }
            fileConfig.outputURL = movie; fileConfig.videoCodecType = .h264; fileConfig.outputFileType = .mp4
            let delegate = StudioRunRelay { [weak self] event in self?.receive(event, id: id) }
            let stream = SCStream(filter: selection, configuration: config, delegate: delegate)
            let output = SCRecordingOutput(configuration: fileConfig, delegate: delegate)
            let r = Run(id: id, destination: destination, storage: storage,
                        delegate: delegate, stream: stream, output: output)
            try stream.addStreamOutput(r.clock, type: .screen, sampleHandlerQueue: r.clock.queue)
            try stream.addRecordingOutput(output)
            run = r; status = .starting
            monitorLimits(r)
            armStartupTimeout(r)
            r.submitted = CMClockGetTime(CMClockGetHostTimeClock())
            stream.startCapture { [weak self] error in
                let ok = error == nil
                Task { @MainActor in self?.streamDidStart(ok, id: id) }
            }
        } catch {
            createdStaging?.removeEmptyDirectory()
            self.selection = nil; releasePicker()
            status = .failed((error as? Problem)?.errorDescription ?? "Recording setup failed. No recording was published.")
        }
    }

    private func monitorLimits(_ r: Run) {
        recordingLimit?.cancel()
        let id = r.id
        recordingLimit = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, let current = self.run, current.id == id, !current.requestedStop else { return }
                do { _ = try current.storage.pinIfPresent() } catch {
                    current.decision.issue = "The recording folder changed."; self.stop(); return
                }
                let output = current.output
                let remaining = try? current.storage.directoryURL?.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                if output.recordedDuration.seconds >= 1800 || output.recordedFileSize >= 2 * 1024 * 1024 * 1024 ||
                    (remaining?.volumeAvailableCapacityForImportantUsage ?? 0) < 256 * 1024 * 1024 {
                    self.stop(); return
                }
            }
        }
    }

    private func armStartupTimeout(_ r: Run) {
        let id = r.id
        startupTimer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let r = self.run, r.id == id, !r.requestedStop,
                  !r.startedStream || !r.startedWriter else { return }
            r.decision.issue = "The recording did not start in time."
            self.cancelStart()
        }
    }
    private func markRecordingIfReady(_ r: Run) {
        guard r.startedStream, r.startedWriter, !r.requestedStop, r.decision.issue == nil else { return }
        diagnostic.phase = .recording
        startupTimer?.cancel(); startupTimer = nil; status = .recording
    }
    private func streamDidStart(_ ok: Bool, id: UUID) {
        guard let r = run, r.id == id else { return }
        if !ok {
            if r.driver.hasActivity {
                // A startup error does not erase affirmative writer activity.
                r.decision.issue = "The recording startup failed after media activity."
                r.decision.request(starting: true)
                if r.decision.stopped { tryFinish(r) }
                else { status = .stopping; requestStop(r) }
                return
            }
            r.decision.stopped = true
            if r.decision.intent == .cancel && !r.startedWriter {
                abandon(r, r.decision.issue ?? "Start cancelled.", cancelled: r.decision.issue == nil)
            } else { abandon(r, "Recording could not start. No recording was published.") }
            return
        }
        r.driver.streamStarted = true
        guard !r.decision.stopped else { return } // late acknowledgement of the already-stopped run
        if r.requestedStop { requestStop(r); return }
        markRecordingIfReady(r)
    }

    func cancelStart() {
        guard let r = run, status == .starting else { return }
        r.decision.request(starting: true)
        status = .stopping; requestStop(r)
    }

    func stop() {
        guard let r = run else { return }
        if status == .starting { cancelStart(); return }
        guard !r.decision.stopped else { return }
        diagnostic.phase = .stopping
        r.decision.request(starting: false) // cannot promote a cancelled start to Save
        status = .stopping; requestStop(r)
    }
    private func requestStop(_ r: Run) {
        startupTimer?.cancel(); startupTimer = nil
        armStopTimeout(r)
        guard let attempt = r.driver.next(stopped: r.decision.stopped) else { return }
        let id = r.id
        r.stream.stopCapture { [weak self] error in
            let ok = error == nil
            Task { @MainActor in
                guard let self, let r = self.run, r.id == id else { return }
                guard !r.decision.stopped else { return }
                switch r.driver.complete(attempt, success: ok) {
                case .confirmed: self.confirmStopped(r)
                case .unconfirmed:
                    self.status = .needsAttention("Stop was not confirmed. Retry Stop or use the macOS recording control.")
                case .awaitingStartup:
                    self.status = .needsAttention("Waiting for macOS to resolve startup. No file was published. Retry Stop if needed.")
                case .ignore: break
                }
            }
        }
    }
    private func confirmStopped(_ r: Run) {
        if !r.decision.stopped {
            r.decision.stopped = true
            // This is a NEW deadline for the writer and asset verifier after capture has ended.
            watchdog?.cancel(); watchdog = nil
            diagnostic.phase = .finalizing; status = .finalizing; armStopTimeout(r)
        }
        tryFinish(r)
    }
    private func receive(_ event: StudioRunEvent, id: UUID) {
        guard let r = run, r.id == id else { return }
        switch event {
        case .writerStarted:
            r.driver.writerStarted = true
            do { _ = try r.storage.pinIfPresent() }
            catch {
                r.decision.issue = "The recording file changed."; stop(); return
            }
            if r.requestedStop { requestStop(r) }
            else { markRecordingIfReady(r) }
        case .writerFinished(let bytes, let seconds):
            diagnostic.writerBytes = bytes; diagnostic.writerSeconds = seconds.isFinite ? seconds : nil
            r.decision.finished = true; r.recordedBytes = bytes; r.recordedSeconds = seconds
            if !r.requestedStop {
                r.decision.issue = "Recording ended outside Screen Studio."
                r.decision.request(starting: !r.startedStream); status = .stopping; requestStop(r)
            }
            tryFinish(r)
        case .writerFailed:
            diagnostic.phase = .writerFailed
            r.decision.issue = "The recording could not be finalized."; r.decision.writerFailed = true
            r.decision.request(starting: !r.startedStream)
            if !r.decision.stopped { status = .stopping; requestStop(r) }
            tryFinish(r)
        case .streamInterrupted:
            diagnostic.phase = .interrupted
            r.decision.issue = "The selected source stopped or its capture permission changed."
            r.decision.request(starting: !r.startedStream); confirmStopped(r)
        }
    }
    private func armStopTimeout(_ r: Run) {
        guard watchdog == nil else { return }
        let id = r.id
        watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let r = self.run, r.id == id else { return }
            self.watchdog = nil
            switch r.decision.deadline {
            case .stillCapturing:
                r.driver.timedOut()
                self.status = .needsAttention("macOS has not confirmed Stop. Retry Stop or use the macOS recording control.")
            case .leavePartial:
                self.abandon(r, "Capture stopped, but the video did not finish in time. Nothing was saved to your selected file.")
            }
        }
    }
    private func tryFinish(_ r: Run) {
        guard r.decision.stopped, r.decision.finished || r.decision.writerFailed else { return }
        if let issue = r.decision.issue { abandon(r, issue); return }
        if r.decision.intent == .cancel {
            do { _ = try r.storage.pinIfPresent(); r.storage.cleanKnownOutput(); reset(); status = .cancelled }
            catch { abandon(r, "Start cancelled; the staging file could not safely be removed.") }
            return
        }
        guard r.decision.canPublish, !r.verifying else { return }
        diagnostic.frames = r.clock.snapshot
        diagnostic.elapsed = r.decision.interval(submitted: r.submitted, frames: diagnostic.frames)
        diagnostic.phase = .writerMetrics
        guard let elapsed = diagnostic.elapsed, r.recordedBytes > 0, r.recordedSeconds.isFinite, r.recordedSeconds > 0 else {
            abandon(r, "The writer did not confirm complete media."); return
        }
        guard StudioMediaCoverage.withinStop(elapsed: elapsed, end: r.recordedSeconds) else {
            diagnostic.phase = .pastStop
            abandon(r, "The video timing did not match Stop. Nothing was published."); return
        }
        diagnostic.phase = .fileIdentity
        guard let (movie, version) = try? r.storage.verificationInput() else {
            abandon(r, "The recording file identity could not be verified."); return
        }
        diagnostic.phase = .checkingMedia
        let frames = diagnostic.frames
        r.verifying = true
        let id = r.id
        verificationTask = Task { @MainActor [weak self] in
            let result = (try? await Self.assess(movie, elapsed: elapsed, frames: frames)) ?? StudioFileAssessment(phase: .mediaStructure)
            guard !Task.isCancelled, let self, let active = self.run, active.id == id,
                  active.verifying, active.decision.canPublish, self.status == .finalizing else { return }
            self.diagnostic.phase = result.phase; self.diagnostic.trackSeconds = result.seconds
            self.diagnostic.lastEncodedEnd = result.sampleEnd
            guard result.phase == .verified else {
                self.abandon(active, "The complete recorded interval could not be verified. Nothing was published."); return
            }
            self.diagnostic.phase = .publishing
            do {
                try active.storage.publish(version)
                active.storage.cleanKnownOutput()
                self.reset(); self.diagnostic.phase = .saved; self.status = .saved(active.outputURL)
            } catch { self.diagnostic.phase = .publishFailed; self.abandon(active, "The verified video could not be safely published. No existing file was replaced.") }
        }
    }

    // Metadata-only tail read, bounded by a short time range, sample count and task cancellation.
    // Empty edit-list markers don't prove a frame exists at their timestamps.
    nonisolated static func assess(_ movie: URL, elapsed: Double, frames: StudioFrameEvidence) async throws -> StudioFileAssessment {
        guard movie.isFileURL, elapsed.isFinite, elapsed > 0 else { return .init(phase: .mediaStructure) }
        guard frames.changes > 0 else { return .init(phase: .streamEvidence) }
        let handle = try FileHandle(forReadingFrom: movie)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 12), header.count == 12,
              header[4..<8].elementsEqual("ftyp".utf8) else { return .init(phase: .mediaStructure) }
        let asset = AVURLAsset(url: movie, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        let playable = try await asset.load(.isPlayable)
        let seconds = try await asset.load(.duration).seconds
        let video = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
        guard playable, seconds.isFinite, seconds > 0, video.count == 1, let track = video.first, audio.isEmpty else {
            return .init(phase: .mediaStructure)
        }
        return try await assessVideo(asset, track: track, seconds: seconds, elapsed: elapsed, frames: frames)
    }

    /// Both callers have validated the allowed track set and asset container.
    /// A permitted AAC track never weakens the video endpoint requirements.
    nonisolated static func assessVideo(_ asset: AVURLAsset, track: AVAssetTrack, seconds: Double,
                                         elapsed: Double, frames: StudioFrameEvidence) async throws -> StudioFileAssessment {
        let range = try await track.load(.timeRange)
        guard StudioMediaCoverage.withinStop(elapsed: elapsed, end: seconds),
              StudioMediaCoverage.withinStop(elapsed: elapsed, end: range.end.seconds),
              StudioMediaCoverage.withinStop(elapsed: elapsed, end: range.duration.seconds) else {
            return .init(phase: .pastStop, seconds: seconds)
        }
        guard StudioMediaCoverage.covers(elapsed: elapsed, start: range.start.seconds, duration: range.duration.seconds) else {
            return .init(phase: .shortTrack, seconds: seconds)
        }
        let tolerance = min(0.75, max(0.1, elapsed * 0.1))
        // Every clip, including a static screen, must have a nonempty encoded sample
        // whose own presentation interval reaches Stop. An idle signal or edit-list endpoint
        // cannot stretch the file. A genuinely long held sample counts; a metadata marker cannot.
        var requests = [elapsed]
        if frames.checkpoints.count > 1 {
            requests.append(frames.checkpoints[frames.checkpoints.count / 2])
            requests.append(frames.lastChange)
        }
        var lastEnd: Double?
        var tailPTS: CMTime?
        for (index, target) in requests.enumerated() {
            try Task.checkCancellation()
            let reader = try AVAssetReader(asset: asset)
            let lower = max(0, target - 1)
            reader.timeRange = CMTimeRange(start: .init(seconds: lower, preferredTimescale: 600),
                                 duration: .init(seconds: 2, preferredTimescale: 600))
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return .init(phase: .mediaStructure, seconds: seconds) }
            reader.add(output)
            guard reader.startReading() else { return .init(phase: .mediaStructure, seconds: seconds) }
            defer { if reader.status == .reading { reader.cancelReading() } }
            var matched = false, count = 0
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation(); count += 1
                guard count <= 600 else { return .init(phase: .missingSamples, seconds: seconds, sampleEnd: lastEnd) }
                let start = sample.outputPresentationTimeStamp.seconds, dur = sample.outputDuration.seconds
                guard sample.numSamples > 0, sample.totalSampleSize > 0 else { continue }
                guard start.isFinite, dur.isFinite, dur >= 0 else {
                    return .init(phase: .missingSamples, seconds: seconds, sampleEnd: lastEnd)
                }
                guard StudioMediaCoverage.withinStop(elapsed: elapsed, end: start + dur) else {
                    return .init(phase: .pastStop, seconds: seconds, sampleEnd: start + dur)
                }
                if index == 0 {
                    lastEnd = max(lastEnd ?? 0, start + dur)
                    // Backed by actual encoded data, either a repeated frame or a legitimate dwell.
                    if start <= target + tolerance && start + dur >= target - tolerance {
                        // A clipped reader range can move the output timestamp of a long
                        // genuine dwell. Decode its actual backing sample, not the clip edge.
                        let time = sample.presentationTimeStamp
                        let end = (time + sample.duration).seconds
                        guard time.isNumeric, time.epoch == 0, time >= .zero, time.seconds <= target + tolerance,
                              end >= target - tolerance, StudioMediaCoverage.withinStop(elapsed: elapsed, end: end)
                        else { continue }
                        if tailPTS == nil || time > (tailPTS ?? .zero) { tailPTS = time }
                        matched = true
                    }
                } else if abs(start - target) <= tolerance {
                    // A later source change must have a corresponding later real sample, not a held frame.
                    matched = true
                }
            }
            guard reader.status == .completed, matched else {
                return .init(phase: .missingSamples, seconds: seconds, sampleEnd: lastEnd)
            }
        }
        try Task.checkCancellation()
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 48, height: 48)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        guard let tailPTS else { return .init(phase: .missingSamples, seconds: seconds, sampleEnd: lastEnd) }
        for probe in [range.start, tailPTS] {
            try Task.checkCancellation()
            let decoded = try await generator.image(at: probe)
            guard decoded.image.width > 0, decoded.image.height > 0,
                  StudioMediaCoverage.matchesDecoded(decoded.actualTime, requested: probe) else {
                return .init(phase: .firstFrame, seconds: seconds, sampleEnd: lastEnd)
            }
        }
        return .init(phase: .verified, seconds: seconds, sampleEnd: lastEnd)
    }

    private func abandon(_ r: Run, _ reason: String, cancelled: Bool = false) {
        // If the writer timed out it may still finish. Never delete its partial or claim Saved.
        let location = r.storage.recoveryDirectory
        if location == nil { r.storage.removeEmptyDirectory() }
        reset()
        if let location {
            status = .failed(reason + " A possible partial remains in " + location.path + ".")
        } else { status = cancelled ? .cancelled : .failed(reason) }
    }
    private func reset() {
        watchdog?.cancel(); watchdog = nil; startupTimer?.cancel(); startupTimer = nil
        verificationTask?.cancel(); verificationTask = nil; recordingLimit?.cancel(); recordingLimit = nil
        run = nil; selection = nil; releasePicker()
    }
}

// The SDK's Objective-C observers are not promised a main-actor callback queue.
// This box only transports an already-constructed system filter to MainActor;
// it is never mutated or read off that actor. No UI work from delegate queues.
final class StudioFilterHandoff: @unchecked Sendable {
    let value: SCContentFilter
    init(_ value: SCContentFilter) { self.value = value }
}
enum StudioPickerEvent: Sendable {
    case cancelled, failed, selected(StudioFilterHandoff)
}
final class StudioPickerRelay: NSObject, SCContentSharingPickerObserver {
    private let send: @MainActor @Sendable (StudioPickerEvent) -> Void
    init(_ send: @escaping @MainActor @Sendable (StudioPickerEvent) -> Void) { self.send = send }
    private func report(_ event: StudioPickerEvent) {
        let send = self.send; Task { @MainActor in send(event) }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        if stream == nil { report(.cancelled) }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        if stream == nil { report(.selected(StudioFilterHandoff(filter))) }
    }
    func contentSharingPickerStartDidFailWithError(_ error: any Error) { report(.failed) }
}

private enum StudioRunEvent: Sendable {
    case writerStarted, writerFinished(Int, Double), writerFailed, streamInterrupted
}
private final class StudioRunRelay: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {
    private let send: @MainActor @Sendable (StudioRunEvent) -> Void
    init(_ send: @escaping @MainActor @Sendable (StudioRunEvent) -> Void) { self.send = send }
    private func report(_ event: StudioRunEvent) {
        let send = self.send; Task { @MainActor in send(event) }
    }
    func recordingOutputDidStartRecording(_ output: SCRecordingOutput) { report(.writerStarted) }
    func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) {
        report(.writerFinished(output.recordedFileSize, output.recordedDuration.seconds))
    }
    func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: any Error) { report(.writerFailed) }
    func stream(_ stream: SCStream, didStopWithError error: any Error) { report(.streamInterrupted) }
}
