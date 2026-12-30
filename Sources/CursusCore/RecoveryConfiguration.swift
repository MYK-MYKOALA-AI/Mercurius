import Foundation

public struct RecoveryConfiguration: Codable, Equatable, Sendable {
    public enum Engine: String, Codable, Sendable { case local, cloud, oneStep, elevenLabs }
    public var engine: Engine
    public var speechModel: String
    public var cleanupModel: String?
    public var cleanupEnabled: Bool
    public var writingStyle: String? = nil
    public var smart: Bool
    public init(engine: Engine, speechModel: String, cleanupModel: String? = nil, cleanupEnabled: Bool = false, smart: Bool = true) {
        self.engine = engine; self.speechModel = speechModel; self.cleanupModel = cleanupModel
        self.cleanupEnabled = cleanupEnabled; self.smart = smart
    }
    public static let recovered = RecoveryConfiguration(engine: .local, speechModel: "apple-speech")
    public static func retryConfiguration(stored: RecoveryConfiguration?, current: RecoveryConfiguration,
                                          useCurrent: Bool) -> RecoveryConfiguration {
        recovered
    }
}
