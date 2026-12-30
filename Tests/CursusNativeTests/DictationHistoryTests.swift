import CursusCore
import Foundation
import Testing
@testable import CursusVox

@MainActor @Test func privateHistorySurvivesRestartExpiresAndClearsExceptPins() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let now = Date()
    let store = DictationHistory(directory: folder, now: now)
    let one = DictationItem(text: "first", at: now)
    let two = DictationItem(text: "second", at: now)
    #expect(store.add(one, permitted: true))
    #expect(store.add(two, permitted: true))
    #expect(store.setPinned(two.id, true))
    let file = folder.appendingPathComponent("history.json")
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
    #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    let opened = DictationHistory(directory: folder, now: now.addingTimeInterval(604799))
    #expect(opened.items.count == 2)
    #expect(opened.pinned(two.id))
    opened.purge(now: now.addingTimeInterval(604800))
    #expect(opened.items.map(\.id) == [two.id])
    #expect(opened.add(one, permitted: true))
    #expect(opened.clearAll())
    let restored = DictationHistory(directory: folder, now: now)
    #expect(restored.items.map(\.id) == [two.id])
    #expect(restored.pinned(two.id))
    #expect(restored.delete(two.id))
    #expect(DictationHistory(directory: folder).items.isEmpty)
    try Data([0xff]).write(to: file)
    let damaged = DictationHistory(directory: folder)
    #expect(damaged.items.isEmpty)
    #expect(damaged.takeRecoveryNotice() != nil)
    #expect(damaged.takeRecoveryNotice() == nil)
    #expect(damaged.add(one, permitted: true))
    damaged.flush()
    #expect(DictationHistory(directory: folder).items == [one])
    #expect(damaged.clearAll())
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["history.json"])
}

@Test func credentialAppsAndSecureFieldsAlwaysRefuseHistory() {
    #expect(!DictationHistory.permits(secure: false, app: "Passwords", bundleID: "com.apple.Passwords"))
    #expect(!DictationHistory.permits(secure: true, app: "Notes", bundleID: "com.apple.Notes"))
    #expect(DictationHistory.permits(secure: false, app: "Notes", bundleID: "com.apple.Notes"))
}

@MainActor @Test func timeCorrectionCannotEraseNewerDictation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date()
    let item = DictationItem(text: "Calendar fixture", at: now)
    let store = DictationHistory(directory: directory)
    #expect(store.add(item, permitted: true))
    store.purge(now: now.addingTimeInterval(-3600))
    #expect(store.items == [item])
    store.flush()
    #expect(DictationHistory(directory: directory, now: now.addingTimeInterval(-3600)).items == [item])
}

@MainActor @Test func measureAddingToAWeekOfHistory() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date()
    let saved = (1...3000).map { DictationItem(text: String(repeating: "Generated example. ", count: 12), at: now.addingTimeInterval(-Double($0) * 180)) }
    let folder = try SafeFolder.open(directory, followLink: false, create: true, mode: 0o700)
    try folder.replace("history.json", data: JSONEncoder().encode(saved))
    let store = DictationHistory(directory: directory, now: now)
    var measurements: [Double] = []
    for _ in 0..<7 {
        let next = DictationItem(text: "Timing fixture", at: now)
        let start = ContinuousClock.now
        let added = store.add(next, permitted: true)
        let elapsed = start.duration(to: .now).components
        measurements.append(Double(elapsed.attoseconds) / 1e15 + Double(elapsed.seconds) * 1000)
        #expect(added)
    }
    print("HISTORY_ADD_MS median", measurements.sorted()[3], "max", measurements.max() ?? 0)
    #expect(store.items.count == 3007)
    store.flush()
    #expect(DictationHistory(directory: directory).items.count == 3007)
}

@MainActor @Test func damagedCopyExpiresAcrossRestartWithoutAnotherDictation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let folder = try SafeFolder.open(directory, followLink: false, create: true, mode: 0o700)
    try folder.replace("history.json", data: Data([0xff]))
    let now = Date()
    let store = DictationHistory(directory: directory, now: now)
    #expect(store.takeRecoveryNotice() != nil)
    let restored = DictationHistory(directory: directory, now: now.addingTimeInterval(600))
    #expect(restored.takeRecoveryNotice() == nil)
    #expect(folder.entry("history.damaged") != nil)
    restored.purge(now: now.addingTimeInterval(604800))
    #expect(folder.missing("history.damaged"))
}

@MainActor @Test func destinationNameRequiresPermissionAndLegacyRowsStillDecode() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let folder = try SafeFolder.open(directory, followLink: false, create: true, mode: 0o700)
    let id = UUID()
    let old = "[{\"id\":\"\(id)\",\"at\":0,\"pinned\":true,\"text\":\"Earlier fixture\"}]"
    try folder.replace("history.json", data: Data(old.utf8))
    let store = DictationHistory(directory: directory)
    #expect(store.items.first?.id == id && store.items.first?.appName == nil)
    let item = DictationItem(text: "Target fixture")
    #expect(store.add(item, permitted: true))
    store.recordDestination(item.id, appName: "Passwords", permitted: false)
    #expect(store.items.last?.appName == nil)
    store.recordDestination(item.id, appName: "Notes", permitted: true)
    store.flush()
    #expect(DictationHistory(directory: directory).items.last?.appName == "Notes")
    #expect(store.add(DictationItem(text: "Pending fixture"), permitted: true))
    #expect(store.clearAll())
    store.flush()
    #expect(DictationHistory(directory: directory).items.map(\.id) == [id])
}
