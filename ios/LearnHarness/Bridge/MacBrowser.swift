import Foundation
import Network
import Observation

/// Lists Macs advertising the LearnHarness bridge over Bonjour.
@MainActor
@Observable
final class MacBrowser {
    struct Mac: Identifiable, Hashable {
        let name: String
        var id: String { name }
        var endpoint: NWEndpoint { .service(name: name, type: BridgeClient.serviceType, domain: "local.", interface: nil) }
    }

    private(set) var macs: [Mac] = []
    private(set) var problem: String?
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: BridgeClient.serviceType, domain: "local."), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { result -> String? in
                if case .service(let name, _, _, _) = result.endpoint { return name }
                return nil
            }
            Task { @MainActor in
                self?.macs = Array(Set(names)).sorted().map(Mac.init(name:))
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .failed(let error), .waiting(let error):
                    if case .dns(let code) = error, code == -65570 /* kDNSServiceErr_PolicyDenied */ {
                        self?.problem = "Allow Local Network access for LearnHarness in Settings › Privacy & Security › Local Network."
                    } else {
                        self?.problem = "Couldn’t search the network (\(error.localizedDescription))."
                    }
                case .ready: self?.problem = nil
                default: break
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
