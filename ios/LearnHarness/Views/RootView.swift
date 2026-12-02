import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var linkError: String?
    @State private var acceptingLink = false

    var body: some View {
        @Bindable var model = model
        ZStack {
            Color(uiColor: model.themeBackground).ignoresSafeArea()
            if model.pairing == nil {
                PairingView()
            } else {
                if let origin = model.origin {
                    WebContainer(origin: origin, reloadSignal: model.reloadSignal)
                        .ignoresSafeArea()
                }
                switch model.status {
                case .idle, .connecting:
                    if !model.pageLoaded { ConnectingView() }
                case .macAppClosed:
                    MacAppClosedView()
                case .unreachable(let message):
                    UnreachableView(message: message)
                case .ready:
                    EmptyView()
                }
            }
        }
        .preferredColorScheme(model.pairing == nil ? nil : model.colorScheme)
        .sheet(isPresented: $model.showConnectionSheet) { ConnectionSheet() }
        .alert("Pair with \(model.pendingLink?.name ?? "this Mac")?",
               isPresented: Binding(get: { model.pendingLink != nil }, set: { if !$0 { model.pendingLink = nil } })) {
            Button("Pair") {
                acceptingLink = true
                Task {
                    defer { acceptingLink = false }
                    do { try await model.acceptPendingLink() } catch { linkError = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) { model.pendingLink = nil }
        } message: {
            Text(model.pairing == nil
                 ? "This iPad will open LearnHarness from that Mac."
                 : "This replaces the Mac this iPad is paired with now.")
        }
        .alert("Couldn’t pair", isPresented: Binding(get: { linkError != nil }, set: { if !$0 { linkError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(linkError ?? "")
        }
        .overlay {
            if acceptingLink { ProgressView().controlSize(.large).padding(24).background(.regularMaterial, in: .rect(cornerRadius: 16)) }
        }
        .onOpenURL { model.handle(url: $0) }
    }
}

struct WebContainer: UIViewControllerRepresentable {
    @Environment(AppModel.self) private var model
    let origin: URL
    let reloadSignal: Int

    func makeUIViewController(context: Context) -> WebViewController {
        WebViewController(origin: origin, model: model)
    }

    func updateUIViewController(_ controller: WebViewController, context: Context) {
        _ = reloadSignal
        controller.update(origin: origin)
    }
}

struct ConnectingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text("Connecting to \(model.pairing?.name ?? "your Mac")…")
                .font(.headline)
            Text("This iPad shows the LearnHarness app running on your Mac.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: model.themeBackground))
    }
}

/// The Mac answers but the LearnHarness app isn't open: offer to open it, and wait.
struct MacAppClosedView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "macbook.and.ipad")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.secondary)
            Text("LearnHarness isn’t open on \(model.macName)")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("This iPad shows the same LearnHarness as your Mac: the same window, lessons and data. Open the app on the Mac, or open it from here.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                if model.serverMode != "own" && model.serverMode != "external" {
                    Button {
                        model.openAppOnMac()
                    } label: {
                        if model.launchingMacApp { ProgressView() } else { Label("Open on Mac", systemImage: "arrow.up.forward.app") }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.launchingMacApp)
                }
                Button("Connection Settings") { model.showConnectionSheet = true }
                    .buttonStyle(.bordered)
            }
            if let error = model.launchError {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for LearnHarness… this screen closes by itself when it opens.")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: model.themeBackground).opacity(0.97))
    }
}

struct UnreachableView: View {
    @Environment(AppModel.self) private var model
    let message: String

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.secondary)
            Text("Can’t reach \(model.pairing?.name ?? "your Mac")")
                .font(.title2.weight(.semibold))
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            VStack(alignment: .leading, spacing: 6) {
                Label("The Mac is awake and on the same network", systemImage: "wifi")
                Label("The LearnHarness bridge is running on the Mac", systemImage: "terminal")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Try Again") { model.reconnect() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                Button("Connection Settings") { model.showConnectionSheet = true }
                    .buttonStyle(.bordered)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: model.themeBackground).opacity(0.97))
    }
}
