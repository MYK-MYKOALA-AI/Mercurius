import AVFoundation
import CursusCore
import Foundation
import Testing
@testable import CursusVox

private struct SpoolFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var folder: URL { root.appendingPathComponent("in-progress") }
    var files: [URL] { (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] }
    func remove() { try? FileManager.default.removeItem(at: root) }

    func record(seconds: Int, spool: RecordingSpool) throws -> AudioAccumulator {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                channels: 1, interleaved: true))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        input.frameLength = 16_000
        let capture = try AudioAccumulator(source: format, budget: AudioBudget(), spool: spool)
        for second in 1...seconds {
            input.int16ChannelData?[0].update(repeating: Int16(second), count: 16_000)
            capture.append(input)
        }
        return capture
    }

    // Simulate loss of all process-owned handles without calling seal or cancel.
    func interrupt(seconds: Int) throws -> URL {
        let spool = RecordingSpool(outboxDirectory: root)
        let capture = try record(seconds: seconds, spool: spool)
        spool.flush()
        #expect(capture.error == nil)
        return try #require(files.first { $0.lastPathComponent == spool.name })
    }
}

@MainActor @Test func nineMinuteCrashRecoversOnceAndExpiresFromLastWrite() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let file = try fixture.interrupt(seconds: 540)
    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attrs[.posixPermissions] as? Int == 0o600)
    #expect(try FileManager.default.attributesOfItem(atPath: fixture.folder.path)[.posixPermissions] as? Int == 0o700)
    #expect(try fixture.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    let stopped = try #require(attrs[.modificationDate] as? Date)
    let now = stopped.addingTimeInterval(300)
    let box = AudioOutbox(directory: fixture.root, now: now)
    let saved = try #require(box.list(now: now).first)
    #expect(saved.seconds == 540)
    #expect(abs(saved.at.timeIntervalSince(stopped)) < 0.001)
    #expect(saved.configuration?.engine == .local)
    let batch = try LocalFileRetry.batch(#require(box.data(saved, now: now)))
    let buffer = batch.input.buffer
    defer { withExtendedLifetime(buffer) {} }
    let pcm = try #require(buffer.int16ChannelData?[0])
    for second in 0..<540 { #expect(pcm[second * 16_000] == Int16(second + 1)) }
    #expect(fixture.files.isEmpty)
    let again = AudioOutbox(directory: fixture.root, now: now)
    let list = HomePanel()
    list.showRecordings(box.snapshot(now: now).items)
    list.showRecordings(again.snapshot(now: now).items)
    #expect(list.failed == [saved])
    var retry: [UUID] = []
    list.retry = { retry.append($0.id) }
    list.retry(try #require(list.failed.first))
    #expect(retry == [saved.id])
    #expect(again.list(now: stopped.addingTimeInterval(599)) == [saved])
    #expect(again.list(now: stopped.addingTimeInterval(601)).isEmpty)
}

@Test func incompleteFinalChunkAndStaleSpools() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let file = try fixture.interrupt(seconds: 20)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 15 * 32_000 + 80_001)
    try handle.close()
    let expired = try fixture.interrupt(seconds: 10)
    let now = Date()
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-601)], ofItemAtPath: expired.path)
    let box = AudioOutbox(directory: fixture.root, now: now)
    #expect(box.list(now: now).map(\.seconds) == [15])
    #expect(fixture.files.isEmpty)
}

@Test(arguments: [false, true]) func liveSpoolIsExclusiveAndHandoffOrCancelErasesIt(cancel: Bool) throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let spool = RecordingSpool(outboxDirectory: fixture.root)
    let capture = try fixture.record(seconds: 10, spool: spool)
    spool.flush()
    #expect(fixture.files.count == 1)
    let second = AudioOutbox(directory: fixture.root)
    #expect(second.list().isEmpty)
    second.purge(now: Date().addingTimeInterval(700))
    #expect(fixture.files.count == 1)
    if cancel {
        capture.cancel()
    } else {
        let batch = try capture.seal()
        #expect(batch.frames == 160_000)
        #expect(fixture.files.count == 1)
        batch.checkpoint?.discard()
    }
    #expect(fixture.files.isEmpty)
    #expect(AudioOutbox(directory: fixture.root).list().isEmpty)
}

