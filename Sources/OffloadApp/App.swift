import OffloadCore
import SwiftUI

@main
struct OffloadApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: "sparkles").symbolEffect(.variableColor.iterative, isActive: model.cycleRunning)
                .accessibilityLabel("Offload")
        }
        // Settings is a custom window (styled like the rest of the app), so ⌘, is rebound to open it.
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.openSettings() }.keyboardShortcut(",")
            }
        }
    }
}
