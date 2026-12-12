import AppKit
import Security
import CursusCore

// Browser credentials stay out of the view hierarchy. Manual and browser keys
// share the same explicit Save action. Opening this form never starts sign-in.
@MainActor final class CredentialSetupWindow: NSObject {
    let panel = FeatureWindow(title: "Provider keys")
    let provider = NSPopUpButton()
    let key = NSSecureTextField()
    private(set) var status: NSTextField!
    private(set) var saveButton: ActionButton!
    private(set) var closeButton: ActionButton!
    private(set) var signInButton: ActionButton!
    private(set) var browserNotice: NSTextField!
    private let makeSignIn: () -> OpenRouterSignIn
    private let now: () -> ContinuousClock.Instant
    private var signIn: OpenRouterSignIn?
    private var browserKey: (value: String, expiresAt: ContinuousClock.Instant)?
    private var expiry: Task<Void, Never>?
    private var setup = CredentialSetup()
    var isSaving: Bool { setup.isSaving }
    private let waitNotice: Duration
    private let store: @Sendable (String, CloudCredentials.Provider) -> OSStatus

    init(store: @escaping @Sendable (String, CloudCredentials.Provider) -> OSStatus = { CloudCredentials.save($0, provider: $1) },
         waitNotice: Duration = .seconds(5),
         now: @escaping () -> ContinuousClock.Instant = { .now },
         makeSignIn: @escaping () -> OpenRouterSignIn = { OpenRouterSignIn() }) {
        self.makeSignIn = makeSignIn; self.now = now
        self.store = store; self.waitNotice = waitNotice
        super.init()
        setup.receive(.opened)
        panel.window.setContentSize(NSSize(width: 580, height: 520))
        panel.text("Sign in with OpenRouter or enter an existing API key. No key is needed for on-device speech.")
        panel.text("Saving does not check connection, provider credits, microphone access or successful transcription. Reopen Mercurius after saving to apply the key.")
        provider.addItems(withTitles: CloudCredentials.Provider.allCases.map(\.rawValue))
        provider.setAccessibilityLabel("Credential provider")
        provider.target = self; provider.action = #selector(providerChanged)
        panel.stack.addArrangedSubview(provider)
        browserNotice = panel.text("OpenRouter creates a personal API key and bills your account for usage. New keys have no spending limit or expiry by default. Set both in your browser. Discarding here does not revoke the key.")
        signInButton = ActionButton(title: "Sign in with OpenRouter") { [weak self] in self?.browserAction() }
        panel.stack.addArrangedSubview(signInButton)
        key.placeholderString = "Existing API key"
        key.setAccessibilityLabel("Existing provider API key")
        key.translatesAutoresizingMaskIntoConstraints = false
        panel.stack.addArrangedSubview(key)
        key.widthAnchor.constraint(equalTo: panel.stack.widthAnchor).isActive = true
        saveButton = ActionButton(title: "Save to Keychain") { [weak self] in self?.save() }
        saveButton.setAccessibilityLabel("Save provider key to Keychain")
        panel.stack.addArrangedSubview(saveButton)
        status = panel.text("No key has been entered or inspected.")
        closeButton = ActionButton(title: "Cancel") { [weak self] in self?.panel.window.close() }
        closeButton.keyEquivalent = "\u{1b}"
        panel.stack.addArrangedSubview(closeButton)
        panel.closed = { [weak self] in self?.discardBrowser(); self?.clearInput(); self?.setup.receive(.closed) }
        provider.nextKeyView = signInButton; signInButton.nextKeyView = key; key.nextKeyView = saveButton
        refreshBrowser()
    }
    func show() {
        if !isSaving, signIn == nil, browserKey == nil {
            clearInput()
            status.stringValue = "Choose how to connect. Save replaces any existing key for this provider."
        }
        panel.show()
        if key.isEnabled { panel.window.makeFirstResponder(key) }
    }