@Test func diskFullCannotCreateAHoleInCrashRecovery() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    do {
        let spool = RecordingSpool(outboxDirectory: fixture.root) { fd, data, offset in
            if offset == 160_000 { return false }
            return data.withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, off_t(offset)) == $0.count }
        }
        let capture = try fixture.record(seconds: 20, spool: spool)
        spool.flush()
        #expect(capture.error == nil)
    }
    #expect(AudioOutbox(directory: fixture.root).list().map(\.seconds) == [5])
}

@Test func blockedWriterDoesNotBlockCapture() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let ready = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let spool = RecordingSpool(outboxDirectory: fixture.root) { _, _, _ in
        ready.signal()
        _ = release.wait(timeout: .now() + 3)
        return false
    }
    let capture = try fixture.record(seconds: 5, spool: spool)
    try #require(ready.wait(timeout: .now() + 2) == .success)
    let began = ContinuousClock.now
    let input = try #require(AVAudioPCMBuffer(pcmFormat: AVAudioFormat(commonFormat: .pcmFormatInt16,
        sampleRate: 16_000, channels: 1, interleaved: true)!, frameCapacity: 16_000))
    input.frameLength = 16_000
    input.int16ChannelData?[0].update(repeating: 42, count: 16_000)
    for _ in 0..<6 { capture.append(input) }
    let elapsed = began.duration(to: .now)
    release.signal()
    #expect(elapsed < .seconds(1))
    #expect(try capture.seal().frames == 11 * 16_000)
    #expect(fixture.files.isEmpty)
}

@Test func interruptedImportDoesNotDuplicateOrRenewRecovery() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let original = try fixture.interrupt(seconds: 10)
    let pcm = try Data(contentsOf: original)
    let now = Date()
    let old = now.addingTimeInterval(-500)
    try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: original.path)
    let recovered = AudioOutbox(directory: fixture.root, now: now)
    let saved = try #require(recovered.list(now: now).first)
    // Simulate termination after the index commit but before unlink.
    try pcm.write(to: original)
    let restarted = AudioOutbox(directory: fixture.root, now: now.addingTimeInterval(1))
    #expect(restarted.list(now: now) == [saved])
    #expect(fixture.files.isEmpty)
    try Data([0xff]).write(to: fixture.root.appendingPathComponent("index.json"))
    let damaged = AudioOutbox(directory: fixture.root, now: now.addingTimeInterval(2))
    #expect(damaged.list(now: now.addingTimeInterval(99)).count == 1)
    #expect(damaged.list(now: now.addingTimeInterval(101)).isEmpty)
}

@Test func crashAfterKeyUpBeforeRecognitionRetainsCheckpoint() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    do {
        let spool = RecordingSpool(outboxDirectory: fixture.root)
        let capture = try fixture.record(seconds: 15, spool: spool)
        let batch = try capture.seal()
        #expect(batch.frames == 240_000)
        #expect(fixture.files.count == 1)
        #expect(AudioOutbox(directory: fixture.root).list().isEmpty)
    }
    #expect(AudioOutbox(directory: fixture.root).list().map(\.seconds) == [15])
}

@Test func failedSealKeepsCompleteBlocks() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    do {
        let spool = RecordingSpool(outboxDirectory: fixture.root)
        let capture = try fixture.record(seconds: 12, spool: spool)
        spool.flush()
        // Simulate a torn read in the second block during finalization.
        let handle = try FileHandle(forWritingTo: #require(fixture.files.first))
        try handle.truncate(atOffset: 160_001)
        try handle.close()
        #expect(throws: AudioFailure.self) { try capture.seal() }
    }
    #expect(AudioOutbox(directory: fixture.root).list().map(\.seconds) == [5])
}

@MainActor @Test func failedWAVSaveStillAllowsRecoveryOnRestart() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let outbox = AudioOutbox(directory: fixture.root)
    let speech = LocalSpeech(recoveryOutbox: outbox)
    defer { speech.shutdown() }
    do {
        let spool = RecordingSpool(outboxDirectory: fixture.root)
        let capture = try fixture.record(seconds: 10, spool: spool)
        let batch = try capture.seal()
        let blocked = fixture.root.appendingPathComponent("index.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        #expect(!speech.retainFailedAudio(batch))
        #expect(!speech.recordingSave.canRetry)
        try FileManager.default.removeItem(at: blocked)
    }
    #expect(AudioOutbox(directory: fixture.root).list().map(\.seconds) == [10])
}

