import Foundation

/// When to restart a shortcut listener that macOS stopped, and when to give up and ask.
/// Timing only; the platform adapter owns the listener.
public struct ListenerRecovery: Equatable, Sendable {
    public static let delays: [TimeInterval] = [1, 2, 5, 15, 30]
    /// A listener that ran this long gets its full set of retries back.
    public static let steadyAfter: TimeInterval = 60
    public private(set) var paused = false
    private var failures = 0
    private var startedAt: TimeInterval?
    private var retryAt: TimeInterval?

    public init() {}

    public func mayStart(at now: TimeInterval) -> Bool {
        !paused && now >= retryAt ?? -.infinity
    }
    public mutating func started(at now: TimeInterval) {
        startedAt = now
        retryAt = nil
    }
    public mutating func failed(at now: TimeInterval, permitted: Bool) {
        if let startedAt, now - startedAt >= Self.steadyAfter { failures = 0 }
        startedAt = nil
        // Without permission a retry can only fail again.
        guard permitted, failures < Self.delays.count else { paused = true; return }
        retryAt = now + Self.delays[failures]
        failures += 1
    }
    public mutating func resume() { self = Self() }
}
