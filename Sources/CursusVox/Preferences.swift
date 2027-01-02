import SwiftUI
import CursusCore

struct Preferences: View {
    @Bindable var model: HomePanel

    var body: some View {
        VStack(spacing: 0) {
            BackRow(title: "Settings") { model.page = .home }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heading("Shortcuts")
                    setting("waveform", "Talk") {
                        Menu(model.talkChord) {
                            Button("Fn") { model.setBinding(true) }
                            Button("Control + Option") { model.setBinding(false) }
                        }.fixedSize().accessibilityLabel("Talk shortcut").accessibilityValue(model.talkChord)
                    }
                    rule
                    setting("doc.on.clipboard", "Clip") {
                        Menu(model.clipChord) {
                            Button(model.talkChord + " + W") { model.setClip(13) }
                            Button(model.talkChord + " + T") { model.setClip(17) }
                        }.fixedSize().accessibilityLabel("Clip shortcut").accessibilityValue(model.clipChord)
                    }
                    if let problem = model.shortcutProblem {
                        Text(problem).font(.callout).foregroundStyle(Color.mercury).fixedSize(horizontal: false, vertical: true)
                    }
                    heading("Dictation")
                    microphone
                    rule
                    link("globe", "Language", model.language, model.chooseLanguages)
                    rule
                    link("text.book.closed", "My words", model.dictionary.terms.count.formatted()) { model.page = .dictionary }
                    rule
                    switchRow("sparkles", "Polish with AI", hint: "On this Mac when available",
                              value: $model.polish).onChange(of: model.polish) { _, on in model.setPolish(on) }
                    heading("General")
                    setting("network", "Online clips") {
                        Menu {
                            ForEach(ClipSource.allCases, id: \.self) { source in
                                Picker(source.title, selection: SwiftUI.Binding(
                                    get: { model.clipAccess[source] }, set: { model.clipAccess[source] = $0 })) {
                                    ForEach(ClipAccess.Choice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }.pickerStyle(.menu)
                            }
                        } label: { Text(model.onlineSummary) }
                        .fixedSize().accessibilityLabel("Online clips").accessibilityValue(model.onlineSummary)
                        .help("Google documents and YouTube captions")
                    }
                    rule
                    switchRow("pawprint", "Show Koa", value: $model.showKoa)
                        .onChange(of: model.showKoa) { _, on in model.setKoa(on) }
                    rule
                    switchRow("power", "Open at login", value: .init(get: { model.login }, set: { model.setLogin($0) }))
                }.padding(.horizontal, 16).padding(.bottom, 6).controlSize(.small)
            }.onDisappear { model.stopMicrophone(); model.shortcutProblem = nil }
            Divider()
            HStack {
                Label("Dictation stays on this Mac", systemImage: "lock").foregroundStyle(Color.secondaryText)
                Spacer()
                Button("Quit", action: model.quit).buttonStyle(AccentAction())
            }.font(.callout).padding(.horizontal, 16).padding(.vertical, 10)
        }
    }

    private var rule: some View { Divider().padding(.leading, 28) }

    private func heading(_ title: String) -> some View {
        Text(title).font(.callout.weight(.semibold)).foregroundStyle(Color.mercury)
            .accessibilityAddTraits(.isHeader).padding(.top, 8).padding(.bottom, 2)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).frame(width: 18).foregroundStyle(Color.secondaryText).accessibilityHidden(true)
    }

    private func setting<Control: View>(_ icon: String, _ title: String, hint: String? = nil,
                                        @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            symbol(icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let hint { Text(hint).foregroundStyle(Color.secondaryText).font(.callout) }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            control()
        }.frame(minHeight: 30)
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                symbol("mic")
                VStack(alignment: .leading, spacing: 1) {
                    Text("Microphone")
                    Button {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text(model.microphone).font(.callout).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }.buttonStyle(AccentAction()).help("Choose the system input in Sound settings")
                }
                Spacer(minLength: 0)
                ProgressView(value: model.level).frame(width: 52).accessibilityLabel("Microphone input level")
                Button(model.testingMic ? "Stop" : "Test", action: model.testMicrophone)
                    .fixedSize().accessibilityLabel(model.testingMic ? "Stop microphone test" : "Test microphone for ten seconds")
            }
            if let problem = model.micProblem {
                Text(problem).font(.callout).foregroundStyle(Color.mercury).padding(.leading, 28)
            }
        }.padding(.vertical, 5)
    }

    private func link(_ icon: String, _ title: String, _ value: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            setting(icon, title) {
                Text(value).foregroundStyle(Color.secondaryText).multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.secondaryText)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(value)
    }

    private func switchRow(_ icon: String, _ title: String, hint: String? = nil,
                           value: SwiftUI.Binding<Bool>) -> some View {
        setting(icon, title, hint: hint) {
            Text(value.wrappedValue ? "On" : "Off").font(.callout.weight(.medium))
                .foregroundStyle(value.wrappedValue ? Color.mercury : Color.secondaryText).accessibilityHidden(true)
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).fixedSize()
                .accessibilityLabel(title).accessibilityHint(hint ?? "")
        }.padding(.vertical, hint == nil ? 0 : 4)
    }
}

