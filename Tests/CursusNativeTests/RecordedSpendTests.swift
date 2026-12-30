import Foundation
import Testing
@testable import CursusVox

private func usageFile(in directory: URL, events: String, version: Int = 1) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("usage.json")
    let json = """
        {"version":\(version),"startedAt":0,"events":[\(events)]}
        """
    try Data(json.utf8).write(to: url)
    return url
}

@Test func historicSpendReadsRemainingEventsOnceWithoutChangingTheFile() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let date = Date(timeIntervalSinceReferenceDate: 20_000_000)
    let day = try #require(Calendar.current.dateInterval(of: .day, for: date))
    let start = Int(day.start.timeIntervalSinceReferenceDate)
    let id = UUID()
    let url = try usageFile(in: dir, events: """
        {"id":"\(id)","timestamp":\(start),"unit":"usd","charge":98},
        {"id":"\(id)","timestamp":\(start),"unit":"usd","charge":0.12345},
        {"id":"\(UUID())","timestamp":10,"unit":"usd","charge":1.75,"operation":"migration"},
        {"id":"\(UUID())","timestamp":\(start-1),"unit":"usd","charge":null},
        {"id":"\(UUID())","timestamp":\(start),"unit":"credits","charge":31},
        {"id":"\(UUID())","timestamp":\(start),"unit":"credits"},
        {"id":"\(UUID())","timestamp":\(start),"unit":"usd","charge":-5},
        {"id":"\(UUID())","timestamp":\(start),"unit":"usd","charge":"unknown"},
        {"timestamp":4,"unit":"usd","charge":99}
        """)
    let original = try Data(contentsOf: url)
    let value = await RecordedSpend.load(directory: dir, day: day)
    #expect(value.status == .available)
    #expect(value.today.usd == Decimal(string: "0.12345"))
    #expect(value.lifetime.usd == Decimal(string: "1.87345"))
    #expect(value.today.unpriced == 2 && value.lifetime.unpriced == 3)
    #expect(value.today.credits == 31 && value.lifetime.credits == 31)
    #expect(value.today.unknownCredits == 1)
    #expect(value.earliest == Date(timeIntervalSinceReferenceDate: 10))
    #expect(value.invalid == 1 && value.lifetime.migrated)
    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["usage.json"])
}

@Test func missingDamagedOversizedAndLinkedUsageStayUntouched() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let day = try #require(Calendar.current.dateInterval(of: .day, for: Date()))
    #expect(await RecordedSpend.load(directory: dir, day: day).status == .missing)
    #expect(!FileManager.default.fileExists(atPath: dir.path))
    let url = try usageFile(in: dir, events: "", version: 2)
    #expect(await RecordedSpend.load(directory: dir, day: day).status == .unavailable)
    let malformed = Data("damaged".utf8)
    try malformed.write(to: url)
    #expect(await RecordedSpend.load(directory: dir, day: day).status == .unavailable)
    #expect(try Data(contentsOf: url) == malformed)
    let file = try FileHandle(forWritingTo: url)
    try file.truncate(atOffset: UInt64(RecordedSpend.byteLimit + 1))
    try file.close()
    #expect(await RecordedSpend.load(directory: dir, day: day).status == .unavailable)
    try FileManager.default.removeItem(at: url)
    let original = dir.appendingPathComponent("original.json")
    try Data(#"{"version":1,"events":[]}"#.utf8).write(to: original)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
    #expect(await RecordedSpend.load(directory: dir, day: day).status == .unavailable)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == original.path)
}

@MainActor @Test func openPanelRollsBothPeriodsAtMidnightWithoutReadingOnPoll() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Australia/Sydney"))
    let midnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 5)))
    let timestamp = Int(midnight.timeIntervalSinceReferenceDate)
    defaults.set(95, forKey: "spokenWordsToday")
    defaults.set("2026-10-04", forKey: "costDay")
    defaults.set(999.0, forKey: "costToday")
    let file = try usageFile(in: dir, events: """
        {"id":"\(UUID())","timestamp":\(timestamp-1),"charge":1.25,"unit":"usd"},
        {"id":"\(UUID())","timestamp":\(timestamp),"charge":0.00001,"unit":"usd"}
        """)
    let stats = HomeTotals()
    let words = SpokenTotals(defaults: defaults)
    stats.refresh(words: words, directory: dir, now: midnight - 1, calendar: calendar)
    await stats.settled()
    #expect(stats.counts == .init(lifetime: 95, today: 95))
    #expect(stats.spend.today.usd == Decimal(string: "1.25"))
    let original = try Data(contentsOf: file)
    try Data("changed".utf8).write(to: file)
    for _ in 0..<1000 {
        stats.checkDay(words: words, directory: dir, now: midnight - 1, calendar: calendar)
    }
    await stats.settled()
    #expect(stats.spend.today.usd == Decimal(string: "1.25"))
    try original.write(to: file)
    stats.checkDay(words: words, directory: dir, now: midnight, calendar: calendar)
    await stats.settled()
    #expect(stats.counts == .init(lifetime: 95, today: 0))
    #expect(stats.spend.today.usd == Decimal(string: "0.00001"))
    #expect(stats.spend.lifetime.usd == Decimal(string: "1.25001"))
    #expect(stats.spend.label(today: true).contains("<$0.0001"))
    #expect(stats.spend.label(today: false).contains("Partial"))
    #expect(defaults.double(forKey: "costToday") == 999.0)
}

@Test func absentAndUnpricedSpendNeverClaimsZeroHistoricalCost() {
    for status in [RecordedSpend.Status.missing, .unavailable, .available] {
        var value = RecordedSpend(status: status)
        value.lifetime.unpriced = 3
        #expect(!value.label(today: false).contains("$0"))
    }
}
