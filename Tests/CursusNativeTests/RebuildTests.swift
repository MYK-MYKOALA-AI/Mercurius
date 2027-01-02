import AppKit
import Testing
import CursusCore
@testable import CursusVox

@MainActor @Test func setupResumeIsConsumedEvenWhenAlreadyAllowed() {
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    #expect(!SetupSession.shouldOpen(defaults, allowed: true))
    defaults.set(true, forKey: "permissionWalk")
    #expect(SetupSession.shouldOpen(defaults, allowed: true))
    #expect(!SetupSession.shouldOpen(defaults, allowed: true))
    #expect(SetupSession.shouldOpen(defaults, allowed: false))
}

@MainActor @Test func popupDoesNotTakeFocusOrResizeWhileWordsArrive() {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    pill.reduceMotion = { true }
    pill.show(.listening, now: 1)
    #expect(!pill.panel.canBecomeKey && !pill.panel.canBecomeMain)
    #expect(pill.state.koa && !pill.state.blink)
    #expect(pill.state.peek == 28)
    for text in ["Move", "Move the review to Thursday", String(repeating: "Thursday", count: 120)] {
        pill.preview(settled: text, volatile: "today")
        #expect(pill.panel.frame.width == 360)
        #expect((62...100).contains(pill.panel.frame.height))
    }
    pill.show(.transcribing, now: 2)
    pill.tick(now: 2.09)
    #expect(pill.state.dim == 0.6)
    #expect(!pill.mascotVisible && !pill.waveformVisible)
    pill.show(.done("Inserted"), now: 3)
    #expect(pill.state.sign == .tick)
    pill.tick(now: 3.23)
    #expect(pill.content == nil)
}

@MainActor @Test func popupOnlyOffersRecoveryForTheSavedItem() {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    let id = UUID()
    pill.show(.failed("Couldn’t write that"), now: 1, saved: id)
    #expect(pill.state.retryID == id && !pill.panel.ignoresMouseEvents)
    pill.show(.failed("The recording wasn’t saved."), now: 2)
    #expect(pill.state.retryID == nil && pill.panel.ignoresMouseEvents)
    pill.show(.failed("Paused in a password box"), now: 3)
    #expect(pill.state.sign == .secure && !pill.mascotVisible)
    pill.show(.done("Copied"), now: 4)
    #expect(pill.state.sign == .copied && !pill.mascotVisible)
    pill.tick(now: 7)
    #expect(pill.content != nil)
    pill.tick(now: 7.21)
    #expect(pill.content == nil)
}

@MainActor @Test func listFiltersPinsAndClearsOnlyUnpinnedSpeech() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ClipboardStore(root: root)
    await store.ready()
    let model = HomePanel()
    let history = DictationHistory(directory: root.appendingPathComponent("Speech"))
    let kept = DictationItem(text: "Thursday", at: Date())
    let removed = DictationItem(text: "Tuesday", at: Date())
    #expect(history.add(kept, permitted: true))
    #expect(history.setPinned(kept.id, true))
    #expect(history.add(removed, permitted: true))
    let clip = store.add(clip: ClipDraft(title: "Garden", properties: [], body: "Light"), source: "Safari")
    model.items = history.rows + store.items
    #expect(model.groups.first?.0 == "Pinned")
    model.filter = .clipped
    #expect(model.groups.flatMap { $0.1 }.map(\.id) == [clip])
    model.filter = .said
    model.query = "tues"
    #expect(model.groups.flatMap { $0.1 }.map(\.id) == [removed.id])
    #expect(history.clearAll())
    model.items = history.rows + store.items
    #expect(model.groups.isEmpty)
    #expect(history.pinned(kept.id))
    #expect(store.item(clip) != nil)
    #expect(history.items.map(\.id) == [kept.id])
    await store.settled()
}

@MainActor @Test func clipUsesActualExtentAndIgnoresAnOldAnswer() {
    _ = NSApplication.shared
    let card = ClipCard()
    let draft = ClipDraft(title: "Garden", properties: [], body: "Watch the light.")
    card.orderPanel = { _ in }
    let first = card.begin("Reading", site: "Safari")
    card.present()
    let extractingHeight = card.panel.frame.height
    #expect(extractingHeight > 40 && !card.panel.isVisible)
    let second = card.begin("Reading", site: "Preview")
    #expect(!card.offer(draft, token: first, storeID: nil, visibleOnly: true))
    #expect(card.offer(draft, token: second, storeID: nil))
    #expect(!card.partial && card.detail.contains("Preview") && card.detail.contains("3 words"))
    let third = card.begin("Reading", site: "Preview")
    #expect(card.offer(draft, token: third, storeID: nil, visibleOnly: true))
    #expect(card.partial)
    #expect(card.panel.frame.width == 340)
    #expect(card.panel.frame.height > extractingHeight)
    card.dismiss()
}

@MainActor @Test func onlyAnUnconfirmedReturnOffersRecheck() {
    let setup = SetupSession()
    setup.allowed = Set(SetupSession.order.dropLast())
    let token = UUID()
    setup.track(token, grant: .inputMonitoring, waiting: false)
    setup.leftWindow()
    setup.track(token, grant: .inputMonitoring, waiting: true)
    #expect(!setup.canRecheck)
    setup.returnedToWindow()
    #expect(setup.canRecheck && setup.retryGrant == .inputMonitoring)
    setup.allowed.insert(.inputMonitoring)
    #expect(setup.next == nil && setup.retryGrant == nil)
    setup.allowed.remove(.speech)
    setup.track(UUID(), grant: .speech, waiting: true)
    setup.returnedToWindow()
    #expect(!setup.canRecheck)
}

@MainActor @Test func correctionPromptDoesNotTakeFocusAndExpiresWithoutSaving() throws {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    var inbox = VocabularyInbox()
    inbox.suggest(term: "Koda", from: "Coda", source: .correction, app: LearningApp(id: "editor", name: "Editor"))
    let suggestion = try #require(inbox.pending.first)
    pill.choose = { _, _ in Issue.record("Unexpected automatic approval") }
    pill.show(.done(suggestion.label), now: 1, prompt: suggestion)
    #expect(!pill.panel.canBecomeKey && !pill.panel.canBecomeMain && !pill.panel.ignoresMouseEvents)
    #expect(pill.state.prompt?.id == suggestion.id)
    pill.panel.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    pill.tick(now: 10)
    #expect(pill.content == nil && pill.panel.ignoresMouseEvents)
    pill.show(.done(suggestion.label), now: 12, prompt: suggestion)
    pill.show(.listening, now: 13)
    #expect(pill.state.prompt == nil)
}

@MainActor @Test func correctionConsentAlwaysShowsBothSpellings() throws {
    _ = NSApplication.shared
    let pill = RecordingPill()
    pill.orderPanel = { _ in }
    var inbox = VocabularyInbox()
    for source in ["Insert", "Paste", "Copied"] {
        inbox.suggest(term: "Preferred", from: source, source: .correction)
        let item = try #require(inbox.pending.last)
        pill.show(.done(item.label), now: 1, prompt: item)
        #expect(pill.state.sign != .tick)
        #expect(pill.state.label == item.label)
    }
}