    private var selectsOpenRouter: Bool {
        provider.indexOfSelectedItem == CloudCredentials.Provider.allCases.firstIndex(of: .openRouter)
    }
    private func refreshBrowser() {
        signInButton.isHidden = !selectsOpenRouter
        browserNotice.isHidden = !selectsOpenRouter
        signInButton.isEnabled = !isSaving
        signInButton.title = signIn != nil ? "Cancel sign-in" :
            (browserKey != nil ? "Discard browser key" : "Sign in with OpenRouter")
        key.isEnabled = !isSaving && signIn == nil && browserKey == nil
        saveButton.isEnabled = !isSaving && signIn == nil
    }
    private func discardBrowser() {
        expiry?.cancel(); expiry = nil
        let current = signIn
        signIn = nil; browserKey = nil
        current?.cancel()
        refreshBrowser()
    }
    private func discardExpiredKey() {
        discardBrowser()
        status.stringValue = "Unsaved key discarded. Check your keys on OpenRouter before retrying."
    }
    private func browserAction() {
        guard !isSaving, selectsOpenRouter else { return }
        if signIn != nil || browserKey != nil {
            discardBrowser()
            status.stringValue = "Nothing saved here. Revoke unwanted keys on OpenRouter."
            return
        }
        guard panel.window.makeFirstResponder(nil) else { return }
        clearInput()
        let flow = makeSignIn()
        signIn = flow; refreshBrowser()
        status.stringValue = "Continue in your browser, then return here to save the key."
        flow.start { [weak self, weak flow] result in
            guard let self, let flow, self.signIn === flow else { return }
            self.signIn = nil
            guard self.selectsOpenRouter, !self.isSaving else { self.discardBrowser(); return }
            switch result {
            case let .success(value):
                let cutoff = self.now().advanced(by: .seconds(120))
                self.browserKey = (value, cutoff)
                self.status.stringValue = "Key received. Save to Keychain replaces your OpenRouter key on this Mac. Nothing saved yet."
                self.expiry = Task { [weak self] in
                    do { try await Task.sleep(until: cutoff, clock: .continuous) } catch { return }
                    guard !Task.isCancelled, self?.browserKey?.expiresAt == cutoff else { return }
                    self?.discardExpiredKey()
                }
            case .failure(.denied): self.status.stringValue = "Sign-in declined. No key saved."
            case .failure(.expired): self.status.stringValue = "Sign-in timed out. Check your keys on OpenRouter before retrying."
            case .failure: self.status.stringValue = "Couldn’t finish sign-in. Check OpenRouter or use an existing key."
            }
            self.refreshBrowser()
        }
    }
    func clearInput() {
        // End field editing too: clearing stringValue alone can leave the field editor's copy visible.
        if let editor = key.currentEditor() {
            editor.string = ""; editor.undoManager?.removeAllActions()
        }
        panel.window.endEditing(for: key)
        key.stringValue = ""
    }
    @objc func providerChanged() {
        discardBrowser()
        setup.receive(.edited)
        clearInput()
        status.stringValue = selectsOpenRouter ? "Sign in or enter your existing key." : "Enter your existing ElevenLabs key."
    }
    func save() {
        guard !isSaving, signIn == nil else { return }
        guard panel.window.makeFirstResponder(nil) else { return }
        guard CloudCredentials.Provider.allCases.indices.contains(provider.indexOfSelectedItem),
              browserKey == nil || selectsOpenRouter,
              let value = CloudCredentials.validated(browserKey?.value ?? key.stringValue) else {
            setup.receive(.save(valid: false))
            clearInput(); status.stringValue = "Enter a key without spaces or control characters (4096 bytes maximum)."; return
        }
        let selected = CloudCredentials.Provider.allCases[provider.indexOfSelectedItem]
        clearInput()
        // A queued Save can run before the cleanup timer after wake or a busy UI.
        if let browserKey, now() >= browserKey.expiresAt { discardExpiredKey(); return }
        guard setup.receive(.save(valid: true)) else { return }
        discardBrowser(); provider.isEnabled = false
        closeButton.title = "Close (save continues)"
        status.stringValue = "Saving to Keychain… Closing this window does not cancel the current save."
        let store = self.store
        let notice = Task { [weak self, waitNotice] in
            try? await Task.sleep(for: waitNotice)
            guard !Task.isCancelled, let self, isSaving else { return }
            status.stringValue = "Keychain is taking longer than expected. You may close this window; the current request must finish before retrying."
        }
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { store(value, selected) }.value
            notice.cancel()
            guard let self else { return }
            setup.receive(.completed); refreshBrowser(); provider.isEnabled = true
            closeButton.title = "Close"
            status.stringValue = result == errSecSuccess
                ? "Saved. Reopen Mercurius to apply this key. Connection and transcription have not been checked."
                : "Keychain did not confirm saving. Unlock your login Keychain and try again."
        }
    }
}
