import AppKit
import SwiftUI
import CursusCore

@MainActor @Observable final class HomePanel: NSObject, NSPopoverDelegate {
    enum Page { case home, settings, dictionary, totals }
    let totals = HomeTotals()
    enum Filter: String, CaseIterable { case all = "All", said = "Said", clipped = "Clipped" }
    enum ClipboardAction { case open, copy, pin, save, openFile, reveal, delete }
    typealias Item = ClipboardStore.Item
    typealias DictionaryValues = (terms: [String], replacements: [String:String])
    var page = Page.home
    var filter = Filter.all
    var query = ""
    var selected: UUID?
    var items: [Item] = []
    var failed: [AudioOutbox.Item] = []
    func showRecordings(_ items: [AudioOutbox.Item]) {
        if failed != items { failed = items }
    }
    var message: String?
    var problem: String?
    var hasDamagedHistory = false
    var showKoa = true
    var fn = true
    var clipKey = 13
    var clipAccess = ClipAccess(.standard)
    var polish = false
    var login = false
    var language = ""
    var microphone = "System default"
    var level = 0.0
    var testMicrophone: () -> Void = {}
    var stopMicrophone: () -> Void = {}
    var testingMic = false
    var micProblem: String?
    var dictionary: DictionaryValues = ([], [:])
    var recent: [String] = []
    var suggestions: [VocabularySuggestion] = []
    var learnedRules: [LearnedRule] = []
    var learningMessage: String?
    var chooseRule: (UUID, VocabularyInbox.Choice) -> Void = { _, _ in }
    var latestText: String?
    var suggestEdit: (String, String) -> Bool = { _, _ in false }
    var closed: () -> Void = {}
    var clipboardAction: (ClipboardAction, Item) -> (ok: Bool, message: String)? = { _,_ in nil }
    var retry: (AudioOutbox.Item) -> Void = { _ in }
    var clear: () -> Void = {}
    var chooseLanguages: () -> Void = {}
    var setBinding: (Bool) -> Void = { _ in }
    var setClip: (Int) -> Void = { _ in }
    var setPolish: (Bool) -> Void = { _ in }
    var setKoa: (Bool) -> Void = { _ in }
    var setLogin: (Bool) -> Void = { _ in }
    var saveDictionary: (DictionaryValues) -> Void = { _ in }
    var openSetup: (() -> Void)?
    var quit: () -> Void = {}
    var shortcutProblem: String?
    var talkChord: String { fn ? "Fn" : "Control + Option" }
    var clipChord: String { talkChord + (clipKey == 13 ? " + W" : " + T") }
    var onlineSummary: String {
        clipAccess[.google] == clipAccess[.youtube] ? clipAccess[.google].rawValue : "Custom"
    }
    var hasClips: Bool { items.contains { $0.kind != .dictation } }
    var groups: [(String,[Item])] {
        let matches = items.filter { item in
            (filter == .all || !hasClips || (filter == .said) == (item.kind == .dictation))
                && (query.isEmpty || item.title.localizedCaseInsensitiveContains(query)
                    || item.source?.localizedCaseInsensitiveContains(query) == true)
        }.sorted { $0.at > $1.at }
        let pinned = matches.filter(\.pinned)
        var sections: [(String,[Item])] = pinned.isEmpty ? [] : [("Pinned", pinned)]
        let calendar = Calendar.current
        let dates = Dictionary(grouping: matches.filter { !$0.pinned }) { calendar.startOfDay(for: $0.at) }
        for day in dates.keys.sorted(by: >) {
            let name = calendar.isDateInToday(day) ? "Today" : calendar.isDateInYesterday(day)
                ? "Yesterday" : day.formatted(date: .abbreviated, time: .omitted)
            sections.append((name, dates[day] ?? []))
        }
        return sections
    }
    func act(_ action: ClipboardAction, on item: Item) {
        guard let current = items.first(where: { $0.id == item.id }) else { return }
        if let result = clipboardAction(action, current) { clipboardMessage(result.message, ok: result.ok) }
    }
    func clipboardMessage(_ text: String, ok: Bool) {
        message = text
        if let view = popover.contentViewController?.view {
            NSAccessibility.post(element: view, notification: .announcementRequested,
                userInfo: [.announcement:text, .priority:NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }
    private let popover = NSPopover()
    var isShown: Bool { popover.isShown }
    func show(from button: NSStatusBarButton, page: Page) {
        self.page = page; message = nil
        popover.behavior = .transient; popover.delegate = self
        let host = NSHostingController(rootView: HomeView(model: self))
        host.sizingOptions = []
        popover.contentViewController = host
        popover.contentSize = NSSize(width: 394, height: 486)
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
    func hide() { popover.performClose(nil) }
    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        selected = nil; query = ""; closed()
    }
}

struct HomeView: View {
    @Bindable var model: HomePanel
    var body: some View {
        Group {
            switch model.page {
            case .home: HistoryList(model: model)
            case .settings: Preferences(model: model)
            case .dictionary: WordList(model: model)
            case .totals: TotalsDetail(totals: model.totals) { model.page = .home }
            }
        }.font(.body).tint(Color.mercury).background(Color(nsColor: .textBackgroundColor))
    }
}

private struct HistoryList: View {
    @Bindable var model: HomePanel
    @FocusState private var searching: Bool
    @SwiftUI.State private var confirming = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                HStack {
                    Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Search").keyboardShortcut("f")
                    TextField("Search what you said or clipped", text: $model.query).textFieldStyle(.plain)
                        .focused($searching)
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("Clear search")
                    }
                }.buttonStyle(.plain).padding(9).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                Button { model.page = .settings } label: {
                    Image(systemName: "gearshape").font(.system(size: 16, weight: .medium))
                        .frame(width: 34, height: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .help("Settings (⌘,)").accessibilityLabel("Settings").keyboardShortcut(",")
            }.padding(12)
            if model.hasClips {
                Picker("Show", selection: $model.filter) {
                    ForEach(HomePanel.Filter.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.bottom, 6)
            }
            if let open = model.openSetup { Button("Finish setup", action: open).padding(6) }
            if let problem = model.problem { Text(problem).padding(8) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.failed, id: \.id) { item in
                        HStack {
                            Label("Couldn’t write that", systemImage: "exclamationmark.triangle")
                            Spacer()
                            Text(item.at, style: .time).monospacedDigit()
                            Button("Try again") { model.retry(item) }
                        }.padding(12)
                    }
                    let groups = model.groups
                    if groups.isEmpty && model.failed.isEmpty {
                        VStack(spacing: 12) {
                            if model.showKoa, let koa = Artwork.koa("listen") {
                                Image(nsImage: koa).resizable().scaledToFit().frame(width: 142).accessibilityHidden(true)
                            }
                            Text(model.query.isEmpty ? "Hold \(model.fn ? "fn" : "Control + Option") and say anything" : "No matches")
                        }.frame(maxWidth: .infinity).padding(.top, 48)
                    }
                    ForEach(groups, id: \.0) { section in
                        Text(section.0).font(.callout.weight(.semibold)).foregroundStyle(Color.secondaryText)
                            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
                        ForEach(section.1) { item in HistoryRow(model: model, item: item) }
                    }
                }
            }
            if let message = model.message {
                HStack {
                    Text(message)
                    Spacer()
                    Button { model.message = nil } label: { Image(systemName: "xmark") }.accessibilityLabel("Dismiss")
                }.padding(10)
            }
            Divider()
            TotalsStrip(totals: model.totals) { model.page = .totals }
            Divider()
            HStack {
                Label("Local dictations · 7 days unless pinned", systemImage: "lock")
                    .foregroundStyle(Color.secondaryText).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if model.hasDamagedHistory || model.items.contains(where: { $0.kind == .dictation && !$0.pinned }) {
                    Button("Clear history…") { confirming = true }
                        .buttonStyle(.plain).foregroundStyle(Color.secondaryText).fixedSize()
                }
            }.font(.callout).padding(.horizontal, 14).padding(.vertical, 10)
                .confirmationDialog("Clear unpinned dictations?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Clear history", role: .destructive, action: model.clear)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(model.hasDamagedHistory
                        ? "The damaged history copy will also be removed. Pins, clips, saved notes and totals will stay."
                        : "Pins, clips, saved notes and totals will stay.")
                }
        }
    }
}

