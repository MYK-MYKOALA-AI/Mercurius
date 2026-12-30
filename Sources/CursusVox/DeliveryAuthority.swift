import CursusCore

struct DeliveryAuthority: Sendable {
    let controllerGeneration: UInt64
    let recoveryGeneration: UInt64
    let destination: Destination?
    func observe(_ context: Context, permit: EffectPermit) {
        if context.secure { permit.revoke(); return }
        // A timed-out routine read is inconclusive. Submission still requires
        // its own fresh, matching destination, including its selection.
        guard var observed = context.destination else { return }
        if observed.selection == nil { observed.selection = destination?.selection }
        if destination?.matchesDelivery(observed) != true { permit.revoke() }
    }
    func valid(controller: UInt64, recovery: UInt64?, secure: Bool) -> Bool {
        // Stop can retain an older transcript. New controller activity must
        // still revoke an operation admitted against that earlier recovery.
        controller == controllerGeneration
            && recovery == recoveryGeneration && !secure
    }
}
