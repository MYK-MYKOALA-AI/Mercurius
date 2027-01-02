import AppKit
import CursusCore
import QuartzCore
import os

// Text-free popup trace: `log stream --predicate 'subsystem == "au.com.mykoala.mercurius" AND category == "pill"'`.
enum PillTrace { static let log = Logger(subsystem: AppIdentity.current.id, category: "pill") }
extension NSWindow {
    // A live panel can lose .canJoinAllSpaces in WindowServer and stay pinned to one desktop while AppKit
    // still calls it visible (seen 2026-11-09: Space [3] while on Space 31). Ordering it in again never
    // brings it back; clearing the behaviour and restoring it on a later main-queue turn does (restoring
    // in the same turn does nothing). Takes the behaviour as a value: a second call during the turn would
    // otherwise read the cleared one.
    func orderInOnActiveSpace(behavior: NSWindow.CollectionBehavior) {
        orderFrontRegardless()
        guard !isOnActiveSpace else { return }
        PillTrace.log.notice("window off the active Space, rejoining all Spaces")
        collectionBehavior = []
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            collectionBehavior = behavior
            if isVisible { orderFrontRegardless() }
        }
    }
}
@MainActor final class PillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

import SwiftUI

@MainActor final class RecordingPill {
    static let spaces: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    let panel = PillPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    var orderPanel: (NSPanel) -> Void = { $0.orderInOnActiveSpace(behavior: RecordingPill.spaces) }
    var reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var retry: (UUID) -> Void = { _ in }
    var choose: (UUID, VocabularyInbox.Choice) -> Void = { _, _ in }
    var hideKoa: () -> Void = {}
    var showKoa = true
    var handsFree = false
    var recordingTime: RecordingTime?
    private var changes = LiveCorrection()
    var shortcut = "fn"
    private(set) var content: PillContent?
    private(set) var state = PopupState(sign: .ready, label: "Getting ready")
    private var host: NSHostingView<PopupView>?
    private var began = 0.0, lastTick = 0.0
    private var remaining: Double?
    private var correctionStart: Double?
    var meterLevel: (() -> Float)?
    private var meter: Task<Void, Never>?
    private var previous: PopupState?
    private var transcript = ""
    var shownPreview: String { transcript }
    var mascotVisible: Bool { state.koa }
    var waveformVisible: Bool { state.sign == .live }

    init() {
        panel.level = .statusBar
        panel.collectionBehavior = Self.spaces
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.isMovable = false; panel.isFloatingPanel = true
        panel.isExcludedFromWindowsMenu = true; panel.sharingType = .none
        panel.animationBehavior = .none
        // Build only the inert ready view at launch. Never order it or touch
        // audio until the controller admits a recording.
        render()
    }

