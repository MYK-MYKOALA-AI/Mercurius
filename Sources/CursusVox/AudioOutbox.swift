import Foundation
import CursusCore

// A recording whose transcription failed is kept so it can be retried instead
// of spoken again. Files live in a private
// cache folder (0700, files 0600), at most three, and are deleted after a
// successful retry or ten minutes. They are never logged or synced.
final class AudioOutbox: @unchecked Sendable {
    struct Item: Codable, Equatable { let id: UUID; let at: Date; let seconds: Double; var configuration: RecoveryConfiguration? = nil }
    static let lifetime: TimeInterval = 600
    static let keep = 3
    static let defaultDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("\(AppIdentity.current.id)/outbox", isDirectory: true)
    static let shared = AudioOutbox(directory: defaultDirectory)
    let directory: URL
    private let lock = NSLock()
    private var items: [Item] = []
    private let clock: @Sendable () -> ContinuousClock.Instant
    private var deadlines: [UUID: ContinuousClock.Instant] = [:]
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var lastProblem: String?
    var problem: String? { lock.withLock { lastProblem } }
    private func folder(create: Bool = false) -> SafeFolder? {
        do {
            let folder = try SafeFolder.open(directory, followLink: false, create: create, mode: 0o700)
            try folder.excludeFromBackup()
            return folder
        } catch SafeFolder.Problem.system(let code) where code == ENOENT && !create {
            return nil
        } catch {
            lastProblem = "Recording recovery storage is unavailable. Check free space and folder access."
            return nil
        }
    }

    private struct Manifest: Codable { var version = 1; var items: [Item] }
    init(directory: URL, now: Date = Date(),
         clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.directory = directory
        self.clock = clock
        let opened = clock()
        if let storage = folder(), storage.entry("index.json")?.kind == .file {
            if let data = storage.read("index.json", limit: 128 * 1024),
               let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.version == 1 {
                items = Array(manifest.items.filter { now.timeIntervalSince($0.at) >= 0 && now.timeIntervalSince($0.at) < Self.lifetime &&
                    storage.entry($0.id.uuidString + ".wav")?.kind == .file }.suffix(Self.keep))
            } else {
                // The index is unreadable. Recover the recordings from the files themselves: each is
                // named after its identity and its age is its own modification date, so it can still be
                // offered for retry. Files past the retention window are not recovered and the purge
                // below removes them, so a broken index can neither lose a recording nor strand one
                // past the ten-minute limit. The repaired index is persisted by that same purge.
                lastProblem = "A saved recording index could not be read; recordings were recovered from the files."
                items = Array(storage.entries().compactMap { entry -> Item? in
                    guard entry.kind == .file, entry.name.hasSuffix(".wav"), entry.size >= 44,
                          let id = UUID(uuidString: String(entry.name.dropLast(4))),
                          now.timeIntervalSince(entry.modified) >= 0,
                          now.timeIntervalSince(entry.modified) < Self.lifetime else { return nil }
                    return Item(id: id, at: entry.modified, seconds: Double(entry.size - 44) / 32_000, configuration: nil)
                }.suffix(Self.keep))
            }
        }
        for item in items { schedule(item, from: opened, age: now.timeIntervalSince(item.at)) }
        purge(now: now)
    }