struct BackRow: View {
    let title: String
    let back: () -> Void
    var body: some View {
        ZStack {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader).padding(.horizontal, 60)
            HStack {
                Button(action: back) { Label("Back", systemImage: "chevron.left").frame(minHeight: 32) }
                    .buttonStyle(AccentAction()).keyboardShortcut("[")
                Spacer()
            }
        }.padding(.horizontal, 14).padding(.vertical, 4)
        Divider()
    }
}

struct WordList: View {
    @Bindable var model: HomePanel
    @SwiftUI.State private var input = ""
    @SwiftUI.State private var error = false
    @SwiftUI.State private var editing: String?
    @SwiftUI.State private var draft = ""
    var body: some View {
        VStack {
            BackRow(title: "My words") { model.page = .settings }
            HStack {
                TextField("Word or heard → replacement", text: $input).onSubmit(add)
                Button("Add", action: add)
            }.padding(.horizontal, 12)
            if error { Text("Check the spelling or try a different word.").foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading) {
                    if let message = model.learningMessage {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                    if let original = model.latestText, original.count <= CorrectionLearner.limit {
                        if editing == original {
                            TextField("Correct one name", text: $draft, axis: .vertical).lineLimit(1...4)
                            HStack {
                                Button("Review change") {
                                    if model.suggestEdit(original, draft) {
                                        editing = nil
                                        draft = ""
                                        model.learningMessage = nil
                                    } else { model.learningMessage = "Try one name, or add a replacement above." }
                                }
                                Button("Cancel") { editing = nil; draft = "" }
                            }
                        } else {
                            Button("Fix last dictation") { editing = original; draft = original }
                        }
                    }
                    if !model.suggestions.isEmpty {
                        heading("Review suggestions")
                        Text("Everywhere also changes ordinary uses of a word.").font(.caption).foregroundStyle(.secondary)
                        ForEach(model.suggestions) { item in
                            Text(verbatim: item.label).fixedSize(horizontal: false, vertical: true)
                            HStack {
                                if let app = item.app {
                                    Button(app.name + " only") { model.chooseRule(item.id, .here) }.lineLimit(1)
                                }
                                Button("Everywhere") { model.chooseRule(item.id, .everywhere) }
                                Button("Skip") { model.chooseRule(item.id, .skip) }
                            }.controlSize(.small)
                            Divider()
                        }
                    }
                    if !model.learnedRules.isEmpty {
                        heading("Learned rules")
                        ForEach(model.learnedRules) { rule in
                            Text(verbatim: rule.suggestion.label).fixedSize(horizontal: false, vertical: true)
                            if !rule.everywhere {
                                Text("Everywhere also changes ordinary uses of this word.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack {
                                Text(verbatim: rule.scope).lineLimit(1).foregroundStyle(.secondary)
                                Spacer()
                                if !rule.everywhere {
                                    Button("Use everywhere") { model.chooseRule(rule.id, .everywhere) }
                                }
                                Button("Undo") { model.chooseRule(rule.id, .undo) }
                                if rule.promoted { Button("Remove") { model.chooseRule(rule.id, .remove) } }
                            }.controlSize(.small)
                            Divider()
                        }
                    }
                    let terms = model.dictionary.terms
                    let recent = model.recent.filter { terms.contains($0) }
                    if !recent.isEmpty { heading("Recently learned"); words(recent) }
                    heading("Words"); words(terms.filter { !recent.contains($0) })
                    heading("Replacements"); Group {
                        ForEach(model.dictionary.replacements.keys.sorted(), id: \.self) { key in
                            line(key + " → " + (model.dictionary.replacements[key] ?? "")) {
                                model.dictionary.replacements.removeValue(forKey: key)
                                model.saveDictionary(model.dictionary)
                            }
                        }
                    }
                }.padding(12)
            }
        }
    }
    private func heading(_ title: String) -> some View {
        Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.top, 6).accessibilityAddTraits(.isHeader)
    }
    private func words(_ terms: [String]) -> some View {
        ForEach(terms, id: \.self) { word in
            line(word) {
                model.dictionary.terms.removeAll { $0 == word }
                model.saveDictionary(model.dictionary)
            }
        }
    }
    private func line(_ value: String, remove: @escaping () -> Void) -> some View {
        HStack {
            Text(value).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Remove", action: remove).buttonStyle(AccentAction()).accessibilityLabel("Remove " + value)
        }.padding(.vertical, 4)
    }
    private func add() {
        let old = model.dictionary
        let parsed = DictionaryImport.parse(input, existing: Vocabulary(terms: old.terms, replacements: old.replacements))
        guard !parsed.newTerms.isEmpty || !parsed.newReplacements.isEmpty else { error = true; return }
        for pair in parsed.newReplacements where model.learnedRules.contains(where: {
            $0.everywhere && $0.source.lowercased() == pair.from.lowercased()
        }) {
            model.learningMessage = "Remove the learned rule for “" + pair.from + "” first."
            return
        }
        model.learningMessage = nil
        model.dictionary = parsed.merged(into: old)
        model.saveDictionary(model.dictionary); input = ""; error = false
    }
}
