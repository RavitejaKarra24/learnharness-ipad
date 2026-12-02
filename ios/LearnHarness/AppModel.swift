import Network
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class AppModel {
    enum Status: Equatable {
        case idle
        case connecting
        case ready
        /// The Mac answers, but the LearnHarness app isn't open there. Waits for it without a deadline.
        case macAppClosed
        case unreachable(String)
    }

    private(set) var pairing: Pairing?
    private(set) var status: Status = .idle
    private(set) var origin: URL?
    private(set) var client: BridgeClient?
    private(set) var pageLoaded = false
    /// What the Mac shares (`desktop`, `own`, `external`), from its last answer.
    private(set) var serverMode: String?
    /// "Open on Mac" is in flight / failed.
    private(set) var launchingMacApp = false
    private(set) var launchError: String?
    /// Bumped to ask the web view to reload.
    private(set) var reloadSignal = 0

    var showConnectionSheet = false
    /// A pairing link opened from the Camera app, waiting for the user's confirmation.
    var pendingLink: Pairing?

    var themeBackground = UIColor(hex: "#141414") ?? .black
    var colorScheme: ColorScheme? = .dark

    private var tunnel: LoopbackTunnel?
    private var checking = false
    private var connectTask: Task<Void, Never>?
    /// The page on screen belongs to a server that went away (the Mac app quit); reload it when it's back.
    private var pageIsStale = false

    init() {
        if let saved = PairingStore.load() { use(saved) }
        #if DEBUG
        // Automated simulator checks: LH_TEST_PAIRING_URL pairs without the confirmation alert.
        if let raw = ProcessInfo.processInfo.environment["LH_TEST_PAIRING_URL"], let url = URL(string: raw) {
            handle(url: url)
            Task {
                do { try await acceptPendingLink(); print("[lh-test] paired") }
                catch { print("[lh-test] pairing failed: \(error)") }
            }
        }
        #endif
    }

    // MARK: Pairing

    func pair(endpoint: NWEndpoint, code: PairingCode.Parts, serviceName: String?, host: String?, port: UInt16) async throws {
        let pairing = try await BridgeClient.pair(endpoint: endpoint, code: code, serviceName: serviceName, host: host, port: port)
        PairingStore.save(pairing)
        use(pairing)
    }

    func handle(url: URL) {
        guard let link = PairingLink(url: url) else { return }
        pendingLink = link.pairing
    }

    /// Confirms a scanned pairing link by contacting the Mac with the pinned certificate.
    func acceptPendingLink() async throws {
        guard let candidate = pendingLink else { return }
        pendingLink = nil
        try await confirm(candidate)
    }

    /// Pairs from a QR code scanned inside the app (the person chose to scan, so no extra confirmation).
    func pair(scanned url: URL) async throws {
        guard let link = PairingLink(url: url) else { throw BridgeError.refused("not-a-pairing-code") }
        try await confirm(link.pairing)
    }

    private func confirm(_ candidate: Pairing) async throws {
        let status = try await BridgeClient(pairing: candidate).ping()
        var confirmed = candidate
        confirmed.name = status.name
        PairingStore.save(confirmed)
        use(confirmed)
    }

    func forget() {
        connectTask?.cancel()
        tunnel?.stop()
        tunnel = nil
        client = nil
        origin = nil
        pairing = nil
        pageLoaded = false
        pageIsStale = false
        serverMode = nil
        status = .idle
        showConnectionSheet = false
        PairingStore.clear()
    }

    private func use(_ pairing: Pairing) {
        tunnel?.stop()
        self.pairing = pairing
        pageLoaded = false
        let client = BridgeClient(pairing: pairing)
        let tunnel = LoopbackTunnel(client: client)
        tunnel.onFailure = { [weak self] error in
            Task { @MainActor in self?.tunnelFailed(error) }
        }
        self.client = client
        self.tunnel = tunnel
        reconnect()
    }

    // MARK: Connection

    func reconnect() {
        connectTask?.cancel()
        connectTask = Task { await connect() }
    }

    private func connect() async {
        guard let client, let tunnel else { return }
        if status != .ready { status = .connecting }
        do {
            try await tunnel.start()
            var deadline = Date().addingTimeInterval(120)
            while true {
                let reply = try await client.ping()
                if serverMode != reply.mode { serverMode = reply.mode }
                if reply.serverReady { break }
                if reply.appClosed {
                    // Like T3 Code's host: the Mac stays paired; the app can be opened any time.
                    if status == .ready || pageLoaded { pageIsStale = true }
                    status = .macAppClosed
                    deadline = Date().addingTimeInterval(120)
                    try await Task.sleep(for: .seconds(2))
                    continue
                }
                if Date() > deadline { throw BridgeError.refused("starting") }
                status = .connecting
                try await Task.sleep(for: .seconds(1))
            }
            let wasUnavailable = status != .ready
            if origin != tunnel.origin { origin = tunnel.origin }
            status = .ready
            launchError = nil
            if origin != nil && (pageIsStale || (wasUnavailable && pageLoaded == false)) {
                pageIsStale = false
                pageLoaded = false
                reloadSignal += 1
            }
            // Stay attached: notice the Mac app quitting even while the page is idle.
            while true {
                try await Task.sleep(for: .seconds(10))
                guard let reply = try? await client.ping() else { continue } // failed requests report real outages
                if serverMode != reply.mode { serverMode = reply.mode } // no needless re-render every heartbeat
                if reply.appClosed { reconnect(); return }
            }
        } catch is CancellationError {
            return
        } catch {
            status = .unreachable(error.localizedDescription)
        }
    }

    /// Opens the LearnHarness app on the Mac; the connection loop picks it up once it's running.
    func openAppOnMac() {
        guard let client, !launchingMacApp else { return }
        launchingMacApp = true
        launchError = nil
        Task {
            defer { launchingMacApp = false }
            do {
                try await client.launchApp()
                if status != .macAppClosed { reconnect() }
            } catch {
                launchError = error.localizedDescription
            }
        }
    }

    func reloadPage() {
        pageLoaded = false
        reloadSignal += 1
    }

    /// Called when the app returns to the foreground: rebinding the loopback
    /// listener if iOS reclaimed it, and re-checking the Mac.
    func becameActive() {
        guard pairing != nil else { return }
        reconnect()
    }

    func pageDidLoad() {
        pageLoaded = true
    }

    func pageFailedToLoad(_ error: Error) {
        pageLoaded = false
        verifyConnection(fallback: error.localizedDescription)
    }

    private func tunnelFailed(_ error: Error) {
        if case BridgeError.certificateMismatch = error {
            status = .unreachable(error.localizedDescription)
            return
        }
        verifyConnection(fallback: error.localizedDescription)
    }

    /// A request failed: find out whether the Mac is really gone before interrupting the lesson.
    private func verifyConnection(fallback: String) {
        guard !checking, let client else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                let reply = try await client.ping()
                if serverMode != reply.mode { serverMode = reply.mode }
                if reply.appClosed { reconnect() } // shows "Open LearnHarness on your Mac" and waits for it
                else if !reply.serverReady { status = .unreachable(BridgeError.refused("starting").localizedDescription) }
                else if !pageLoaded { status = .unreachable(fallback) }
            } catch {
                status = .unreachable(error.localizedDescription)
            }
        }
    }

    /// "MacBook Air" rather than the bridge's "LearnHarness on MacBook Air".
    var macName: String {
        let name = pairing?.name ?? "your Mac"
        return name.hasPrefix("LearnHarness on ") ? String(name.dropFirst("LearnHarness on ".count)) : name
    }

    // MARK: Theme (from the page's window.lh.setAppearance)

    func applyAppearance(mode: String?, background: String?) {
        if let background, let color = UIColor(hex: background) { themeBackground = color }
        switch mode {
        case "light": colorScheme = .light
        case "dark": colorScheme = .dark
        default: break
        }
    }
}

extension UIColor {
    convenience init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("#") else { return nil }
        text.removeFirst()
        if text.count == 3 { text = text.map { "\($0)\($0)" }.joined() }
        guard text.count == 6 || text.count == 8, let value = UInt64(text, radix: 16) else { return nil }
        let hasAlpha = text.count == 8
        let r = CGFloat((value >> (hasAlpha ? 24 : 16)) & 0xff) / 255
        let g = CGFloat((value >> (hasAlpha ? 16 : 8)) & 0xff) / 255
        let b = CGFloat((value >> (hasAlpha ? 8 : 0)) & 0xff) / 255
        let a = hasAlpha ? CGFloat(value & 0xff) / 255 : 1
        self.init(red: r, green: g, blue: b, alpha: a)
    }
}
