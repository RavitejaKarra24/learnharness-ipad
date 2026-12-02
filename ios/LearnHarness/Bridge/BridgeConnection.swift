import CryptoKit
import Foundation
import Network
import Security

enum BridgeError: LocalizedError {
    case unreachable(String)
    case certificateMismatch
    case refused(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .unreachable(let detail): return "Couldn’t reach the Mac (\(detail))."
        case .certificateMismatch: return "This Mac’s identity doesn’t match the pairing. Pair again."
        case .refused(let reason):
            switch reason {
            case "auth": return "The Mac rejected this iPad’s pairing code."
            case "starting": return "LearnHarness is still starting on the Mac."
            case "app-closed": return "LearnHarness isn’t open on the Mac."
            case "launch": return "The Mac couldn’t open LearnHarness."
            case "not-a-pairing-code": return "That isn’t a LearnHarness pairing code."
            case "server-unavailable": return "The LearnHarness server on the Mac isn’t running."
            default: return "The Mac refused the request (\(reason))."
            }
        case .closed: return "The connection to the Mac closed unexpectedly."
        }
    }
}

/// How a connection decides whether the Mac's certificate is the paired one.
enum CertificatePolicy {
    /// Normal use: the exact SHA-256 of the certificate.
    case pinned(String)
    /// First contact from a typed code: the code carries 8 Crockford characters of the
    /// fingerprint. The full fingerprint seen is reported so it can be pinned.
    case pairingCheck(String, (String) -> Void)
}

/// One TLS connection to the Mac bridge speaking its line protocol
/// (`LH1 <token> <command> …\n` → `OK …\n` / `ERR …\n`).
final class BridgeConnection {
    let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()

    static let bridgeQueue = DispatchQueue(label: "learnharness.bridge", qos: .userInitiated, attributes: .concurrent)

    init(endpoint: NWEndpoint, policy: CertificatePolicy, queue: DispatchQueue = BridgeConnection.bridgeQueue) {
        self.queue = queue
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let leaf = chain.first else {
                complete(false); return
            }
            let fingerprint = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)).hexString
            switch policy {
            case .pinned(let expected):
                complete(fingerprint == expected)
            case .pairingCheck(let check, let report):
                let ok = PairingCode.fingerprintCheck(hex: fingerprint) == check
                if ok { report(fingerprint) }
                complete(ok)
            }
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        connection = NWConnection(to: endpoint, using: parameters)
    }

    /// Resolves once TLS is up. Fails fast on certificate mismatch.
    func open(timeout: TimeInterval = 8) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            let lock = NSLock()
            func finish(_ result: Result<Void, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                connection.stateUpdateHandler = nil
                continuation.resume(with: result)
            }
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let error), .waiting(let error):
                    connection.cancel()
                    // The only TLS failure our verify block produces is a certificate rejection.
                    if case .tls = error {
                        finish(.failure(BridgeError.certificateMismatch))
                    } else {
                        finish(.failure(BridgeError.unreachable(error.localizedDescription)))
                    }
                case .cancelled: finish(.failure(BridgeError.closed))
                default: break
                }
            }
            connection.start(queue: queue)
            // Only a connection that is still opening times out. (Cancelling unconditionally here
            // used to drop every tunnel a few seconds after it opened: live event streams
            // reconnected constantly and each chat switch had to open fresh connections.)
            queue.asyncAfter(deadline: .now() + timeout) { [connection] in
                let pending = lock.withLock { !resumed }
                guard pending else { return }
                connection.cancel()
                finish(.failure(BridgeError.unreachable("timed out")))
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: BridgeError.unreachable(error.localizedDescription)) }
                else { continuation.resume() }
            })
        }
    }

    func sendLine(_ line: String) async throws { try await send(Data((line + "\n").utf8)) }

    /// Reads one protocol line. Bytes after it stay buffered (see `takeBuffered`).
    func readLine(limit: Int = 8192) async throws -> String {
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer = Data(buffer[buffer.index(after: newline)...])
                return line
            }
            guard buffer.count < limit else { throw BridgeError.closed }
            let chunk = try await receive()
            guard let chunk else { throw BridgeError.closed }
            buffer.append(chunk)
        }
    }

    /// Reads an `OK …` reply; throws on `ERR …`.
    func readReply() async throws -> [String] {
        let parts = try await readLine().split(separator: " ").map(String.init)
        guard let status = parts.first else { throw BridgeError.closed }
        if status == "OK" { return Array(parts.dropFirst()) }
        if status == "ERR" { throw BridgeError.refused(parts.dropFirst().first ?? "unknown") }
        throw BridgeError.closed
    }

    func takeBuffered() -> Data {
        defer { buffer = Data() }
        return buffer
    }

    private func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if let error { continuation.resume(throwing: BridgeError.unreachable(error.localizedDescription)) }
                else if isComplete { continuation.resume(returning: nil) }
                else { continuation.resume(returning: Data()) }
            }
        }
    }

    func close() { connection.cancel() }
}

