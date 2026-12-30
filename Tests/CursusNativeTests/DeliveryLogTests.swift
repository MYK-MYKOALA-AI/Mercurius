import Foundation
import Testing
import CursusCore
@testable import CursusVox

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("cursusvox-log-\(UUID().uuidString)")
}
private let record = DeliveryRecord(time: Date(timeIntervalSince1970: 0), engine: "on-device",
    speechModel: "apple-speech", speechMs: 2130, fallback: nil, cleanupModel: "apple-foundation-models",
    cleanupMs: 370, cleanupNote: nil, app: "com.tinyspeck.slackmacgap", classification: "normal",
    editable: true, outcome: "pasted", reason: nil)

@Test func ledgerKeepsLateFactsUntilCancellationSettles() {
    var ledger = RecordingLedger()
    ledger.register(1)
    #expect(ledger.finished(1, inFlight: true, failure: "cancelled") == nil)
    ledger.recognized(LocalSpeech.Facts(generation: 1, raw: "synthetic", engine: .apple, speechMillis: 1,
        fallback: nil, cleanup: nil, at: 0))
    let ready = ledger.delivered(inFlight: { _ in false })
    #expect(ready.count == 1)
    #expect(ready.first?.1.facts?.speechMillis == 1)
    #expect(ready.first?.1.attempted == false)
    #expect(ledger.delivered(inFlight: { _ in false }).isEmpty)
}

@Test func deliveryLogWritesOnePrivateLinePerRecordingWithoutText() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let log = DeliveryLog(directory: directory)
    log.append(record); log.append(record)
    let content = try String(contentsOf: log.file, encoding: .utf8)
    let lines = content.split(separator: "\n")
    #expect(lines.count == 2)
    let object = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
    #expect(object["engine"] as? String == "on-device")
    #expect(object["outcome"] as? String == "pasted")
    // The record type has no field that could carry transcript or field text.
    let keys = Set(object.keys)
    #expect(keys.isDisjoint(with: ["text", "raw", "cleaned", "transcript", "before"]))
    let mode = try FileManager.default.attributesOfItem(atPath: log.file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
}

@Test func deliveryLogRotatesAtOneMegabyte() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let log = DeliveryLog(directory: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: DeliveryLog.rotateAt).write(to: log.file)
    log.append(record)
    let rotated = log.file.appendingPathExtension("1")
    #expect(FileManager.default.fileExists(atPath: rotated.path))
    let fresh = try String(contentsOf: log.file, encoding: .utf8)
    #expect(fresh.split(separator: "\n").count == 1)
}

@Test func deliveryLogTightensLoosePermissionsOnExistingAndRotatedFiles() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let log = DeliveryLog(directory: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("{}\n".utf8).write(to: log.file)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: log.file.path)
    log.append(record)
    #expect(try FileManager.default.attributesOfItem(atPath: log.file.path)[.posixPermissions] as? Int == 0o600)
    try Data(repeating: 0x41, count: DeliveryLog.rotateAt).write(to: log.file)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: log.file.path)
    log.append(record)
    let rotated = log.file.appendingPathExtension("1")
    #expect(try FileManager.default.attributesOfItem(atPath: rotated.path)[.posixPermissions] as? Int == 0o600)
    #expect(try FileManager.default.attributesOfItem(atPath: log.file.path)[.posixPermissions] as? Int == 0o600)
}

@Test func recordingsThatNeverReachDeliveryAreLoggedAsDiscarded() {
    #expect(DeliveryRecord.discardReason(results: [], heard: .silence, failure: nil) == "no speech")
    #expect(DeliveryRecord.discardReason(results: [], heard: .speech, failure: nil) == "cancelled")
    #expect(DeliveryRecord.discardReason(results: [], heard: .nothing, failure: nil) == "stopped before a transcript")
    #expect(DeliveryRecord.discardReason(results: [], heard: .nothing, failure: "Microphone failed") == "Microphone failed")
    #expect(DeliveryRecord.discardReason(results: [.copied(attributableCounter: nil)], heard: .speech, failure: nil) == nil)
    #expect(DeliveryRecord.outcome([.copied(attributableCounter: 3), .pasteSent]) == "pasted")
    #expect(DeliveryRecord.outcome([.copied(attributableCounter: nil), .failed("x")]) == "copied")
    #expect(DeliveryRecord.outcome([.failed("x")]) == "failed")
}

