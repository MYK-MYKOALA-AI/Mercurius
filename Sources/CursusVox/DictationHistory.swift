import CursusCore
import Foundation

@MainActor final class DictationHistory {
    private let directory: URL
    nonisolated private static let file = "history.json"
    nonisolated private static let damaged = "history.damaged"
    nonisolated private static let limit = 32 * 1024 * 1024
    nonisolated private static let writeProblem = "History changes could not be saved. Check free space and folder access."
    private let writes = DispatchQueue(label: "Mercurius.history", qos: .utility)
    // Test seam for a pending disk write. Production uses the serial queue directly.
    var beforeAsyncWrite: (@Sendable () -> Void)?
    private var revision = 0
    // Failed writes keep the recovery prefix locked until a newer snapshot
    // succeeds, the row is intentionally removed, or the checkpoint expires.
    private var checkpoints: [UUID: RecordingSpool] = [:]
    private var readable = false
    private var pinnedIDs = Set<UUID>()
    private var recoveryNotice: String?
    private(set) var damagedExpiry: Date?
    private(set) var items: [DictationItem] = []
    private(set) var problem: String?

    private func loadItems(_ saved: [DictationItem]) {
        items = saved
        pinnedIDs = Set(saved.filter(\.pinned).map(\.id))
    }

    nonisolated static func permits(secure: Bool, app: String?, bundleID: String?) -> Bool {
        !secure && (app != nil || bundleID != nil)
            && !CaptureAdmission.isCredentialApplication(name: app, bundleID: bundleID)
    }

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("\(AppIdentity.current.id)/Dictations", isDirectory: true), now: Date = Date()) {
        self.directory = directory
        do {
            let folder = try Self.storage(directory)
            for name in folder.names() where name.hasPrefix(".") && name.hasSuffix(".tmp")
                && UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil {
                folder.remove(name)
            }
            if !folder.missing(Self.file) {
                guard folder.entry(Self.file)?.kind == .file else { throw SafeFolder.Problem.rejected }
                if let data = folder.read(Self.file, limit: Self.limit),
                   let saved = try? JSONDecoder().decode([DictationItem].self, from: data),
                   Set(saved.map(\.id)).count == saved.count,
                   saved.allSatisfy({ $0.text.utf8.count <= Policy.textLimit && !$0.text.isEmpty }) {
                    loadItems(saved)
                } else {
                    // Keep only one damaged copy. Rename preserves its original modification date.
                    guard folder.missing(Self.damaged) || folder.remove(Self.damaged),
                          folder.rename(Self.file, to: Self.damaged) else { throw SafeFolder.Problem.rejected }
                    recoveryNotice = "History was damaged. A new list has started. Clear history also removes the damaged copy."
                }
            }
            if let old = folder.entry(Self.damaged) {
                damagedExpiry = min(old.modified, now).addingTimeInterval(DictationItem.lifetime)
            }
            readable = true
            purge(now: now)
        } catch { problem = "Private history storage is unavailable." }
    }

    func takeRecoveryNotice() -> String? {
        defer { recoveryNotice = nil }
        return recoveryNotice
    }

    nonisolated private static func storage(_ directory: URL) throws -> SafeFolder {
        let folder = try SafeFolder.open(directory, followLink: false, create: true, mode: 0o700)
        try folder.excludeFromBackup()
        return folder
    }

    nonisolated private static func persist(_ next: [DictationItem], in directory: URL) -> Bool {
        do {
            let data = try JSONEncoder().encode(next)
            guard data.count <= limit else { throw SafeFolder.Problem.rejected }
            try storage(directory).replace(file, data: data)
            return true
        } catch { return false }
    }

    // Snapshot on main, encode and fsync on one serial writer. Only the latest
    // revision may report an error after a subsequent clear, pin or delete.
    private func enqueueWrite() {
        revision += 1
        writes.async { [weak self, directory, items, revision, beforeAsyncWrite, checkpoints] in
            beforeAsyncWrite?()
            let saved = Self.persist(items, in: directory)
            // Never carry a file lock into the queued UI callback. Shutdown
            // can drain this queue without another main actor turn.
            let retired = saved ? checkpoints.mapValues(\.id) : [:]
            if saved { for spool in checkpoints.values { spool.discard() } }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for (id, spoolID) in retired where self.checkpoints[id]?.id == spoolID {
                    self.checkpoints.removeValue(forKey: id)
                }
                guard self.revision == revision else { return }
                self.problem = saved ? nil : Self.writeProblem
            }
        }
    }
    func flush() { writes.sync {} }

    // User-initiated edits need a definitive result. Waiting behind queued
    // snapshots prevents a late write from resurrecting deleted text.
    private func save(_ next: [DictationItem]) -> Bool {
        guard readable else { return false }
        revision += 1
        guard writes.sync(execute: { Self.persist(next, in: directory) }) else {
            problem = Self.writeProblem
            return false
        }
        for spool in checkpoints.values { spool.discard() }
        checkpoints.removeAll()
        loadItems(next)
        problem = nil
        return true
    }

    @discardableResult func add(_ item: DictationItem, permitted: Bool, checkpoint: RecordingSpool? = nil) -> Bool {
        guard permitted else { checkpoint?.discard(); return false }
        guard readable, !item.text.isEmpty, item.text.utf8.count <= Policy.textLimit,
              !items.contains(where: { $0.id == item.id }) else {
            checkpoint?.releaseForRecovery()
            return false
        }
        checkpoints[item.id] = checkpoint
        items.append(item)
        if item.pinned { pinnedIDs.insert(item.id) }
        enqueueWrite()
        return true
    }

    // A successful retry retires the last copy of the audio. Confirm the
    // replacement text is durable before allowing the caller to discard it.
    func saveRecovery(_ item: DictationItem, permitted: Bool) -> Bool {
        guard permitted, !item.text.isEmpty, item.text.utf8.count <= Policy.textLimit,
              !items.contains(where: { $0.id == item.id }) else { return false }
        return save(items + [item])
    }

    func recordDestination(_ id: UUID, appName: String, permitted: Bool) {
        guard permitted, !appName.isEmpty, !CaptureAdmission.isCredentialApplication(name: appName),
              let i = items.lastIndex(where: { $0.id == id }), items[i].appName == nil else { return }
        items[i].appName = appName
        enqueueWrite()
    }

    func setPinned(_ id: UUID, _ pinned: Bool, now: Date = Date()) -> Bool {
        var next = items
        guard let i = next.firstIndex(where: { $0.id == id && $0.retained(at: now) }) else { return false }
        next[i].pinned = pinned
        return save(next.filter { $0.retained(at: now) })
    }
    func delete(_ id: UUID) -> Bool {
        checkpoints.removeValue(forKey: id)?.discard()
        return save(items.filter { $0.id != id })
    }
    func clearAll() -> Bool {
        for id in Array(checkpoints.keys) where !pinned(id) {
            checkpoints.removeValue(forKey: id)?.discard()
        }
        var kept = items
        DictationItem.clearAll(&kept)
        let cleared = save(kept)
        return discardDamaged() && cleared
    }

    private func discardDamaged() -> Bool {
        guard damagedExpiry != nil else { return true }
        guard let folder = try? Self.storage(directory),
              folder.missing(Self.damaged) || folder.remove(Self.damaged) else {
            problem = "The damaged history copy could not be removed."
            return false
        }
        damagedExpiry = nil
        recoveryNotice = nil
        return true
    }

    func purge(now: Date = Date()) {
        if let expiry = damagedExpiry, now >= expiry, !discardDamaged() {
            damagedExpiry = now.addingTimeInterval(60)
        }
        let kept = items.filter { $0.retained(at: now) }
        if kept.count != items.count, !save(kept) { loadItems(kept) }
    }
    func pinned(_ id: UUID) -> Bool { pinnedIDs.contains(id) }
}
