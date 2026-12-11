import AppKit

// Pure navigation. Presentation may be reopened; a late Keychain completion from another
// provider or an abandoned window cannot advance the current first-run attempt.
struct FirstRunFlow: Equatable {
    struct Attempt: Equatable {
        let provider: CloudCredentials.Provider
        let id: UUID
    }
    enum Step: Equatable { case choices, connection(Attempt), permissions }
    private(set) var step: Step = .choices
    mutating func choose(_ provider: CloudCredentials.Provider, id: UUID = UUID()) -> Attempt? {
        guard step == .choices else { return nil }
        let pending = Attempt(provider: provider, id: id); step = .connection(pending); return pending
    }
    mutating func local() { if step == .choices { step = .permissions } }
    mutating func saved(_ attempt: Attempt) -> Bool {
        guard step == .connection(attempt) else { return false }
        step = .permissions; return true
    }
    mutating func abandon(_ attempt: Attempt) {
        if step == .connection(attempt) { step = .choices }
    }
    mutating func reset(checklistOnly: Bool) { step = checklistOnly ? .permissions : .choices }
}

// Setup checklist. Each row re-reads live state every second, so granting a
// permission ticks it off without reopening the app.
@MainActor final class Onboarding: NSObject, NSWindowDelegate {
    enum Status { case done, todo, warning, info }
    struct Row {
        let title: String
        let detail: String
        let status: Status
        let button: String?
        let action: (() -> Void)?
        var enabled = true
    }
    let window: NSWindow
    var rows: () -> [Row] = { [] }
    var closed: (() -> Void)?
    var finished: (() -> Void)?
    var openConnection: ((FirstRunFlow.Attempt) -> Bool)?
    var chooseLocal: (() -> Bool)?
    private(set) var flow = FirstRunFlow()
    private let firstPage = NSStackView(), permissionPage = NSStackView()
    private let choiceButtons = NSStackView()
    private let prompt = NSTextField(wrappingLabelWithString: "Choose where your speech is processed.")
    private var shortcutName = "Fn"
    private let list = NSStackView()
    private let tryField = NSTextField()
    private let heading = NSTextField(wrappingLabelWithString: "")
    private var lastSignature = ""

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Set up Mercurius"; window.isReleasedWhenClosed = false; window.delegate = self
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 14
        tryField.placeholderString = "Click here, hold Fn and say something"
        tryField.setAccessibilityLabel("Try dictation here")
        let tryLabel = NSTextField(labelWithString: "Try it")
        tryLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let done = NSButton(title: "Continue", target: self, action: #selector(finish))
        done.keyEquivalent = "\r"
        let notice = NSTextField(wrappingLabelWithString:
            "Choose Allow beside each permission you want to grant. Opening this checklist does not request access. You can continue and return to setup later.")
        notice.font = .systemFont(ofSize: 12); notice.textColor = .secondaryLabelColor
        let local = ActionButton(title: "Use this Mac for free") { [weak self] in
            guard let self, flow.step == .choices else { return }
            guard chooseLocal?() == true else { prompt.stringValue = "Finish the current dictation, then choose your engine."; return }
            flow.local(); renderStep()
        }
        local.setAccessibilityHelp("Select on-device dictation. No provider key required.")
        func addChoice(_ button: NSButton, _ copy: String) {
            let detail = NSTextField(wrappingLabelWithString: copy)
            detail.font = .systemFont(ofSize: 12); detail.textColor = .secondaryLabelColor
            button.setAccessibilityHelp(copy)
            let row = NSStackView(views: [button, detail])
            row.orientation = .vertical; row.alignment = .leading; row.spacing = 3
            choiceButtons.addArrangedSubview(row)
        }
        choiceButtons.orientation = .vertical; choiceButtons.spacing = 14; choiceButtons.alignment = .leading
        addChoice(local, "Audio and cleanup stay on your Mac. No provider account or API key.")
        for provider in [CloudCredentials.Provider.openRouter, .elevenLabs] {
            let button = ActionButton(title: "Use " + provider.rawValue) { [weak self] in self?.choose(provider) }
            let detail = provider == .openRouter
                ? "Audio goes to your selected OpenRouter speech model (Grok by default). A saved ElevenLabs fallback may receive audio if it fails. AI cleanup may send text to OpenRouter. Charges may apply."
                : "Audio goes to ElevenLabs Scribe. If AI cleanup is on and an OpenRouter key is saved, text may go to OpenRouter. Charges may apply."
            addChoice(button, detail)
        }
        firstPage.orientation = .vertical; firstPage.alignment = .leading; firstPage.spacing = 16
        for item in [prompt as NSView, choiceButtons] { firstPage.addArrangedSubview(item) }
        permissionPage.orientation = .vertical; permissionPage.alignment = .leading; permissionPage.spacing = 14
        for item in [notice as NSView, list, tryLabel, tryField, done] { permissionPage.addArrangedSubview(item) }
        let root = NSStackView(views: [heading, firstPage, permissionPage])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 16
        permissionPage.setCustomSpacing(6, after: tryLabel)
        root.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true
        window.contentView = scroll
        let content = FlippedView()
        scroll.documentView = content
        content.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(root)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            firstPage.widthAnchor.constraint(equalTo: root.widthAnchor),
            permissionPage.widthAnchor.constraint(equalTo: root.widthAnchor),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
            list.widthAnchor.constraint(equalTo: root.widthAnchor),
            tryField.widthAnchor.constraint(equalTo: root.widthAnchor),
            heading.widthAnchor.constraint(equalTo: root.widthAnchor),
            notice.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])
        renderStep()
    }
    func showDictationKey(fn: Bool) {
        let key = fn ? "Fn" : "Control+Option"
        shortcutName = key
        if flow.step == .permissions { heading.stringValue = "Hold \(key), talk, let go. Your words appear where you're typing." }
        tryField.placeholderString = "Click here, hold \(key) and say something"
    }
    var isVisible: Bool { window.isVisible }
    func show(checklistOnly: Bool = false) {
        if !isVisible { flow.reset(checklistOnly: checklistOnly); renderStep() }
        refresh(force: true)
        window.center(); NSApp.activate(); window.makeKeyAndOrderFront(nil)
    }
    func showExistingChecklist() { flow.reset(checklistOnly: true); renderStep() }

    private func choose(_ provider: CloudCredentials.Provider) {
        guard let attempt = flow.choose(provider) else { return }
        renderStep()
        if openConnection?(attempt) != true {
            flow.abandon(attempt); renderStep()
            prompt.stringValue = "Finish the current dictation or key entry, then choose again."
        }
    }
    func acceptSaved(_ attempt: FirstRunFlow.Attempt) -> Bool {
        guard flow.saved(attempt) else { return false }
        renderStep(); return true
    }
    func connectionClosed(_ attempt: FirstRunFlow.Attempt) {
        guard flow.step == .connection(attempt) else { return }
        flow.abandon(attempt); renderStep()
    }
    private func renderStep() {
        permissionPage.isHidden = flow.step != .permissions
        firstPage.isHidden = !permissionPage.isHidden
        switch flow.step {
        case .choices:
            heading.stringValue = "Where should Mercurius transcribe?"
            prompt.stringValue = "Choose how dictation starts. You can change providers and AI cleanup in Settings."
            choiceButtons.isHidden = false
        case let .connection(attempt):
            heading.stringValue = "Connect " + attempt.provider.rawValue
            prompt.stringValue = "Save your existing key in the secure provider window, or close it to choose another option."
            choiceButtons.isHidden = true
        case .permissions:
            heading.stringValue = "Hold \(shortcutName), talk, let go. Your words appear where you're typing."
            lastSignature = ""; refresh(force: true)
        }
    }
    func refresh(force: Bool = false) {
        guard flow.step == .permissions else { return }
        guard window.isVisible || force else { return }
        let current = rows()
        let signature = current.map { "\($0.title)|\($0.detail)|\($0.status)|\($0.button ?? "")|\($0.enabled)" }.joined(separator: "\n")
        guard force || signature != lastSignature else { return }
        lastSignature = signature
        for view in list.arrangedSubviews { list.removeArrangedSubview(view); view.removeFromSuperview() }
        for row in current { list.addArrangedSubview(view(for: row)) }
    }
    private func view(for row: Row) -> NSView {
        let (symbol, color): (String, NSColor) = switch row.status {
        case .done: ("checkmark.circle.fill", .systemGreen)
        case .todo: ("circle", .secondaryLabelColor)
        case .warning: ("exclamationmark.triangle.fill", .systemOrange)
        case .info: ("info.circle", .secondaryLabelColor)
        }
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = color
        icon.symbolConfiguration = .init(pointSize: 17, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = NSTextField(labelWithString: row.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: row.detail)
        detail.textColor = .secondaryLabelColor; detail.font = .systemFont(ofSize: 12)
        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        var views: [NSView] = [icon, text]
        if let label = row.button, let action = row.action {
            let button = ActionButton(title: label, action: action)
            button.isEnabled = row.enabled
            button.setAccessibilityLabel("\(label) \(row.title)")
            button.setContentHuggingPriority(.required, for: .horizontal)
            views.append(button)
        }
        let line = NSStackView(views: views)
        line.orientation = .horizontal; line.alignment = .top; line.spacing = 12
        title.setAccessibilityLabel("\(row.title): \(row.status == .done ? "done" : row.detail)")
        return line
    }
    @objc private func finish() {
        guard flow.step == .permissions else { return }
        finished?(); window.performClose(nil)
    }
    func windowWillClose(_ notification: Notification) {
        flow.reset(checklistOnly: false); closed?()
    }
}

// A button that runs a closure, so rows can carry their own action.
@MainActor final class ActionButton: NSButton {
    private var run: (() -> Void)?
    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title; bezelStyle = .rounded; run = action
        target = self; self.action = #selector(fire)
    }
    @objc private func fire() { run?() }
}
