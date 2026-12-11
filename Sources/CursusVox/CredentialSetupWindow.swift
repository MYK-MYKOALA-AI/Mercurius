import AppKit
import Security
import CursusCore

// Values stay in a secure field until explicit Save; no Keychain reads or network checks on open.
@MainActor final class CredentialSetupWindow: NSObject {
    let panel = FeatureWindow(title: "Provider keys")
    let provider = NSPopUpButton()
    let key = NSSecureTextField()
    private(set) var status: NSTextField!
    private(set) var saveButton: ActionButton!
    private(set) var closeButton: ActionButton!
    private var setup = CredentialSetup()
    let pinnedProvider: CloudCredentials.Provider?
    var dismissed: (() -> Void)?
    var isSaving: Bool { setup.isSaving }
    private let waitNotice: Duration
    private let store: @Sendable (String, CloudCredentials.Provider) -> OSStatus

    // Private point-to-point delivery; never publish secret values as notifications or UI state.
    private let didSave: @MainActor (CloudCredentials.Provider, String) -> Bool

    init(store: @escaping @Sendable (String, CloudCredentials.Provider) -> OSStatus = { CloudCredentials.save($0, provider: $1) },
         waitNotice: Duration = .seconds(5),
         pinnedProvider: CloudCredentials.Provider? = nil,
         didSave: @escaping @MainActor (CloudCredentials.Provider, String) -> Bool = { _, _ in false }) {
        self.pinnedProvider = pinnedProvider
        self.store = store; self.waitNotice = waitNotice; self.didSave = didSave
        super.init()
        setup.receive(.opened)
        panel.window.setContentSize(NSSize(width: 580, height: 420))
        if let pinnedProvider {
            panel.window.title = "Connect " + pinnedProvider.rawValue
            panel.text("Enter your existing " + pinnedProvider.rawValue + " API key. Saving will select this provider for future dictation.")
        } else {
            panel.text("Use an existing OpenRouter or ElevenLabs API key. Keys stay in this Mac's Keychain.")
        }
        if let pinnedProvider {
            panel.text(pinnedProvider == .openRouter
                ? "Dictation audio goes to your selected OpenRouter model; a saved ElevenLabs fallback may receive audio. AI cleanup may send text to OpenRouter. Charges may apply."
                : "Dictation audio goes to ElevenLabs. If AI cleanup is on and an OpenRouter key is saved, text may go there. Charges may apply.")
        }
        panel.text("Keys are saved in this Mac’s Keychain. Saving does not check provider access, credits or transcription.")
        provider.addItems(withTitles: CloudCredentials.Provider.allCases.map(\.rawValue))
        if let pinnedProvider, let index = CloudCredentials.Provider.allCases.firstIndex(of: pinnedProvider) {
            provider.selectItem(at: index); provider.isEnabled = false
        }
        provider.setAccessibilityLabel("Credential provider")
        provider.target = self; provider.action = #selector(providerChanged)
        panel.stack.addArrangedSubview(provider)
        key.placeholderString = "Existing API key"
        key.setAccessibilityLabel("Existing provider API key")
        key.translatesAutoresizingMaskIntoConstraints = false
        panel.stack.addArrangedSubview(key)
        key.widthAnchor.constraint(equalTo: panel.stack.widthAnchor).isActive = true
        saveButton = ActionButton(title: pinnedProvider == nil ? "Save to Keychain" : "Save and use " + (pinnedProvider?.rawValue ?? "")) { [weak self] in self?.save() }
        saveButton.setAccessibilityLabel("Save provider key to Keychain")
        panel.stack.addArrangedSubview(saveButton)
        status = panel.text("No key has been entered or inspected.")
        closeButton = ActionButton(title: "Cancel") { [weak self] in self?.panel.window.close() }
        closeButton.keyEquivalent = "\u{1b}"
        panel.stack.addArrangedSubview(closeButton)
        panel.closed = { [weak self] in self?.clearInput(); self?.setup.receive(.closed); self?.dismissed?() }
        provider.nextKeyView = key; key.nextKeyView = saveButton
    }
    func show() {
        clearInput()
        if !isSaving {
            status.stringValue = pinnedProvider.map { "Enter an existing key, then choose Save and use " + $0.rawValue + "." }
                ?? "Enter an existing key, then choose Save to Keychain."
        }
        panel.show(); panel.window.makeFirstResponder(key)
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
        setup.receive(.edited)
        clearInput()
        status.stringValue = "Enter the existing key for the selected provider."
    }
    func save() {
        guard !isSaving else { return }
        guard panel.window.makeFirstResponder(nil) else { return }
        guard CloudCredentials.Provider.allCases.indices.contains(provider.indexOfSelectedItem),
              let value = CloudCredentials.validated(key.stringValue) else {
            setup.receive(.save(valid: false))
            clearInput(); status.stringValue = "Enter a key without spaces or control characters (4096 bytes maximum)."; return
        }
        let selected = pinnedProvider ?? CloudCredentials.Provider.allCases[provider.indexOfSelectedItem]
        clearInput()
        guard setup.receive(.save(valid: true)) else { return }
        saveButton.isEnabled = false; provider.isEnabled = false; key.isEnabled = false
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
            setup.receive(.completed); saveButton.isEnabled = true; provider.isEnabled = pinnedProvider == nil; key.isEnabled = true
            closeButton.title = "Close"
            if result == errSecSuccess {
                let active = didSave(selected, value)
                let detail = active ? "Available for the next dictation." : "Your selected engine hasn’t changed."
                status.stringValue = "Saved. " + detail + " Connection and transcription have not been checked."
            } else if result == errSecUserCanceled {
                status.stringValue = "Save cancelled. Your existing key is unchanged."
            } else {
                status.stringValue = "Keychain did not confirm saving. Unlock this Mac and try Save again."
            }
        }
    }
}
