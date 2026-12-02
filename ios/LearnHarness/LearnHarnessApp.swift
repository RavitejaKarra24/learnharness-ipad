import SwiftUI

@main
struct LearnHarnessApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.becameActive() }
        }
        .commands {
            CommandMenu("Connection") {
                Button("Reload LearnHarness") { model.reloadPage() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.pairing == nil)
                Button("Reconnect to Mac") { model.reconnect() }
                    .disabled(model.pairing == nil)
                Divider()
                Button("Connection Settings…") { model.showConnectionSheet = true }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .disabled(model.pairing == nil)
            }
        }
    }
}
