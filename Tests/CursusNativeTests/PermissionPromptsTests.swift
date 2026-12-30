import AppKit
import Testing
import CursusCore
@testable import CursusVox

@MainActor @Suite(.serialized) struct PermissionPromptsTests {
    @Test func observingSetupDoesNotInvokeAnyPermissionAdapter() async {
        var requests: [PermissionSetup.Permission] = []
        let prompts = PermissionPrompts { requests.append($0); return .completed }
        await prompts.receive(.opened)
        await prompts.receive(.refreshed)
        #expect(requests.isEmpty)
        #expect(!prompts.isRequesting)
        for permission in PermissionSetup.Permission.allCases {
            await prompts.receive(.request(permission))
            #expect(requests.last == permission)
            #expect(!prompts.isRequesting)
        }
        #expect(requests == PermissionSetup.Permission.allCases)
    }

    @Test func pendingDialogBlocksRepeatedClicksAndCannotBeCompletedByAnExternalEvent() async throws {
        var requests: [PermissionSetup.Permission] = []
        var continuation: CheckedContinuation<Void, Never>?
        let prompts = PermissionPrompts {
            requests.append($0)
            await withCheckedContinuation { continuation = $0 }
            return .completed
        }
        var busy: [Bool] = []
        prompts.changed = { [weak prompts] in busy.append(prompts?.isRequesting == true) }
        let first = Task { await prompts.receive(.request(.microphone)) }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let response = try #require(continuation)
        #expect(prompts.isRequesting)
        await prompts.receive(.completed(.microphone))
        if let token = prompts.token { prompts.resume(token) }
        await prompts.receive(.request(.speech))
        await prompts.receive(.request(.microphone))
        #expect(requests == [.microphone])
        #expect(prompts.isRequesting)
        // Even a cancelled OS request owns the gate until its callback returns.
        first.cancel()
        response.resume()
        await first.value
        #expect(!prompts.isRequesting)
        #expect(busy == [true, false])
        #expect(requests == [.microphone])
    }

    @Test func cancelledActionDoesNotPromptAndReleasesAdmission() async {
        var requests: [PermissionSetup.Permission] = []
        let prompts = PermissionPrompts { requests.append($0); return .completed }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await prompts.receive(.request(.microphone))
        }
        await task.value
        #expect(requests.isEmpty)
        #expect(!prompts.isRequesting)
        await prompts.receive(.request(.speech))
        #expect(requests == [.speech])
    }

    @Test func returningFromAnAdapterDoesNotFinishAnExternalPermissionInteraction() async {
        var requests: [PermissionSetup.Permission] = []
        let prompts = PermissionPrompts { permission in
            requests.append(permission)
            return permission == .accessibility ? .settingsOpened : .completed
        }
        await prompts.receive(.request(.accessibility))
        #expect(prompts.isRequesting)
        #expect(prompts.awaitingSettings)
        await prompts.receive(.refreshed)
        await prompts.receive(.request(.microphone))
        await prompts.receive(.completed(.accessibility))
        #expect(requests == [.accessibility])
        #expect(prompts.isRequesting)
        if let token = prompts.token { prompts.resume(token) }
        #expect(!prompts.isRequesting)
        #expect(!prompts.awaitingSettings)
        await prompts.receive(.request(.microphone))
        #expect(requests == [.accessibility, .microphone])
    }
}

@MainActor @Test func anObservedGrantReleasesTheOtherButtonsOnceSettingsIsLeft() async {
    for permission in [PermissionSetup.Permission.accessibility, .inputMonitoring] {
        var finished = 0
        let prompts = PermissionPrompts { _ in .settingsOpened }
        prompts.keyboardSetupFinished = { finished += 1 }
        prompts.settle(granted: { _ in true }, settingsInFront: false)
        #expect(finished == 0)
        await prompts.receive(.request(permission))
        prompts.settle(granted: { _ in false }, settingsInFront: false)
        prompts.settle(granted: { $0 != permission }, settingsInFront: false)
        prompts.settle(granted: { _ in true }, settingsInFront: true)
        #expect(prompts.isRequesting && finished == 0)
        prompts.settle(granted: { $0 == permission }, settingsInFront: false)
        prompts.settle(granted: { _ in true }, settingsInFront: false)
        #expect(!prompts.isRequesting && !prompts.awaitingSettings && finished == 1)
    }
}