private struct HistoryRow: View {
    let model: HomePanel
    let item: ClipboardStore.Item
    @SwiftUI.State private var hover = false
    @FocusState private var focused: Bool
    private var active: Bool { hover || focused || model.selected == item.id }
    private var pinTitle: String { item.pinned ? "Unpin" : "Pin" }
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.pinned ? "pin.fill" : item.kind == .dictation ? "waveform" : "doc.text")
                .frame(width: 16).foregroundStyle(Color.mercury)
                .accessibilityLabel(item.kind == .dictation ? "Said" : "Clipped")
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.title).lineSpacing(2).fontWeight(item.kind == .dictation ? .regular : .semibold)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    Text(item.at, style: .time).font(.callout).monospacedDigit().foregroundStyle(Color.secondaryText).fixedSize()
                }
                ViewThatFits(in: .horizontal) {
                    HStack { source.fixedSize(); Spacer(); if active { actions.fixedSize() } }
                    VStack(alignment: .leading) { source; if active { actions } }
                }
            }
        }.padding(.vertical, 6).padding(.horizontal, 16)
            .background(active ? Color.primary.opacity(0.07) : .clear)
            .contentShape(Rectangle()).onHover { hover = $0 }.focusable().focused($focused)
            .onTapGesture { focused = true }
            .onKeyPress(.return) { model.act(item.kind == .clip ? .open : .copy, on: item); return .handled }
            .onKeyPress(.delete) { model.act(.delete, on: item); return .handled }
            .onKeyPress("c") { model.act(.copy, on: item); return .handled }
            .onKeyPress("p") { model.act(.pin, on: item); return .handled }
            .contextMenu { actions; extraActions }
            .accessibilityElement(children: .combine)
            .accessibilityActions { actions; extraActions }
    }
    private var source: some View {
        Text((item.source ?? (item.kind == .dictation ? "Dictation" : "Clip")) + (item.saved == nil ? "" : " · Saved"))
            .font(.callout).foregroundStyle(Color.secondaryText)
    }
    private var actions: some View {
        HStack(spacing: 10) {
            if item.kind == .clip { Button("Open") { model.act(.open, on: item) } }
            Button("Copy") { model.act(.copy, on: item) }
            Button(pinTitle) { model.act(.pin, on: item) }
            Button(item.saved == nil ? "Delete" : "Remove") { model.act(.delete, on: item) }
        }.buttonStyle(AccentAction()).font(.callout)
    }
    @ViewBuilder private var extraActions: some View {
        if item.saved != nil {
            Button("Open note") { model.act(.openFile, on: item) }
            Button("Show in Finder") { model.act(.reveal, on: item) }
        } else { Button("Save note") { model.act(.save, on: item) } }
    }
}

extension DictationHistory {
    var rows: [ClipboardStore.Item] {
        items.map { row in
            ClipboardStore.Item(id: row.id, kind: .dictation, title: row.text, source: row.appName,
                                at: row.at, bytes: row.text.utf8.count, pinned: row.pinned)
        }
    }
}
