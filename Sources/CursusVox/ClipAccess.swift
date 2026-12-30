import Foundation
import Observation

enum ClipSource: String, CaseIterable {
    case google, youtube

    var title: String { self == .google ? "Google documents" : "YouTube captions" }
    var question: String {
        self == .google ? "Get the full document from Google?" : "Get the captions from YouTube?"
    }
    var detail: String {
        self == .google ? "Your browser will request the document from Google."
                        : "Mercurius will send the video ID to YouTube."
    }
}

@MainActor @Observable final class ClipAccess {
    enum Choice: String, CaseIterable { case ask = "Ask", allow = "Allow", local = "On screen only" }
    private let defaults: UserDefaults
    private var choices = [ClipSource: Choice]()

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        for source in ClipSource.allCases {
            choices[source] = defaults.string(forKey: Self.key(source)).flatMap(Choice.init(rawValue:)) ?? .ask
        }
    }

    private static func key(_ source: ClipSource) -> String { "clipAccess." + source.rawValue }
    subscript(_ source: ClipSource) -> Choice {
        get { choices[source] ?? .ask }
        set {
            choices[source] = newValue
            defaults.set(newValue.rawValue, forKey: Self.key(source))
        }
    }
}

// A decision is scoped to one source and one card presentation. Dismissing the
// card, replacing the extraction or cancelling the task leaves no preference.
extension ClipCard {
    struct Question: Identifiable {
        let id = UUID()
        let source: ClipSource
        let response: AsyncStream<Bool>.Continuation
    }

    func answer(_ id: UUID, allow: Bool) {
        guard let question, question.id == id else { return }
        question.response.yield(allow)
        question.response.finish()
        self.question = nil
    }

    func cancelQuestion() {
        question?.response.finish()
        question = nil
    }

    func decision(for source: ClipSource, token: Int, access: ClipAccess) async -> ClipAccess.Choice? {
        guard !Task.isCancelled, model.token == token, dismissedToken != token,
              case .extracting = phase, question == nil else { return nil }
        if access[source] != .ask { return access[source] }
        let responses = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let prompt = Question(source: source, response: responses.continuation)
        question = prompt
        resize()
        defer {
            if question?.id == prompt.id { cancelQuestion() }
            if model.token == token { resize() }
        }
        for await allowed in responses.stream {
            guard !Task.isCancelled, model.token == token, dismissedToken != token else { return nil }
            if access[source] == .ask { access[source] = allowed ? .allow : .local }
            return access[source]
        }
        return nil
    }
}
