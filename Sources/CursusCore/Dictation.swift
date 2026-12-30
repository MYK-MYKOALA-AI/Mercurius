import Foundation

public struct LiveTranscript: Equatable, Sendable {
    public enum DateDisposition: Sendable { case none, resolved, preserved }

    public struct Correction: Equatable, Sendable {
        public let original: String
        public let replacement: String
        // Date edits address the raw hypothesis and returned text respectively.
        public internal(set) var originalUTF8: Range<Int>?
        public internal(set) var replacementUTF8: Range<Int>?
        public internal(set) var uniqueSource = true
    }
    public let text: String
    public let corrections: [Correction]
    public let dateDisposition: DateDisposition
    public init(text: String, corrections: [Correction] = [], dateDisposition: DateDisposition = .none) {
        self.dateDisposition = dateDisposition
        self.text = text
        self.corrections = corrections
    }
}

public struct RecordingTime: Equatable, Sendable {
    public static let limit = 600
    public let secondsLeft: Int
    public var warning: Bool { secondsLeft <= 60 }
    public init(elapsed: TimeInterval) {
        secondsLeft = Self.limit - Int(min(Double(Self.limit), max(0, elapsed)))
    }
}

public enum RecordingSave: Sendable {
    case saved, notSaved
    public var canRetry: Bool { self == .saved }
}

public struct DictationItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let at: Date
    public var pinned: Bool
    public var appName: String?

    public init(id: UUID = UUID(), text: String, at: Date = Date(), pinned: Bool = false, appName: String? = nil) {
        self.id = id
        self.text = text
        self.at = at
        self.pinned = pinned
        self.appName = appName
    }

    public static let lifetime: TimeInterval = 7 * 86_400
    public func retained(at now: Date) -> Bool {
        pinned || now.timeIntervalSince(at) < Self.lifetime
    }

    public static func clearAll(_ items: inout [Self]) {
        items.removeAll { !$0.pinned }
    }
}
