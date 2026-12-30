import AppKit
import Foundation
import Testing
import CursusCore
@testable import CursusVox

private actor ReadGate {
    private var continuation: CheckedContinuation<String?, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    func read() async -> String? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation; observer?.resume(); observer = nil
        }
    }
    func started() async {
        if continuation != nil { return }
        await withCheckedContinuation { observer = $0 }
    }
    func finish() { continuation?.resume(returning: "Original retained text"); continuation = nil }
}

@Suite(.serialized) @MainActor struct WritingWindowTests {
    private func fixture(read: ((UUID) async -> String?)? = nil, model: @escaping () -> String? = { nil },
                         capture: (() async -> NativeWritingSelection.Snapshot?)? = nil) throws -> (WritingToolsWindow, ClipboardStore, URL, UserDefaults, String) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("writing-fixture-" + UUID().uuidString)
        let name = "WritingTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let clipboard = ClipboardStore(root: root.appendingPathComponent("clips"), vault: root.appendingPathComponent("vault"))
        let window = WritingToolsWindow(clipboard: clipboard, history: { [] }, dictionary: { [] }, model: model,
            usage: UsageStore(url: root.appendingPathComponent("usage.json")), canRecord: { false }, defaults: defaults,
            captureSelection: capture ?? { nil }, readText: read)
        return (window, clipboard, root, defaults, name)
    }
    @Test func voiceCommandRefusalsExplainTheCurrentBlocker() async throws {
        let (window, clipboard, root, defaults, name) = try fixture()
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready()
        let ready = Availability(frameworkAvailable: true, localeSupported: true, assetsInstalled: true,
                                 microphone: .authorized, speech: .authorized)
        func check(_ stage: String, _ expected: String, _ availability: Availability? = nil, secure: Bool = false) throws {
            #expect(!window.canStartCommand(availability: availability, secure: secure))
            #expect(window.note.stringValue.contains(expected))
            window.note.window?.contentView?.layoutSubtreeIfNeeded()
            window.note.scrollToVisible(window.note.bounds)
            try renderWritingFixture(window.note.window, name: stage)
        }
        await window.open(text: "Garden club", present: false)
        try check("busy", "dictation", ready)
        try check("protected", "protected", ready, secure: true)
        var missing = ready
        missing.assetsInstalled = false
        try check("unavailable", missing.explanation, missing)
        window.refreshRetention(now: Date().addingTimeInterval(601))
        try check("expired", "Open Writing tools")
    }

    @Test func changedCommandCannotGenerateAnOlderCloudInstruction() async throws {
        var modelReads = 0
        let (window, clipboard, root, defaults, name) = try fixture(model: { modelReads += 1; return nil })
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready(); await window.open(text: "Original", present: false)
        window.command.stringValue = "rewrite formal"; window.runCommand()
        window.command.stringValue = "translate to French"; window.generatePreview()
        #expect(modelReads == 0)
        #expect(window.source.string == "Original" && window.output.string.isEmpty)
    }
    @Test func recordedCommandOnlyFillsTheEditableFieldAndInvalidatesOlderWork() async throws {
        var modelReads = 0
        let (window, clipboard, root, defaults, name) = try fixture(model: { modelReads += 1; return nil })
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready(); await window.open(text: "Original", present: false)
        window.command.stringValue = "rewrite formal"; window.runCommand()
        window.receiveSpokenCommand("Uppercase.")
        #expect(window.command.stringValue == "Uppercase")
        #expect(window.output.string.isEmpty && window.source.string == "Original")
        window.generatePreview()
        #expect(modelReads == 0 && window.output.string.isEmpty)
        window.runCommand()
        #expect(window.output.string == "ORIGINAL")
        window.clearSession(); window.receiveSpokenCommand("Lowercase.")
        #expect(window.command.stringValue.isEmpty)
    }
    @Test(arguments: [false, true]) func retainedSourceExpiresUnlessEdited(edited: Bool) async throws {
        let (window, clipboard, root, defaults, name) = try fixture()
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready()
        let id = clipboard.add(dictation: "Original retained text", at: Date())
        await window.open(present: false); window.command.stringValue = "search retained"; window.runCommand()
        await window.task?.value
        let result = try #require(window.results.arrangedSubviews.first as? NSButton)
        result.performClick(nil); await window.task?.value
        #expect(window.source.string == "Original retained text")
        if edited { window.source.string = "New draft for the garden club." }
        window.textDidChange(Notification(name: NSText.didChangeNotification, object: window.source))
        clipboard.delete(id); window.refreshRetention()
        #expect(window.source.string == (edited ? "New draft for the garden club." : ""))
        #expect(window.output.string.isEmpty)
        if edited {
            try renderWritingFixture(window.source.window, name: "edited")
            window.refreshRetention(now: Date().addingTimeInterval(601))
            #expect(window.source.string.isEmpty)
        }
        await clipboard.settled()
    }
    @Test func oldSearchLoadCannotOverwriteReopenedSession() async throws {
        let gate = ReadGate()
        let (window, clipboard, root, defaults, name) = try fixture(read: { _ in await gate.read() })
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready(); clipboard.add(dictation: "Original retained text", at: Date())
        await window.open(present: false); window.command.stringValue = "search retained"; window.runCommand()
        await window.task?.value
        let result = try #require(window.results.arrangedSubviews.first as? NSButton)
        result.performClick(nil); let oldTask = window.task
        await gate.started()
        await window.open(text: "New session", present: false)
        await gate.finish(); await oldTask?.value
        #expect(window.source.string == "New session")
        await clipboard.settled()
    }
    @Test func commonModeRetentionPollClearsPastedTextAtDeadline() async throws {
        let (window, clipboard, root, defaults, name) = try fixture()
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready(); await window.open(text: "Synthetic private text", present: false)
        window.command.stringValue = "uppercase"; window.runCommand()
        #expect(window.output.string == "SYNTHETIC PRIVATE TEXT")
        window.refreshRetention(now: Date().addingTimeInterval(601))
        #expect(window.source.string.isEmpty && window.output.string.isEmpty && window.command.stringValue.isEmpty)
    }

    @Test func interruptionClearsOriginalPreviewAndPendingCommand() async throws {
        let (window, clipboard, root, defaults, name) = try fixture()
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready(); await window.open(text: "Synthetic original", present: false)
        window.command.stringValue = "uppercase"; window.runCommand()
        window.interrupt(reason: "Synthetic lock")
        #expect(window.source.string.isEmpty && window.output.string.isEmpty && window.command.stringValue.isEmpty)
        #expect(!window.commandCaptureActive)
    }

    @Test func interruptionDuringSelectionCaptureCannotOpenANewSessionAfterward() async throws {
        let gate = ReadGate()
        let (window, clipboard, root, defaults, name) = try fixture(capture: { _ = await gate.read(); return nil })
        defer { window.clearSession(); defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        await clipboard.ready()
        let opening = Task { await window.open(text: "Synthetic private text", present: false) }
        await gate.started(); window.interrupt(reason: "Synthetic lock while opening")
        await gate.finish(); await opening.value
        #expect(window.source.string.isEmpty && window.output.string.isEmpty)
    }

}

