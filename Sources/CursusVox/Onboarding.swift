import AppKit
import CursusCore
import SwiftUI
import Speech

typealias Grant = PermissionSetup.Permission
extension PermissionSetup.Permission {
    var title: String {
        switch self {
        case .microphone: "Microphone"
        case .speech: "Speech Recognition"
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        }
    }
    var reason: String {
        switch self {
        case .microphone: "To hear you while you hold the shortcut"
        case .speech: "To turn your voice into words on this Mac"
        case .accessibility: "So your words can land in any app"
        case .inputMonitoring: "To notice when you hold the shortcut"
        }
    }
}

@MainActor @Observable final class SetupSession {
    static let order: [Grant] = [.microphone, .speech, .accessibility, .inputMonitoring]
    static func shouldOpen(_ defaults: UserDefaults, allowed: Bool) -> Bool {
        let resume = defaults.bool(forKey: "permissionWalk")
        defaults.removeObject(forKey: "permissionWalk")
        return resume || !allowed
    }

    var allowed = Set<Grant>()
    var next: Grant? { Self.order.first { !allowed.contains($0) } }
    private(set) var pending: UUID?
    private var requested: Grant?
    private var away: UUID?
    private var returned: UUID?
    private(set) var waiting = false
    var retryGrant: Grant? {
        guard pending != nil, waiting, let requested,
              !allowed.contains(requested) else { return nil }
        return requested
    }

    var canRecheck: Bool { retryGrant != nil && pending == returned }
    var openPane: (Grant, UUID) -> Void = { _, _ in }

    func track(_ token: UUID?, grant: Grant?, waiting: Bool) {
        if token != pending { away = nil; returned = nil }
        pending = token; requested = grant; self.waiting = waiting
    }
    func leftWindow() { away = pending; returned = nil }
    func returnedToWindow() {
        guard let away, away == pending else { return }
        returned = away
        self.away = nil
    }
    var key = "fn"
    var pressed = false
    var showKoa = true
    var warnings = [String]()
    var language: String?
    var progress: Double?
    var ready = false
    var problem: String?
    var request: (Grant) -> Void = { _ in }
    var resume: (UUID) -> Void = { _ in }
    var finish: () -> Void = {}
    var choose: () -> Void = {}
    private var generation = UUID()

    func checkLanguage() {
        let id = UUID()
        generation = id
        ready = false; problem = nil; progress = nil; language = nil
        Task { [weak self] in
            let locale = await SpeechLanguageStore.locale()
            guard let self, generation == id else { return }
            guard let locale else { problem = "Choose an available speech language."; return }
            language = locale.identifier
            let status = await AssetInventory.status(forModules: [SpeechTranscriber(locale: locale, preset: .transcription)])
            guard generation == id else { return }
            ready = status == .installed
        }
    }

    func install() {
        guard let language, progress == nil, next == nil else { return }
        let id = generation
        progress = 0; problem = nil
        Task {
            do {
                try await SpeechLanguageStore.install(language) { amount in
                    if self.generation == id, self.progress != nil { self.progress = amount }
                }
                guard generation == id else { return }
                progress = nil; ready = true
            } catch {
                guard generation == id else { return }
                progress = nil; problem = "Download failed. Try again or choose another language."
            }
        }
    }
}

struct SetupView: View {
    let state: SetupSession
    @SwiftUI.State private var practice = ""
    @FocusState private var testing: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(alignment: .bottom, spacing: 26) {
            if state.showKoa, let image = Artwork.koa(state.pressed ? "listen" : state.ready && state.next == nil ? "happy" : state.progress != nil ? "think" : "hello") {
                Image(nsImage: image).resizable().scaledToFit().frame(width: 200).accessibilityHidden(true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("So much to say.")
                        Text("So slow to type.").foregroundStyle(Color.peach)
                    }.font(Artwork.headline()).accessibilityAddTraits(.isHeader)
                    if state.next != nil {
                        ForEach(SetupSession.order, id: \.self) { permission in
                            let done = state.allowed.contains(permission)
                            let current = permission == state.next
                            HStack(alignment: .firstTextBaseline, spacing: 11) {
                                Image(systemName: done ? "checkmark" : "minus").bold().frame(width: 16)
                                    .foregroundStyle(done ? Color.cream : Color.peach).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(permission.title)
                                    if current { Text(permission.reason).font(.callout).foregroundStyle(Color(hex: 0xD3C0B3)) }
                                }
                            }.opacity(done || current || contrast == .increased ? 1 : 0.75)
                                .accessibilityElement(children: .combine).accessibilityValue(done ? "Allowed" : "Needed")
                        }
                        if let token = state.pending {
                            if let grant = state.retryGrant {
                                if state.canRecheck {
                                    GrantButton("Check \(grant.title) again") { state.resume(token) }.fixedSize().id(token)
                                } else {
                                    Text("Turn on Mercurius under Privacy & Security → \(grant.title).")
                                        .font(.callout)
                                    GrantButton("Open \(grant.title) in Settings") { state.openPane(grant, token) }.fixedSize().id(token)
                                }
                            } else { Text("Waiting for macOS…") }
                        } else if let permission = state.next {
                            GrantButton("Open " + permission.title) { state.request(permission) }.fixedSize().id(permission)
                        }
                    } else {
                        ForEach(state.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(Color.peach)
                        }
                        if let problem = state.problem { Text(problem) }
                        if state.ready {
                            HStack {
                                KeyCaps(keys: [state.key], lit: state.pressed)
                                Text("Hold \(state.key) and say anything")
                            }
                            TextField("Try dictation here", text: $practice, axis: .vertical)
                                .lineLimit(2...5).textFieldStyle(.roundedBorder).focused($testing)
                                .onAppear { testing = true }.onDisappear { practice = "" }
                            Button("Finish setup") { state.finish() }
                        } else if let progress = state.progress {
                            Text("Downloading \(state.language.map(SpeechLanguageStore.name) ?? "language")")
                            ProgressView(value: progress).tint(Color.peach)
                        } else {
                            if let id = state.language {
                                Button("Download " + SpeechLanguageStore.name(id)) { state.install() }
                            }
                            Button("Choose language…") { state.choose() }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 26)
            }
        }.padding(.horizontal, 28).font(.system(size: 14)).foregroundStyle(Color.cream)
            .buttonStyle(SetupButton()).background(Color.espresso).environment(\.colorScheme, .dark)
    }
}

