import AppKit
import Network
import CryptoKit
import Security
import Testing
@testable import CursusVox

@MainActor private final class BrowserProbe: OpenRouterCallbackSource {
    var ready: ((UInt16) -> Void)?
    var request: ((Data) -> Bool)?
    var failed: (() -> Void)?
    var stopped = false
    var authorization: URL?
    var requests: [URLRequest] = []

    func start(ready: @escaping (UInt16) -> Void, request: @escaping (Data) -> Bool,
               failed: @escaping () -> Void) throws {
        self.ready = ready; self.request = request; self.failed = failed
    }
    func stop() { stopped = true }
    func offer(_ target: String, host: String = "localhost:48771", method: String = "GET",
               extra: String = "") -> Bool {
        request?(Data("\(method) \(target) HTTP/1.1\r\nHost: \(host)\r\n\(extra)\r\n".utf8)) ?? false
    }
}

@MainActor @Test func openRouterSingleUseCallbackAndPKCE() async throws {
    let source = BrowserProbe()
    var successes = 0
    let flow = OpenRouterSignIn(source: source, open: { source.authorization = $0; return true }, exchange: {
        source.requests.append($0)
        return "synthetic-browser-result"
    })
    flow.start { result in if case .success = result { successes += 1 } }
    flow.start { _ in Issue.record("Starting twice replaced the active completion") }
    source.ready?(48771)
    source.ready?(48772)
    let auth = try #require(source.authorization)
    let items = try #require(URLComponents(url: auth, resolvingAgainstBaseURL: false)?.queryItems)
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    #expect(auth.scheme == "https" && auth.host == "openrouter.ai" && auth.path == "/auth")
    #expect(value("code_challenge_method") == "S256" && value("code_verifier") == nil)
    let callback = try #require(value("callback_url").flatMap(URL.init(string:)))
    #expect(callback.scheme == "http" && callback.host == "localhost" && callback.port == 48771)
    let state = try #require(value("state"))
    let target = callback.path + "?code=synthetic-code&state=" + state
    #expect(!source.offer(target + "&code=second"))
    #expect(!source.offer(target + "&error=access_denied"))
    #expect(!source.offer(callback.path + "?code=bad%&state=" + state))
    #expect(!source.offer(target, extra: "Content-Length: 1\r\n"))
    #expect(!source.offer(target, extra: "Transfer-Encoding: chunked\r\n"))
    #expect(!source.offer(target, extra: "Origin: https://invalid.example\r\n"))
    #expect(!source.offer(target + "&state=" + state))
    #expect(!source.offer(target, host: "localhost:48772"))
    #expect(!source.offer(target, host: "not-localhost.invalid:48771"))
    #expect(!source.offer(target, method: "POST"))
    #expect(!source.offer(target, extra: "Host: localhost:48771\r\n"))
    #expect(!source.offer(callback.path + "?code=synthetic-code&state=wrong"))
    #expect(!source.offer("/wrong?code=synthetic-code&state=" + state))
    #expect(source.requests.isEmpty)
    #expect(source.offer(target))
    #expect(!source.offer(target))
    for _ in 0..<100 where successes == 0 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(source.stopped && source.requests.count == 1 && successes == 1)
    let request = try #require(source.requests.first)
    #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/auth/keys")
    #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") == nil)
    let body = try JSONDecoder().decode([String:String].self, from: #require(request.httpBody))
    let verifier = try #require(body["code_verifier"])
    let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    #expect(value("code_challenge") == digest && verifier.count >= 43)
    #expect(body["code"] == "synthetic-code" && body["code_challenge_method"] == "S256")
    #expect(!auth.absoluteString.contains(verifier))
}

@MainActor private extension BrowserProbe {
    func route() throws -> (path: String, state: String) {
        let auth = try #require(authorization)
        let args = try #require(URLComponents(url: auth, resolvingAgainstBaseURL: false)?.queryItems)
        let callback = try #require(args.first { $0.name == "callback_url" }?.value.flatMap(URL.init(string:)))
        let state = try #require(args.first { $0.name == "state" }?.value)
        return (callback.path, state)
    }
    func approve() throws -> Bool {
        let route = try route()
        return offer(route.path + "?code=fixture&state=" + route.state)
    }
}

@MainActor @Test func openRouterDenialCancellationTimeoutAndLateEvents() async throws {
    var states = Set<String>(), paths = Set<String>()
    for scenario in 0..<5 {
        let source = BrowserProbe()
        var results: [OpenRouterSignIn.Failure] = []
        let flow = OpenRouterSignIn(source: source, timeout: scenario == 2 ? .milliseconds(15) : .seconds(90),
            open: { source.authorization = $0; return scenario != 3 }, exchange: { request in
                source.requests.append(request)
                try? await Task.sleep(for: .milliseconds(40))
                return "delayed-fixture"
            })
        flow.start { result in
            if case let .failure(reason) = result { results.append(reason) }
            else { Issue.record("A cancelled flow delivered a key") }
        }
        source.ready?(48771)
        let route = try source.route()
        #expect(states.insert(route.state).inserted && paths.insert(route.path).inserted)
        switch scenario {
        case 0:
            #expect(!source.offer(route.path + "?error=access_denied&state=wrong"))
            #expect(source.offer(route.path + "?error=access_denied"))
        case 1: flow.cancel()
        case 2: try await Task.sleep(for: .milliseconds(100))
        case 3: break
        default:
            #expect(try source.approve())
            for _ in 0..<100 where source.requests.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
            flow.cancel()
            try await Task.sleep(for: .milliseconds(60))
        }
        source.failed?(); source.ready?(48771)
        #expect(try !source.approve())
        let expected: [OpenRouterSignIn.Failure] = [.denied, .cancelled, .expired, .unavailable, .cancelled]
        #expect(results == [expected[scenario]] && source.stopped)
        #expect(source.requests.count == (scenario == 4 ? 1 : 0))
    }
}

private final class KeyStoreProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [CloudCredentials.Provider] = []
    var providers: [CloudCredentials.Provider] { lock.withLock { stored } }
    func store(_ value: String, _ provider: CloudCredentials.Provider) -> OSStatus {
        guard value == "synthetic-browser-result" else { return errSecParam }
        lock.withLock { stored.append(provider) }
        return errSecSuccess
    }
}

