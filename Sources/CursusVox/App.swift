import AppKit
import os
import AVFoundation
import ApplicationServices
import CursusPlatform
import CursusCore
import Carbon
import Speech
import ServiceManagement

@MainActor final class Application: NSObject, NSApplicationDelegate {
    let policy = Policy(clock: MonotonicClock())
    let destination = NativeContext()
    let speech = LocalSpeech(displayActivity: .system)
    let correctionWatch = CorrectionWatch()

    let vocabularyInbox = LocalSettings(key: "vocabularyInboxV1", initial: VocabularyInbox()) // gitleaks:allow -- UserDefaults storage name, not a credential.
    let languageWindow = LanguageWindow()
    var retryTask: Task<Void, Never>?
    var outboxPurgedAt: TimeInterval = 0
    let keys = GlobalKeys()
    let permissionPrompts = PermissionPrompts()
    var clipTask: Task<Void, Never>?
    var clipPermit: EffectPermit?
    // A clip that hangs must not swallow every later shortcut: after `clipDeadline` the next
    // press abandons the stalled run and starts a fresh one (2026-11-01).
    static let clipDeadline: TimeInterval = 20
    var clipStartedAt = Date.distantPast
    var clipRun: UUID?
    // The clip store and the review card, made on first use.
    let clipboard = ClipboardStore(defaults: .standard)
    var cardStorage: ClipCard?
    let defaults = UserDefaults.standard
    var item: NSStatusItem!
    var timer: Timer?
    var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    var pill: RecordingPill!
    var home: HomePanel!
    var onboarding: Onboarding!
    var pillActive = false
    private var pendingRetryNotice: (message: String, ok: Bool)?
    // While a clip runs it owns the pill: the dictation it cancelled doesn't hide its progress.
    var clipOwnsPill = false
    // Text-free trace of each clip (front app id and outcome), for `log show --predicate 'category == "clip"'`.
    static let clipLog = Logger(subsystem: AppIdentity.current.id, category: "clip")
    var namesSeen: [(at: Date, words: [String], language: String)] = []
    var logTracker = RecordingLogTracker()
    var ledger = RecordingLedger()
    var deliveringGeneration: UInt64?
    var lastFocusTookNoText = false
    var historyGeneration: UInt64?
    var previousApp: NSRunningApplication?
    var checkedAt: TimeInterval = 0
    var nextExpiry = Date.distantFuture
    var nextAudioExpiry: ContinuousClock.Instant?
    var pumping = false
    var quitting = false
    let focusCache = FocusCache()
    var focusObservedAt: TimeInterval = 0
    var pumpScheduled = false
    var observationTask: Task<Void, Never>?
    var observationRevision: UInt64 = 0
    var deliveryTask: Task<Void, Never>?
    var deliveryPermit: EffectPermit?
    var deliveryAuthority: DeliveryAuthority?
    // The seed list plus the user's own words, kept in defaults (never transcripts).
    var preferences: MacPreferences { MacPreferences(defaults: defaults) }
    var savedDictionary: HomePanel.DictionaryValues { preferences.dictionary }
    func saveDictionary(_ dictionary: (terms: [String], replacements: [String: String])) {
        // A word the user takes out, however it got in, is never added back automatically.
        let kept = Set(dictionary.terms.map { $0.lowercased() })
        let removed = savedDictionary.terms.map { $0.lowercased() }.filter { !kept.contains($0) }
        if !removed.isEmpty {
            let before = Set(defaults.stringArray(forKey: "removedNames") ?? [])
            defaults.set(Array(before.union(removed)).sorted(), forKey: "removedNames")
        }
        let old = savedDictionary
        let revision = defaults.integer(forKey: "dictionaryRevision") + 1
        var versions = defaults.dictionary(forKey: "dictionaryEntryVersions") as? [String:Int] ?? [:]
        let oldWords = Dictionary(old.terms.map { ($0.lowercased(),$0) },uniquingKeysWith: { a,_ in a })
        let newWords = Dictionary(dictionary.terms.map { ($0.lowercased(),$0) },uniquingKeysWith: { a,_ in a })
        for key in Set(oldWords.keys).union(newWords.keys) where oldWords[key] != newWords[key] { versions["term:"+key] = revision }
        for key in Set(old.replacements.keys).union(dictionary.replacements.keys) where old.replacements[key] != dictionary.replacements[key] { versions["rule:"+key.lowercased()] = revision }
        defaults.set(revision,forKey: "dictionaryRevision"); defaults.set(versions,forKey: "dictionaryEntryVersions")
        let hints = (defaults.stringArray(forKey: "recognitionOnlyTerms") ?? []).filter { kept.contains($0.lowercased()) }
        defaults.set(hints, forKey: "recognitionOnlyTerms")
        defaults.set(dictionary.terms, forKey: "dictionaryTerms")
        defaults.set(dictionary.replacements, forKey: "dictionaryReplacements")
    }
    var vocabulary: Vocabulary { vocabulary(for: nil) }
    func vocabulary(for appID: String?) -> Vocabulary {
        let terms = Vocabulary.seed + (defaults.stringArray(forKey: "dictionaryTerms") ?? [])
        let hints = defaults.stringArray(forKey: "recognitionOnlyTerms") ?? []
        var merged = Vocabulary.seedReplacements
        if let user = defaults.dictionary(forKey: "dictionaryReplacements") as? [String: String] {
            for (k, v) in user { merged[k] = v }
        }
        return Vocabulary.effective(terms: terms,
                          replacements: vocabularyInbox.value.replacements(for: appID, manual: merged),
                          takeBacks: takeBackPhrases, recognitionOnly: hints)
    }
    var takeBackPhrases: [String] { defaults.stringArray(forKey: "takeBackPhrases") ?? TakeBack.defaults }
    var strictBundleIDs: [String] {
        // An explicitly saved empty list must not restore the seed.
        if defaults.object(forKey: "strictBundleIDs") != nil { return defaults.stringArray(forKey: "strictBundleIDs") ?? [] }
        return CleanupContext.terminals.sorted()
    }
    func nonCredentialApp(_ app: NSRunningApplication?) -> NSRunningApplication? {
        guard let app, !CaptureAdmission.isCredentialApplication(name: app.localizedName, bundleID: app.bundleIdentifier) else { return nil }
        return app
    }
    func cleanupContext() -> CleanupContext {
        let front = NSWorkspace.shared.frontmostApplication
        // Keep credential apps out of cleanup context.
        let app = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? previousApp : front
        return CleanupContext(app: nonCredentialApp(app)?.localizedName, bundleID: app?.bundleIdentifier,
                              style: CleanupContext.style(for: app?.bundleIdentifier, custom: strictBundleIDs))
    }
    var mayKeepDictation: Bool {
        let app = NSWorkspace.shared.frontmostApplication
        return DictationHistory.permits(secure: currentContext().secure, app: app?.localizedName, bundleID: app?.bundleIdentifier)
    }
    var pendingDeliveries: [CommitToken] = []
    var shortcutFailure: String?
    var shortcutsSuspended = false

