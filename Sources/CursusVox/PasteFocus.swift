import AppKit
import CursusCore

// This is only the currently eligible application. The actual destination and
// clipboard ownership are still checked at delivery; focus is never pinned here.
struct PasteFocus: Equatable {
    let name: String
    private init(name: String) { self.name = name }

    @MainActor static func current(_ context: Context, state: State, copyEnabled: Bool) -> PasteFocus? {
        guard !context.secure, context.destination?.qualified == true,
              let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else { return nil }
        return prediction(context, state: state, copyEnabled: copyEnabled, pid: app.processIdentifier,
                          launched: app.launchDate, name: app.localizedName)
    }

    static func prediction(_ context: Context, state: State, copyEnabled: Bool,
                           pid: pid_t, launched: Date?, name: String?) -> PasteFocus? {
        switch state {
        case .startingHeld, .startingToggle, .recordingHeld, .recordingToggle, .finalizing: break
        case .idle, .delivering, .recoverableError: return nil
        }
        // Same process key as NativeContext. A cached field from a previous
        // foreground application must never be labeled with the new app's name.
        guard !context.secure, let target = context.destination, target.qualified,
              target.route == .qualifiedAX || copyEnabled,
              pid > 0, let launched, target.process == "\(pid):\(launched.timeIntervalSince1970)",
              let name, name.utf8.count <= 256,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0)
                  || CharacterSet.newlines.contains($0) || $0.properties.generalCategory == .format }) else { return nil }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? nil : PasteFocus(name: label)
    }
}
