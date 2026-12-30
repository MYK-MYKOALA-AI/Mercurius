import AppKit
import CursusCore
import Testing
@testable import CursusVox

@MainActor @Test func sessionReturnRetriesPausedShortcutsOnlyWithPermission() {
    let workspace = NotificationCenter()
    let distributed = NotificationCenter()
    for (center, name) in [(workspace, NSWorkspace.didWakeNotification),
                           (workspace, NSWorkspace.screensDidWakeNotification),
                           (workspace, NSWorkspace.sessionDidBecomeActiveNotification),
                           (distributed, Notification.Name("com.apple.screenIsUnlocked"))] {
        var allowed = true
        var now: TimeInterval = 0
        let keys = GlobalKeys(permitted: { allowed }, now: { now })
        for delay in ListenerRecovery.delays + [0] {
            keys.checkHealth()
            keys.checkHealth()
            now += delay
        }
        #expect(keys.paused)
        var retries = 0
        let tokens = Application.observeDesktopChanges(workspace: workspace, distributed: distributed,
            keys: keys, retry: { retries += 1 }, attachPill: {})
        defer { for (source, token) in tokens { source.removeObserver(token) } }
        workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        #expect(keys.paused && retries == 0)
        allowed = false
        center.post(name: name, object: nil)
        #expect(keys.paused && retries == 0)
        allowed = true
        center.post(name: name, object: nil)
        center.post(name: name, object: nil)
        #expect(keys.mayStart && retries == 1)
        #expect(!keys.active)
    }
}
