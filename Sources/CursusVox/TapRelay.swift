import AppKit
import CursusCore
import Synchronization

// The event thread never waits for regular typing or modifier changes. Only a
// shortcut that might be swallowed needs a reply. If the UI misses its budget,
// pass the event through and disarm the entire tap until explicitly restarted.
final class TapRelay: Sendable {
    private let stopped = Atomic(false)
    private let unavailable: @MainActor @Sendable () -> Void
    private let timeout: DispatchTimeInterval

    init(timeout: DispatchTimeInterval = .milliseconds(40), unavailable: @escaping @MainActor @Sendable () -> Void) {
        self.timeout = timeout
        self.unavailable = unavailable
    }
    var active: Bool { !stopped.load(ordering: .acquiring) }
    func stop() { stopped.store(true, ordering: .releasing) }
    func interrupt() {
        if !stopped.exchange(true, ordering: .acquiringAndReleasing) {
            DispatchQueue.main.async(execute: unavailable)
        }
    }

    private final class Reply: Sendable {
        let ready = DispatchSemaphore(value: 0)
        let consumed = Atomic(false)
    }

    func submit(needsReply: Bool, _ handle: @escaping @MainActor @Sendable () -> Bool) -> Bool {
        guard active else { return false }
        let deadline = DispatchTime.now() + (needsReply ? timeout : .milliseconds(200))
        let reply = needsReply ? Reply() : nil
        DispatchQueue.main.async { [self] in
            defer { reply?.ready.signal() }
            guard active else { return }
            guard DispatchTime.now() < deadline else { interrupt(); return }
            let consumed = handle()
            reply?.consumed.store(consumed, ordering: .releasing)
        }
        guard let reply else { return false }
        guard reply.ready.wait(timeout: deadline) == .success else { interrupt(); return false }
        return active && reply.consumed.load(ordering: .acquiring)
    }
}
