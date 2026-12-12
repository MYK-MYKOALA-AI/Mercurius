import Dispatch
import Synchronization

// Regular typing never waits for the UI. A shortcut can be swallowed only
// when the main actor claims it before the event thread releases it.
final class TapRelay: Sendable {
    private let stopped = Atomic(false)
    private let controlOption = Atomic(false)
    private let unavailable: @MainActor @Sendable () -> Void
    private let stale: @MainActor @Sendable () -> Void
    private let timeout: DispatchTimeInterval

    init(timeout: DispatchTimeInterval = .milliseconds(40),
         stale: @escaping @MainActor @Sendable () -> Void = {},
         unavailable: @escaping @MainActor @Sendable () -> Void) {
        self.timeout = timeout
        self.stale = stale
        self.unavailable = unavailable
    }
    var controlOptionChords: Bool {
        get { controlOption.load(ordering: .acquiring) }
        set { controlOption.store(newValue, ordering: .releasing) }
    }
    var active: Bool { !stopped.load(ordering: .acquiring) }
    func stop() { stopped.store(true, ordering: .releasing) }
    func interrupt() {
        if !stopped.exchange(true, ordering: .acquiringAndReleasing) {
            DispatchQueue.main.async(execute: unavailable)
        }
    }

    private final class Reply: Sendable {
        private static let pending = 0, claimed = 1, released = 2
        private let decision = Atomic<Int>(Reply.pending)
        let ready = DispatchSemaphore(value: 0)

        func claim() -> Bool {
            guard decision.compareExchange(expected: Self.pending, desired: Self.claimed,
                                           ordering: .acquiringAndReleasing).exchanged else { return false }
            ready.signal()
            return true
        }

        func wait(until deadline: DispatchTime) -> Bool {
            _ = ready.wait(timeout: deadline)
            // If the main actor won, the key belongs to the app even if the
            // callback hasn't finished. Otherwise no later claim can succeed.
            return decision.compareExchange(expected: Self.pending, desired: Self.released,
                                            ordering: .acquiringAndReleasing).original == Self.claimed
        }
    }

    func submit(needsReply: Bool, _ handle: @escaping @MainActor @Sendable (_ claim: () -> Bool) -> Void) -> Bool {
        guard active else { return false }
        let deadline = DispatchTime.now() + (needsReply ? timeout : .milliseconds(200))
        let reply = needsReply ? Reply() : nil
        DispatchQueue.main.async { [self] in
            defer { reply?.ready.signal() }
            guard active else { return }
            guard DispatchTime.now() < deadline else { stale(); return }
            handle {
                guard let reply, active, DispatchTime.now() < deadline else { return false }
                return reply.claim()
            }
        }
        return reply?.wait(until: deadline) ?? false
    }
}