// Give each permission step a native control with a stable accessible
// name, keyboard activation and a testable AppKit action, even offscreen.
private struct GrantButton: NSViewRepresentable {
    typealias NSViewType = Control
    typealias Coordinator = Void
    let title: String
    let action: @MainActor () -> Void
    init(_ title: String, action: @escaping @MainActor () -> Void) {
        self.title = title; self.action = action
    }
    func makeNSView(context: NSViewRepresentableContext<GrantButton>) -> Control {
        let button = Control()
        button.isBordered = false
        button.controlSize = .large
        button.font = .systemFont(ofSize: 14, weight: .semibold)
        button.target = button; button.action = #selector(Control.activateGrant)
        return button
    }
    func updateNSView(_ button: Control, context: NSViewRepresentableContext<GrantButton>) {
        button.title = title
        button.setAccessibilityLabel(title)
        button.run = action
        button.invalidateIntrinsicContentSize()
    }
    final class Control: NSButton {
        var run: (() -> Void)?
        @objc func activateGrant() { run?() }
        private var label: NSAttributedString {
            NSAttributedString(string: title, attributes: [
                .font: font ?? NSFont.systemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor(Color.espresso)
            ])
        }
        override var intrinsicContentSize: NSSize {
            NSSize(width: ceil(label.size().width) + 36, height: ceil(label.size().height) + 24)
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(isHighlighted ? Color.peach : Color.cream).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            let text = label
            text.draw(at: NSPoint(x: (bounds.width-text.size().width)/2, y: (bounds.height-text.size().height)/2))
        }
    }
}

private struct SetupButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.bold().foregroundStyle(Color.espresso).padding(.horizontal, 18).padding(.vertical, 12)
            .background(configuration.isPressed ? Color.peach : Color.cream, in: RoundedRectangle(cornerRadius: 6))
    }
}

@MainActor final class Onboarding: NSObject, NSWindowDelegate {
    let state = SetupSession()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 365),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    var closed: (() -> Void)?
    var isVisible: Bool { window.isVisible }
    override init() {
        super.init()
        window.title = "Set up Mercurius"; window.isReleasedWhenClosed = false
        window.delegate = self; window.contentMinSize = NSSize(width: 580, height: 320)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: SetupView(state: state))
        state.finish = { [weak self] in self?.window.performClose(nil) }
    }
    func showDictationKey(fn: Bool) { state.key = fn ? "fn" : "Control + Option" }
    func show() {
        NSApp.setActivationPolicy(.regular)
        refresh(force: true)
        window.center(); bringForward()
    }
    func bringForward() { NSApp.activate(); window.makeKeyAndOrderFront(nil) }
    func refresh(force: Bool = false) {
        guard force || isVisible else { return }
        let wasMissing = state.next != nil
        let grants = Set(SetupSession.order.filter(SystemChecks.granted))
        if state.allowed != grants { state.allowed = grants }
        if state.next == nil {
            if wasMissing || force && state.language == nil { state.checkLanguage() }
            var warnings = [String]()
            if state.key == "fn" {
                if !SystemChecks.globeKeyFree { warnings.append("In Keyboard settings, set “Press 🌐 key to” to Do Nothing.") }
                if SystemChecks.wisprRunning || SystemChecks.museTakesFn { warnings.append("Another dictation app may also use fn.") }
            }
            if warnings != state.warnings { state.warnings = warnings }
        }
    }
    func windowDidResignKey(_ notification: Notification) { state.leftWindow() }
    func windowDidBecomeKey(_ notification: Notification) {
        refresh()
        state.returnedToWindow()
    }
    func windowWillClose(_ notification: Notification) {
        window.contentView = NSHostingView(rootView: SetupView(state: state))
        closed?()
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