@MainActor @Test func historyRetiresAudioOnlyAfterTheWriteCompletes() throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let historyURL = fixture.root.appendingPathComponent("history")
    let history = DictationHistory(directory: historyURL)
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    history.beforeAsyncWrite = {
        entered.signal()
        _ = release.wait(timeout: .now() + 3)
    }
    let spool = RecordingSpool(outboxDirectory: fixture.root)
    let capture = try fixture.record(seconds: 10, spool: spool)
    let batch = try capture.seal()
    let item = DictationItem(text: "History handoff fixture")
    #expect(history.add(item, permitted: true, checkpoint: batch.checkpoint))
    try #require(entered.wait(timeout: .now() + 2) == .success)
    #expect(fixture.files.count == 1)
    #expect(AudioOutbox(directory: fixture.root).list().isEmpty)
    release.signal()
    history.flush()
    #expect(fixture.files.isEmpty)
    #expect(DictationHistory(directory: historyURL).items == [item])
}

@MainActor @Test(arguments: ["restart", "clear", "delete"])
func failedHistoryWriteProtectsTheCheckpointAndRespectsDeletion(action: String) throws {
    let fixture = SpoolFixture()
    defer { fixture.remove() }
    let historyURL = fixture.root.appendingPathComponent("history")
    do {
        let history = DictationHistory(directory: historyURL)
        let spool = RecordingSpool(outboxDirectory: fixture.root)
        let capture = try fixture.record(seconds: 10, spool: spool)
        let batch = try capture.seal()
        let blocker = historyURL.appendingPathComponent("history.json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let item = DictationItem(text: "Unwritten fixture")
        #expect(history.add(item, permitted: true, checkpoint: batch.checkpoint))
        history.flush()
        #expect(fixture.files.count == 1)
        try FileManager.default.removeItem(at: blocker)
        if action == "delete" { #expect(history.delete(item.id)) }
        if action == "clear" { #expect(history.clearAll()) }
    }
    let box = AudioOutbox(directory: fixture.root)
    #expect(box.list().count == (action == "restart" ? 1 : 0))
}

@MainActor @Test(arguments: ["expiry", "delete", "clear"])
func checkpointRetryRespectsIntentAcrossExpiry(action: String) async throws {
    let fixture = SpoolFixture()
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite); fixture.remove() }
    let box = AudioOutbox(directory: fixture.root)
    let speech = LocalSpeech(microphoneStatus: { .authorized }, speechStatus: { .authorized }, recoveryOutbox: box)
    defer { speech.shutdown() }
    let spool = RecordingSpool(outboxDirectory: fixture.root)
    let capture = try fixture.record(seconds: 10, spool: spool)
    let batch = try capture.seal()
    let checkpoint = try #require(batch.checkpoint)
    try #require(speech.retainFailedAudio(batch))
    let item = try #require(box.list().first)
    #expect(item.id == checkpoint.id && fixture.files.isEmpty)
    let words = SpokenTotals(defaults: defaults)
    let directory = fixture.root.appendingPathComponent("history")
    let history = DictationHistory(directory: directory)
    speech.retryLocal = { data in
        #expect((try? LocalFileRetry.batch(data).frames) == 160_000)
        box.purge(now: item.at + 601)
        #expect(box.list().isEmpty)
        return ("Move the review", "en_AU")
    }
    speech.cleanup = { text, _, context in
        #expect(context.language == "en_AU")
        if action == "delete" { box.discard(item) }
        if action == "clear" { box.purge(all: true) }
        return CleanupOutcome(text: text, model: nil, millis: 0, note: nil)
    }
    let outcome = await speech.recover(item, outbox: box, history: history,
                                       words: words, context: .init(), permitted: { true })
    #expect(outcome == (action == "expiry" ? .saved : .cancelled))
    let reopened = DictationHistory(directory: directory)
    #expect(reopened.items.count == (action == "expiry" ? 1 : 0))
    #expect(words.snapshot().lifetime == 0)
    if let row = reopened.items.first {
        words.copied(row.id); words.copied(row.id)
        #expect(words.snapshot().lifetime == 3)
    }
    #expect(AudioOutbox(directory: fixture.root).list().isEmpty)
}
