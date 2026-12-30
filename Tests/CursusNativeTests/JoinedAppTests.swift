import AppKit
import CursusCore
import Testing
@testable import CursusVox

@MainActor @Test func updatingKeepsLocalChoicesAndSavedClipsWithoutRevivingCloudSettings() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    let words = (0..<215).map { "Example\($0)" }
    let replacements = Dictionary(uniqueKeysWithValues: (0..<144).map { ("heard \($0)", "replacement \($0)") })
    defaults.setPersistentDomain([
        "dictionaryTerms": words, "dictionaryReplacements": replacements,
        "binding": CursusCore.Binding.controlOption.rawValue, "speechLanguages": ["de_DE","en_AU"],
        "speechLanguage": "en_AU", "openAtLogin": false, "onboarded": true,
        "speechBackend": "cloud", "aiCleanup": true, "onDeviceCleanup": true,
        "elevenLabsDirect": true, "allowElevenLabsBackup": true,
        "appPresetsV1": Data("retired".utf8)
    ], forName: suite)
    let vault = root.appendingPathComponent("Notes")
    let clipboard = root.appendingPathComponent("Clipboard")
    let old = ClipboardStore(root: clipboard, vault: vault, defaults: defaults)
    await old.ready()
    let draft = ClipDraft(title: "How to plan a small garden", properties: [], body: "Start with the light.")
    let file = try ClipsVault.save(draft.markdown, title: draft.title, folder: "Clips", in: vault)
    let id = old.add(clip: draft, source: "Safari")
    old.markSaved(id, file: file, draft: draft)
    await old.settled()
    let reopened = try #require(UserDefaults(suiteName: suite))
    let launch = MacPreferences(defaults: reopened)
    #expect(!launch.setupRequired { _ in true })
    #expect(launch.binding == .controlOption)
    #expect(launch.dictionary.terms == words && launch.dictionary.replacements == replacements)
    #expect(launch.languages.chosen == ["de_DE","en_AU"] && launch.languages.active == "en_AU")
    #expect(!launch.opensAtLogin && !launch.polish)
    #expect(ClipAccess(reopened)[.google] == .ask && ClipAccess(reopened)[.youtube] == .ask)
    let current = ClipboardStore(root: clipboard, vault: vault, defaults: reopened)
    await current.ready()
    await current.importFromVault()
    #expect(current.items.count == 1)
    #expect(current.item(id)?.saved == file)
    #expect(await current.text(id)?.contains("Start with the light.") == true)
    #expect(reopened.string(forKey: "speechBackend") == "cloud")
    await current.settled()
}

@MainActor @Test func legacyRecoveryUsesOnlyLocalAudioAndConfirmsTheWriteBeforeDiscard() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let box = AudioOutbox(directory: root.appendingPathComponent("Outbox"))
    let wav = NativeAudio.wavHeader(byteCount: 320) + Data(repeating: 0, count: 320)
    let speech = LocalSpeech(recoveryOutbox: box)
    defer { speech.shutdown() }
    let directory = root.appendingPathComponent("History")
    let history = DictationHistory(directory: directory)
    var calls = 0
    speech.retryLocal = { bytes in
        #expect(bytes == wav)
        calls += 1
        return ("Move the review.", "en_AU")
    }
    for engine in [RecoveryConfiguration.Engine.cloud, .oneStep, .elevenLabs] {
        let config = RecoveryConfiguration(engine: engine, speechModel: "old", cleanupModel: "old", cleanupEnabled: true)
        let saved = try #require(box.save(wav, configuration: config))
        let result = try #require(await speech.retry(saved, outbox: box))
        let row = DictationItem(text: result.text)
        #expect(!history.saveRecovery(row, permitted: false))
        #expect(box.url(for: saved) != nil)
        #expect(history.saveRecovery(row, permitted: true))
        #expect(DictationHistory(directory: directory).items.last == row)
        box.discard(saved)
    }
    #expect(calls == 3 && box.list().isEmpty)
}

@Test func strikeoutRequiresAnExactUnambiguousRuleEvent() throws {
    var changes = LiveCorrection()
    let words = Vocabulary(terms: [], takeBacks: TakeBack.defaults)
    #expect(changes.update(.init(text: "Tuesday")) == nil)
    #expect(changes.update(.init(text: "Thursday")) == nil)
    let live = TranscriptCleanup.live("Move to Tuesday, no wait, Thursday", vocabulary: words)
    let change = changes.update(live)
    let event = try #require(change)
    #expect(event.removed == "Tuesday" && event.replacement == "Thursday")
    #expect(event.prefix + event.replacement + event.suffix == live.text)
    #expect(changes.update(live) == nil)
    var repeated = LiveCorrection()
    #expect(repeated.update(TranscriptCleanup.live("Thursday to Tuesday, no wait, Thursday", vocabulary: words)) == nil)
}

@Test func terminalsAndCodeEditorsStayStrict() {
    for id in ["com.apple.Terminal", "com.t3tools.t3code", "com.microsoft.VSCode"] {
        #expect(CleanupContext.style(for: id, custom: []) == .strict)
    }
    #expect(!CleanupContext(bundleID: "com.apple.Terminal").spokenBreaks)
    #expect(CleanupContext(bundleID: "com.t3tools.t3code").spokenBreaks)
    #expect(CleanupContext.style(for: "com.apple.mail", custom: []) == .smart)
}

@MainActor @Test func pinAndClearSerializeWithQueuedHistoryWrites() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DictationHistory(directory: directory)
    let keep = DictationItem(text: "Move the review.")
    let drop = DictationItem(text: "Thursday")
    for row in [keep, drop] {
        let pending = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        store.beforeAsyncWrite = {
            pending.signal()
            _ = release.wait(timeout: .now() + 2)
        }
        #expect(store.add(row, permitted: true))
        try #require(pending.wait(timeout: .now() + 2) == .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { release.signal() }
        if row.id == keep.id { #expect(store.setPinned(row.id, true)) }
        else { #expect(store.clearAll()) }
    }
    store.flush()
    let reopened = DictationHistory(directory: directory)
    #expect(reopened.items.map(\.id) == [keep.id])
    #expect(reopened.pinned(keep.id))
}

@MainActor @Test func storedVisibleClipStillDisclosesItsExtent() throws {
    _ = NSApplication.shared
    var draft = ClipDraft(title: "Garden", properties: [], body: "Watch the light.")
    draft.markVisibleOnly()
    let saved = ClipsVault.draft(fromNote: draft.markdown, title: draft.title)
    let card = ClipCard()
    card.load(saved, savedAt: nil, folder: "Clips", storeID: nil)
    #expect(card.partial)
}

@MainActor @Test func popupWarningUsesTheRecordingClock() {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    pill.handsFree = true
    pill.show(.listening, now: 0)
    pill.recordingTime = RecordingTime(elapsed: 539)
    pill.tick(now: 1)
    #expect(pill.state.seconds == 539)
    pill.recordingTime = RecordingTime(elapsed: 540)
    pill.tick(now: 2)
    #expect(pill.state.timer(pill.state.seconds ?? 0) == "1 minute left")
    pill.hide()
}