    // The persisted date establishes remaining time on restart. ContinuousClock
    // includes sleep and cannot be extended by changing the system date.
    private func schedule(_ item: Item, from: ContinuousClock.Instant, age: TimeInterval) {
        let deadline = from + .seconds(Self.lifetime - age)
        deadlines[item.id] = deadline
        timers[item.id] = Task { [weak self] in
            do { try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous) }
            catch { return }
            self?.purge()
        }
    }

    deinit { for timer in timers.values { timer.cancel() } }

    private func persist() -> Bool {
        do {
            guard let storage = folder(create: true) else { return false }
            try storage.replace("index.json", data: JSONEncoder().encode(Manifest(items: items)))
            return true
        } catch { lastProblem = "Recording recovery index could not be saved. Check free space and folder access."; return false }
    }

    func save(_ wav: Data, now: Date = Date(), configuration: RecoveryConfiguration? = nil,
              checkpointID: UUID? = nil) -> Item? {
        lock.withLock {
            saveLocked(wav, id: checkpointID ?? UUID(), at: now, age: 0, configuration: configuration)
        }
    }

    private func saveLocked(_ wav: Data, id: UUID, at: Date, age: TimeInterval,
                            configuration: RecoveryConfiguration?) -> Item? {
        let started = clock()
        guard wav.count <= Policy.audioLimit, wav.count >= 44 else { return nil }
        lastProblem = nil
        guard let storage = folder(create: true) else { return nil }
        let item = Item(id: id, at: at, seconds: Double(wav.count - 44) / 32_000, configuration: configuration)
        do {
            _ = try storage.create(file(id).lastPathComponent, data: wav, modifiedAt: age > 0 ? at : nil)
        } catch {
            lastProblem = "Recording could not be retained for retry. Check free space and folder access."
            return nil
        }
        let previous = items
        items.append(item)
        if age > 0 { items.sort { $0.at < $1.at } }
        items = Array(items.suffix(Self.keep))
        guard persist() else { items = previous; remove(item.id); return nil }
        schedule(item, from: started, age: age)
        for old in previous where !items.contains(old) { remove(old.id) }
        return item
    }
    func list(now: Date = Date()) -> [Item] { snapshot(now: now).items }
    // Read both together. The purge timer can fire while Home is closed.
    func snapshot(now: Date = Date()) -> (items: [Item], nextExpiry: ContinuousClock.Instant?) {
        lock.withLock {
            purgeLocked(now)
            return (items, deadlines.values.min())
        }
    }
    // One admitted user retry per outbox. The in-memory token is independent
    // of the file timer. Explicit removal or a full purge revokes it.
    final class RetryAdmission: Sendable {
        let id: UUID
        fileprivate init(id: UUID) { self.id = id }
    }
    private weak var retry: RetryAdmission?

    func admitRetry(_ item: Item) -> (RetryAdmission, Data)? {
        lock.withLock {
            purgeLocked(Date())
            guard retry == nil, items.contains(where: { $0.id == item.id }),
                  let bytes = folder()?.read(file(item.id).lastPathComponent, limit: Policy.audioLimit)
            else { return nil }
            let admission = RetryAdmission(id: item.id)
            retry = admission
            return (admission, bytes)
        }
    }
    func authorizes(_ admission: RetryAdmission) -> Bool {
        lock.withLock { retry === admission }
    }

    // Serialize the durable history write with intentional delete/clear. Never
    // hold this lock while transcribing, polishing or touching the UI.
    func finishRetry(_ admission: RetryAdmission, save: () -> Bool) -> Bool? {
        lock.withLock {
            guard retry === admission else { return nil }
            defer { retry = nil }
            guard save() else { return false }
            if items.contains(where: { $0.id == admission.id }) {
                items.removeAll { $0.id == admission.id }
                remove(admission.id)
                _ = persist()
            }
            return true
        }
    }

    func data(_ item: Item, now: Date = Date()) -> Data? { lock.withLock {
        purgeLocked(now)
        guard items.contains(where: { $0.id == item.id }),
              let data = folder()?.read(file(item.id).lastPathComponent, limit: Policy.audioLimit) else { return nil }; return data
    } }
    func url(for item: Item) -> URL? { lock.withLock {
        purgeLocked(Date())
        guard items.contains(where: { $0.id == item.id }),
              let entry = folder()?.entry(file(item.id).lastPathComponent), entry.kind == .file,
              (44...Policy.audioLimit).contains(entry.size) else { return nil }
        return file(item.id)
    } }
    func discard(_ item: Item) {
        lock.withLock {
            if retry?.id == item.id { retry = nil }
            items.removeAll { $0.id == item.id }
            remove(item.id)
            _ = persist()
        }
    }
    // Also clears files left by an earlier run (crash or quit), which the list doesn't know about.
    func purge(now: Date = Date(), all: Bool = false) {
        lock.withLock {
            if all {
                retry = nil
                for timer in timers.values { timer.cancel() }
                timers.removeAll()
                deadlines.removeAll()
                items.removeAll()
            }
            purgeLocked(now)
            let known = Set(items.map { file($0.id).lastPathComponent })
            if let storage = folder() {
                for entry in storage.entries() where !known.contains(entry.name) && entry.name != "index.json" && entry.kind != .folder {
                    if !storage.remove(entry.name) { lastProblem = "Expired recording files could not be deleted. Check folder access." }
                }
                // A crash between persisting the index and retiring the spool
                // must not duplicate a recording or extend its original lifetime.
                RecordingSpool.recover(in: storage, now: now, clear: all) { id, modified, wav in
                    if items.contains(where: { $0.id == id }) { return true }
                    if items.count >= Self.keep, items.allSatisfy({ $0.at >= modified }) { return true }
                    return saveLocked(wav, id: id, at: modified, age: now.timeIntervalSince(modified),
                                      configuration: .recovered) != nil
                }
                if all, !storage.missing("index.json"), !storage.remove("index.json") {
                    lastProblem = "Recording recovery index could not be deleted. Check folder access."
                }
            }
            if !all && !items.isEmpty { _ = persist() }
        }
    }
    private func purgeLocked(_ now: Date) {
        let instant = clock()
        let expired = items.filter {
            instant >= (deadlines[$0.id] ?? instant) || now.timeIntervalSince($0.at) >= Self.lifetime
        }
        guard !expired.isEmpty else { return }
        for item in expired { remove(item.id) }
        items.removeAll { expired.contains($0) }
        _ = persist()
    }
    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".wav") }
    private func remove(_ id: UUID) {
        timers.removeValue(forKey: id)?.cancel()
        deadlines.removeValue(forKey: id)
        guard let storage = folder() else { return }
        let name = file(id).lastPathComponent
        if !storage.missing(name), !storage.remove(name) { lastProblem = "Expired recording could not be deleted. Check folder access." }
    }
}
