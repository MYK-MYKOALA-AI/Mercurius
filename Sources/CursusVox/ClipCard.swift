import AppKit
import QuartzCore

@MainActor final class ClipCardPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onKey?(event) == true { return true }
        // Edit keys work here even though CursusVox isn't the active app.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers?.lowercased() {
            let selector: Selector? = switch key {
            case "x": #selector(NSText.cut(_:))
            case "c": #selector(NSText.copy(_:))
            case "v": #selector(NSText.paste(_:))
            case "a": #selector(NSText.selectAll(_:))
            case "z": Selector(("undo:"))
            default: nil
            }
            if let selector, NSApp.sendAction(selector, to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
    // Esc closes the card, unless it is finishing a typed accent or an input-method word.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            onEscape?(); return
        }
        super.sendEvent(event)
    }
}

import SwiftUI

@MainActor @Observable final class ClipCard {
    static let width: CGFloat = 340
    let panel = ClipCardPanel(contentRect: NSRect(x: 0,y: 0,width: 340,height: 220),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let model = ClipCardModel()
    var effects: ClipCardModel.Effects?
    var retry: (() -> Void)?
    var closed: (() -> Void)?
    var changed: ((ClipDraft, UUID?) -> Void)?
    var isShown: Bool { panel.isVisible }
    var phase = ClipCardModel.Phase.extracting("")
    var question: Question?
    private(set) var dismissedToken: Int?
    var title = ""
    var text = ""
    var source = ""
    var detail = ""
    var partial = false
    var notice: String?
    var status: String?
    var busy = false
    private var timeout: Task<Void, Never>?

    init() {
        panel.isReleasedWhenClosed = false; panel.backgroundColor = .clear; panel.isOpaque = false
        panel.hidesOnDeactivate = false; panel.level = .floating; panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.onEscape = { [weak self] in self?.dismiss() }
        panel.onKey = { [weak self] event in
            guard let self, model.canAct else { return false }
            if event.keyCode == 36 { start(.save); return true }
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "c",
               (panel.firstResponder as? NSTextView)?.selectedRange().length ?? 0 == 0 {
                start(.copyPlain); return true
            }
            return false
        }
    }
    @discardableResult func begin(_ message: String, site: String) -> Int {
        cancelQuestion(); flush(); timeout?.cancel()
        source = site; status = nil; notice = nil; partial = false; title = ""; text = ""; busy = false
        let token = model.begin(message)
        phase = model.phase; resize()
        return token
    }
    @discardableResult func offer(_ draft: ClipDraft, token: Int, storeID: UUID?, notice: String? = nil,
                                  visibleOnly: Bool = false) -> Bool {
        guard model.offer(draft, token: token, notice: notice) else { return false }
        model.storeID = storeID
        partial = visibleOnly
        fill(draft)
        return true
    }
    func load(_ draft: ClipDraft, savedAt file: URL?, folder: String, storeID: UUID?) {
        cancelQuestion(); flush()
        model.load(draft, savedAt: file, folder: folder, storeID: storeID)
        source = draft.site ?? "Clip"; partial = draft.visibleOnly; status = nil; busy = false
        fill(draft)
    }
    private func fill(_ draft: ClipDraft) {
        phase = model.phase; title = draft.displayTitle(); text = draft.body
        notice = [partial ? nil : model.notice, draft.truncationNotice].compactMap { $0 }.joined(separator: " ")
        let extent = !partial && (draft.originalBytes != nil || model.notice != nil) ? "Excerpt" : "Clip"
        detail = "\(extent) from \(source), \(draft.words.formatted()) words"
        resize(); scheduleDismissal()
    }
    func fail(_ reason: String, token: Int) {
        guard model.token == token, !model.ready else { return }
        model.fail(reason, token: token); phase = model.phase
        resize(); scheduleDismissal()
    }
    func flush() {
        if let edit = model.takeEdits() { changed?(edit.draft, edit.storeID) }
    }
    func start(_ action: ClipCardModel.Action) {
        let token = model.token
        Task { if token == model.token { await run(action) } }
    }
    func run(_ action: ClipCardModel.Action) async {
        guard let effects, model.canAct else { return }
        flush(); let token = model.token
        busy = true; timeout?.cancel()
        let result = await model.perform(action, effects)
        guard token == model.token else { return }
        busy = false
        switch result { case .done(let text), .failed(let text): status = text }
        resize(); scheduleDismissal()
        if let status, panel.isVisible {
            NSAccessibility.post(element: panel, notification: .announcementRequested,
                userInfo: [.announcement: status, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }
    func scheduleDismissal() {
        timeout?.cancel()
        guard isShown, !busy, phase == .ready || phase.isFailure else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, !panel.frame.contains(NSEvent.mouseLocation) else { return }
            dismiss()
        }
    }
    func hover(_ over: Bool) { if over { timeout?.cancel() } else { scheduleDismissal() } }
    var orderPanel: (NSPanel) -> Void = { $0.makeKeyAndOrderFront(nil) }
    func present() {
        let host = NSHostingView(rootView: ClipView(card: self))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        resize()
        orderPanel(panel)
        scheduleDismissal()
    }
    func resize() {
        guard let host = panel.contentView as? NSHostingView<ClipView> else { return }
        let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .init(x: 0, y: 0, width: 900, height: 720)
        // Measure the new phase before SwiftUI commits the previous host's layout.
        let view = ClipView(card: self)
        let height = min(area.height-24, NSHostingView(rootView: view).fittingSize.height)
        host.rootView = view
        panel.setFrame(.init(x: area.maxX-354, y: area.maxY-12-height, width: Self.width, height: height), display: true)
    }
    func dismiss() {
        dismissedToken = model.token; cancelQuestion()
        timeout?.cancel(); flush(); panel.orderOut(nil); panel.contentView = nil; closed?()
    }
}

private extension ClipCardModel.Phase {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}

struct ClipView: View {
    let card: ClipCard
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label(card.phase == .ready ? card.detail : card.source, systemImage: "doc.text")
                    .foregroundStyle(Color.mercury).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button { card.dismiss() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close clip").keyboardShortcut(.cancelAction).buttonStyle(.plain)
            }
            switch card.phase {
            case .extracting(let message):
                if let prompt = card.question {
                    Text(prompt.source.question).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(prompt.source.detail + " Change this later in Settings → Online clips.")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Allow") { card.answer(prompt.id, allow: true) }
                        Button("Not now") { card.answer(prompt.id, allow: false) }
                    }
                } else {
                    HStack { ProgressView().controlSize(.small); Text(message) }
                }
            case .failed(let reason):
                Text(reason).fixedSize(horizontal: false, vertical: true)
                Button("Try again") { card.retry?() }
            case .ready:
                if card.partial {
                    Text("Visible part only").font(.callout).padding(5).background(.quaternary, in: Capsule())
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(card.title).font(.system(size: 17, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                        Text(card.text).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        if let notice = card.notice, !notice.isEmpty { Text(notice).font(.callout).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(height: min(260, max(80, contentHeight)))
                HStack(spacing: 16) {
                    Button { card.start(.save) } label: {
                        Text("Save note").fontWeight(.semibold).padding(.horizontal, 14).padding(.vertical, 9)
                            .foregroundStyle(.white).background(Color.clay, in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
                    Button("Copy") { card.start(.copyPlain) }.buttonStyle(AccentAction())
                    Spacer()
                    Menu {
                        ForEach(card.model.menu, id: \.self) { action in
                            Button(action.title) { card.start(action) }
                        }
                    } label: { Image(systemName: "ellipsis") }.fixedSize().accessibilityLabel("More clip actions")
                }.disabled(card.busy)
                if let status = card.status { Text(status).font(.callout).fixedSize(horizontal: false, vertical: true) }
            }
        }.font(.body).tint(Color.mercury).padding(16).frame(width: ClipCard.width)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
            .onHover { card.hover($0) }
    }
    private var contentHeight: CGFloat {
        let string = String((card.title + "\n" + card.text + (card.notice ?? "")).prefix(1500))
        return (string as NSString).boundingRect(with: .init(width: 300, height: 260),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 15)]).height + 30
    }
}
