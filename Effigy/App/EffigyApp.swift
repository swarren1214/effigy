import SwiftUI

@main
struct EffigyApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("Effigy") {
            ContentView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 720)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await model.updater.check(userInitiated: true) } }
            }
            CommandGroup(after: .newItem) {
                Button(model.recordingTake == nil ? "Record" : "Stop Recording") { model.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command])
                Button("Add a Phone…") { model.setPairingWindow(open: true) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}
