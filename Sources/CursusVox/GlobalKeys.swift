import AppKit
import CursusCore

// The loop owns TapInput for the lifetime of its unretained callback.
// Only the worker uses its key state. Main accesses the thread-safe relay
// and invalidates the run-loop source on close.
private final class TapLoop: @unchecked Sendable {
    let source: CFRunLoopSource
    let input: TapInput
    init(_ source: CFRunLoopSource, _ input: TapInput) {
        self.source = source
        self.input = input
    }

    func start() {
        Thread.detachNewThread { [self] in
            Thread.current.name = "Mercurius shortcuts"
            let loop = CFRunLoopGetCurrent()
            guard input.relay.active, CFRunLoopSourceIsValid(source) else { return }
            CFRunLoopAddSource(loop, source, .defaultMode)
            // The callback's unretained pointer must survive even a concurrent close.
            withExtendedLifetime(input) {
                while CFRunLoopSourceIsValid(source) && input.relay.active {
                    CFRunLoopRunInMode(.defaultMode, 1, true)
                }
            }
            CFRunLoopRemoveSource(loop, source, .defaultMode)
        }
    }
}

// Mutable key state lives exclusively on the event thread. Only abstract
// policy events and the three supported shortcut codes leave the callback.
final class TapInput {
    let relay: TapRelay
    let handle: @MainActor @Sendable (KeyEvent, Int64?, Bool, () -> Bool) -> Void
    private var fnDown = false
    private var spaceConsumed = false
    private var held: Int64?

    init(relay: TapRelay, handle: @escaping @MainActor @Sendable (KeyEvent, Int64?, Bool, () -> Bool) -> Void) {
        self.relay = relay
        self.handle = handle
    }

    func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard relay.active else { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            relay.interrupt()
            return false
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .flagsChanged { fnDown = event.flags.contains(.maskSecondaryFn) }
        if code == held, type == .keyDown || type == .keyUp {
            if type == .keyUp { held = nil }
            return true
        }
        guard let key = GlobalKeys.keyEvent(type: type, event: event) else { return false }
        let fn = fnDown || event.flags.contains(.maskSecondaryFn)
        let controlOption = relay.controlOptionChords
        let chord = held == nil && type == .keyDown && (code == 13 || code == 14 || code == 17)
            && GlobalKeys.isChord(event.flags, fnHeld: fn, controlOption: controlOption)
            && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
        let shortcut = chord ? code : nil
        let space = type != .flagsChanged && code == 49
        let toggle = space && (spaceConsumed || (controlOption ? event.flags.contains([.maskControl, .maskAlternate]) : fn))
        let needsReply = chord || toggle || (type == .keyDown && code == 53)
        let consumed = relay.submit(needsReply: needsReply) { [handle] claim in handle(key, shortcut, fn, claim) }
        if space { spaceConsumed = type == .keyDown && consumed }
        if consumed && chord { held = code }
        return consumed
    }
}

@MainActor final class GlobalKeys {
    private var port: CFMachPort?
    private var loop: TapLoop?
    var receive: ((KeyEvent, () -> Bool) -> Void)?
    var stale: (() -> Void)?
    var chord: ((Int64, () -> Bool) -> Bool)?
    var controlOptionChords = false {
        didSet { loop?.input.relay.controlOptionChords = controlOptionChords }
    }
    var unavailable: (() -> Void)?
    private(set) var paused = false
    var active: Bool { loop?.input.relay.active == true && (port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false) }

    private var missedHealthCheck = false
    func checkHealth() {
        // A real tap-disable callback interrupts immediately. Confirm an
        // isolated negative health probe on the next poll before pausing.
        if active { missedHealthCheck = false }
        else if missedHealthCheck { pause() }
        else { missedHealthCheck = true }
    }

    func resume() { paused = false }

    func enable() -> Bool {
        guard !paused else { return false }
        close()
        let relay = TapRelay(stale: { [weak self] in self?.stale?() }) { [weak self] in
            guard let self, loop?.input.relay.active == false else { return }
            pause()
        }
        relay.controlOptionChords = controlOptionChords
        let input = TapInput(relay: relay) { [weak self] key, shortcut, fn, claim in
            guard let self else { return }
            if let shortcut, fn || controlOptionChords, chord?(shortcut, claim) == true {
                receive?(.otherKeyDown, { false })
            } else {
                receive?(key, claim)
            }
        }
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
            | (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let input = Unmanaged<TapInput>.fromOpaque(info).takeUnretainedValue()
            return input.consume(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let created = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(input).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0) else {
            CFMachPortInvalidate(created); return false
        }
        port = created
        loop = TapLoop(source, input)
        loop?.start()
        CGEvent.tapEnable(tap: created, enable: true)
        if !active { close(); return false }
        return true
    }
    // Fn plus a bare letter (Cmd/Shift/Option/Control+W keep their usual meaning), or, when enabled,
    // exactly Control+Option plus the letter.
    nonisolated static func isChord(_ flags: CGEventFlags, fnHeld: Bool, controlOption: Bool) -> Bool {
        let others: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        if fnHeld, flags.isDisjoint(with: others) { return true }
        return controlOption && !fnHeld && !flags.contains(.maskSecondaryFn) && flags.contains([.maskControl, .maskAlternate])
            && flags.isDisjoint(with: [.maskCommand, .maskShift])
    }
    nonisolated static func keyEvent(type: CGEventType, event: CGEvent) -> KeyEvent? {
        if type == .flagsChanged {
            return .flags(fn: event.flags.contains(.maskSecondaryFn),
                          control: event.flags.contains(.maskControl), option: event.flags.contains(.maskAlternate))
        }
        // Media and brightness events carry no typed input and must not cancel held dictation.
        if type.rawValue == UInt32(NSEvent.EventType.systemDefined.rawValue) { return nil }
        guard type == .keyDown || type == .keyUp else { return nil }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if code == 49 { return type == .keyDown ? .spaceDown(repeated: repeated) : .spaceUp }
        if code == 53 && type == .keyDown { return .escape(repeated: repeated) }
        return type == .keyDown ? .otherKeyDown : nil
    }
    func pause() {
        guard !paused else { return }
        paused = true
        close()
        unavailable?()
    }

    func close() {
        missedHealthCheck = false
        loop?.input.relay.stop()
        if let port { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
        if let loop { CFRunLoopSourceInvalidate(loop.source) }
        port = nil
        loop = nil
    }
}