/// Finds a working route to the paired Mac (Bonjour first, then the saved address)
/// and opens authenticated bridge sessions over it.
final class BridgeClient {
    let pairing: Pairing
    private let lock = NSLock()
    private var preferred: Int = 0
    /// The address Bonjour last resolved to. Connecting to it directly skips an mDNS
    /// resolution on every new connection; on failure the normal routes are tried again.
    private var learned: NWEndpoint?

    init(pairing: Pairing) { self.pairing = pairing }

    static let serviceType = "_lharness._tcp"

    var endpoints: [NWEndpoint] {
        var list: [NWEndpoint] = []
        if let learned = lock.withLock({ learned }) { list.append(learned) }
        if let service = pairing.serviceName {
            list.append(.service(name: service, type: Self.serviceType, domain: "local.", interface: nil))
        }
        if let host = pairing.host, let port = NWEndpoint.Port(rawValue: pairing.port) {
            list.append(.hostPort(host: NWEndpoint.Host(host), port: port))
        }
        return list
    }

    /// Opens a TLS session and sends the command line. The caller reads the reply.
    func session(_ command: String) async throws -> BridgeConnection {
        let candidates = endpoints
        let learnedIndex: Int? = lock.withLock { learned == nil ? nil : 0 }
        guard !candidates.isEmpty else { throw BridgeError.unreachable("no address saved") }
        let start = lock.withLock { preferred < candidates.count ? preferred : 0 }
        var lastError: Error = BridgeError.unreachable("no route")
        for offset in 0..<candidates.count {
            let index = (start + offset) % candidates.count
            let connection = BridgeConnection(endpoint: candidates[index], policy: .pinned(pairing.fingerprint))
            do {
                try await connection.open(timeout: index == start ? 6 : 4)
                let resolved = connection.connection.currentPath?.remoteEndpoint
                lock.withLock {
                    if case .service = candidates[index], case .hostPort? = resolved {
                        learned = resolved
                        preferred = 0
                    } else {
                        preferred = index
                    }
                }
                try await connection.sendLine("LH1 \(pairing.token) \(command)")
                return connection
            } catch BridgeError.certificateMismatch {
                throw BridgeError.certificateMismatch
            } catch {
                lastError = error
                // A stale learned address (the Mac's IP changed): forget it and fall back to Bonjour.
                if index == learnedIndex {
                    lock.withLock {
                        learned = nil
                        preferred = 0
                    }
                }
            }
        }
        throw lastError
    }

    struct Status {
        let name: String
        let serverReady: Bool
        /// `ready`, `starting` or `app-closed` (older bridges don't send it).
        let state: String
        /// What the Mac shares: `desktop` (the LearnHarness app from Applications), `own` or `external`.
        let mode: String?

        /// The Mac is reachable but the LearnHarness app isn't open there.
        var appClosed: Bool { state == "app-closed" }
    }

    func ping() async throws -> Status {
        let connection = try await session("PING")
        defer { connection.close() }
        let reply = try await connection.readReply()
        let name = reply.first.flatMap { Data(base64URL: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? pairing.name
        let ready = reply.count > 2 && reply[2] == "1"
        return Status(name: name, serverReady: ready,
                      state: reply.count > 3 ? reply[3] : (ready ? "ready" : "starting"),
                      mode: reply.count > 4 ? reply[4] : nil)
    }

    /// Asks the Mac to open the LearnHarness app (desktop mode only).
    func launchApp() async throws {
        let connection = try await session("LAUNCH")
        defer { connection.close() }
        _ = try await connection.readReply()
    }

    /// Pairs with a Mac from a typed code: verifies the certificate against the code,
    /// authenticates, and returns the completed pairing (with the full fingerprint pinned).
    static func pair(endpoint: NWEndpoint, code: PairingCode.Parts, serviceName: String?, host: String?, port: UInt16) async throws -> Pairing {
        let seen = Locked<String?>(nil)
        let connection = BridgeConnection(endpoint: endpoint, policy: .pairingCheck(code.fingerprintCheck, { seen.value = $0 }))
        defer { connection.close() }
        try await connection.open()
        try await connection.sendLine("LH1 \(code.token) PING")
        let reply = try await connection.readReply()
        guard let fingerprint = seen.value else { throw BridgeError.certificateMismatch }
        let name = reply.first.flatMap { Data(base64URL: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? "Mac"
        var resolvedHost = host
        if resolvedHost == nil, case .hostPort(let h, _)? = connection.connection.currentPath?.remoteEndpoint {
            resolvedHost = Self.describe(h)
        }
        var resolvedPort = port
        if case .hostPort(_, let p)? = connection.connection.currentPath?.remoteEndpoint { resolvedPort = p.rawValue }
        return Pairing(name: name, serviceName: serviceName, host: resolvedHost, port: resolvedPort, token: code.token, fingerprint: fingerprint)
    }

    private static func describe(_ host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv4(let address):
            return "\(address)".split(separator: "%").first.map(String.init)
        case .name(let name, _): return name
        case .ipv6: return nil // link-local v6 needs a scope; Bonjour covers it
        @unknown default: return nil
        }
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

extension Data {
    init?(base64URL: String) {
        var s = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        self.init(base64Encoded: s)
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