@MainActor @Test func openRouterFormRequiresExplicitSaveAndForgetsDiscardedResults() async throws {
    for action in 0..<4 {
        let store = KeyStoreProbe(), source = BrowserProbe()
        let form = CredentialSetupWindow(store: { store.store($0, $1) }, makeSignIn: {
            OpenRouterSignIn(source: source, open: { source.authorization = $0; return true }, exchange: { request in
                source.requests.append(request)
                return "synthetic-browser-result"
            })
        })
        defer { form.panel.window.close() }
        #expect(source.authorization == nil && store.providers.isEmpty)
        #expect(form.browserNotice.stringValue.contains("no spending limit") && form.browserNotice.stringValue.contains("expiry"))
        form.signInButton.performClick(nil)
        source.ready?(48771)
        #expect(!form.saveButton.isEnabled && !form.key.isEnabled)
        #expect(try source.approve())
        for _ in 0..<100 where !form.saveButton.isEnabled { try await Task.sleep(for: .milliseconds(5)) }
        #expect(form.saveButton.isEnabled && form.key.stringValue.isEmpty && store.providers.isEmpty)
        #expect(!form.status.stringValue.contains("synthetic-browser-result"))
        switch action {
        case 0: form.saveButton.performClick(nil)
        case 1: form.provider.selectItem(at: 1); form.providerChanged(); form.save()
        case 2: form.panel.window.close(); form.save()
        default: form.signInButton.performClick(nil); form.save()
        }
        for _ in 0..<100 where form.isSaving { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.providers == (action == 0 ? [.openRouter] : []))
        #expect(form.key.isEnabled)
        #expect(action != 1 || (form.signInButton.isHidden && form.browserNotice.isHidden))
    }
}

private final class ExchangeFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let mode = request.value(forHTTPHeaderField: "X-Scenario")
        let status = mode == "redirect" ? 302 : mode == "refused" ? 401 : 200
        let payload = switch mode {
        case "malformed": #"{"key":"not valid"}"#
        case "missing": #"{"other":"ignored"}"#
        case "large": #"{"key":"fixture","ignored":""# + String(repeating: "x", count: 20_000) + #""}"#
        default: #"{"key":"fixture"}"#
        }
        let fields = status == 302 ? ["Location": "https://invalid.example/"] : [:]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: fields) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor @Test func openRouterTransportRequiresSuccessfulBoundedKeyResponse() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/auth"))
    for mode in ["ok", "redirect", "refused", "malformed", "missing", "large"] {
        var request = URLRequest(url: url)
        request.setValue(mode, forHTTPHeaderField: "X-Scenario")
        do {
            let value = try await OpenRouterSignIn.redeem(request, protocols: [ExchangeFixture.self])
            #expect(mode == "ok" && value == "fixture")
        } catch { #expect(mode != "ok") }
    }
}

@MainActor @Test func openRouterListenerConfigurationIsEphemeralAndLoopbackOnly() {
    let parameters = OpenRouterLoopback.parameters()
    #expect(parameters.requiredInterfaceType == .loopback)
    guard case let .hostPort(.ipv4(address), port) = parameters.requiredLocalEndpoint else {
        Issue.record("Missing numeric local endpoint"); return
    }
    #expect(address == .loopback && port == .any)
}

