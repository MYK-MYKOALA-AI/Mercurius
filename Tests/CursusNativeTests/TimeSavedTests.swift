import Foundation
import Testing
@testable import CursusVox

@Test func timeSavedRoundsAtTheMinuteWithoutOverflow() {
    #expect(TimeSaved(words: 0).compact == "0m")
    #expect(TimeSaved(words: -1).compact == "0m")
    #expect(TimeSaved(words: 1).compact == "<1m")
    #expect(TimeSaved(words: 59).compact == "<1m")
    #expect(TimeSaved(words: 60).compact == "1m")
    #expect(TimeSaved(words: 89).compact == "1m")
    #expect(TimeSaved(words: 90).compact == "2m")
    #expect(TimeSaved(words: 3569).compact == "59m")
    #expect(TimeSaved(words: 3570).compact == "1h")
    #expect(TimeSaved(words: 3600).compact == "1h")
    #expect(TimeSaved(words: 40_319).compact == "11h 12m")
    #expect(TimeSaved(words: 2_100).compact == "35m")
    let maximum = TimeSaved(words: Int.max)
    #expect(maximum.hours == 2_562_047_788_015_215)
    #expect(maximum.minutes == 30)
}

@Test func spokenLabelsReadBothPeriodsWithoutAbbreviatingTime() {
    let totals = TotalsColumn(title: "All time", words: 40_319, cost: "$19.10 USD · Partial")
    #expect(totals.voiceLabel.contains("All time"))
    #expect(totals.voiceLabel.contains("11 hours 12 minutes"))
    #expect(totals.voiceLabel.contains("estimated time saved"))
    #expect(totals.voiceLabel.contains("Partial"))
    let today = TotalsColumn(title: "Today", words: 1, cost: "No USD records")
    #expect(today.voiceLabel.contains("Today, 1 word,"))
    #expect(today.voiceLabel.contains("less than a minute"))
}

@MainActor @Test func utcMidnightDoesNotResetSydneyEstimates() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    var sydney = utc
    sydney.timeZone = try #require(TimeZone(identifier: "Australia/Sydney"))
    let midnight = try #require(utc.date(from: DateComponents(year: 2026, month: 12, day: 30)))
    for calendar in [utc, sydney] {
        defaults.set(2_100, forKey: "spokenWordsToday")
        defaults.set(40_319, forKey: "spokenWordsAllTime")
        defaults.set(calendar == utc ? "2026-12-29" : "2026-12-30", forKey: "costDay")
        let words = SpokenTotals(defaults: defaults)
        let before = words.snapshot(at: midnight - 1, calendar: calendar)
        let after = words.snapshot(at: midnight, calendar: calendar)
        #expect(TimeSaved(words: before.today).compact == "35m")
        #expect(TimeSaved(words: after.today).compact == (calendar == utc ? "0m" : "35m"))
        #expect(TimeSaved(words: after.lifetime).compact == "11h 12m")
    }
}
