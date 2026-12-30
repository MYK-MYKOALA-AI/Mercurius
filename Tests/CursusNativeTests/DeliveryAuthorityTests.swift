import CursusCore
import Foundation
import Testing
@testable import CursusVox

@Test func olderRecoveryRemainsAdmissibleUntilControllerOrRecoveryChanges() {
    // Stop before capture preserves an older transcript while advancing the
    // controller generation. Explicit Copy Last must still be available.
    let authority = DeliveryAuthority(controllerGeneration: 3, recoveryGeneration: 1, destination: nil)
    #expect(authority.valid(controller: 3, recovery: 1, secure: false))
    #expect(!authority.valid(controller: 4, recovery: 1, secure: false))
    #expect(!authority.valid(controller: 3, recovery: 2, secure: false))
    #expect(!authority.valid(controller: 3, recovery: nil, secure: false))
    #expect(!authority.valid(controller: 3, recovery: 1, secure: true))
}

@Test func routineFocusCheckKeepsTheActiveFieldAfterACaretMove() {
    let target = Destination(process: "current", window: "window", element: "editor",
        classification: .normal, enabled: true, editable: true, route: .qualifiedClipboard,
        selection: SelectionAnchor(location: 1, length: 0))
    let authority = DeliveryAuthority(controllerGeneration: 3, recoveryGeneration: 3, destination: target)
    var moved = target
    moved.selection = SelectionAnchor(location: 8, length: 0)
    for observed in [target, moved] {
        let permit = EffectPermit(expiresAt: ProcessInfo.processInfo.systemUptime + 10)
        authority.observe(Context(destination: observed), permit: permit)
        #expect(permit.claim())
    }
}

@Test func routineFocusCheckRevokesChangedOrProtectedTargets() {
    let target = Destination(process: "current", window: "window", element: "editor",
        classification: .normal, enabled: true, editable: true, route: .qualifiedClipboard,
        selection: SelectionAnchor(location: 1, length: 0))
    let authority = DeliveryAuthority(controllerGeneration: 3, recoveryGeneration: 3, destination: target)
    var app = target, window = target, field = target, secure = target, selection = target, disabled = target
    app.process = "other"
    window.window = "other"
    field.element = "other"
    secure.classification = .secure
    selection.selection = SelectionAnchor(location: 1, length: 3)
    disabled.enabled = false
    for observed in [app, window, field, secure, selection, disabled, target] {
        let permit = EffectPermit(expiresAt: ProcessInfo.processInfo.systemUptime + 10)
        authority.observe(Context(destination: observed, secureEventInput: observed == target), permit: permit)
        authority.observe(Context(destination: target), permit: permit)
        #expect(!permit.claim())
    }
}

@Test func unknownRoutineFocusStillRequiresAMatchingFinalTarget() {
    let target = Destination(process: "current", window: "window", element: "editor",
        classification: .normal, enabled: true, editable: true, route: .qualifiedClipboard,
        selection: SelectionAnchor(location: 1, length: 0))
    let authority = DeliveryAuthority(controllerGeneration: 3, recoveryGeneration: 3, destination: target)
    var other = target
    other.element = "other"
    for final in [target, other, nil] {
        let permit = EffectPermit(expiresAt: ProcessInfo.processInfo.systemUptime + 10)
        authority.observe(Context(destination: nil), permit: permit)
        var noCaret = target
        noCaret.selection = nil
        authority.observe(Context(destination: noCaret), permit: permit)
        #expect(permit.valid)
        let submitted = target.matchesDelivery(final) && permit.claim()
        #expect(submitted == (final == target))
    }
    let secure = EffectPermit(expiresAt: ProcessInfo.processInfo.systemUptime + 10)
    authority.observe(Context(destination: nil, secureEventInput: true), permit: secure)
    #expect(!secure.claim())
}
