import AppKit
import Testing
@testable import CursusVox

@MainActor private func waitForQuestion(_ card: ClipCard) async throws -> UUID {
    for _ in 0..<200 where card.question == nil { await Task.yield() }
    return try #require(card.question?.id)
}

@MainActor @Test func clipConsentIsSeparateRememberedAndRevocable() async throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = ClipAccess(defaults)
    let card = ClipCard()
    let token = card.begin("Reading", site: "Safari")
    let google = Task { await card.decision(for: .google, token: token, access: access) }
    let first = try await waitForQuestion(card)
    #expect(access[.google] == .ask)
    card.answer(first, allow: false)
    #expect(await google.value == .local)
    #expect(ClipAccess(defaults)[.google] == .local)
    let video = Task { await card.decision(for: .youtube, token: token, access: access) }
    let second = try await waitForQuestion(card)
    card.answer(first, allow: true)
    #expect(card.question?.id == second && access[.youtube] == .ask)
    card.answer(second, allow: true)
    #expect(await video.value == .allow)
    #expect(ClipAccess(defaults)[.youtube] == .allow)
    access[.youtube] = .local
    #expect(await card.decision(for: .youtube, token: token, access: access) == .local)
    #expect(card.question == nil)
}

@MainActor @Test func dismissedOrCancelledQuestionCannotGrantNetworkAccess() async throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = ClipAccess(defaults)
    let card = ClipCard()
    for i in 0..<3 {
        let token = card.begin("Reading", site: "Safari")
        let task = Task { await card.decision(for: .google, token: token, access: access) }
        let id = try await waitForQuestion(card)
        switch i {
        case 0: card.dismiss()
        case 1: card.begin("Another clip", site: "Safari")
        default: task.cancel()
        }
        card.answer(id, allow: true)
        #expect(await task.value == nil)
        #expect(access[.google] == .ask)
        #expect(card.question == nil)
    }
}
