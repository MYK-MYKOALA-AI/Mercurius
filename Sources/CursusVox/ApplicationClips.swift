import AppKit
import CryptoKit
import os
import AVFoundation
import ApplicationServices
import CursusPlatform
import CursusCore
import Carbon
import Speech
import ServiceManagement

extension Application {
    // True when a clip may start now. A run still working blocks a second one; a run older than
    // the deadline is cancelled first, so a stalled capture never leaves the shortcuts silent.
    func prepareClipRun() -> Bool {
        if let task = clipTask {
            guard Date().timeIntervalSince(clipStartedAt) > Self.clipDeadline else {
                Self.clipLog.info("clip press ignored: a clip is still running")
                return false
            }
            Self.clipLog.info("clip restart: abandoned a stalled run")
            task.cancel()
            // The abandoned run must not clear the state its replacement is about to set.
            clipRun = nil
            clipTask = nil
            clipPermit?.revoke(); clipPermit = nil
        }
        clipStartedAt = Date()
        return true
    }
    func captureStillCurrent(_ origin: ScreenText.Origin, token: Int? = nil) async -> Bool {
        if let token, (clipCard.model.token != token || clipCard.dismissedToken == token) { return false }
        guard await CaptureExecution.allows(origin.observation.permit, current: { await ScreenText.isCurrent(origin) }) else {
            let message = "Capture cancelled because the originating window changed or became protected. Return to it and try again."
            if let token { clipCard.fail(message, token: token) } else { clipStatus(.failed(message)) }
            return false
        }
        if let token { return clipCard.model.token == token && clipCard.dismissedToken != token }
        return true
    }
    func finishCapture(_ note: WebClipper.Note, origin: ScreenText.Origin, token: Int,
                               source: String, notice: String?) async {
        guard await captureStillCurrent(origin, token: token) else { return }
        var draft = ClipDraft(note: note)
        var detail = notice
        if let url = draft.source, let id = YouTubeTranscript.videoID(url) {
            guard let choice = await clipCard.decision(for: .youtube, token: token, access: home.clipAccess),
                  await captureStillCurrent(origin, token: token) else { return }
            if choice == .allow && home.clipAccess[.youtube] == .allow {
                let lines = await YouTubeTranscript.fetch(id: id) ?? []
                if !lines.isEmpty { draft.appendTranscript(YouTubeTranscript.render(lines)) }
                else { detail = ClipDraft.visibleOnlyLabel }
            } else { detail = ClipDraft.visibleOnlyLabel }
            if draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // No accessible words. Local OCR is the only remaining option.
                if CGPreflightScreenCaptureAccess(),
                   await readAsImage(origin, token: token, name: source, bundleID: nil,
                                     accessibleWords: nil, localOnly: true) { return }
                finishClip(nil, failure: "No visible text was available.", token: token)
                return
            }
        }
        guard await captureStillCurrent(origin, token: token) else { return }
        finishClip(draft, failure: nil, token: token, source: source, notice: detail)
    }

    // Revalidate after consent and again after the browser returns. A denied or
    // failed export falls through to the accessible, on-screen clip.
    private func exportDocument(_ address: String, browser: String, origin: ScreenText.Origin,
                                token: Int, name: String) async -> Bool {
        guard let export = GoogleDocs.export(for: address) else { return false }
        guard let choice = await clipCard.decision(for: .google, token: token, access: home.clipAccess),
              await captureStillCurrent(origin, token: token) else { return true }
        guard choice == .allow, home.clipAccess[.google] == .allow else { return false }
        guard let file = await DocsExport.fetch(export, browser: browser) else { return false }
        let note = ScreenText.note(title: GoogleDocs.title(fromFile: file.name), url: address,
                                   body: GoogleDocs.body(file.text, isTable: export.isTable), site: name)
        await finishCapture(note, origin: origin, token: token, source: name, notice: file.left.map(GoogleDocs.leftBehind))
        return true
    }
    func finishClip(_ draft: ClipDraft?, failure: String?, token: Int, source: String? = nil,
                    notice: String? = nil) {
        guard var draft else {
            clipCard.fail(failure ?? "Clipping failed", token: token)
            return
        }
        if notice == ClipDraft.visibleOnlyLabel { draft.markVisibleOnly() }
        let id = clipboard.add(clip: draft, source: source)
        clipCard.offer(draft, token: token, storeID: id, notice: notice, visibleOnly: draft.visibleOnly)
    }
    // The one capture: whatever is in the front window becomes a Markdown note in the review card.
    // A Google Doc uses its own export, other windows their accessible text, and a window with no
    // readable text (an image, a scanned page) is read as an image on this Mac.
    enum CaptureRoute: Equatable {
        case clip, text
        init?(keyCode: Int64) {
            switch keyCode { case 13, 17: self = .clip; default: return nil }
        }
        var readingLabel: String { self == .clip ? "Building a clip" : "Reading text" }
    }

    func finishTextCapture(_ text: String, origin: ScreenText.Origin, token: Int,
                                   title: String, name: String, partial: Bool, visibleOCR: Bool = false) async {
        guard await captureStillCurrent(origin, token: token) else { return }
        let kept = ClipDraft.prefix(text, bytes: ClipboardStore.textLimit)
        guard !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finishClip(nil, failure: ScreenText.Problem.empty.message, token: token); return
        }
        _ = clipboard.add(capture: kept, title: title, source: name, url: nil)
        let willCopy = defaults.bool(forKey: "copyAfterCapture")
        let problem = willCopy ? verifiedCopy(text) : nil
        clipCard.dismiss()
        clipStatus(Self.captureStatus(words: text.split(whereSeparator: \.isWhitespace).count,
                                      from: visibleOCR ? name + " (visible text · OCR)" : name + " (readable text)",
                                      copied: willCopy && problem == nil, copyProblem: problem,
                                      kept: kept, whole: text, thin: false, leftBehind: nil, partial: partial))
    }

    func captureScreen(route: CaptureRoute = .clip) {
        // A clip can be taken again. Speech can't.
        guard !policy.hasUnsavedSpeech, prepareClipRun() else { return }
        if policy.isActive { policy.cancel(reason: "Clip window started"); pump() }
        guard let front = FrontApp.current() else {
            Self.clipLog.info("window clip refused: no front app could be read")
            return
        }
        lastClipAction = { [weak self] in self?.captureScreen(route: route) }
        let name = front.localizedName ?? "this app"
        let bundleID = front.bundleIdentifier
        Self.clipLog.info("window clip start, front app \(bundleID ?? "none", privacy: .public)")
        clipOwnsPill = true
        pill.hide()
        let card = clipCard
        let token = card.begin("\(route.readingLabel) in \(name)…", site: name)
        presentCard()
        let run = UUID(); clipRun = run
        clipTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if clipRun == run { clipPermit?.revoke(); clipPermit = nil; clipTask = nil; clipRun = nil; clipOwnsPill = false }
            }
            let origin: ScreenText.Origin
            switch await ScreenText.start(pid: front.processIdentifier) {
            case let .success(value): origin = value
            case let .failure(problem):
                Self.clipLog.info("clip refused: \(String(describing: problem), privacy: .public)")
                finishClip(nil, failure: problem.message, token: token); return
            }
            clipPermit = origin.observation.permit
            guard await captureStillCurrent(origin, token: token) else { return }
            if route == .text, CGPreflightScreenCaptureAccess(),
               await readAsImage(origin, token: token, name: name, bundleID: bundleID,
                                 accessibleWords: nil, route: .text, allowAXFallback: true) { return }
            let browser = bundleID.flatMap { FrontPage.isBrowser($0) ? $0 : nil }
            // Docs, Sheets and Slides: the file itself, through Docs' export in this browser.
            let address = browser == nil ? nil : origin.address
            let document = GoogleDocs.export(for: address) != nil
            if route == .clip, let browser, let address, document,
               await exportDocument(address, browser: browser, origin: origin, token: token, name: name) { return }
            let capture = await ScreenText.result(origin: origin)
            guard await captureStillCurrent(origin, token: token) else { return }
            let seen: ScreenText.Capture?
            if case let .success(value) = capture { seen = value } else { seen = nil }
            let foundDocument = GoogleDocs.export(for: seen?.url) != nil
            if route == .clip, let browser, !document, let url = seen?.url, foundDocument,
               await exportDocument(url, browser: browser, origin: origin, token: token, name: name) { return }
            guard let seen, seen.textProblem == nil else {
                // Keep YouTube transcript parity with Fn+W even when accessible page text is empty.
                if route == .clip, let address, YouTubeTranscript.videoID(address) != nil {
                    let note = ScreenText.note(title: ScreenText.pageTitle(origin.title, app: name, url: address), url: address, body: "", site: name)
                    await finishCapture(note, origin: origin, token: token, source: name,
                                        notice: "Accessible page text was unavailable; the note contains the video's transcript only.")
                    return
                }
                let problem: ScreenText.Problem
                if case let .failure(value) = capture { problem = value } else { problem = seen?.textProblem ?? .empty }
                if problem == .empty || problem == .readFailed,
                   await readAsImage(origin, token: token, name: name, bundleID: bundleID, accessibleWords: nil, route: route) { return }
                finishClip(nil, failure: problem.message, token: token); return
            }
            if route == .text {
                await finishTextCapture(seen.plainText, origin: origin, token: token,
                                        title: seen.title, name: name, partial: seen.partial)
                return
            }
            // A window with only a few accessible words (an image viewer's toolbar) may hold far more as pixels.
            if browser == nil, seen.words < 20, CGPreflightScreenCaptureAccess(),
               await readAsImage(origin, token: token, name: name, bundleID: bundleID, accessibleWords: seen.words) { return }
            Self.clipLog.info("window clip from \(bundleID ?? "-", privacy: .public): \(seen.words) words")
            let note = seen.note(url: seen.url, site: name, bundleID: bundleID)
            let notice = (seen.partial || document || foundDocument) ? ClipDraft.visibleOnlyLabel : GoogleDocs.notice(url: seen.url, words: seen.words)
            await finishCapture(note, origin: origin, token: token, source: name, notice: notice)
        }
    }
    // True when it finished the clip (with a note or a failure); false leaves the caller's own result.
    // accessibleWords nil: there was no text at all, so a missing permission is worth explaining.
    func readAsImage(_ origin: ScreenText.Origin, token: Int, name: String, bundleID: String?, accessibleWords: Int?, route: CaptureRoute = .clip, allowAXFallback: Bool = false, localOnly: Bool = false) async -> Bool {
        guard await captureStillCurrent(origin, token: token) else { return true }
        switch await ScreenOCR.text(window: origin.window, pid: origin.pid, title: origin.title, admitted: {
            await CaptureExecution.allows(origin.observation.permit, current: { await ScreenText.isCurrent(origin) })
        }) {
        case let .failure(problem):
            Self.clipLog.info("image read failed: \(String(describing: problem), privacy: .public)")
            if problem == .cancelled {
                _ = await captureStillCurrent(origin, token: token)
                return true
            }
            if allowAXFallback { return false }
            guard accessibleWords == nil, problem == .permission else { return false }
            finishClip(nil, failure: problem.message, token: token); return true
        case let .success(text):
            let words = text.split(whereSeparator: \.isWhitespace).count
            if route == .text {
                guard words > 0 else { return false }
                await finishTextCapture(text, origin: origin, token: token,
                                        title: origin.title, name: name, partial: false, visibleOCR: true)
                return true
            }
            if let accessibleWords, !ScreenOCR.prefers(ocrWords: words, over: accessibleWords) { return false }
            Self.clipLog.info("window clip from its image: \(words) words")
            let note = ScreenText.note(title: ScreenText.pageTitle(origin.title, app: name, url: origin.address), url: ScreenText.clipSource(url: origin.address, bundleID: bundleID), body: text, site: name)
            if localOnly {
                guard await captureStillCurrent(origin, token: token) else { return true }
                finishClip(ClipDraft(note: note), failure: nil, token: token, source: name, notice: ClipDraft.visibleOnlyLabel)
            } else {
                await finishCapture(note, origin: origin, token: token, source: name, notice: ClipDraft.visibleOnlyLabel)
            }
            return true
        }
    }
    // What the pill said after a legacy plain-text capture (tests still cover the wording).
    static func captureStatus(words: Int, from name: String, copied: Bool, copyProblem: String?, kept: String, whole: String,
                              thin: Bool, leftBehind: String?, partial: Bool = false) -> PillContent {
        let truncated = !copied && kept.utf8.count < whole.utf8.count
        // Warnings lead, most pressing first, so the pill's three lines always show them.
        var warnings: [String] = []
        if let leftBehind { warnings.append(leftBehind) }
        if let copyProblem { warnings.append("Not copied: \(copyProblem)") }
        if truncated { warnings.append("Clipboard kept only the first 2 MB") }
        if partial { warnings.append("Partial capture: some content could not be read; check the source window") }
        if thin { warnings.append(GoogleDocs.hint) }
        let headline = copied ? "Copied \(words.formatted()) words from \(name)"
            : "Kept \((truncated ? kept.split(whereSeparator: \.isWhitespace).count : words).formatted()) words from \(name) in Clipboard"
        guard !warnings.isEmpty else { return .done(headline) }
        let message = (warnings + [headline]).map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }.joined(separator: ". ")
        return .failed(message)
    }
    var clipCard: ClipCard {
        if let cardStorage { return cardStorage }
        let card = ClipCard()
        card.effects = ClipCardModel.Effects(
            // The card and the Clipboard row share one save gate per entry: no duplicate notes.
            save: { [clipboard] draft, folder, id in
                await clipboard.savingNote(id) { await Self.saveNote(draft, folder: folder) }
            },
            // verifiedCopy's nil means copied; only a gone app is a failure.
            copy: ClipCardModel.Effects.copying(self) { app, text in app.verifiedCopy(text) },
            open: { file in await Self.openNote(file) { await Self.openInObsidian($0) } },
            reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) })
        card.model.onSaved = { [weak self] file, draft, id in self?.noteSaved(file, draft: draft, id: id) }
        card.changed = { [weak self] draft, id in self?.clipEdited(draft, id: id) }
        card.retry = { [weak self] in self?.lastClipAction?() ?? self?.captureScreen() }
        card.closed = { [weak self] in
            CaptureExecution.interrupt(self?.clipTask, permit: self?.clipPermit)
            self?.windowClosed()
        }
        cardStorage = card
        return card
    }
    static let obsidianBundle = "md.obsidian"
    // Writes the note off the main thread; the vault checks the folder and never overwrites.
    nonisolated static func saveNote(_ draft: ClipDraft, folder: String) async -> Result<URL, ClipsVault.SaveError> {
        let markdown = draft.markdown, title = draft.title
        return await Task.detached(priority: .userInitiated) { () -> Result<URL, ClipsVault.SaveError> in
            do { return .success(try ClipsVault.save(markdown, title: title, folder: folder)) }
            catch let error as ClipsVault.SaveError { return .failure(error) }
            catch { return .failure(.failed(EIO)) }
        }.value
    }
    // Open note (a Clipboard row) and Open in Obsidian (the card) open a saved note only after
    // checking it again just before, as readNote reads one: inside the vault, a plain file,
    // reached through no link. nil once `open` opened it; otherwise why not.
    static func openNote(_ file: URL, in vault: URL = ClipsVault.folder, with open: (URL) async -> String?) async -> String? {
        guard await Task.detached(priority: .userInitiated, operation: { ClipsVault.isNote(file, in: vault) }).value else {
            return "That note was moved, replaced or isn't in Mercurius Clips, so it wasn't opened"
        }
        return await open(file)
    }
    // Opens the saved note with the Obsidian app itself (no obsidian:// hand-off); nil once it opened.
    static func openInObsidian(_ file: URL) async -> String? {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: obsidianBundle) else {
            return "Obsidian isn't installed"
        }
        do { _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init()); return nil }
        catch { return "Obsidian couldn't open the note" }
    }
    // nil once the system clipboard reads back exactly this text; otherwise why it doesn't.
    func verifiedCopy(_ text: String) -> String? {
        guard !IsSecureEventInputEnabled() else { return "a password field is active" }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(text, forType: .string), board.string(forType: .string) == text else {
            return "the clipboard didn't keep it"
        }
        return nil
    }
    func noteSaved(_ file: URL, draft: ClipDraft, id: UUID?) {
        Self.clipLog.info("clip saved")
        let entry: UUID
        if let id, clipboard.item(id) != nil { entry = id } else { entry = clipboard.add(clip: draft, source: nil) }
        clipboard.markSaved(entry, file: file, draft: draft)
        if cardStorage?.model.storeID == nil { cardStorage?.model.storeID = entry }
    }
    // An edit on the card reaches the clipboard (a clip whose entry was deleted meanwhile comes back).
    func clipEdited(_ draft: ClipDraft, id: UUID?) {
        if let id, clipboard.item(id) != nil { clipboard.update(id, draft: draft) }
        else {
            let entry = clipboard.add(clip: draft, source: nil)
            if cardStorage?.model.draft == draft { cardStorage?.model.storeID = entry }
        }
    }
    // Opens the card on screen, with the Obsidian action only when Obsidian is installed.
    func presentCard() {
        clipCard.model.obsidianInstalled = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.obsidianBundle) != nil
        clipCard.present()
    }
    // What a Clipboard row's buttons do. The message says what happened (only once it did), or
    // nil. Reading an item's file happens off the main actor, so Open, Copy and Save report when
    // they finish; one action runs at a time per item, so a double press can't save twice.
    func clipboardAction(_ action: HomePanel.ClipboardAction, _ item: ClipboardStore.Item) -> (ok: Bool, message: String)? {
        if item.kind == .dictation { return historyAction(action, item) }
        guard !clipboard.busy.contains(item.id) else { return (false, "Still working on that one") }
        switch action {
        case .open:
            guard item.kind == .clip else { return nil }
            Task { [weak self] in
                guard let self, let found = await clipboard.exclusive(item.id, { [clipboard] in
                    (draft: await clipboard.draft(item.id), edited: await clipboard.editedSinceSave(item.id))
                }) else { return }
                guard let draft = found.draft else {
                    home.clipboardMessage("That note was moved, deleted or can't be read, so it can't be opened", ok: false); return
                }
                home.hide()
                clipCard.load(draft, savedAt: found.edited ? nil : item.saved,
                              folder: item.saved.map { ClipsVault.folder(of: $0) } ?? ClipsVault.defaultFolder, storeID: item.id)
                presentCard()
            }
            return nil
        case .copy:
            Task { [weak self] in
                guard let self, let text = await clipboard.exclusive(item.id, { [clipboard] in await clipboard.text(item.id) }) else { return }
                guard let text else {
                    home.clipboardMessage("Its text couldn’t be read (the note may have been moved)", ok: false)
                    return
                }
                let problem = verifiedCopy(text)
                home.clipboardMessage(problem.map { "Not copied: " + $0 } ?? "Copied", ok: problem == nil)
            }
            return nil
        case .pin:
            clipboard.setPinned(item.id, !item.pinned)
            return (true, item.pinned ? "Unpinned" : "Pinned: kept until you unpin it")
        case .save:
            Task { [weak self] in
                guard let self else { return }
                switch await clipboard.saveToClips(item.id, write: { draft, folder in await Self.saveNote(draft, folder: folder) }) {
                case .busy: home.clipboardMessage("Still working on that one", ok: false)
                case .nothing: home.clipboardMessage("Nothing left to save", ok: false)
                case let .saved(file): home.clipboardMessage("Saved to " + ClipsVault.relative(file), ok: true)
                case let .failed(error): home.clipboardMessage("Not saved: " + error.reason, ok: false)
                }
            }
            return (true, "Saving…")
        case .openFile:
            guard let file = item.saved else { return (false, "The note couldn't be opened") }
            Task { [weak self, vault = clipboard.vault] in
                let problem = await Self.openNote(file, in: vault) { NSWorkspace.shared.open($0) ? nil : "The note couldn't be opened" }
                if let problem { self?.home.clipboardMessage(problem, ok: false) }
            }
            return nil
        case .reveal:
            guard let file = item.saved else { return nil }
            NSWorkspace.shared.activateFileViewerSelecting([file])
            return nil
        case .delete:
            clipboard.delete(item.id)
            return (true, item.saved == nil ? "Deleted" : "Removed from the list. The saved note stays in Clips.")
        }
    }
    static func clipProblem(_ problem: FrontPage.Problem, browser: String) -> String {
        switch problem {
        case .noWindow: return "Open a web page in \(browser) first"
        case .timedOut, .browserNotResponding: return "\(browser) didn't answer; try again"
        case .notAWebPage: return "This tab isn't a web page Mercurius can clip"
        case .tooLarge: return "This page is too large to clip (over 16 MB)"
        case .automationDenied, .noPageAccess:
            return "Couldn't read this \(browser) page. Check \(AppIdentity.current.name) is on in System Settings › Privacy & Security › Accessibility."
        }
    }
    // Clip progress and results own the pill: posted after the cancelled dictation (fn+W cancels the
    // one fn started) has cleared it, so they aren't hidden by that dictation's own clean-up.
    func clipStatus(_ content: PillContent) {
        switch content {
        // The reason can name a document ("Resume.md" is still in Downloads): kept out of the public log.
        case let .failed(reason): Self.clipLog.info("clip failed: \(reason, privacy: .private)")
        case .done: Self.clipLog.info("capture done")
        default: break
        }
        guard !policy.isActive else { return }
        pill.show(content, now: ProcessInfo.processInfo.systemUptime)
    }
}
