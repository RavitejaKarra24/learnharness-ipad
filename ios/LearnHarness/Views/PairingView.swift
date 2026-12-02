import Network
import SwiftUI

struct PairingView: View {
    @Environment(AppModel.self) private var model
    @State private var browser = MacBrowser()
    @State private var selected: MacBrowser.Mac?
    @State private var manual = false
    @State private var host = ""
    @State private var port = "47300"
    @State private var code = ""
    @State private var pairing = false
    @State private var error: String?
    @State private var scanning = false
    @State private var scanError: String?
    @FocusState private var codeFocused: Bool

    private var parsedCode: PairingCode.Parts? { PairingCode.parse(code) }
    private var target: (NWEndpoint, String?, String?, UInt16)? {
        if manual {
            let trimmed = host.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let p = UInt16(port), let nwPort = NWEndpoint.Port(rawValue: p) else { return nil }
            return (.hostPort(host: NWEndpoint.Host(trimmed), port: nwPort), nil, trimmed, p)
        }
        guard let selected else { return nil }
        return (selected.endpoint, selected.name, nil, 47300)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("This app shows the LearnHarness app running on your Mac: the same window, lessons, practice, knowledge graph and settings, live.")
                        Text("On the Mac, run **`node lh-bridge.mjs install`** once. It runs quietly in the background and shares LearnHarness whenever you open it from Applications. It shows a QR code: tap **Scan QR Code** below to pair instantly.")
                    }
                    .font(.callout)
                    .padding(.vertical, 4)
                }

                Section {
                    Button {
                        scanning = true
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 30, weight: .regular))
                                .frame(width: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Scan QR Code").font(.headline)
                                Text("Use this iPad’s camera on the code your Mac shows.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if pairing { ProgressView() } else { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                        }
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(pairing)
                } footer: {
                    if let scanError { Text(scanError).foregroundStyle(.red) }
                    else { Text("Or pick your Mac below and type its pairing code.") }
                }

                Section {
                    Picker("Connect by", selection: $manual) {
                        Text("Macs nearby").tag(false)
                        Text("Address").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                if manual {
                    Section("Mac address") {
                        TextField("IP address or name, e.g. 192.168.1.20", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Port", text: $port)
                            .keyboardType(.numberPad)
                    }
                } else {
                    Section {
                        if browser.macs.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Looking for Macs running the LearnHarness bridge…")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(browser.macs) { mac in
                            Button {
                                selected = mac
                                codeFocused = true
                            } label: {
                                HStack {
                                    Label(mac.name, systemImage: "desktopcomputer")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if selected == mac { Image(systemName: "checkmark").foregroundStyle(.tint) }
                                }
                            }
                        }
                    } header: {
                        Text("Macs nearby")
                    } footer: {
                        if let problem = browser.problem { Text(problem).foregroundStyle(.red) }
                    }
                }

                Section {
                    TextField("XXXXX-XXXXX-XXXXX-XXXXX", text: $code)
                        .font(.system(.title3, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .focused($codeFocused)
                        .submitLabel(.go)
                        .onSubmit(startPairing)
                } header: {
                    Text("Pairing code")
                } footer: {
                    Text("Shown on the Mac by **`node lh-bridge.mjs pair`**. It also verifies you’re talking to your Mac.")
                }

                Section {
                    Button(action: startPairing) {
                        HStack {
                            Spacer()
                            if pairing { ProgressView() } else { Text("Pair").fontWeight(.semibold) }
                            Spacer()
                        }
                    }
                    .disabled(pairing || parsedCode == nil || target == nil)
                } footer: {
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            .contentMargins(.horizontal, max(20, (geometry.size.width - 680) / 2), for: .scrollContent)
            }
            .navigationTitle("Connect to your Mac")
        }
        .fullScreenCover(isPresented: $scanning) {
            QRScanSheet { url in pairScanned(url) }
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }

    private func pairScanned(_ url: URL) {
        guard !pairing else { return }
        pairing = true
        scanError = nil
        Task {
            defer { pairing = false }
            do {
                try await model.pair(scanned: url)
            } catch BridgeError.certificateMismatch {
                scanError = "That QR code doesn’t match the Mac that answered. Show a fresh code with node lh-bridge.mjs pair."
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

    private func startPairing() {
        guard let parts = parsedCode, let (endpoint, service, host, port) = target, !pairing else { return }
        pairing = true
        error = nil
        Task {
            defer { pairing = false }
            do {
                try await model.pair(endpoint: endpoint, code: parts, serviceName: service, host: host, port: port)
            } catch BridgeError.certificateMismatch {
                error = "That code doesn’t belong to this Mac. Check the code shown in the Mac’s terminal."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