// Capture the same offscreen frame before and after a synthetic user action.
@MainActor func renderWritingFixture(_ window: NSWindow?, name: String) throws {
    guard let dir = ProcessInfo.processInfo.environment["CURSUS_RENDER_UI"],
          let stage = ProcessInfo.processInfo.environment["CURSUS_RENDER_STAGE"] else { return }
    let view = try #require(window?.contentView?.superview)
    window?.contentView?.layoutSubtreeIfNeeded()
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    try #require(rep.representation(using: .png, properties: [:]))
        .write(to: URL(fileURLWithPath: dir).appendingPathComponent(stage + "-" + name + ".png"))
}

private final class SnippetDefaults: UserDefaults, @unchecked Sendable {
    var rejectWrite = false
    override func set(_ value: Any?, forKey key: String) {
        if !rejectWrite { super.set(value, forKey: key) }
    }
}

@MainActor @Test(arguments: [false, true]) func refusedSnippetChangesLeaveTheSavedBookVisible(deleting: Bool) throws {
    _ = NSApplication.shared
    let name = "SnippetTests." + UUID().uuidString
    let defaults = try #require(SnippetDefaults(suiteName: name))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
    let clipboard = ClipboardStore(root: root.appendingPathComponent("clips"), vault: root.appendingPathComponent("vault"))
    let store = LocalSettings(key: "testSnippets", initial: SnippetBook(), defaults: defaults)
    try store.value.save(Snippet(cue: "my reply", text: "Thanks for the update."), dictionary: [])
    try #require(store.save())
    let original = store.value
    let window = WritingToolsWindow(clipboard: clipboard, history: { [] }, dictionary: { [] }, model: { nil },
        usage: UsageStore(url: root.appendingPathComponent("usage.json")), canRecord: { false },
        defaults: defaults, snippets: store)
    window.manageSnippets(present: false)
    let panel = try #require(window.snippetWindow)
    let views = panel.stack.arrangedSubviews
    let cue = try #require(views.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    let editors = views.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
    let body = try #require(editors.first)
    let title = deleting ? "Delete “my reply”" : "Save snippet"
    let button = try #require(views.compactMap { $0 as? NSButton }.first { $0.title == title })
    if !deleting {
        cue.stringValue = "garden club reminder"
        body.string = "The meeting starts at six."
    }
    defaults.rejectWrite = true
    button.performClick(nil)
    panel.window.contentView?.layoutSubtreeIfNeeded()
    try renderWritingFixture(panel.window, name: deleting ? "delete" : "save")
    #expect(store.value == original)
    let shownFields = panel.stack.arrangedSubviews.compactMap { $0 as? NSTextField }
    let shownCue = try #require(shownFields.first { $0.isEditable })
    #expect(shownCue.frame.width >= panel.stack.bounds.width - 1)
    let messages = panel.stack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
    #expect(messages.contains { $0.contains("Could not") })
    #expect(messages.contains { $0.contains("Thanks for the update.") })
    if !deleting { #expect(body.string == "The meeting starts at six.") }
    defaults.rejectWrite = false
    button.performClick(nil)
    let reloaded = LocalSettings(key: "testSnippets", initial: SnippetBook(), defaults: defaults)
    #expect(reloaded.value == store.value)
    #expect(store.value.entries.count == (deleting ? 0 : 2))
}
