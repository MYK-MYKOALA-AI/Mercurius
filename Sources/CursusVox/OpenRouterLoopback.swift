import Foundation
import Network

// OpenRouter supports localhost on an OS-selected port. Bind the listener to a
// numeric loopback address, not all interfaces. Nothing is listening at startup.
@MainActor final class OpenRouterLoopback: OpenRouterCallbackSource {
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var onReady: ((UInt16) -> Void)?
    private var onError: (() -> Void)?
    private var onRequest: ((Data) -> Bool)?
    private let queue = DispatchQueue(label: "Mercurius.OpenRouter.callback")

    static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.requiredInterfaceType = .loopback
        return parameters
    }

    func start(ready: @escaping (UInt16) -> Void, request: @escaping (Data) -> Bool,
               failed: @escaping () -> Void) throws {
        let server = try NWListener(using: Self.parameters())
        listener = server; onRequest = request; onReady = ready; onError = failed
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor in
                guard let server, self?.listener === server else { return }
                switch state {
                case .ready:
                    guard let port = server.port else { self?.onError?(); return }
                    self?.onReady?(port.rawValue)
                case .failed: self?.onError?()
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] connection in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.clients.count < 4,
                      case let .hostPort(.ipv4(address), _) = connection.endpoint,
                      address == .loopback else { connection.cancel(); return }
                let id = ObjectIdentifier(connection)
                self.clients[id] = connection
                connection.start(queue: self.queue)
                self.read(connection, buffer: Data())
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    self?.clients[id] = nil; connection.cancel()
                }
            }
        }
        server.start(queue: queue)
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - buffer.count) {
            [weak self] bytes, _, complete, error in
            Task { @MainActor in
                let id = ObjectIdentifier(connection)
                guard let self, self.clients[id] === connection else { connection.cancel(); return }
                var data = buffer
                if let bytes { data.append(bytes) }
                if error == nil, !complete, !data.isEmpty, data.count < 8192,
                   data.range(of: Data("\r\n\r\n".utf8)) == nil {
                    self.read(connection, buffer: data)
                    return
                }
                // Detach before consuming a successful callback: stop() closes the
                // listener and any competing requests, not the response being sent.
                self.clients[id] = nil
                let accepted = error == nil && self.onRequest?(data) == true
                let status = accepted ? "200 OK" : "400 Bad Request"
                let message = accepted ? "Return to Mercurius to finish." : "This sign-in request is not valid."
                let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n" +
                    "Content-Length: \(message.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" +
                    "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'\r\nConnection: close\r\n\r\n\(message)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    func stop() {
        listener?.cancel(); listener = nil; onRequest = nil; onError = nil; onReady = nil
        for connection in clients.values { connection.cancel() }
        clients.removeAll()
    }
}
