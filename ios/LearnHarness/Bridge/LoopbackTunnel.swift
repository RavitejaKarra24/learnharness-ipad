import Foundation
import Network

/// Serves the Mac's LearnHarness at http://127.0.0.1:<port> on this iPad.
///
/// Each TCP connection WebKit opens here is relayed byte-for-byte through its own
/// authenticated TLS session to the Mac bridge. Loading the app from a loopback
/// origin keeps it a secure context (microphone, audio worklets, crypto) and makes
/// LearnHarness's own localhost host/origin checks pass unchanged.
final class LoopbackTunnel {
    static let preferredPort: UInt16 = 47301

    private(set) var port: UInt16 = LoopbackTunnel.preferredPort
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "learnharness.tunnel", qos: .userInitiated)
    private let client: BridgeClient
    private var relays: [ObjectIdentifier: Relay] = [:]

    /// Reported when the Mac refuses or can't be reached, so the UI can explain it.
    var onFailure: ((Error) -> Void)?

    init(client: BridgeClient) { self.client = client }

    var origin: URL { URL(string: "http://127.0.0.1:\(port)/")! }

    /// Binds to loopback only, so nothing else on the network can use the tunnel.
    func start() async throws {
        if let listener, listener.state == .ready { return }
        listener?.cancel()
        do {
            try await bind(Self.preferredPort)
        } catch {
            // Another process holds the port; any loopback port works (but starts a fresh web origin).
            try await bind(0)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [self] in
            for relay in relays.values { relay.cancel() }
            relays.removeAll()
        }
    }

    private func bind(_ requested: UInt16) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: requested) ?? .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard !resumed else { return }
                    resumed = true
                    self?.port = listener.port?.rawValue ?? requested
                    continuation.resume()
                case .failed(let error):
                    listener.cancel()
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
    }

    private func accept(_ local: NWConnection) {
        let relay = Relay(local: local, queue: queue)
        let key = ObjectIdentifier(relay)
        relays[key] = relay
        relay.onFinish = { [weak self] in self?.queue.async { self?.relays[key] = nil } }
        local.start(queue: queue)
        Task { [client, weak self] in
            do {
                let remote = try await client.session("TUNNEL")
                relay.attach(remote)
            } catch {
                relay.cancel()
                self?.onFailure?(error)
            }
        }
    }
}

/// One browser connection ⇄ one bridge session.
private final class Relay {
    let local: NWConnection
    let queue: DispatchQueue
    private var remote: BridgeConnection?
    private var finished = false
    var onFinish: (() -> Void)?

    init(local: NWConnection, queue: DispatchQueue) {
        self.local = local
        self.queue = queue
    }

    func attach(_ remote: BridgeConnection) {
        queue.async { [self] in
            guard !finished else { remote.close(); return }
            self.remote = remote
            // Browser → Mac starts at once; the bridge buffers until the server socket opens.
            pump(from: local, to: remote.connection)
            Task {
                do {
                    _ = try await remote.readReply() // "OK"
                    let early = remote.takeBuffered()
                    queue.async { [self] in
                        if early.isEmpty { pump(from: remote.connection, to: local) }
                        else {
                            local.send(content: early, completion: .contentProcessed { [self] error in
                                if error != nil { cancel() } else { pump(from: remote.connection, to: local) }
                            })
                        }
                    }
                } catch {
                    cancel()
                }
            }
        }
    }

    private func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { [self] sendError in
                    if sendError != nil || isComplete || error != nil { cancel() }
                    else { pump(from: source, to: destination) }
                })
            } else if isComplete || error != nil {
                cancel()
            } else {
                pump(from: source, to: destination)
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !finished else { return }
            finished = true
            local.cancel()
            remote?.close()
            onFinish?()
        }
    }
}