@MainActor @Test func keyboardPermissionNeedsASecondExplicitClickToOpenSettings() async {
    for permission in [PermissionSetup.Permission.accessibility, .inputMonitoring] {
        var requests = 0, panes: [String] = []
        let prompts = PermissionPrompts(openSettings: { panes.append($0) }) { _ in
            requests += 1
            return .settingsOpened
        }
        #expect(prompts.button(for: permission) == "Allow")
        await prompts.receive(.request(permission))
        await prompts.receive(.request(permission))
        #expect(requests == 1 && panes.isEmpty)
        if let token = prompts.token { prompts.resume(token) }
        #expect(prompts.button(for: permission) == "Open Settings")
        await prompts.receive(.request(permission))
        #expect(requests == 1)
        #expect(panes == [permission == .accessibility ? "Privacy_Accessibility" : "Privacy_ListenEvent"])
    }
}

@MainActor @Test func lateReturnCannotFinishTheNextSettingsRequest() async throws {
    let prompts = PermissionPrompts { _ in .settingsOpened }
    await prompts.receive(.request(.accessibility))
    let old = try #require(prompts.token)
    prompts.resume(old)
    await prompts.receive(.request(.inputMonitoring))
    prompts.resume(old)
    await prompts.receive(.resumed)
    #expect(prompts.awaitingSettings)
    #expect(prompts.token != old)
}

@MainActor @Test func settingsActionSurvivesSilentKeyboardDenial() async throws {
    for grant in [Grant.inputMonitoring, .accessibility] {
        let state = SetupSession()
        state.allowed = Set(SetupSession.order.filter { $0 != grant })
        let prompts = PermissionPrompts { _ in .settingsOpened }
        await prompts.receive(.request(grant))
        state.track(prompts.token, grant: grant, waiting: prompts.awaitingSettings)
        #expect(state.retryGrant == grant)
    }
}

@MainActor @Test func explicitPaneClickCannotOpenAnotherGrantOrReleaseItsRequest() async throws {
    var panes = [String]()
    let prompts = PermissionPrompts(openSettings: { panes.append($0) }, perform: { _ in .settingsOpened })
    await prompts.receive(.request(.accessibility))
    let token = try #require(prompts.token)
    prompts.openPane(.inputMonitoring, token: token, granted: { _ in false })
    #expect(panes.isEmpty)
    prompts.openPane(.accessibility, token: token, granted: { _ in false })
    #expect(prompts.isRequesting && panes == ["Privacy_Accessibility"])
    prompts.openPane(.accessibility, token: token, granted: { _ in true })
    await prompts.receive(.request(.inputMonitoring))
    prompts.openPane(.accessibility, token: token, granted: { _ in true })
    prompts.openPane(.inputMonitoring, token: token, granted: { _ in false })
    #expect(prompts.pendingGrant == .inputMonitoring && prompts.isRequesting)
    #expect(panes == ["Privacy_Accessibility"])
}

@MainActor @Test func actualSetupButtonsRequestOnlyTheirNamedPermissionAndRefreshWithoutPrompts() async throws {
    _ = NSApplication.shared
    let onboarding = Onboarding()
    let state = onboarding.state
    var requests = [Grant]()
    var panes = [String]()
    let prompts = PermissionPrompts(openSettings: { panes.append($0) }) { grant in
        requests.append(grant)
        return .settingsOpened
    }
    state.request = { grant in Task { await prompts.receive(.request(grant)) } }
    state.openPane = { grant, token in prompts.openPane(grant, token: token, granted: { _ in false }) }
    prompts.changed = { [weak prompts] in
        state.track(prompts?.token, grant: prompts?.pendingGrant, waiting: prompts?.awaitingSettings == true)
    }
    let host = try #require(onboarding.window.contentView)
    func buttons(_ view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap(buttons)
    }
    func press(_ label: String) async throws {
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            if let button = buttons(host).first(where: { $0.accessibilityLabel() == label }) {
                #expect(button.isEnabled)
                button.performClick(nil)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("No accessible button for \(label)")
    }
    for (index, grant) in SetupSession.order.enumerated() {
        state.allowed = Set(SetupSession.order.prefix(index))
        host.layoutSubtreeIfNeeded()
        #expect(requests.count == index)
        await prompts.receive(.refreshed)
        try await press("Open " + grant.title)
        for _ in 0..<100 where !prompts.awaitingSettings { await Task.yield() }
        #expect(requests == Array(SetupSession.order.prefix(index+1)))
        #expect(panes.count == index)
        try await press("Open " + grant.title + " in Settings")
        #expect(panes.count == index+1)
        #expect(prompts.pendingGrant == grant)
        prompts.settle(granted: { $0 == grant }, settingsInFront: false)
    }
    #expect(panes == ["Privacy_Microphone","Privacy_SpeechRecognition","Privacy_Accessibility","Privacy_ListenEvent"])
    #expect(!onboarding.window.isVisible)
}
