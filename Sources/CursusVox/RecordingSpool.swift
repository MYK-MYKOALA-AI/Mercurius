import CursusCore
import Foundation

// The callback only enqueues owned blocks. The serial writer holds the exclusive
// file lock from creation through removal. Process death releases it automatically.
final class RecordingSpool: @unchecked Sendable {
    static let blockFrames = 5 * 16_000
    static let blockBytes = blockFrames * 2
    private static let subfolder = "in-progress"
    let id = UUID()
    var name: String { id.uuidString + ".pcm" }
    private var expiry: Task<Void, Never>?
    private let queue = DispatchQueue(label: "Mercurius.recording-spool", qos: .userInitiated)
    private let outboxDirectory: URL?
    private var folder: SafeFolder?
    private var fd: Int32 = -1
    private var fallback: [Int: (Data, AudioLease)] = [:]
    private let writeChunk: @Sendable (Int32, Data, Int) -> Bool

    // No outbox for command audio, diagnostics or a standalone accumulator.
    init(outboxDirectory: URL? = nil,
         writeChunk: @escaping @Sendable (Int32, Data, Int) -> Bool = RecordingSpool.write) {
        self.outboxDirectory = outboxDirectory
        self.writeChunk = writeChunk
    }
    deinit {
        expiry?.cancel()
        if fd >= 0 { close(fd) }
    }

    private static func write(_ fd: Int32, _ data: Data, _ offset: Int) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            return pwrite(fd, base, bytes.count, off_t(offset)) == bytes.count
        }
    }

    private func openPrivateFile() {
        guard let outboxDirectory else { return }
        do {
            let root = try SafeFolder.open(outboxDirectory, followLink: false, create: true, mode: 0o700)
            try root.excludeFromBackup()
            let directory = try root.folder(Self.subfolder, create: true)
            guard fchmod(directory.fd, 0o700) == 0 else { return }
            try directory.excludeFromBackup()
            let flags = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
            fd = openat(directory.fd, name, flags, 0o600)
            if fd >= 0 { folder = directory }
        } catch { return }
    }

    func append(_ data: Data, lease: AudioLease, offset: Int) {
        queue.async { [self] in
            if offset == 0 { openPrivateFile() }
            // Never write beyond a failed block. A crash must leave a contiguous
            // prefix, never a hole followed by apparently successful speech.
            if !fallback.isEmpty || fd < 0 || !writeChunk(fd, data, offset) || fsync(fd) != 0 {
                fallback[offset] = (data, lease)
            }
        }
    }

    func flush() { queue.sync {} }

    // Once the contiguous batch exists we only need the recoverable prefix.
    // A failed history write must not keep a locked checkpoint indefinitely.
    func checkpoint() -> RecordingSpool? {
        queue.sync {
            fallback.removeAll()
            guard fd >= 0, let entry = folder?.entry(name), entry.size >= Self.blockBytes else {
                finish(remove: true)
                return nil
            }
            let remaining = max(0, AudioOutbox.lifetime - max(0, Date().timeIntervalSince(entry.modified)))
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(remaining), clock: .continuous) }
                catch { return }
                self?.discard()
            }
            return self
        }
    }

    func discard() { queue.sync { finish(remove: true) } }
    func releaseForRecovery() { queue.sync { finish(remove: false) } }

    private func finish(remove: Bool) {
        expiry?.cancel()
        expiry = nil
        if fd >= 0 {
            if remove { folder?.removeIfSame(name, as: fd) }
            close(fd)
            fd = -1
            folder = nil
        }
        fallback.removeAll()
    }

    private static func readAll(_ fd: Int32, into target: UnsafeMutableRawPointer,
                                bytes: Int, offset: Int) -> Bool {
        var read = 0
        while read < bytes {
            let count = pread(fd, target.advanced(by: read), bytes - read, off_t(offset + read))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            read += count
        }
        return true
    }

    func restore(into target: UnsafeMutableRawPointer, bytes: Int) throws {
        try queue.sync {
            for offset in stride(from: 0, to: bytes, by: Self.blockBytes) {
                let out = target.advanced(by: offset)
                if let (data, _) = fallback[offset] {
                    guard data.count == Self.blockBytes else { throw AudioFailure.conversion }
                    data.copyBytes(to: out.assumingMemoryBound(to: UInt8.self), count: data.count)
                } else {
                    guard fd >= 0, Self.readAll(fd, into: out, bytes: Self.blockBytes, offset: offset) else {
                        throw AudioFailure.conversion
                    }
                }
            }
        }
    }

    // Never wait for or remove a live recording, including during a purge.
    // Only whole, synced-size PCM blocks can enter the normal retry store.
    static func recover(in root: SafeFolder, now: Date, clear: Bool,
                        consume: (UUID, Date, Data) -> Bool) {
        guard let directory = try? root.folder(subfolder, create: false) else { return }
        for file in directory.entries().sorted(by: { $0.modified < $1.modified }) {
            guard file.kind == .file, file.name.hasSuffix(".pcm"),
                  let id = UUID(uuidString: String(file.name.dropLast(4))) else { continue }
            let fd = openat(directory.fd, file.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_size >= 0 else { continue }
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                + Double(info.st_mtimespec.tv_nsec) / 1e9)
            let age = now.timeIntervalSince(modified)
            let bytes = Int(info.st_size) / blockBytes * blockBytes
            guard !clear, age >= 0, age < AudioOutbox.lifetime, bytes > 0, info.st_size <= Policy.audioLimit - 44 else {
                directory.removeIfSame(file.name, as: fd)
                continue
            }
            var wav = NativeAudio.wavHeader(byteCount: bytes)
            wav.count = bytes + 44
            let read = wav.withUnsafeMutableBytes { buffer in
                readAll(fd, into: buffer.baseAddress!.advanced(by: 44), bytes: bytes, offset: 0)
            }
            if read, consume(id, modified, wav) {
                directory.removeIfSame(file.name, as: fd)
            }
        }
    }
}