@MainActor @Test func openRouterClosingDuringConsentAndRejectedSaveCannotConnect() async throws {
    for abandon in [true, false] {
        let source = BrowserProbe()
        let writes = KeyStoreProbe()
        let form = CredentialSetupWindow(store: { value, provider in
            _ = writes.store(value, provider)
            return errSecUserCanceled
        }, makeSignIn: {
            OpenRouterSignIn(source: source, open: { source.authorization = $0; return true }, exchange: { request in
                source.requests.append(request)
                return "synthetic-browser-result"
            })
        })
        defer { form.panel.window.close() }
        form.signInButton.performClick(nil)
        source.ready?(48771)
        form.save()
        #expect(writes.providers.isEmpty)
        if abandon {
            form.panel.window.close()
            #expect(source.stopped)
            #expect(try !source.approve())
            #expect(source.requests.isEmpty && writes.providers.isEmpty)
        } else {
            #expect(try source.approve())
            for _ in 0..<100 where !form.saveButton.isEnabled { try await Task.sleep(for: .milliseconds(5)) }
            form.save(); form.save()
            for _ in 0..<100 where form.isSaving { try await Task.sleep(for: .milliseconds(5)) }
            #expect(writes.providers == [.openRouter])
            #expect(form.status.stringValue.contains("did not confirm"))
            #expect(!form.status.stringValue.contains("synthetic-browser-result"))
            #expect(form.key.stringValue.isEmpty && form.key.isEnabled && form.provider.isEnabled)
        }
    }
}

// Advance just the comparison clock, never the cleanup timer. This models a timer
// queued behind user events on a busy main actor without making the suite sleep.
@MainActor private final class ConsentClock {
    var instant = ContinuousClock.Instant.now
    func advance(_ seconds: Int) { instant = instant.advanced(by: .seconds(seconds)) }
}

@MainActor @Test func openRouterAbsoluteDeadlineRejectsLateCallbacksAndExchangeResults() async throws {
    enum Delay: CaseIterable { case listener, callback, submission, response }
    for delay in Delay.allCases {
        let time = ConsentClock(), source = BrowserProbe()
        var expired = false, completed = 0
        let flow = OpenRouterSignIn(source: source, timeout: .seconds(180), now: { time.instant }, open: {
            source.authorization = $0; return true
        }, exchange: { request in
            source.requests.append(request)
            if delay == .response { time.advance(181) }
            return "delayed-result"
        })
        flow.start { result in
            completed += 1
            if case .failure(.expired) = result { expired = true }
        }
        if delay == .listener { time.advance(180) }
        source.ready?(48771)
        if delay == .listener {
            let opened = source.authorization != nil
            #expect(!opened)
        } else {
            if delay == .callback { time.advance(180) }
            let accepted = try source.approve()
            #expect(accepted == (delay != .callback))
            if delay == .submission { time.advance(180) }
        }
        for _ in 0..<100 where completed == 0 { await Task.yield() }
        #expect(completed == 1 && expired && source.stopped)
        #expect(source.requests.count == (delay == .response ? 1 : 0))
        flow.cancel()
        #expect(completed == 1)
    }
}

@MainActor @Test func openRouterStaleBrowserKeyCannotBeSavedButManualEntryStillWorks() async throws {
    let time = ConsentClock(), source = BrowserProbe(), store = KeyStoreProbe()
    let form = CredentialSetupWindow(store: { value, provider in
        if provider == .elevenLabs && value != "synthetic-manual-result" { return errSecParam }
        return store.store(provider == .elevenLabs ? "synthetic-browser-result" : value, provider)
    }, now: { time.instant }, makeSignIn: {
        OpenRouterSignIn(source: source, now: { time.instant }, open: { source.authorization = $0; return true },
                         exchange: { _ in "synthetic-browser-result" })
    })
    defer { form.panel.window.close() }
    form.signInButton.performClick(nil)
    source.ready?(48771)
    #expect(try source.approve())
    for _ in 0..<100 where !form.saveButton.isEnabled { await Task.yield() }
    #expect(form.saveButton.isEnabled && !form.key.isEnabled)
    time.advance(120)
    form.saveButton.performClick(nil)
    for _ in 0..<100 where form.isSaving { try await Task.sleep(for: .milliseconds(5)) }
    #expect(store.providers.isEmpty && !form.isSaving && form.key.isEnabled)
    #expect(form.status.stringValue.contains("discarded"))
    form.provider.selectItem(at: 1); form.providerChanged()
    form.key.stringValue = "synthetic-manual-result"
    form.saveButton.performClick(nil)
    for _ in 0..<100 where form.isSaving { try await Task.sleep(for: .milliseconds(5)) }
    #expect(store.providers == [.elevenLabs])
}

@MainActor @Test func openRouterTimelyBrowserResultGetsItsOwnSaveWindow() async throws {
    let time = ConsentClock(), source = BrowserProbe(), store = KeyStoreProbe()
    let form = CredentialSetupWindow(store: { store.store($0, $1) }, now: { time.instant }, makeSignIn: {
        OpenRouterSignIn(source: source, now: { time.instant }, open: { source.authorization = $0; return true },
                         exchange: { _ in "synthetic-browser-result" })
    })
    defer { form.panel.window.close() }
    form.signInButton.performClick(nil)
    source.ready?(48771)
    time.advance(179)
    #expect(try source.approve())
    for _ in 0..<100 where !form.saveButton.isEnabled { await Task.yield() }
    #expect(form.saveButton.isEnabled && !form.key.isEnabled && store.providers.isEmpty)
    time.advance(119)
    form.saveButton.performClick(nil)
    for _ in 0..<100 where form.isSaving { try await Task.sleep(for: .milliseconds(5)) }
    #expect(store.providers == [.openRouter])
}
