import SwiftUI

@MainActor @Observable final class HomeTotals {
    var counts = SpokenCounts()
    var spend = RecordedSpend()
    private var day: DateInterval?
    private var zone: TimeZone?
    private var loading: Task<Void, Never>?

    // The open panel already checks for changes every second. Most checks
    // stop here, without touching defaults, reading the ledger or redrawing.
    func checkDay(words: SpokenTotals, directory: URL, now: Date = Date(), calendar: Calendar = .current) {
        if let day, day.start <= now, now < day.end, zone == calendar.timeZone { return }
        refresh(words: words, directory: directory, now: now, calendar: calendar)
    }

    func refresh(words: SpokenTotals, directory: URL, now: Date = Date(), calendar: Calendar = .current) {
        let updated = words.snapshot(at: now, calendar: calendar)
        if counts != updated { counts = updated }
        zone = calendar.timeZone
        guard let interval = calendar.dateInterval(of: .day, for: now), interval != day else { return }
        day = interval
        loading?.cancel()
        spend = RecordedSpend()
        loading = Task { [weak self] in
            let result = await RecordedSpend.load(directory: directory, day: interval)
            guard !Task.isCancelled, let self, day == interval else { return }
            spend = result
        }
    }

    func settled() async { await loading?.value }
}

extension RecordedSpend {
    // Only versions from before 0.2.0 could cost anything. Without their records, money is just confusing.
    var isWorthShowing: Bool { status == .available || status == .unavailable }

    func label(today isToday: Bool) -> String {
        switch status {
        case .loading: return "Checking USD…"
        case .missing: return isToday ? "$0 USD on device" : "No USD records"
        case .unavailable: return "USD unavailable"
        case .available: break
        }
        let period = isToday ? today : lifetime
        if period.priced == 0 {
            if period.unpriced > 0 { return "USD unpriced" }
            if invalid > 0 { return "USD unavailable" }
            return isToday ? "$0 USD on device" : "No USD records"
        }
        let amount = period.usd > 0 && period.usd < Decimal(1) / 10_000
            ? "<$0.0001" : "$" + period.usd.formatted(.number.precision(.fractionLength(2...4)))
        let partial = !isToday || period.unpriced > 0 || period.migrated || invalid > 0
        return amount + (partial ? " USD · Partial" : " USD recorded")
    }

    var coverage: String {
        switch status {
        case .loading: return "Checking saved cost records…"
        case .missing: return "No historical usage file was found. Earlier spending is unknown."
        case .unavailable: return "The historical usage file couldn’t be read. Earlier spending is unknown."
        case .available:
            guard let earliest else {
                return invalid > 0 ? "No readable cost records." : "No saved cost records."
            }
            return "Earliest saved record: " + earliest.formatted(date: .abbreviated, time: .omitted)
        }
    }
}

struct TotalsStrip: View {
    let totals: HomeTotals
    let details: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            column("All time", words: totals.counts.lifetime, today: false)
            Divider()
            column("Today", words: totals.counts.today, today: true)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .overlay(alignment: .topTrailing) {
            Button(action: details) { Image(systemName: "info.circle").frame(width: 24, height: 24) }
                .buttonStyle(.plain).foregroundStyle(Color.secondaryText)
                .accessibilityLabel("About word totals and estimated time saved")
                .help("How words and time saved are calculated")
                .padding(.trailing, 11).padding(.top, 4)
        }
    }

    private func column(_ title: String, words: Int, today: Bool) -> some View {
        let cost = totals.spend.isWorthShowing ? totals.spend.label(today: today) : nil
        let reading = TotalsColumn(title: title, words: words, cost: cost)
        return VStack(alignment: .leading, spacing: 2) {
            let wide = words.formatted().count > 17
            Text(wide ? title + " words" : title).font(.callout.weight(.medium)).foregroundStyle(Color.secondaryText)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(words.formatted())
                    .font(.system(size: 22, weight: .semibold).monospacedDigit())
                    .foregroundStyle(today ? Color.primary : Color.mercury)
                    .lineLimit(1).minimumScaleFactor(0.5)
                if !wide { Text(reading.unit).font(.callout).foregroundStyle(Color.secondaryText).fixedSize() }
            }
            Text("Est. \(reading.estimate.compact) saved")
                .font(.callout).monospacedDigit().lineLimit(2).minimumScaleFactor(0.88)
            if let cost {
                Text(cost).font(.callout).monospacedDigit().foregroundStyle(Color.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reading.voiceLabel)
    }
}

struct TotalsDetail: View {
    let totals: HomeTotals
    let back: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            BackRow(title: "Dictation totals", back: back)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Dictation on this Mac is free.").font(.headline)
                    Text("The first copy or paste counts the words spoken before cleanup. Clearing history keeps your totals.")
                    Text("Estimated time saved").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("We estimate one second per word at 40 wpm typing and 120 wpm dictating. We don’t measure time or include editing and processing.")
                    if totals.spend.isWorthShowing {
                        Divider()
                        Text("Recorded costs").font(.headline).accessibilityAddTraits(.isHeader)
                        Text(totals.spend.coverage)
                        if totals.spend.status == .available {
                            if totals.spend.earliest != nil {
                                period("All saved records", totals.spend.lifetime)
                                period("Today", totals.spend.today)
                            }
                            if totals.spend.invalid > 0 {
                                Text("Unreadable records omitted: \(totals.spend.invalid.formatted())")
                            }
                            if totals.spend.lifetime.migrated {
                                Text("An earlier summary is included. Its individual charges can’t be verified.")
                            }
                        }
                        Text("Earlier versions kept up to 90 days. Older costs may be missing. Credits are separate from USD.")
                            .foregroundStyle(Color.secondaryText)
                    }
                }.fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
    }

    private func period(_ heading: String, _ value: RecordedSpend.Period) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).fontWeight(.semibold)
            Text(value.priced > 0 ? "Reported USD: " + value.usd.formatted() : "No reported USD")
            Text("Unpriced USD entries: \(value.unpriced.formatted())")
            Text("Credits: \(value.credits.formatted()) reported, \(value.unknownCredits.formatted()) unpriced")
        }.monospacedDigit().accessibilityElement(children: .combine)
    }
}
