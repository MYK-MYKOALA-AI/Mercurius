import Foundation

// Read-only projection of usage.json v1. The old app could prune older events.
// Never infer lifetime coverage from startedAt, or add the overlapping costToday
// default to the charges already represented here.
struct RecordedSpend: Equatable, Sendable {
    enum Status: Sendable { case loading, missing, unavailable, available }
    var status: Status = .loading
    var earliest: Date?
    var invalid = 0
    var lifetime = Period()
    var today = Period()

    struct Period: Sendable, Equatable {
        var usd: Decimal = 0
        var credits: Decimal = 0
        var priced = 0
        var unpriced = 0
        var unknownCredits = 0
        var migrated = false

        fileprivate mutating func add(_ event: Event) {
            migrated = migrated || event.migrated
            switch event.unit {
            case .usd:
                if Self.sum(event.charge, into: &usd) { priced += 1 } else { unpriced += 1 }
            case .credits:
                if !Self.sum(event.charge, into: &credits) { unknownCredits += 1 }
            }
        }
        private static func sum(_ amount: Decimal?, into total: inout Decimal) -> Bool {
            guard var amount, !amount.isNaN, amount >= 0 else { return false }
            var result = Decimal()
            guard NSDecimalAdd(&result, &total, &amount, .plain) == .noError else { return false }
            total = result
            return true
        }
    }

    fileprivate struct Event: Decodable {
        enum Unit: String, Decodable { case usd, credits }
        let id: UUID
        let timestamp: Date
        let unit: Unit
        let charge: Decimal?
        let migrated: Bool

        enum Keys: CodingKey { case id, timestamp, unit, charge, operation }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            id = try fields.decode(UUID.self, forKey: .id)
            timestamp = try fields.decode(Date.self, forKey: .timestamp)
            unit = try fields.decode(Unit.self, forKey: .unit)
            charge = try? fields.decode(Decimal.self, forKey: .charge)
            migrated = try fields.decodeIfPresent(String.self, forKey: .operation) == "migration"
        }
    }

    private struct Archive: Decodable {
        enum Keys: CodingKey { case version, events }
        var records: [UUID: Event] = [:]
        var invalid = 0
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            guard try fields.decode(Int.self, forKey: .version) == 1 else { throw CocoaError(.fileReadCorruptFile) }
            var rows = try fields.nestedUnkeyedContainer(forKey: .events)
            while !rows.isAtEnd {
                if rows.currentIndex.isMultiple(of: 1024) { try Task.checkCancellation() }
                let row = try rows.superDecoder()
                guard let event = try? Event(from: row),
                      (0..<253_402_300_800).contains(event.timestamp.timeIntervalSince1970) else {
                    invalid += 1
                    continue
                }
                // A completion updates the earlier admission with the same ID.
                records[event.id] = event
            }
        }
    }

    static let byteLimit = 32 * 1024 * 1024

    @concurrent static func load(directory: URL, day: DateInterval) async -> Self {
        do {
            let folder = try SafeFolder.open(directory, followLink: false, create: false)
            guard !folder.missing("usage.json") else { return Self(status: .missing) }
            guard let data = folder.read("usage.json", limit: byteLimit) else { return Self(status: .unavailable) }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            var value = Self(status: .available, invalid: archive.invalid)
            for event in archive.records.values {
                value.earliest = min(value.earliest ?? event.timestamp, event.timestamp)
                value.lifetime.add(event)
                if event.timestamp >= day.start && event.timestamp < day.end { value.today.add(event) }
            }
            return value
        } catch SafeFolder.Problem.system(ENOENT) {
            return Self(status: .missing)
        } catch { return Self(status: .unavailable) }
    }
}
