import OffloadCore
import SwiftUI

struct MenuContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let error = model.startupError { Text(error).foregroundStyle(.primary); Divider() }
        Text(statusLine)
        Divider()
        Button("Ask or give a task…") { model.openAssistant() }.keyboardShortcut(" ", modifiers: [.command, .shift])
        Button("Home") { model.showHome() }
        Button("Suggestions" + (model.cards.isEmpty ? "" : " (\(model.cards.count))")) { model.showSuggestions() }
        Divider()
        Button(model.cycleRunning ? "Stop reading" : "Analyze now") { model.cycleRunning ? model.stopCycle() : model.startCycle() }.disabled(model.runtime == nil)
        Toggle("Help with the screen on a double-tap of right ⌘", isOn: $model.doubleTapEnabled)
        Toggle("Learn from my notifications", isOn: $model.notificationWatchEnabled)
        if model.notificationWatchEnabled, case .needsAccess = model.notificationStatus.state {
            Button("Notifications need Full Disk Access…") { model.settingsTab = .sources; model.openSettings() }
        }
        Divider()
        Button("Settings…") { model.openSettings() }.keyboardShortcut(",")
        Button("My profile…") { model.openSettings(tab: .profile) }
        Button("Welcome guide…") { model.showOnboarding(restart: true) }
        Divider()
        Button("Quit Offload") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
    }

    private var statusLine: String {
        if model.cycleRunning { return model.home.data.analysis.source.map { "Reading \($0)…" } ?? "Working…" }
        let n = model.counts["survivor"] ?? 0
        return n == 0 ? "Nothing read yet" : "\(n.formatted()) items known"
    }
}
