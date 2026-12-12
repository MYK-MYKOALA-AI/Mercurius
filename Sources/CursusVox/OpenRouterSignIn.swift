import AppKit
import CryptoKit

// One browser consent attempt. A fresh object owns each listener and its one-use verifier.
@MainActor protocol OpenRouterCallbackSource: AnyObject {
    func start(ready: @escaping (UInt16) -> Void, request: @escaping (Data) -> Bool,
               failed: @escaping () -> Void) throws
    func stop()
}

@MainActor final class OpenRouterSignIn {
    enum Failure: Error { case unavailable, denied, expired, cancelled, exchange }
    typealias Completion = (Result<String, Failure>) -> Void
    private let source: OpenRouterCallbackSource
    private let open: (URL) -> Bool
    private let exchange: (URLRequest) async throws -> String
    private let timeout: Duration
    private let now: () -> ContinuousClock.Instant
    private var completion: Completion?
    private var expiresAt: ContinuousClock.Instant?
    private var cleanupTimer: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var started = false
    private var challenge: Challenge?

    init(source: OpenRouterCallbackSource = OpenRouterLoopback(),
         timeout: Duration = .seconds(180),
         now: @escaping () -> ContinuousClock.Instant = { .now },
         open: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         exchange: @escaping (URLRequest) async throws -> String = { try await redeem($0) }) {
        self.source = source; self.timeout = timeout; self.open = open; self.exchange = exchange
        self.now = now
    }

    func start(_ completion: @escaping Completion) {
        guard !started else { return }
        started = true; self.completion = completion
        let cutoff = now().advanced(by: timeout)
        expiresAt = cutoff
        cleanupTimer = Task { [weak self] in
            do { try await Task.sleep(until: cutoff, clock: .continuous) } catch { return }
            self?.finish(.failure(.expired))
        }
        do {
            try source.start(ready: { [weak self] in self?.begin(port: $0) },
                             request: { [weak self] in self?.receive($0) ?? false },
                             failed: { [weak self] in self?.finish(.failure(.unavailable)) })
        } catch { finish(.failure(.unavailable)) }
    }
    func cancel() { finish(.failure(.cancelled)) }

    // The main actor can deliver a callback or resume an exchange before its
    // queued timeout handler runs. The clock, not task order, decides admission.
    private func stillCurrent() -> Bool {
        guard completion != nil, let expiresAt else { return false }
        guard now() < expiresAt else { finish(.failure(.expired)); return false }
        return true
    }

    private func finish(_ result: Result<String, Failure>) {
        guard let complete = completion else { return }
        completion = nil; challenge = nil
        expiresAt = nil; cleanupTimer?.cancel(); cleanupTimer = nil
        pending?.cancel(); pending = nil
        source.stop()
        complete(result)
    }

    private struct Challenge {
        let port: UInt16
        let path = "/mercurius/" + UUID().uuidString
        let state = nonce()
        let verifier = nonce()

        private static func encoded(_ bytes: Data) -> String {
            bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        private static func nonce() -> String {
            var random = SystemRandomNumberGenerator()
            return encoded(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) }))
        }
        var url: URL? {
            var parts = URLComponents(string: "https://openrouter.ai/auth")
            parts?.queryItems = [
                .init(name: "callback_url", value: "http://localhost:\(port)\(path)"),
                .init(name: "code_challenge", value: Self.encoded(Data(SHA256.hash(data: Data(verifier.utf8))))),
                .init(name: "code_challenge_method", value: "S256"),
                .init(name: "state", value: state), .init(name: "key_label", value: "Mercurius")
            ]
            return parts?.url
        }
    }

    private func begin(port: UInt16) {
        guard stillCurrent(), challenge == nil, pending == nil else { return }
        let value = Challenge(port: port)
        challenge = value
        guard port != 0, let url = value.url, open(url) else { finish(.failure(.unavailable)); return }
    }

    // Ignore unrelated browser requests and malformed callbacks. Only the exact origin-form
    // path, host, state and one code may consume this attempt. Denials can omit state.
    private func receive(_ data: Data) -> Bool {
        guard stillCurrent(), let challenge, data.count <= 8192, let raw = String(data: data, encoding: .ascii),
              raw.hasSuffix("\r\n\r\n") else { return false }
        let lines = String(raw.dropLast("\r\n\r\n".count)).components(separatedBy: "\r\n")
        guard let first = lines.first else { return false }
        let pieces = first.components(separatedBy: " ")
        guard pieces.count == 3, pieces[0] == "GET", pieces[2] == "HTTP/1.1" else { return false }
        var host: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon > line.startIndex,
                  line.utf8.allSatisfy({ (32...126).contains($0) }) else { return false }
            let name = line[..<colon].lowercased()
            guard name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  !["transfer-encoding", "content-length", "origin"].contains(name) else { return false }
            if name == "host" {
                guard host == nil else { return false }
                host = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let target = pieces[1]
        guard host == "localhost:\(challenge.port)", target.hasPrefix(challenge.path + "?"),
              !target.contains("#"), target.utf8.allSatisfy({ (33...126).contains($0) }),
              let items = URLComponents(string: target, encodingInvalidCharacters: false)?.queryItems else { return false }
        var fields: [String: String] = [:]
        for item in items {
            guard fields[item.name] == nil, let value = item.value, !value.isEmpty else { return false }
            fields[item.name] = value
        }
        if fields["error"] == "access_denied", fields.keys.allSatisfy({ ["error", "state", "error_description"].contains($0) }),
           fields["state"] == nil || fields["state"] == challenge.state {
            finish(.failure(.denied)); return true
        }
        guard fields.count == 2, fields["state"] == challenge.state, let code = fields["code"],
              code.utf8.count <= 2048, code.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URL(string: "https://openrouter.ai/api/v1/auth/keys") else { return false }
        self.challenge = nil
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["code": code, "code_verifier": challenge.verifier,
                                                    "code_challenge_method": "S256"])
        pending = Task { [weak self, exchange] in
            guard !Task.isCancelled, self?.stillCurrent() == true else { return }
            do {
                guard request.httpBody != nil else { throw Failure.exchange }
                let value = try await exchange(request)
                guard !Task.isCancelled, self?.stillCurrent() == true else { return }
                guard let key = CloudCredentials.validated(value) else { throw Failure.exchange }
                self?.finish(.success(key))
            } catch {
                guard !Task.isCancelled, self?.stillCurrent() == true else { return }
                self?.finish(.failure(.exchange))
            }
        }
        source.stop()
        return true
    }

    static func redeem(_ request: URLRequest, protocols: [AnyClass]? = nil) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil; configuration.httpCookieStorage = nil
        configuration.urlCache = nil; configuration.timeoutIntervalForResource = 20
        if let protocols { configuration.protocolClasses = protocols }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await MetadataResponse.data(for: request, session: session, limit: 16_384)
        struct Payload: Decodable { let key: String }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == request.url,
              let key = CloudCredentials.validated(try JSONDecoder().decode(Payload.self, from: data).key)
        else { throw Failure.exchange }
        return key
    }
}