    func show(_ value: PillContent, now: TimeInterval, saved: UUID? = nil,
              prompt: VocabularySuggestion? = nil, undo: UUID? = nil) {
        if content == value && !value.isTerminal {
            position()
            if panel.isVisible && !panel.isOnActiveSpace { reattach() }
            return
        }
        let fresh = content == nil
        if fresh { transcript = "" }
        let prior = state
        content = value; began = now; lastTick = now; remaining = nil; correctionStart = nil
        switch value {
        case .starting:
            changes = LiveCorrection()
            state = .init(sign: .ready, label: "Getting ready")
        case .listening:
            state = .init(sign: .live, label: "Listening", seconds: handsFree ? 0 : nil,
                          shortcut: shortcut, koa: showKoa)
        case .transcribing:
            state = .init(sign: .working, label: "Working")
            if prior.sign == .live, prior.pending.isEmpty { state.words = transcript }
        case .busy(let message): state = .init(sign: .working, label: message)
        case .blockedDelivery:
            state = .init(sign: .warning, label: "Couldn’t paste. Open Mercurius to copy.")
            remaining = 3.2
        case .delivered, .done:
            if let prompt {
                state = .init(sign: .copied, label: prompt.label)
            } else if case let .done(message) = value, message.hasPrefix("Copied") {
                state = .init(sign: .copied, label: "Copied. Press ⌘V"); remaining = 3.2
            } else if case let .done(message) = value, !message.hasPrefix("Insert"), !message.hasPrefix("Paste") {
                state = .init(sign: .copied, label: message); remaining = 3.2
            } else {
                state = .init(sign: .tick, label: "Done"); remaining = 0.22
            }
        case .failed(let message):
            let text = message.lowercased()
            remaining = 1.4
            if text.contains("secure input") || text == "paused in a password box" {
                state = .init(sign: .secure, label: "Paused in a password box")
            } else if text.contains("too short") {
                state = .init(sign: .short, label: "Hold a bit longer")
            } else if text.contains("no speech") || text.contains("silence") {
                state = .init(sign: .silence, label: "Didn’t hear anything")
            } else {
                state = .init(sign: .warning, label: saved != nil ? "Couldn’t write that" : message, retryID: saved)
                remaining = 6
            }
        }
        if prompt != nil || undo != nil {
            state.prompt = prompt
            state.undoID = undo
            remaining = 8
        }
        if value == .listening, !transcript.isEmpty { state.words = transcript }
        if value != .listening { transcript = "" }
        if state == previous { position() } else { render() }
        if fresh {
            panel.alphaValue = 1
            orderPanel(panel)
        }
        meter?.cancel()
        meter = nil
        if value == .listening, let meterLevel {
            // Only the live waveform needs a faster clock. Do not accelerate
            // policy polling, focus reads or background work.
            meter = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                    guard let self, !Task.isCancelled, self.content == .listening else { return }
                    self.level(meterLevel())
                    self.tick(now: ProcessInfo.processInfo.systemUptime)
                }
            }
        }
        guard panel.isVisible else { return }
        NSAccessibility.post(element: panel, notification: .announcementRequested,
            userInfo: [.announcement: state.voiceLabel, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func preview(_ live: LiveTranscript, pending: Bool, unavailable: LivePreview.Unavailable?, now: Double) {
        guard content == .listening || content == .starting else { return }
        // A tentative fix can be withdrawn on the next partial. Display
        // the replacement immediately, reserving strikes for settled text.
        if pending { state.correction = nil; correctionStart = nil }
        let correction = pending ? nil : changes.update(live)
        let visible = String(live.text.suffix(480))
        if let correction, !reduceMotion(), content == .listening {
            correct(correction, now: now)
        } else {
            if visible != transcript { state.correction = nil; correctionStart = nil }
            preview(settled: pending ? "" : visible, volatile: pending ? visible : "", unavailable: unavailable)
        }
    }

    func preview(settled: String, volatile: String, unavailable: LivePreview.Unavailable? = nil) {
        guard content == .listening || content == .starting else { return }
        let words = [settled, volatile].filter { !$0.isEmpty }.joined(separator: " ")
        if words.isEmpty {
            state.correction = nil; correctionStart = nil
            changes = LiveCorrection()
        }
        transcript = String((words.isEmpty ? unavailable?.message ?? "" : words).suffix(480))
        state.words = transcript; state.pending = ""
        if !volatile.isEmpty, let last = transcript.split(whereSeparator: \.isWhitespace).last {
            state.pending = String(last)
            state.words = String(transcript[..<last.startIndex]).trimmingCharacters(in: .whitespaces)
        }
        render()
    }

    // Only a confirmed rules event may animate a take-back.
    func correct(_ event: PopupState.Correction, now: Double) {
        guard content == .listening else { return }
        transcript = event.prefix + event.replacement + event.suffix
        state.words = transcript; state.pending = ""
        if !reduceMotion() { state.correction = event; correctionStart = now }
        render()
    }

    func level(_ value: Float) {
        guard content == .listening else { return }
        let level = Double(min(1, max(0, value)))
        if reduceMotion() { state.levels = Array(repeating: level, count: 8) }
        else { state.levels.removeFirst(); state.levels.append(level) }
    }

    func tick(now: Double) {
        guard content != nil else { return }
        defer { lastTick = now }
        if let left = remaining {
            let hover = state.interactive && panel.frame.contains(NSEvent.mouseLocation)
            if !hover { remaining = left - max(0, now-lastTick) }
            if (remaining ?? 0) <= 0 { hide(); return }
        }
        let age = max(0, now-began)
        if content == .listening {
            let clock = recordingTime ?? RecordingTime(elapsed: age)
            state.seconds = handsFree ? RecordingTime.limit - clock.secondsLeft : nil
            state.lastMinute = !handsFree && clock.warning
            state.koa = showKoa && (!handsFree || age < 2.5)
            state.blink = !reduceMotion() && age.truncatingRemainder(dividingBy: 4) > 3.84
            if let start = correctionStart {
                state.correction?.elapsed = now-start
                if now-start >= 0.56 { state.correction = nil; correctionStart = nil }
            }
        } else if content == .transcribing { state.dim = max(0.6, 1-age/0.08*0.4) }
        if state != previous { render() }
    }

    private func render() {
        guard previous != state else { return }
        let measure = previous.map { state.needsLayout(after: $0) } ?? true
        previous = state
        let id = state.retryID
        let choiceID = state.prompt?.id ?? state.undoID
        let view = PopupView(state: state, choose: { [weak self] action in
            guard let self, let choiceID, (state.prompt?.id ?? state.undoID) == choiceID else { return }
            choose(choiceID, action)
        }, retry: { [weak self] in
            guard let self, let id, state.retryID == id else { return }
            retry(id)
        }, hideKoa: { [weak self] in self?.hideKoa() })
        if let host { host.rootView = view }
        else {
            let host = NSHostingView(rootView: view)
            host.sizingOptions = [.intrinsicContentSize]
            panel.contentView = host; self.host = host
        }
        guard measure else { return }
        if let host {
            host.invalidateIntrinsicContentSize()
            let size = host.intrinsicContentSize
            if size != panel.frame.size { panel.setContentSize(size) }
        }
        panel.ignoresMouseEvents = !state.interactive && !state.koa
        position()
    }
    private func position() {
        guard let area = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame else { return }
        let point = NSPoint(x: (area.midX-panel.frame.width/2).rounded(), y: area.minY+24)
        if point != panel.frame.origin { panel.setFrameOrigin(point) }
    }
    func reattach() { if content != nil { position(); orderPanel(panel) } }
    func hide() {
        guard content != nil else { return }
        meter?.cancel(); meter = nil
        panel.orderOut(nil)
        content = nil; transcript = ""; remaining = nil; correctionStart = nil
        changes = LiveCorrection()
        state = .init(sign: .ready, label: "Getting ready")
        render()
    }
}
