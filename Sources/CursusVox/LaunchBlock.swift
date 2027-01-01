import AppKit

// Checked before the app opens its history, registers its login item or listens for the shortcut.
enum LaunchBlock: Equatable {
    // The disk image, or the read-only place macOS runs a download from. Open at login would
    // remember a path that disappears.
    case notInstalled
    // Both copies would hear the shortcut and type the words twice.
    case otherCopy

    struct Copy { var launched: Date?; var pid: pid_t }

    static func mustMove(path: String, readOnly: Bool) -> Bool {
        readOnly && !path.hasPrefix("/Applications/")
    }
    // Two copies starting together at login agree on which came first, so exactly one stays.
    // An app without a process reports -1, and kill(-1, 0) asks about every process at once.
    static func earlier(_ copies: [Copy], than me: Copy) -> [pid_t] {
        func order(_ copy: Copy) -> (Date, pid_t) { (copy.launched ?? .distantPast, copy.pid) }
        return copies.filter { $0.pid > 0 && order($0) < order(me) }.map(\.pid)
    }
    // After a permission change macOS opens the new copy while the old one is still saving and quitting.
    static func stays(_ pids: [pid_t], tries: Int = 30, alive: (pid_t) -> Bool = { kill($0, 0) == 0 },
                      wait: () -> Void = { usleep(100_000) }) -> Bool {
        for _ in 0..<tries {
            guard pids.contains(where: alive) else { return false }
            wait()
        }
        return pids.contains(where: alive)
    }

    @MainActor static var current: LaunchBlock? {
        let bundle = Bundle.main.bundleURL
        let volume = try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        if mustMove(path: bundle.path, readOnly: volume?.volumeIsReadOnly == true) { return .notInstalled }
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentity.current.id)
            .filter { $0.processIdentifier != me.processIdentifier && !$0.isTerminated }
            .map { Copy(launched: $0.launchDate, pid: $0.processIdentifier) }
        let first = earlier(others, than: Copy(launched: me.launchDate, pid: me.processIdentifier))
        return stays(first) ? .otherCopy : nil
    }

    func message(name: String) -> (title: String, text: String) {
        switch self {
        case .notInstalled:
            ("Move \(name) to Applications", "Drag \(name) onto the Applications folder, then open it from there.")
        case .otherCopy:
            ("Another copy of \(name) is open", "Quit it from the menu bar, then open this one again.")
        }
    }
}

// Says why the app won't start, then quits. A menu bar app has no Dock icon to bring a hidden
// window forward, so this one gets an icon and stays above the disk image's window.
@MainActor final class BlockedLaunch: NSObject, NSApplicationDelegate {
    private let block: LaunchBlock
    init(_ block: LaunchBlock) { self.block = block }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let message = block.message(name: AppIdentity.current.name)
        let alert = NSAlert()
        alert.messageText = message.title
        alert.informativeText = message.text
        alert.addButton(withTitle: "Quit")
        alert.layout()
        alert.window.level = .floating
        NSApp.activate()
        alert.window.orderFrontRegardless()
        alert.runModal()
        NSApp.terminate(nil)
    }
}
