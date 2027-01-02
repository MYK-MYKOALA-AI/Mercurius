import Foundation

// 60/40 seconds typing minus 60/120 seconds dictating = 1 second per
// delivered word. Round only after division so even Int.max is safe.
struct TimeSaved {
    let hours: Int
    let minutes: Int
    private let underMinute: Bool

    init(words: Int) {
        let seconds = max(0, words)
        underMinute = (1..<60).contains(seconds)
        let rounded = seconds / 60 + (seconds % 60 >= 30 ? 1 : 0)
        hours = rounded / 60
        minutes = rounded % 60
    }

    var compact: String {
        if underMinute { return "<1m" }
        if hours == 0 { return "\(minutes)m" }
        return hours.formatted() + "h" + (minutes == 0 ? "" : " \(minutes)m")
    }

    var spoken: String {
        if underMinute { return "less than a minute" }
        let h = hours.formatted() + (hours == 1 ? " hour" : " hours")
        let m = minutes.formatted() + (minutes == 1 ? " minute" : " minutes")
        if hours == 0 { return m }
        return minutes == 0 ? h : h + " " + m
    }
}

struct TotalsColumn {
    let title: String
    let words: Int
    let cost: String?
    var unit: String { words == 1 ? "word" : "words" }
    var estimate: TimeSaved { TimeSaved(words: words) }
    var voiceLabel: String {
        "\(title), \(words.formatted()) \(unit), estimated time saved \(estimate.spoken)" + (cost.map { ", " + $0 } ?? "")
    }
}