@Test func everyRecordingIsLoggedExactlyOnce() {
    var tracker = RecordingLogTracker()
    #expect(tracker.settled() == nil)
    // Normal: start, settle, settle again.
    #expect(tracker.started(1) == nil)
    #expect(tracker.settled() == 1)
    #expect(tracker.settled() == nil)
    // The next recording starts before the last one settled on screen.
    #expect(tracker.started(2) == nil)
    #expect(tracker.started(3) == 2)
    // A start-up that fails synchronously is still logged when idle is seen.
    #expect(tracker.settled() == 3)
    #expect(tracker.started(4) == nil)
    #expect(tracker.started(5) == 4)
    #expect(tracker.settled() == 5)
}

@Test func ledgerWaitsForEachRecordingsOwnDeliveries() {
    var ledger = RecordingLedger()
    let context = Context(destination: nil)
    ledger.register(1); ledger.register(2)
    ledger.delivering(1, context: context, app: "a", facts: nil)
    ledger.record(1, .copied(attributableCounter: nil))
    // Recording 1 ends while its paste is still running: nothing logged yet.
    #expect(ledger.finished(1, inFlight: true) == nil)
    // Recording 2 runs meanwhile; its results never mix into recording 1.
    ledger.record(2, .failed("x"))
    #expect(ledger.delivered(inFlight: { $0 == 1 }).isEmpty)
    ledger.record(1, .pasteSent)
    let ready = ledger.delivered(inFlight: { _ in false })
    #expect(ready.map(\.0) == [1])
    #expect(ready.first?.1.results == [.copied(attributableCounter: nil), .pasteSent])
    #expect(ledger.finished(2, inFlight: false)?.results == [.failed("x")])
}

@Test func ledgerNeverReopensALoggedRecordingAndMarksRefusals() {
    var ledger = RecordingLedger()
    ledger.register(1)
    let facts = LocalSpeech.Facts(generation: 1, raw: "heard", engine: .apple, speechMillis: 1, fallback: nil,
                                  cleanup: nil, at: 0)
    ledger.delivering(1, context: Context(destination: nil, secureEventInput: true), app: nil, facts: facts)
    let entry = ledger.finished(1, inFlight: false)
    #expect(entry?.attempted == true)
    #expect(entry?.results.isEmpty == true)
    #expect(DeliveryRecord.outcome([]) == "refused")
    // Copy last for recording 1 later: no entry (and no transcript) is kept.
    ledger.delivering(1, context: Context(destination: nil), app: nil, facts: facts)
    ledger.record(1, .copied(attributableCounter: nil))
    #expect(ledger.finished(1, inFlight: false) == nil)
    #expect(ledger.delivered(inFlight: { _ in false }).isEmpty)
}

@Test func ledgerIgnoresRecordingsItWasNotToldAbout() {
    var ledger = RecordingLedger()
    for generation in UInt64(2)...40 { ledger.register(generation); _ = ledger.finished(generation, inFlight: false) }
    let facts = LocalSpeech.Facts(generation: 1, raw: "heard", engine: .apple, speechMillis: 1, fallback: nil,
                                  cleanup: nil, at: 0)
    ledger.delivering(1, context: Context(destination: nil), app: nil, facts: facts)
    ledger.record(1, .copied(attributableCounter: nil))
    #expect(ledger.finished(1, inFlight: false) == nil)
}

@Test func failureReasonSurvivesWhileTheLogWaitsForDelivery() {
    var ledger = RecordingLedger()
    ledger.register(7)
    ledger.delivering(7, context: Context(destination: nil), app: nil, facts: nil)
    #expect(ledger.finished(7, inFlight: true, failure: "Microphone disconnected") == nil)
    let ready = ledger.delivered(inFlight: { _ in false })
    #expect(ready.first?.1.failure == "Microphone disconnected")
}