    let micLight = NSView(frame: NSRect(x: 0, y: 0, width: 4, height: 4))
    let polish = LocalPolish()
    lazy var dictations = DictationHistory()
    var historyNotice: String?
    var historyIDs = [UInt64: UUID]()
    lazy var spoken = SpokenTotals(defaults: defaults)
    private lazy var usageDirectory = AppIdentity.current.supportFolder()
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildMainMenu()
        // Restore the clipboard after a qualified paste.
        policy.setCopyEnabled(true)
        policy.setBinding(preferences.binding)
        keys.controlOptionChords = policy.binding == .controlOption
        polish.setEnabled(preferences.polish)
        defaults.register(defaults: ["openAtLogin": AppIdentity.current.opensAtLoginByDefault,
            "learnCorrections": true, "autoAddNames": true, "showKoa": true, "clipKey": 13])
        speech.recordedFacts = { [weak self] facts in
            guard let self else { return }
            ledger.recognized(facts)
        }
        speech.cleanup = { [weak self] raw, budget, context in
            guard let self else { return CleanupOutcome(text: raw, model: nil, millis: 0, note: nil) }
            let vocabulary = context.vocabulary ?? vocabulary
            return await context.process(raw, vocabulary: vocabulary) { rules in
                let outcome = await polish.apply(rules, budget: budget, language: context.language)
                guard context.savedConfiguration == nil, let target = observedPillTarget() else { return outcome }
                let formatted = await destination.formattedForInsertion(outcome.text, target: target)
                guard observedPillTarget() == target, formatted.utf8.count <= Policy.textLimit else { return outcome }
                return CleanupOutcome(text: formatted, model: outcome.model, millis: outcome.millis, note: outcome.note)
            }
        }
        pill = RecordingPill()
        pill.meterLevel = { [weak self] in self?.speech.level ?? 0 }
        speech.previewEnabled = true
        speech.observePreview(allowed: { [weak self] id in
            guard let self, !quitting, policy.activeGeneration == id else { return false }
            return PillDisplay.active(policy.state) == .listening && !currentContext().secure
        }) { [weak self] _, live, pending, unavailable in
            self?.pill.preview(live, pending: pending, unavailable: unavailable, now: ProcessInfo.processInfo.systemUptime)
        }
        home = HomePanel(); onboarding = Onboarding()
        buildStatusItem(); wireHome(); wireOnboarding()
        spoken.retainPending(in: dictations.items)
        refreshTotals()
        updateHomeHistory(); clipboardChanged()
        Task { [weak self] in
            guard let self else { return }
            await destination.setRestoreEnabled(true)
            await destination.setChanged { [weak self] in
                MainActor.assumeIsolated { self?.scheduleObservation() }
            }
        }
        speech.updated = { [weak self] in
            guard let self else { return }
            for (generation, entry) in ledger.delivered(inFlight: inFlight) { writeLog(generation, entry, failure: entry.failure) }
            refresh(); onboarding.refresh()
        }
        speech.event = { [weak self] event in
            guard let self, !quitting else { return }
            spoken.observe(event, policy: policy)
            policy.send(event); checkDeliveryAuthority(); pump()
        }
        // Dispatched asynchronously off the CGEventTap callback so AppKit/Clipboard work never blocks the tap.
        keys.chord = { [weak self] code, claim in
            guard let self, !quitting, !shortcutsSuspended else { return false }
            if CaptureRoute(keyCode: code) != nil, code == Int64(home.clipKey), claim() {
                DispatchQueue.main.async { [weak self] in self?.captureScreen() }
                return true
            }
            return false
        }
        keys.receive = { [weak self] event, claim in
            guard let self, !quitting, !shortcutsSuspended else { return }
            let context = focusCache.read(at: ProcessInfo.processInfo.systemUptime,
                                          secureInput: IsSecureEventInputEnabled())
            // A pending manual paste can outlive the recording.
            if case .escape = event { invalidateDelivery() }
            if case .escape(false) = event, !policy.isActive { retryTask?.cancel() }
            if context.secure { retryTask?.cancel() }
            let wasActive = policy.isActive
            policy.key(event, context: context, claim: claim)
            // While idle nothing watches the focused field, and it could be a password.
            if !wasActive, policy.isActive { observe() }
            keys.dictationActive = policy.isActive
            checkDeliveryAuthority()
            schedulePump()
        }
        keys.unavailable = { [weak self] in
            guard let self else { return }
            invalidateDelivery()
            shortcutFailure = keys.paused ? "Shortcuts paused. Retry in Setup." : "Restarting shortcuts"
            item.button?.toolTip = shortcutFailure
            policy.setListener(Listener()); schedulePump()
            if keys.paused, !policy.isActive {
                pill.show(.failed("Shortcuts paused. Open Mercurius to retry."), now: ProcessInfo.processInfo.systemUptime)
            }
        }
        installNotifications()
        setPolling(fast: true)
        updateShortcutSuspension()
        ensureShortcuts(); pump()
        if preferences.setupRequired(granted: SystemChecks.granted) {
            showOnboarding()
        }
    }
    func buildMainMenu() {
        // An accessory app still needs these for Cmd-Q, Cmd-W and editing in its windows.
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit \(AppIdentity.current.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        for (title, submenu) in [(AppIdentity.current.name, appMenu), ("Edit", edit), ("Window", window)] {
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: ""); entry.submenu = submenu
            main.addItem(entry)
        }
        NSApp.mainMenu = main
    }
    func buildStatusItem() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Artwork.helmet()
        if let button = item.button {
            micLight.wantsLayer = true
            micLight.layer?.backgroundColor = NSColor(srgbRed: 1, green: 91/255, blue: 24/255, alpha: 1).cgColor
            micLight.isHidden = true; button.addSubview(micLight)
            micLight.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([micLight.widthAnchor.constraint(equalToConstant: 4),
                micLight.heightAnchor.constraint(equalToConstant: 4),
                micLight.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -2),
                micLight.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -3)])
        }
        item.button?.setAccessibilityLabel("Mercurius dictation")
        item.button?.target = self; item.button?.action = #selector(statusClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    @objc func statusClicked() {
        if onboarding.isVisible { onboarding.bringForward(); return }
        if home.isShown { home.hide() } else { openPanel(.home) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if onboarding.isVisible { onboarding.bringForward() } else { openPanel(.home) }
        return false
    }
    func openPanel(_ page: HomePanel.Page) {
        guard let button = item.button else { return }
        historyNotice = dictations.takeRecoveryNotice() ?? historyNotice
        rememberFrontApp(); refreshHome(); home.show(from: button, page: page); setPolling(fast: true)
        if page == .home, let notice = pendingRetryNotice {
            pendingRetryNotice = nil
            home.clipboardMessage(notice.message, ok: notice.ok)
        }
    }
    private var meter: NativeAudio?
    private var meterUntil = 0.0

    private func toggleMicTest() {
        if meter != nil { stopMicTest(); return }
        guard !shortcutsSuspended, !policy.isActive, SystemChecks.microphone else {
            home.micProblem = "Finish setup and stop dictating before testing."
            return
        }
        let audio = NativeAudio()
        do {
            try audio.prepare(); try audio.start()
            meter = audio; meterUntil = ProcessInfo.processInfo.systemUptime + 10
            home.testingMic = true; home.micProblem = nil
        } catch {
            audio.close(); home.micProblem = "Couldn’t start this microphone."
        }
    }
    private func stopMicTest() {
        meter?.close(); meter = nil
        home.testingMic = false; home.level = 0
    }
    func wireHome() {
        home.fn = policy.binding == .fn
        home.clipKey = defaults.integer(forKey: "clipKey") == 17 ? 17 : 13
        home.polish = preferences.polish
        home.setPolish = { [weak self] on in
            self?.defaults.set(on, forKey: LocalPolish.setting)
            self?.polish.setEnabled(on)
        }
        home.showKoa = defaults.bool(forKey: "showKoa")
        home.setKoa = { [weak self] on in
            guard let self else { return }
            defaults.set(on, forKey: "showKoa")
            pill.showKoa = on; onboarding.state.showKoa = on
        }
        pill.showKoa = home.showKoa; onboarding.state.showKoa = home.showKoa
        pill.hideKoa = { [weak self] in self?.home.showKoa = false; self?.home.setKoa(false) }
        pill.retry = { [weak self] id in
            guard let item = AudioOutbox.shared.list().first(where: { $0.id == id }) else {
                self?.retryFeedback("The recording is no longer available.", ok: false, foreground: true)
                return
            }
            self?.retryRecording(item)
        }
        home.setLogin = { [weak self] on in
            self?.defaults.set(on, forKey: "openAtLogin")
            self?.applyOpenAtLogin(userAsked: true)
        }
        applyOpenAtLogin()
        home.setBinding = { [weak self] fn in self?.changeBinding(fn) }
        home.setClip = { [weak self] code in
            guard let self, code != home.clipKey else { return }
            changeShortcut {
                home.clipKey = code
                defaults.set(code, forKey: "clipKey")
            }
        }
        home.clear = { [weak self] in
            guard let self else { return }
            retryTask?.cancel(); pendingRetryNotice = nil
            guard dictations.clearAll() else { clipboardChanged(); return }
            historyNotice = nil
            spoken.retainPending(in: dictations.items)
            historyIDs = historyIDs.filter { dictations.pinned($0.value) }
            if !policy.isActive { policy.clear() }
            namesSeen.removeAll()
            correctionWatch.stop()
            lastDelivery = nil
            refreshHome()
        }
        home.quit = { NSApp.terminate(nil) }
        home.closed = { [weak self] in self?.stopMicTest(); self?.historyNotice = nil; self?.windowClosed() }
        home.testMicrophone = { [weak self] in self?.toggleMicTest() }
        home.stopMicrophone = { [weak self] in self?.stopMicTest() }
        home.chooseLanguages = { [weak self] in self?.home.hide(); self?.showLanguages() }
        home.saveDictionary = { [weak self] value in self?.saveDictionary(value) }
        home.retry = { [weak self] item in self?.retryRecording(item) }
        home.clipboardAction = { [weak self] action, item in self?.clipboardAction(action, item) }
        correctionWatch.learned = { [weak self] fix, app in
            guard let self, mayKeepDictation, !policy.isActive else { return }
            offer(fix, app: app, popup: !clipOwnsPill && !home.isShown)
        }
        home.chooseRule = { [weak self] id, choice in self?.chooseRule(id, choice, popup: false) }
        pill.choose = { [weak self] id, choice in
            guard let self, !policy.isActive, !clipOwnsPill, mayKeepDictation else { return }
            chooseRule(id, choice, popup: true)
        }
        home.suggestEdit = { [weak self] original, edited in
            guard let self, mayKeepDictation, let latest = dictations.items.last, latest.text == original,
                  case let .learned(fix) = CorrectionLearner.compare(before: original, pastedAt: 0,
                    pasted: original, now: edited) else { return false }
            let app = lastDelivery?.row == latest.id ? lastDelivery?.app : nil
            return offer(fix, app: app, popup: false)
        }
        clipboard.changed = { [weak self] in self?.clipboardChanged() }
        Task { [clipboard] in await clipboard.importFromVault() }
    }

    func clipboardChanged() {
        home.items = dictations.rows + clipboard.items.filter { $0.kind != .dictation }
        home.hasDamagedHistory = dictations.damagedExpiry != nil
        home.problem = dictations.problem ?? historyNotice ?? clipboard.problem
    }

    func historyAction(_ action: HomePanel.ClipboardAction, _ row: ClipboardStore.Item) -> (ok: Bool, message: String)? {
        guard let item = dictations.items.first(where: { $0.id == row.id && $0.retained(at: Date()) }) else {
            return (false, "This dictation is no longer available.")
        }
        defer { updateHomeHistory(); clipboardChanged() }
        switch action {
        case .pin:
            guard dictations.setPinned(item.id, !item.pinned) else { return (false, "Couldn’t change the pin.") }
            spoken.retainPending(in: dictations.items)
            return (true, item.pinned ? "Unpinned" : "Pinned")
        case .delete:
            guard dictations.delete(item.id) else { return (false, "Couldn’t delete this dictation.") }
            if !policy.isActive, let recovery = policy.recovery, historyIDs[recovery.generation] == item.id { policy.clear() }
            historyIDs = historyIDs.filter { $0.value != item.id }
            spoken.retainPending(in: dictations.items)
            return (true, "Deleted")
        case .copy:
            guard mayKeepDictation else { return (false, "Copy is paused in protected fields.") }
            if let problem = verifiedCopy(item.text) { return (false, "Not copied: " + problem) }
            spoken.copied(item.id)
            refreshTotals()
            return (true, "Copied")
        case .save:
            let draft = ClipDraft(title: String(item.text.prefix(64)), properties: [], body: item.text)
            let id = clipboard.add(clip: draft, source: item.appName)
            guard let note = clipboard.item(id) else { return (false, "Couldn’t create a note.") }
            return clipboardAction(.save, note)
        default: return nil
        }
    }
    private func refreshTotals() {
        home.totals.refresh(words: spoken, directory: usageDirectory)
    }

    func refreshHome() {
        home.totals.checkDay(words: spoken, directory: usageDirectory)
        updateHomeHistory()
        clipboardChanged()
        home.dictionary = savedDictionary
        syncLearning()
        home.latestText = mayKeepDictation ? dictations.items.last?.text : nil
        var seen = Set<String>()
        home.recent = Array(vocabularyInbox.value.accepted.sorted { $0.revision > $1.revision }
            .map(\.term).filter { seen.insert($0).inserted }.prefix(12))
        home.language = SpeechLanguageStore.recognitionOrder.first.map(SpeechLanguageStore.name) ?? "Automatic"
        home.microphone = AVCaptureDevice.default(for: .audio)?.localizedName ?? "System default"
        if shortcutsSuspended || keys.paused {
            home.openSetup = { [weak self] in self?.keys.resume(); self?.showOnboarding() }
        } else { home.openSetup = nil }
    }
    func showLanguages() {
        languageWindow.changed = { [weak self] in
            guard let self else { return }
            onboarding.state.checkLanguage(); onboarding.refresh(force: true)
        }
        languageWindow.show()
    }
    func wireOnboarding() {
        let state = onboarding.state
        state.request = { [weak self] grant in
            guard let self, onboarding.state.next == grant, !permissionPrompts.isRequesting else { return }
            Task { [weak self] in
                guard let self, onboarding.isVisible, onboarding.state.next == grant,
                      !SystemChecks.granted(grant), !permissionPrompts.isRequesting else { return }
                defaults.set(true, forKey: "permissionWalk")
                await permissionPrompts.receive(.request(grant))
            }
        }
        state.resume = { [weak self] token in self?.permissionPrompts.resume(token) }
        state.openPane = { [weak self] grant, token in
            guard let self, onboarding.isVisible else { return }
            permissionPrompts.openPane(grant, token: token, granted: SystemChecks.granted)
        }
        state.choose = { [weak self] in self?.showLanguages() }
        onboarding.closed = { [weak self] in
            guard let self else { return }
            if !quitting {
                defaults.removeObject(forKey: "permissionWalk")
                if let token = permissionPrompts.token { permissionPrompts.resume(token) }
            }
            NSApp.setActivationPolicy(.accessory)
            windowClosed()
        }
        permissionPrompts.keyboardSetupFinished = { [weak self] in self?.keys.resume() }
        permissionPrompts.changed = { [weak self] in
            guard let self, !quitting else { return }
            onboarding.state.track(permissionPrompts.token, grant: permissionPrompts.pendingGrant,
                                   waiting: permissionPrompts.awaitingSettings)
            if !permissionPrompts.isRequesting { defaults.removeObject(forKey: "permissionWalk") }
            updateShortcutSuspension()
            onboarding.refresh(force: true)
            if !shortcutsSuspended { ensureShortcuts() }
        }
    }
    // Never listen for shortcuts or inspect the focused field during a
    // permission handoff, including a trip to Settings outside onboarding.
    func updateShortcutSuspension() {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let suspend = permissionPrompts.isRequesting || front == "com.apple.systempreferences"
            || !SetupSession.order.allSatisfy(SystemChecks.granted)
        guard shortcutsSuspended != suspend else { return }
        shortcutsSuspended = suspend
        if suspend {
            retryTask?.cancel()
            stopMicTest()
            keys.close()
            invalidateDelivery()
            if policy.listener.selected { policy.setListener(Listener()) }
            shortcutFailure = "Shortcuts paused during setup"
            pill?.hide()
        }
        scheduleObservation()
    }

    func ensureShortcuts() {
        guard !quitting, !shortcutsSuspended, NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.systempreferences", keys.mayStart, !keys.active else { return }
        guard !policy.listener.selected else { return }
        guard SystemChecks.accessibility, SystemChecks.inputMonitoring else {
            shortcutFailure = "Finish setup to use the shortcut"
            return
        }
        if keys.enable() {
            shortcutFailure = nil
            item.button?.toolTip = nil
            policy.setListener(Listener(shortcutsEnabled: true, suppressingTapActive: true,
                                        competingBindingsAcknowledged: true))
        }
        refresh(); onboarding.refresh()
    }
    func observe() {
        guard !quitting, !shortcutsSuspended, observationTask == nil else { return }
        let requestedAt = ProcessInfo.processInfo.systemUptime
        let revision = observationRevision
        focusObservedAt = requestedAt
        observationTask = Task { [weak self, destination] in
            let context = await destination.snapshot()
            guard let self else { return }
            observationTask = nil
            guard !quitting, !Task.isCancelled, observationRevision == revision else { return }
            if let deliveryPermit {
                deliveryAuthority?.observe(context, permit: deliveryPermit)
            }
            if context.secure { retryTask?.cancel() }
            focusCache.update(context, at: requestedAt)
            policy.send(.observed(context)); checkDeliveryAuthority(); pump()
        }
    }
    func scheduleObservation() {
        observationRevision &+= 1
        invalidateDelivery(); focusCache.invalidate()
        policy.send(.observed(Context(destination: nil, secureEventInput: IsSecureEventInputEnabled())))
        pump()
        observe()
    }
    func invalidateDelivery() { deliveryPermit?.revoke() }
    func checkDeliveryAuthority() {
        guard let authority = deliveryAuthority else { return }
        if !authority.valid(controller: policy.generation, recovery: policy.recovery?.generation,
                            secure: IsSecureEventInputEnabled()) { invalidateDelivery() }
    }
    func currentContext() -> Context {
        focusCache.read(at: ProcessInfo.processInfo.systemUptime, secureInput: IsSecureEventInputEnabled())
    }
    func schedulePump() {
        guard !pumpScheduled, !quitting else { return }
        pumpScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pumpScheduled = false
            self.pump()
        }
    }
    // Anything on screen or under way needs quick, regular checks. With nothing going on, macOS
    // reports app and focus changes itself, so a slow check is enough and lets the Mac rest.
    var isBusy: Bool {
        policy.isActive || deliveryTask != nil || !pendingDeliveries.isEmpty || retryTask != nil || clipTask != nil
            || meter != nil || pill.content != nil || home.isShown || onboarding.isVisible
            || permissionPrompts.awaitingSettings
    }
    func setPolling(fast: Bool) {
        let interval = fast ? 0.05 : 0.5
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        let next = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        next.tolerance = fast ? 0 : 0.2
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }
    func poll() {
        guard !quitting else { return }
        defer { setPolling(fast: isBusy) }
        let now = ProcessInfo.processInfo.systemUptime
        if permissionPrompts.awaitingSettings && now - checkedAt >= 1 {
            let settings = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences"
            permissionPrompts.settle(granted: SystemChecks.granted, settingsInFront: settings)
        }
        if retryTask != nil && (IsSecureEventInputEnabled() || (now - focusObservedAt >= 0.2 && !mayKeepDictation)) {
            retryTask?.cancel()
        }
        if now - focusObservedAt >= 0.2, isBusy || policy.recovery != nil { observe() }
        else if IsSecureEventInputEnabled() {
            invalidateDelivery()
            policy.send(.observed(Context(destination: nil, secureEventInput: true)))
        }

        policy.send(.tick)
        // These use their own clocks, even when no policy action is emitted.
        speech.purgeExpiredFacts(now: now)
        checkDeliveryAuthority()
        if policy.isActive && speech.permissionsRevoked { policy.send(.interrupted("Permission revoked")) }
        // Drain cancellation before polling an adapter that belongs to that session.
        pump()
        if Self.retentionDue(nextExpiry, audio: nextAudioExpiry, now: Date(), instant: .now) { refresh() }
        speech.poll()
        if policy.listener.selected { keys.checkHealth() }
        if now - checkedAt >= 1 {
            checkedAt = now
            updateShortcutSuspension()
            ensureShortcuts()
            onboarding.refresh()
            if now - outboxPurgedAt >= 60 {
                outboxPurgedAt = now; AudioOutbox.shared.purge()
                Task.detached(priority: .utility) { ClipsVault.purge() }
                Task { [clipboard] in await clipboard.dropMissingNotes() }
            }
            // Dictation history has its own seven-day expiry.
            clipboard.purge()
            if home.isShown { refreshHome() }
        }
        // Focus and panel visibility can change without a recording transition.
        if let active = PillDisplay.active(policy.state) { updateActivePill(active, now: now) }
        if meter != nil && (now >= meterUntil || !home.isShown || meter?.failure != nil || IsSecureEventInputEnabled()) {
            stopMicTest()
        }
        if home.isShown { home.level = Double(meter?.level ?? speech.level) }
        updateLight()
        if (pill.state.prompt != nil || pill.state.undoID != nil) && !mayKeepDictation { pill.hide() }
        if pill.content != .listening { pill.tick(now: now) }
        if defaults.bool(forKey: "learnCorrections") { correctionWatch.tick(now: now) }
        pump()
    }
    static func pumpActions(_ policy: Policy, handle: ([Action]) -> Void, finish: () -> Void,
                            refresh: () -> Void) {
        var batch = policy.drainActions()
        let changed = !batch.isEmpty
        while !batch.isEmpty {
            handle(batch)
            batch = policy.drainActions()
        }
        finish()
        if changed { refresh() }
    }
    func pump() {
        guard !pumping, !quitting else { return }
        defer { keys.dictationActive = policy.isActive; if isBusy { setPolling(fast: true) } }
        pumping = true
        Self.pumpActions(policy, handle: { batch in
            for action in batch {
                switch action {
                case let .startupRequested(id):
                    stopMicTest()
                    if let previous = logTracker.started(id) {
                        // The next recording started before the last one settled.
                        finishLog(previous, failure: nil)
                    }
                    // The mic starts at once so the first word isn't clipped; a tap
                    // shorter than Policy.minimumHeld is discarded by the policy.
                    if policy.activeGeneration == id {
                        var context = cleanupContext()
                        guard !shortcutsSuspended, !permissionPrompts.isRequesting,
                              SetupSession.order.allSatisfy(SystemChecks.granted), mayKeepDictation else {
                            policy.send(.observed(Context(destination: nil, secureEventInput: true)))
                            continue
                        }
                        ledger.register(id)
                        correctionWatch.stop()
                        if let front = NSWorkspace.shared.frontmostApplication, let bundle = front.bundleIdentifier,
                           bundle == context.bundleID, CorrectionWatch.allowsLearning(bundleID: bundle, name: front.localizedName),
                           vocabularyInbox.value.rules.contains(where: { !$0.everywhere && $0.suggestion.app?.id == bundle }) {
                            let process = "\(front.processIdentifier):\(front.launchDate?.timeIntervalSince1970 ?? -1)"
                            policy.bindVocabulary(to: process, generation: id)
                            context.vocabulary = vocabulary(for: bundle)
                        } else {
                            context.vocabulary = vocabulary
                        }
                        speech.startup(id, context: context)
                    }
                case let .sampleStartClipboard(id):
                    if policy.copyEnabled && policy.activeGeneration == id && !IsSecureEventInputEnabled() {
                        policy.send(.startClipboardSample(id, NSPasteboard.general.changeCount))
                    }
                case let .captureStarted(id):
                    if policy.activeGeneration == id { speech.capture(id) }
                case let .finalizeRequested(id, _): speech.finalize(id)
                case let .saveTimedOutAudio(id):
                    let saved = speech.saveTimedOutAudio(id)
                    policy.reportTimedOutAudio(id, saved: saved, problem: AudioOutbox.shared.problem)
                case let .closeAdapters(id):
                    speech.close(id, keepingForHistory: policy.recovery?.generation == id && mayKeepDictation)
                case .status(let message) where message.contains("secure input"):
                    pill.show(.failed("Paused in a password box"), now: ProcessInfo.processInfo.systemUptime)
                case let .manualDeliveryFailed(id, message):
                    if id == policy.generation, !policy.isActive, !clipOwnsPill {
                        pill.show(.failed(message), now: ProcessInfo.processInfo.systemUptime)
                    }
                case let .decision(id, outcomes):
                    spoken.decided(id, outcomes: outcomes,
                                   permitted: policy.generation == id && mayKeepDictation,
                                   row: historyIDs[id])
                    refreshTotals()
                case let .commitReady(token): pendingDeliveries.append(token)
                case .recoveryCleared: speech.dropCheckpoint()
                default: break
                }
            }
        }, finish: {
            pumping = false
            let recoveryGeneration = policy.recovery?.generation
            pendingDeliveries.removeAll { $0.generation != recoveryGeneration }
            checkDeliveryAuthority()
        }, refresh: refresh)
        beginDelivery()
    }
    static func deliveryContext(_ token: CommitToken, policy: Policy, read: () async -> Context,
                                observed: () -> Void) async -> Context {
        if let focus = policy.deliveryFocus(for: token) { return focus }
        let focus = await read()
        policy.send(.observed(focus))
        observed()
        return focus
    }
    func beginDelivery() {
        guard !quitting, deliveryTask == nil, !pendingDeliveries.isEmpty else { return }
        let token = pendingDeliveries.removeFirst()
        deliveryTask = Task { [weak self, destination] in
            guard let self else { return }
            deliveringGeneration = token.generation
            defer {
                deliveryPermit?.revoke(); deliveryPermit = nil; deliveryAuthority = nil
                deliveryTask = nil; deliveringGeneration = nil
                for (generation, entry) in ledger.delivered(inFlight: inFlight) { writeLog(generation, entry, failure: entry.failure) }
                pump()
                // The pump starts the paste that follows a copy, which still needs the saved clipboard.
                if deliveryTask == nil { Task { [destination] in await destination.forgetClipboard() } }
            }
            var context = await Self.deliveryContext(token, policy: policy, read: { await destination.snapshot() }, observed: pump)
            guard !quitting, !Task.isCancelled,
                  let recovery = policy.recovery, recovery.generation == token.generation else { return }
            context.secureEventInput = context.secureEventInput || IsSecureEventInputEnabled()
            // Clipboard sampling follows worker queries and checks the CURRENT
            // setting on the main actor. Copy Off therefore never queues a read.
            if policy.needsClipboardCounter(for: token, context: context) {
                context.clipboardCounter = NSPasteboard.general.changeCount
            }
            let permit = EffectPermit(expiresAt: min(recovery.receivedAt + Policy.recoveryLifetime,
                ProcessInfo.processInfo.systemUptime + 1))
            deliveryPermit = permit
            deliveryAuthority = DeliveryAuthority(controllerGeneration: policy.generation,
                                                   recoveryGeneration: token.generation, destination: context.destination)
            lastFocusTookNoText = context.destination.map(NativeTargets.takesNoText) ?? false
            let facts = speech.lastFacts?.generation == token.generation ? speech.lastFacts : nil
            ledger.delivering(token.generation, context: context,
                              app: nonCredentialApp(NSWorkspace.shared.frontmostApplication)?.bundleIdentifier,
                              facts: facts)
            let effect = await policy.commitAsync(token, context: context) { [weak self, destination, permit] effect in
                let result = await destination.perform(effect, permit: permit)
                await self?.recordDelivery(token.generation, result, effect: effect)
                return result
            }
            switch effect {
            case let .axInsert(_, target, _)? where policy.lastSubmittedOutcome == .insertedConfirmed:
                if defaults.bool(forKey: "learnCorrections"), let text = policy.recovery?.text {
                    let field = await destination.deliveredField(target)
                    correctionWatch.start(pasted: text, field: field, now: ProcessInfo.processInfo.systemUptime,
                        language: CorrectionWatch.spellingLanguage(facts?.language, text: facts?.raw ?? text))
                }
                do {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    guard !quitting else { return }
                    _ = await destination.restoreClipboard()
                }
            case let .pasteKey(_, target)? where policy.lastSubmittedOutcome == .pasteSentUnconfirmed:
                // Give the target app time to read the clipboard, then put the
                // user's own clipboard back unless they asked to keep the text.
                // Cancelled (quitting) leaves the transcript, never a half-read paste.
                // A blind paste (no field visible to AX) keeps the text, so it's never lost.
                if defaults.bool(forKey: "learnCorrections"), let text = policy.recovery?.text {
                    let field = await destination.deliveredField(target)
                    correctionWatch.start(pasted: text, field: field, now: ProcessInfo.processInfo.systemUptime,
                        language: CorrectionWatch.spellingLanguage(facts?.language, text: facts?.raw ?? text))
                }
                // Give the target app time to read the clipboard, then read the field once: one more
                // copy of this delivery's text than before the paste is confirmed; anything
                // else stays honestly unconfirmed.
                // An app-level paste has no field to read and keeps the text on the clipboard: no wait.
                guard target.element != NativeTargets.appLevelElement else { break }
                let delivered = recovery.text
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard !quitting else { return }
                // Secure input can start while the readback runs, before its observation clears recovery.
                if await destination.pasteLanded(target, text: delivered), !quitting,
                   !IsSecureEventInputEnabled(), !currentContext().secure {
                    policy.confirmPaste(token.generation); schedulePump()
                }
                if NativeTargets.restoresClipboard(after: target) {
                    _ = await destination.restoreClipboard()
                }
            default: break
            }
        }
    }
    private func observedPillTarget() -> Destination? {
        guard !quitting, let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return focusCache.placementTarget(at: ProcessInfo.processInfo.systemUptime,
            secureInput: IsSecureEventInputEnabled(),
            foreground: "\(app.processIdentifier):\(app.launchDate?.timeIntervalSince1970 ?? -1)")
    }
    func resultDisplay() -> PillContent? {
        PillDisplay.result(policy.lastOutcomes,
                           onDevice: true,
                           noTextField: lastFocusTookNoText,
                           transcript: policy.recovery?.text,
                           cleanup: speech.lastFacts?.generation == policy.recovery?.generation ? speech.lastFacts?.cleanup : nil,
                           recoveryGeneration: policy.recovery?.generation,
                           controllerGeneration: policy.generation)
    }
    func updateActivePill(_ active: PillContent, now: TimeInterval) {
        guard !currentContext().secure else {
            if pill.state.sign != .secure { pill.show(.failed("Paused in a password box"), now: now) }
            return
        }
        pill.handsFree = policy.state == .recordingToggle
        pill.recordingTime = policy.recordingTime
        pill.shortcut = policy.binding == .fn ? "fn" : "⌃ ⌥"
        pill.show(active, now: now)
    }
    func updateLight() {
        let recording = policy.state == .recordingHeld || policy.state == .recordingToggle
        let listening = recording || meter != nil
        if micLight.isHidden == listening {
            micLight.isHidden = !listening
            item.button?.setAccessibilityLabel(listening ? "Mercurius listening" : "Mercurius dictation")
        }
        if onboarding.isVisible, onboarding.state.pressed != recording { onboarding.state.pressed = recording }
    }
    // A previous result may still need its first permitted history write.
    // Escape during this startup can clear that recovery before capture.
    static func canDeferHistory(_ policy: Policy, saved: UInt64?) -> Bool {
        guard PillDisplay.active(policy.state) == .starting else { return false }
        return policy.recovery.map { $0.generation == saved } ?? true
    }

    func refresh() {
        guard pill != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let active = PillDisplay.active(policy.state) {
            updateActivePill(active, now: now)
            pillActive = true
        } else if pillActive {
            pillActive = false
            if clipOwnsPill { return }
            if currentContext().secure { pill.show(.failed("Stopped near a password"), now: now) }
            else if policy.message == "Stopped before capture began" { pill.show(.failed("Too short"), now: now) }
            else if policy.message.contains("Too short") || policy.message.contains("No speech") {
                pill.show(.failed(policy.message), now: now)
            } else if policy.state == .recoverableError {
                let saved = speech.recordingSave.canRetry ? speech.savedRecordingID : nil
                let message = policy.message.lowercased().contains("no speech") ? policy.message
                    : "Couldn’t write that. The recording wasn’t saved."
                pill.show(.failed(message), now: now, saved: saved)
            } else if let result = resultDisplay() { pill.show(result, now: now) }
            else { pill.hide() }
        }
        if PillDisplay.active(policy.state) == nil, let generation = logTracker.settled() {
            finishLog(generation, failure: policy.state == .recoverableError ? policy.message : nil)
        }
        updateLight()
        // Do not rescan history or the outbox between ordering the ready
        // panel and the pending audio startup task. Expiry still runs in poll.
        if Self.canDeferHistory(policy, saved: historyGeneration),
           !Self.retentionDue(nextExpiry, audio: nextAudioExpiry, now: Date(), instant: .now) { return }
        if let r = policy.recovery, r.generation != historyGeneration, mayKeepDictation {
            historyGeneration = r.generation
            let facts = speech.lastFacts?.generation == r.generation ? speech.lastFacts : nil
            let at = Date()
            let row = DictationItem(text: r.text, at: at)
            if dictations.add(row, permitted: true, checkpoint: speech.takeCheckpoint(for: r.generation)) {
                historyIDs[r.generation] = row.id
            }
            clipboardChanged()
            namesSeen.append((Date(), RepeatedTerms.terms(in: r.text),
                              CorrectionWatch.spellingLanguage(facts?.language, text: facts?.raw ?? r.text)))
            addNamesSaidOften()
        }
        let date = Date()
        if date >= nextExpiry {
            dictations.purge(now: date)
            spoken.retainPending(in: dictations.items)
            let ids = Set(dictations.items.map(\.id))
            historyIDs = historyIDs.filter { ids.contains($0.value) }
            clipboardChanged()
        }
        namesSeen.removeAll { date.timeIntervalSince($0.at) >= RepeatedTerms.namesLifetime }
        speech.purgeExpiredFacts()
        updateHomeHistory()
    }
    func updateHomeHistory() {
        let (failed, deadline) = AudioOutbox.shared.snapshot()
        nextAudioExpiry = deadline
        nextExpiry = Self.retentionDeadline(text: dictations.items.lazy.filter { !$0.pinned }.map(\.at).min(),
            names: namesSeen.lazy.map(\.at).min(), audio: failed.lazy.map(\.at).min())
        if let expiry = dictations.damagedExpiry { nextExpiry = min(nextExpiry, expiry) }
        home.showRecordings(failed)
    }
    static func retentionDue(_ deadline: Date, audio: ContinuousClock.Instant?,
                             now: Date, instant: ContinuousClock.Instant) -> Bool {
        now >= deadline || audio.map { instant >= $0 } == true
    }
    static func retentionDeadline(text: Date?, names: Date?, audio: Date?) -> Date {
        min(text?.addingTimeInterval(DictationItem.lifetime) ?? .distantFuture,
            names?.addingTimeInterval(RepeatedTerms.namesLifetime) ?? .distantFuture,
            audio?.addingTimeInterval(AudioOutbox.lifetime) ?? .distantFuture)
    }
    private func recordDelivery(_ generation: UInt64, _ result: EffectResult, effect: Effect) {
        // Clipboard-only delivery has no destination. Record the first actual
        // submission only while the front process still matches its target.
        switch (effect, result) {
        case let (.axInsert(_, target, _), .axConfirmed), let (.axInsert(_, target, _), .axSent),
             let (.pasteKey(_, target), .pasteSent):
            if mayKeepDictation, let app = nonCredentialApp(NSWorkspace.shared.frontmostApplication),
               target.process == "\(app.processIdentifier):\(app.launchDate?.timeIntervalSince1970 ?? -1)",
               let name = app.localizedName, let id = historyIDs[generation] {
                if let bundle = app.bundleIdentifier, CorrectionWatch.allowsLearning(bundleID: bundle, name: name) {
                    lastDelivery = (id, LearningApp(id: bundle, name: name))
                }
                dictations.recordDestination(id, appName: name, permitted: true)
                clipboardChanged()
            }
        default: break
        }
        ledger.record(generation, result)
    }
    func inFlight(_ generation: UInt64) -> Bool {
        speech.isFinalizing(generation) || deliveringGeneration == generation || pendingDeliveries.contains { $0.generation == generation }
    }
    // A recording ended; its line is written once its own deliveries are done.
    func finishLog(_ generation: UInt64, failure: String?) {
        guard let entry = ledger.finished(generation, inFlight: inFlight(generation), failure: failure) else { return }
        writeLog(generation, entry, failure: entry.failure)
    }
    // One text-free line per finished recording in the app's log folder.
    func writeLog(_ generation: UInt64, _ entry: RecordingLedger.Entry, failure: String?) {
        let facts = entry.facts ?? (speech.lastFacts?.generation == generation ? speech.lastFacts : nil)
        let engine = "on-device"
        let heard: DeliveryRecord.Heard = facts == nil ? .nothing
            : facts!.raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .silence : .speech
        if !entry.attempted, let reason = DeliveryRecord.discardReason(results: entry.results, heard: heard, failure: failure) {
            // Nothing reached delivery: a short tap, Esc, silence, or a startup failure.
            DeliveryLog.shared.append(DeliveryRecord(time: Date(), engine: engine, speechMs: facts?.speechMillis,
                fallback: facts?.fallback, outcome: "discarded", reason: reason))
            return
        }
        let target = entry.target
        let outcome = DeliveryRecord.outcome(entry.results)
        var reason: String?
        if outcome != "pasted" {
            if let failure { reason = failure }
            else if entry.secure { reason = "secure input" }
            else if let target {
                reason = target.classification != Classification.normal ? "\(target.classification) app"
                    : !target.editable ? "no text field" : "paste not admitted"
            } else { reason = "no focused app" }
        }
        DeliveryLog.shared.append(DeliveryRecord(time: Date(), engine: engine,
            speechModel: facts.map { _ in "apple-speech" },
            speechMs: facts?.speechMillis, fallback: facts?.fallback, cleanupModel: facts?.cleanup?.model,
            cleanupMs: facts?.cleanup?.millis, cleanupNote: facts?.cleanup?.note, app: entry.app,
            classification: target.map { "\($0.classification)" }, editable: target?.editable,
            outcome: outcome, reason: reason))
    }
    func watch(_ center: NotificationCenter, _ name: Notification.Name, _ reason: String) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.quitting else { return }
                self.stopMicTest()
                self.retryTask?.cancel()
                self.invalidateDelivery()
                self.pill?.hide()
                CaptureExecution.interrupt(self.clipTask, permit: self.clipPermit)
                self.speech.preserveForInterruption(policy: self.policy, permitted: self.mayKeepDictation)
                self.policy.send(.interrupted(reason)); self.pump()
            }
        }
        tokens.append((center, token))
    }
    func installNotifications() {
        let workspace = NSWorkspace.shared.notificationCenter
        watch(workspace, NSWorkspace.willSleepNotification, "Sleep cancelled session")
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification, "Session resign cancelled session")
        watch(workspace, NSWorkspace.screensDidSleepNotification, "Screen sleep cancelled session")
        watch(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"), "Screen lock cancelled session")
        // NativeAudio observes its own engine. A camera or unused microphone
        // disconnecting must not cancel dictation or an in-flight delivery.
        let token = workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasSuspended = self.shortcutsSuspended
                self.updateShortcutSuspension()
                if wasSuspended == self.shortcutsSuspended { self.scheduleObservation() }
            }
        }
        tokens.append((workspace, token))
        tokens += Self.observeDesktopChanges(workspace: workspace, distributed: DistributedNotificationCenter.default(),
            keys: keys, retry: { [weak self] in self?.ensureShortcuts() },
            attachPill: { [weak self] in self?.pill?.reattach() })
    }
    static func observeDesktopChanges(workspace: NotificationCenter, distributed: NotificationCenter,
        keys: GlobalKeys, retry: @escaping @MainActor @Sendable () -> Void,
        attachPill: @escaping @MainActor @Sendable () -> Void) -> [(NotificationCenter, NSObjectProtocol)] {
        // The pill can drop out of WindowServer across these while AppKit still calls it visible.
        let reattach: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.didWakeNotification), (workspace, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.activeSpaceDidChangeNotification), (.default, NSApplication.didChangeScreenParametersNotification)]
        let returns: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.didWakeNotification), (workspace, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"))]
        let pillTokens = reattach.map { center, name in
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { attachPill() }
            }
            return (center, token)
        }
        return pillTokens + returns.map { center, name in
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    if keys.resumeAfterSessionReturn() { retry() }
                }
            }
            return (center, token)
        }
    }
    // Retry owns the history write, never the current dictation's delivery.
    // A new generation only takes away permission to present foreground UI.
    static func beginRetryProgress(_ pill: RecordingPill, now: TimeInterval) -> @MainActor (Bool) -> Void {
        pill.show(.transcribing, now: now)
        return { current in
            if current, pill.content == .transcribing { pill.hide() }
        }
    }

    func retryFeedback(_ message: String, ok: Bool, foreground: Bool) {
        if home.isShown && home.page == .home {
            home.clipboardMessage(message, ok: ok)
        } else if foreground, !policy.isActive, !clipOwnsPill {
            pill.show(ok ? .done(message) : .failed(message), now: ProcessInfo.processInfo.systemUptime)
        } else {
            pendingRetryNotice = (message, ok)
        }
    }

    private var retryPermitted: Bool {
        !quitting && !shortcutsSuspended && mayKeepDictation && SetupSession.order.allSatisfy(SystemChecks.granted)
    }

    func retryRecording(_ saved: AudioOutbox.Item) {
        guard retryTask == nil, !policy.isActive, retryPermitted else {
            let message = retryTask != nil ? "Retry already in progress." :
                policy.isActive ? "Finish dictating before retrying." : "Retry unavailable. Check setup or leave the protected field."
            retryFeedback(message, ok: false, foreground: retryTask == nil)
            return
        }
        let startedAt = policy.generation
        var context = cleanupContext()
        context.vocabulary = vocabulary
        let finish = Self.beginRetryProgress(pill, now: ProcessInfo.processInfo.systemUptime)
        retryTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await speech.recover(saved, outbox: .shared, history: dictations,
                                               words: spoken, context: context, permitted: { self.retryPermitted })
            retryTask = nil
            guard !quitting else { return }
            let foreground = policy.generation == startedAt && !policy.isActive && !clipOwnsPill && pill.content == .transcribing
            finish(foreground)
            refreshHome()
            switch outcome {
            case .saved:
                if foreground && !home.isShown { openPanel(.home) }
                retryFeedback("Recovered. Choose Copy when ready.", ok: true, foreground: foreground)
            case .failed(let message):
                retryFeedback(message, ok: false, foreground: foreground)
            case .cancelled:
                retryFeedback("Retry cancelled. No text was added.", ok: false, foreground: foreground && retryPermitted)
            }
        }
    }
    private var lastDelivery: (row: UUID, app: LearningApp)?
    func syncLearning() {
        var inbox = vocabularyInbox.value
        inbox.purge()
        home.suggestions = inbox.pending
        home.learnedRules = Array(inbox.rules.reversed())
    }

    @discardableResult func offer(_ fix: CorrectionLearner.Correction, app: LearningApp?, popup: Bool) -> Bool {
        guard fix.heard != fix.correct else { return false }
        var inbox = vocabularyInbox.value
        inbox.suggest(term: fix.correct, from: fix.heard, source: .correction, app: app)
        guard let item = inbox.pending.first(where: {
            $0.app?.id == app?.id && $0.term == fix.correct && $0.from == fix.heard
        }), vocabularyInbox.commit(inbox) else { return false }
        syncLearning()
        if popup {
            pill.show(.done(item.label), now: ProcessInfo.processInfo.systemUptime, prompt: item)
        }
        return true
    }

    func chooseRule(_ id: UUID, _ choice: VocabularyInbox.Choice, popup: Bool) {
        var inbox = vocabularyInbox.value
        let oldID = inbox.rules.last?.id
        var undo: UUID?
        let message: String
        do {
            try inbox.choose(choice, id: id, manual: savedDictionary.replacements)
            guard vocabularyInbox.commit(inbox) else { throw VocabularyInbox.Failure.unavailable }
            switch choice {
            case .here, .everywhere:
                if let saved = inbox.rules.last, saved.id != oldID {
                    undo = saved.id
                    message = "Learned " + saved.suggestion.term + " · " + saved.scope
                } else { message = "Already saved" }
            case .skip: message = "Skipped"
            case .undo: message = "Undone"
            case .remove: message = "Removed"
            }
        } catch VocabularyInbox.Failure.conflict {
            message = "Rule already exists. Review it in My words."
        } catch VocabularyInbox.Failure.full {
            message = "Remove a rule in My words first."
        } catch {
            message = "Couldn’t save. Check My words."
        }
        syncLearning()
        home.learningMessage = message
        if popup {
            pill.show(.done(message), now: ProcessInfo.processInfo.systemUptime, undo: undo)
        } else if pill.state.prompt?.id == id || pill.state.undoID == id {
            pill.hide()
        }
    }

    // A dictation app that is gone after a restart looks broken: an installed copy quit on logout
    // on 2026-11-12 and nothing brought it back. On by default; the Settings switch turns it off.
    // `userAsked`: the Settings switch was just flipped. At launch, a login item someone turned off
    // in System Settings (requiresApproval) is left alone; only the switch sends them there.
    func applyOpenAtLogin(userAsked: Bool = false) {
        let item = SMAppService.mainApp
        switch (preferences.opensAtLogin, item.status) {
        case (true, .notRegistered), (true, .notFound):
            do { try item.register() }
            catch { Self.clipLog.error("open at login failed: \(error.localizedDescription, privacy: .public)") }
        case (true, .requiresApproval) where userAsked:
            SMAppService.openSystemSettingsLoginItems()
        case (false, .enabled), (false, .requiresApproval):
            do { try item.unregister() }
            catch { Self.clipLog.error("open at login removal failed: \(error.localizedDescription, privacy: .public)") }
        default: break
        }
        // The switch shows what macOS will actually do, not only what was asked.
        home.login = item.status == .enabled
    }
    func repeatedSuggestions() -> [RepeatedTerms.Suggestion] {
        let seen = namesSeen
        return RepeatedTerms.suggest(names: seen.map(\.words), existing: vocabulary) { word in
            let languages = Set(seen.compactMap { entry in
                entry.words.contains { $0.lowercased() == word.lowercased() } ? entry.language : nil
            })
            return languages.contains { CorrectionWatch.isCommonWord(word, language: $0) }
        }
    }
    // Repeated names need review too. Nothing becomes a global rule silently.
    func addNamesSaidOften() {
        guard defaults.bool(forKey: "autoAddNames") else { return }
        let skip = Set(defaults.stringArray(forKey: "removedNames") ?? [])
        var inbox = vocabularyInbox.value
        let known = Set(inbox.rules.map { $0.suggestion.term.lowercased() })
        for item in repeatedSuggestions() where !skip.contains(item.term.lowercased()) && !known.contains(item.term.lowercased()) {
            inbox.suggest(term: item.term, from: nil, source: .repeated, count: item.count)
        }
        if inbox != vocabularyInbox.value { _ = vocabularyInbox.commit(inbox) }
    }
    func rememberFrontApp() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
    }
    @objc func showOnboarding() {
        // The panel floats above ordinary windows and would cover the Allow buttons.
        rememberFrontApp(); home.hide()
        // A Dock icon until setup closes, so the window can be found again after a macOS prompt.
        NSApp.setActivationPolicy(.regular)
        onboarding.showDictationKey(fn: policy.binding == .fn); onboarding.show()
        setPolling(fast: true)
    }
    // Hand focus back to the app the user came from once our windows are gone.
    func windowClosed() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !home.isShown, !onboarding.isVisible, cardStorage?.isShown != true else { return }
            // Closing the panel by clicking another app leaves focus there.
            let stillOurs = NSWorkspace.shared.frontmostApplication?.processIdentifier
                == ProcessInfo.processInfo.processIdentifier
            if Self.mayHandBackFocus(stillOurs: stillOurs, windows: NSApp.windows) { previousApp?.activate() }
            previousApp = nil
        }
    }
    // A button in the panel can open Speech languages as the panel
    // closes; handing focus back then buried that window and looked like a crash. Popovers, the
    // pill and the confetti are untitled, so they never hold focus here.
    static func mayHandBackFocus(stillOurs: Bool, windows: [NSWindow]) -> Bool {
        stillOurs && !windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
    }
    // A menu may have been open when recording started. Check at selection,
    // before changing preferences, resetting the listener or revoking a paste.
    static func applyShortcutChange(policy: Policy, deliveryPending: Bool, home: HomePanel, change: () -> Void) {
        guard !policy.isActive, !deliveryPending else {
            home.shortcutProblem = "Finish dictating before changing shortcuts."
            return
        }
        home.shortcutProblem = nil
        change()
    }
    private func changeShortcut(_ change: () -> Void) {
        Self.applyShortcutChange(policy: policy, deliveryPending: deliveryTask != nil || !pendingDeliveries.isEmpty
            || deliveryPermit != nil || deliveringGeneration != nil, home: home, change: change)
    }
    func changeBinding(_ fn: Bool) {
        let selected: Binding = fn ? .fn : .controlOption
        guard selected != policy.binding else { return }
        changeShortcut {
            invalidateDelivery()
            policy.setBinding(selected); defaults.set(selected.rawValue, forKey: "binding")
            keys.controlOptionChords = selected == .controlOption
            home.fn = fn
            onboarding.showDictationKey(fn: selected == .fn)
            // setBinding resets the listener; the running tap serves the new keys.
            if keys.active {
                policy.setListener(Listener(shortcutsEnabled: true, suppressingTapActive: true,
                                            competingBindingsAcknowledged: true))
            }
            pump(); onboarding.refresh()
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        stopMicTest()
        invalidateDelivery(); observationTask?.cancel(); deliveryTask?.cancel()
        speech.preserveForInterruption(policy: policy, permitted: mayKeepDictation)
        policy.cancel(reason: "Quit")
        for action in policy.drainActions() { if case let .closeAdapters(id) = action { speech.close(id) } }
        // Write the line for a recording cut off by quitting, and any still waiting.
        if let generation = logTracker.settled(),
           let entry = ledger.finished(generation, inFlight: false, failure: "app quit") {
            writeLog(generation, entry, failure: entry.failure)
        }
        for (generation, entry) in ledger.delivered(inFlight: { _ in false }) {
            writeLog(generation, entry, failure: entry.failure ?? "app quit")
        }
        CaptureExecution.interrupt(clipTask, permit: clipPermit)
        quitting = true; speech.shutdown(); keys.close()
        Task { await destination.close() }
        keys.receive = nil; keys.unavailable = nil; timer?.invalidate(); timer = nil
        for (center, token) in tokens { center.removeObserver(token) }; tokens.removeAll()
        retryTask?.cancel(); namesSeen.removeAll(); AudioOutbox.shared.purge()
        dictations.flush()
        cardStorage?.flush(); clipboard.flush()
        pill.hide(); home.hide(); onboarding.window.orderOut(nil)
        NSStatusBar.system.removeStatusItem(item)
    }
}
