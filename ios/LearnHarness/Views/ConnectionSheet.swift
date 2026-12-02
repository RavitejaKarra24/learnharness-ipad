import SwiftUI

struct ConnectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            Form {
                if let pairing = model.pairing {
                    Section("Mac") {
                        LabeledContent("Name", value: pairing.name)
                        if let host = pairing.host { LabeledContent("Address", value: "\(host):\(pairing.port)") }
                        LabeledContent("Status", value: statusText)
                        if let shows = sharedText { LabeledContent("Shows", value: shows) }
                        LabeledContent("Certificate") {
                            Text(pairing.fingerprint.prefix(16) + "…").font(.caption.monospaced())
                        }
                    }
                    Section {
                        Button("Reload LearnHarness") { model.reloadPage(); dismiss() }
                        Button("Reconnect") { model.reconnect() }
                        if model.serverMode == "desktop" {
                            Button("Open LearnHarness on the Mac") { model.openAppOnMac() }
                                .disabled(model.launchingMacApp)
                        }
                    }
                    Section {
                        Text("Attachments you pick or drop are copied to **~/LearnHarness iPad Uploads** on the Mac, and the lesson refers to them there. Your sessions, knowledge graph, keys and settings all live on the Mac.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        Button("Unpair This Mac", role: .destructive) { confirmForget = true }
                    }
                }
            }
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Unpair this Mac?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { model.forget() }
            } message: {
                Text("Nothing on the Mac is deleted. You can pair again with its code.")
            }
        }
    }

    private var statusText: String {
        switch model.status {
        case .idle: return "Not connected"
        case .connecting: return "Connecting…"
        case .ready: return "Connected"
        case .macAppClosed: return "LearnHarness isn’t open on the Mac"
        case .unreachable: return "Unreachable"
        }
    }

    private var sharedText: String? {
        switch model.serverMode {
        case "desktop": return "The LearnHarness app on the Mac"
        case "own": return "The bridge’s own LearnHarness server"
        case "external": return "A LearnHarness server on the Mac"
        default: return nil
        }
    }
}
