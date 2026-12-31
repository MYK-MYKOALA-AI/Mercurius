import AppKit

// Checked before the app opens its history, registers its login item or listens for the shortcut.
enum LaunchBlock: Equatable {
    // The disk image, or the read-only place macOS runs a download from. Open at login would
    // remember a path that disappears.
    case notInstalled
    // Both copies would hear the shortcut and type the words twice.
    case otherCopy

    static func find(readOnly: Bool, launched: Date, others: [Date?]) -> LaunchBlock? {
        if readOnly { return .notInstalled }
        // Two copies starting together at login: the later one gives way, not both.
        return others.contains { ($0 ?? .distantPast) < launched } ? .otherCopy : nil
    }

    @MainActor static var current: LaunchBlock? {
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentity.current.id)
            .filter { $0.processIdentifier != me.processIdentifier && !$0.isTerminated }
        let volume = try? Bundle.main.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        return find(readOnly: volume?.volumeIsReadOnly == true, launched: me.launchDate ?? .now, others: others.map(\.launchDate))
    }

    var message: (title: String, text: String) {
        switch self {
        case .notInstalled:
            ("Move Mercurius to Applications", "Drag Mercurius onto the Applications folder, then open it from there.")
        case .otherCopy:
            ("Another copy of Mercurius is open", "Quit it from the menu bar, then open this one again.")
        }
    }

    @MainActor func show() {
        let alert = NSAlert()
        alert.messageText = message.title
        alert.informativeText = message.text
        alert.addButton(withTitle: "Quit")
        NSApplication.shared.activate()
        alert.runModal()
    }
}
