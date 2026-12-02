import AppKit
import OffloadCore
import OffloadUI
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    static let size = CGSize(width: 800, height: 600)

    private static let tabs: [(tab: SettingsTab, title: String, symbol: String)] = [
        (.general, "General", "gearshape"), (.profile, "Profile", "person.crop.circle"), (.sources, "Sources", "tray.full"), (.apps, "Apps", "puzzlepiece.extension"), (.models, "Models", "cpu"),
        (.privacy, "Privacy", "hand.raised"), (.schedule, "Nightly", "moon.stars"), (.advanced, "Advanced", "wrench.and.screwdriver"),
    ]

    /// ChatGPT-style layout: a sidebar of sections on the left, the selected section on the right.
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Settings").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    .padding(.horizontal, 10).padding(.bottom, 12)
                ForEach(Self.tabs, id: \.tab) { item in
                    SidebarRow(symbol: item.symbol, title: item.title, selected: model.settingsTab == item.tab) { model.settingsTab = item.tab }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.bottom, 12).padding(.top, 44)   // clears the window's traffic-light buttons
            .frame(width: 210).frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.sidebar)
            ZStack(alignment: .top) {
                WindowBackground()
                VStack(alignment: .leading, spacing: 0) {
                    Heading(Self.tabs.first { $0.tab == model.settingsTab }?.title ?? "", size: 22)
                        .padding(.horizontal, 28).padding(.top, 40).padding(.bottom, 4)
                    content.id(model.settingsTab)
                }
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .ignoresSafeArea()   // fills the whole window, title bar included, like HomeView
        // Forms are rows separated by hairlines on the glass (no panels), and native controls are re-skinned: white
        // accent, pill switches, outlined buttons, plain fields.
        .environment(\.colorScheme, .dark)
        .tint(Theme.text)
        .formStyle(GlassFormStyle())
        .labeledContentStyle(GlassLabeledContentStyle())
        .textFieldStyle(.plain)
        .toggleStyle(PillToggleStyle())
        .buttonStyle(QuietButtonStyle())
    }

    @ViewBuilder private var content: some View {
        switch model.settingsTab {
        case .general: GeneralTab(model: model)
        case .profile: ProfileTab(model: model)
        case .sources: SourcesTab(model: model)
        case .apps: AppsTab(model: model)
        case .models: ModelsTab(model: model)
        case .privacy: PrivacyTab(model: model)
        case .schedule: ScheduleTab(model: model)
        case .advanced: AdvancedTab(model: model)
        }
    }
}

/// Returns a binding into the configuration that saves (and rebuilds the runtime) on every change.
@MainActor
private func config<T>(_ model: AppModel, _ keyPath: WritableKeyPath<OffloadConfig, T>) -> Binding<T> {
    Binding(get: { model.config[keyPath: keyPath] }, set: { v in model.update { $0[keyPath: keyPath] = v } })
}

/// A labeled text field row: the label on the left and the plain field right-aligned beside it. `GlassFormStyle` does
/// not lay out a field's label itself, so every labeled field goes through here.
func field(_ title: String, _ text: Binding<String>, prompt: String? = nil, lines: ClosedRange<Int>? = nil, secure: Bool = false) -> some View {
    LabeledContent(title) {
        Group {
            // An empty prompt rather than none: without one the field shows its title, repeating the label.
            if secure { SecureField(title, text: text, prompt: Text(prompt ?? "")) }
            else if let lines { TextField(title, text: text, prompt: Text(prompt ?? ""), axis: .vertical).lineLimit(lines) }
            else { TextField(title, text: text, prompt: Text(prompt ?? "")) }
        }
        .labelsHidden().multilineTextAlignment(.trailing).foregroundStyle(Theme.text)
    }
}

func note(_ text: String) -> some View { Text(text).font(.system(size: 12)).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true) }

// MARK: - General

private struct GeneralTab: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Form {
            Section {
                Toggle("Open Offload when I log in", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                Toggle("Help with what is on screen with a double-tap of the right ⌘ key", isOn: $model.doubleTapEnabled)
                note("Reads the message on your screen and pastes an unsent draft in your voice. Needs Screen Recording, Accessibility, and a model on this Mac to read the screen.")
                if model.doubleTapEnabled && !model.intentModelReady { NeedsLocalModel(model: model, what: "A double tap only says so") }
            }
            Section("Ask from anywhere") {
                LabeledContent("Open the assistant") { Text("Click the notch, or press ⌘⇧Space").foregroundStyle(.secondary) }
                Button("Open the welcome guide again") { model.showOnboarding(restart: true) }
            }
            Section("About") {
                LabeledContent("Version") { Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development build") }
                LabeledContent("Your data") {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.paths.support]) }.buttonStyle(PlainLinkButtonStyle())
                }
            }
        }
    }
}

// MARK: - Profile

/// Edits the user profile given to the assistant. Changes go to a draft saved as a whole (and when leaving the tab),
/// because saving the configuration rebuilds the runtime and should not happen on every keystroke.
private struct ProfileTab: View {
    @ObservedObject var model: AppModel
    @State private var draft = UserProfile()
    @State private var loaded = false

    var body: some View {
        Form {
            Section("Personal summary") {
                if draft.summary.isEmpty {
                    note("ChatGPT and Claude may already remember a lot about you. Ask one of them to write it down, then paste the answer here: the assistant starts out knowing you instead of from nothing.")
                }
                HStack {
                    Button("Ask ChatGPT") { model.askForMemory(from: "chatgpt") }
                    Button("Ask Claude") { model.askForMemory(from: "claude") }
                    Spacer()
                    Button("Copy the question") {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(UserProfile.memoryQuestion, forType: .string)
                    }.buttonStyle(PlainLinkButtonStyle())
                }
                TextField("Summary", text: $draft.summary, prompt: Text("Paste what ChatGPT or Claude wrote about you"), axis: .vertical)
                    .labelsHidden().lineLimit(5...12)
                    .padding(10).background(Theme.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                if draft.summary.count > UserProfile.summaryLimit {
                    Text("Only the first \(UserProfile.summaryLimit) characters reach the assistant; this is \(draft.summary.count). Shorten it to what matters most.")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else if draft.summary.isEmpty {
                    note("The question opens in your browser, and is also copied, in case the page does not fill it in. Read the answer before you paste it: what you keep here is given to the assistant with every request.")
                }
            }
            Section {
                field("Name", $draft.name, prompt: "Your full name")
                field("Preferred name", $draft.preferredName, prompt: "What you like to be called")
                field("Email", $draft.email, prompt: "name@example.com")
                field("Phone", $draft.phone, prompt: "+1 555 123 4567")
                field("Address", $draft.address, prompt: "Street, city, postcode, country", lines: 2...4)
            }
            .multilineTextAlignment(.trailing)
            Section {
                field("Occupation", $draft.occupation, prompt: "e.g. PhD student at …")
                field("Languages", $draft.languages, prompt: "e.g. Chinese, English")
                field("Anything else", $draft.notes, prompt: "Things the assistant should always know about you", lines: 3...6)
            }
            .multilineTextAlignment(.trailing)
            Section {
                HStack {
                    Button("Save") { save() }.disabled(draft == model.config.profile)
                    if draft != model.config.profile { Button("Discard changes") { draft = model.config.profile }.buttonStyle(PlainLinkButtonStyle()) }
                    Spacer()
                }
                note(model.assistantIsLocal
                     ? "The assistant is given this with every request, so it can address you by name, sign your replies and fill in forms. It stays on this Mac."
                     : "The assistant is given this with every request, so it can address you by name, sign your replies and fill in forms. Your assistant's model is not on this Mac, so what you fill in here is sent to that provider each time you ask it something. Leave out anything you would not want sent.")
            }
        }
        .onAppear { if !loaded { draft = model.config.profile; loaded = true } }
        .onDisappear { save() }
    }

    private func save() {
        let trimmed = UserProfile(
            name: clean(draft.name), preferredName: clean(draft.preferredName), email: clean(draft.email), phone: clean(draft.phone),
            address: clean(draft.address), occupation: clean(draft.occupation), languages: clean(draft.languages), notes: clean(draft.notes),
            summary: clean(draft.summary))
        draft = trimmed
        model.update { $0.profile = trimmed }
    }

    private func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
}

// MARK: - Sources

private struct SourcesTab: View {
    @ObservedObject var model: AppModel
    @State private var googleClientID = ""
    @State private var googleSecret = ""
    @State private var googleStatus = "Checking…"
    @State private var googleBusy = false

    var body: some View {
        Form {
            Section("Folders") {
                ForEach(model.config.folders, id: \.self) { f in
                    HStack { Image(systemName: "folder").foregroundStyle(.secondary); Text(f).lineLimit(1).truncationMode(.middle); Spacer(); Button("Remove") { model.update { $0.folders.removeAll { $0 == f } } }.buttonStyle(PlainLinkButtonStyle()) }
                }
                Button("Add folder…") { model.pickFolders {} }
            }
            Section("On this Mac") {
                Toggle("Apple Notes", isOn: config(model, \.appleNotesEnabled))
                Toggle("Apple Mail", isOn: config(model, \.mailEnabled))
                Toggle("Apple Calendar", isOn: config(model, \.calendarEnabled))
                HStack {
                    Text("Messages and WhatsApp")
                    Spacer()
                    Text("\(model.config.imessageChats.count + model.config.whatsappChats.count) chats").foregroundStyle(.secondary)
                    Button("Choose chats…") { model.showChatPicker() }
                }
                HStack {
                    Text("SiYuan"); Spacer()
                    Text(model.config.siyuanPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? "off").foregroundStyle(.secondary)
                    Button("Choose…") { model.pickSiYuan {} }
                    if model.config.siyuanPath != nil { Button("Off") { model.update { $0.siyuanPath = nil } } }
                }
                note("Notes, Mail and Messages need Full Disk Access. Only the chats you tick are ever read.")
            }
            Section("Notifications") {
                Toggle("Learn from the notifications I get", isOn: $model.notificationWatchEnabled)
                note("Offload checks each new notification against a few rules (one-time codes, apps you ignore, senders whose offers you almost always turn down). For the apps you switch on below, a model then reads the notification to see whether there is anything to help with, and the notch offers help only if there is; for the other apps nothing reads it and Offload only records what it would have done. What a notification says is never kept.")
                if model.notificationWatchEnabled {
                    NotificationStatusRows(model: model)
                    NotificationAppRows(model: model)
                }
            }
            Section("Google (Gmail and Calendar)") {
                Text(googleStatus).font(.callout)
                field("OAuth client ID", $googleClientID)
                field("OAuth client secret", $googleSecret, secure: true)
                HStack {
                    Button(googleBusy ? "Waiting for the browser…" : "Sign in with Google") { signIn() }.disabled(googleBusy || googleClientID.isEmpty || googleSecret.isEmpty)
                    Button("Sign out") { signOut() }
                }
                Toggle("Read Gmail", isOn: config(model, \.gmailEnabled))
                Toggle("Read Google Calendar", isOn: config(model, \.googleCalendarEnabled))
                note("Google needs an OAuth client of your own: in Google Cloud Console create a project, enable the Gmail and Calendar APIs, and create a client of type “Desktop app”. Access is read-only, and the token stays in your Keychain.")
            }
        }
        .task { await refreshGoogle() }
    }

    private func refreshGoogle() async {
        if let c = await GoogleAuth().credentials() {
            googleStatus = "Signed in. Gmail: \(c.scopes.contains(GoogleAuth.gmailScope) ? "allowed" : "not allowed"), Calendar: \(c.scopes.contains(GoogleAuth.calendarScope) ? "allowed" : "not allowed")."
        } else { googleStatus = "Not signed in." }
    }

    private func signIn() {
        googleBusy = true
        Task {
            defer { googleBusy = false }
            do {
                try await GoogleAuth().signIn(clientID: googleClientID, clientSecret: googleSecret, scopes: [GoogleAuth.gmailScope, GoogleAuth.calendarScope], openURL: { NSWorkspace.shared.open($0) })
                model.update { $0.gmailEnabled = true; $0.googleCalendarEnabled = true }
                googleSecret = ""
            } catch { googleStatus = "\(error)"; return }
            await refreshGoogle()
        }
    }

    private func signOut() {
        Task {
            await GoogleAuth().signOut()
            model.update { $0.gmailEnabled = false; $0.googleCalendarEnabled = false }
            await refreshGoogle()
        }
    }
}

// MARK: - Sources: notifications

/// Per-app switches for notification offers (all off by default) and the learning and history options.
private struct NotificationAppRows: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Offer help with notifications from").font(.callout)
            if model.notificationApps.isEmpty {
                note("Apps show up here once they have sent you a notification.")
            }
            ForEach(model.notificationApps) { app in
                Toggle(app.name, isOn: Binding(get: { model.notificationLiveApps.contains(app.id) }, set: { model.setNotificationLive(app.id, $0) }))
            }
            note("The notch asks whether you want a hand: \"Help me\" opens the assistant with the notification as the task, for you to change before you send it; \"Not now\" closes it. What you choose teaches Offload which senders are worth asking about.")
            Toggle("Decide for me when it is sure (experimental)", isOn: Binding(get: { model.notificationLearned }, set: { model.setNotificationLearned($0) }))
            note("Offload learns from your answers on this Mac, from codes for the words, the sender and the app, never from what was said. After about 20 answers (at least 3 accepted and 3 turned down) it can tell which offers you tend to take. Switched on, it decides by itself when it is quite sure and leaves the rest to the model; a few of the offers it would skip are shown anyway, so it keeps learning. Off, it only keeps its guesses for checking.")
            Toggle("Use what I asked for before", isOn: Binding(get: { model.notificationHistory }, set: { model.setNotificationHistory($0) }))
            note("When a notification comes in, the model is also shown a few earlier cases that bear on it: whether you took up offers about this sender, and what you asked the assistant for about the same thing, in your words. It then words the task the way you would. It all stays on this Mac, as does Offload's own suggestion of what you might ask from those cases.")
            if !model.notificationLiveApps.isEmpty && !model.intentModelReady {
                NeedsLocalModel(model: model, what: "Notifications from the apps you switched on are read and logged, but none is offered")
            }
        }
        .onAppear { model.refreshNotificationApps() }
    }
}

/// Says that a feature is off because no model on this Mac reads notifications and the screen, with a way to choose one.
private struct NeedsLocalModel: View {
    @ObservedObject var model: AppModel
    /// What happens meanwhile, as the start of a sentence.
    let what: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No model on this Mac reads notifications and the screen, and the assistant's model never does. \(what) until you choose one.")
                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            Button("Choose a model on this Mac") { model.settingsTab = .models }
        }
    }
}

/// Describes the notification monitor's state and, when it is blocked, what the user can do about it.
private struct NotificationStatusRows: View {
    @ObservedObject var model: AppModel
    private static let fullDiskAccess = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    var body: some View {
        let status = model.notificationStatus
        switch status.state {
        case .stopped:
            Text("Starting…").font(.callout).foregroundStyle(.secondary)
        case .running:
            LabeledContent("Status") {
                Text("Watching. \(status.handled) looked at since Offload started.").foregroundStyle(.secondary)
            }
        case .needsAccess:
            VStack(alignment: .leading, spacing: 6) {
                Text("Offload needs Full Disk Access to read notifications.").font(.callout).foregroundStyle(.orange)
                Button("Open Full Disk Access settings") { NSWorkspace.shared.open(Self.fullDiskAccess) }
                note("Add Offload to the list and switch it on. If this stays here, quit and reopen Offload. (A rebuilt copy of the app counts as a new app and must be added again.)")
            }
        case .failing(let message):
            Text("Can't read notifications right now: \(message)").font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        case .heldElsewhere(let who):
            Text("Another Offload process (\(who)) is already reading notifications. This one waits until it stops.").font(.callout).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Models

private struct ModelsTab: View {
    @ObservedObject var model: AppModel
    @State private var apiKey = ""

    var body: some View {
        Form {
            Section {
                ModelPicker(title: "Answers, drafts and acts", profile: config(model, \.assistant), offersLookups: true)
                note("Reading your sources uses no model: files, mail and messages are indexed on this Mac as they are.")
                ForEach(model.runtime?.fallbackNotes ?? [], id: \.self) { Label($0, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.secondary) }
            }
            Section("Models on this Mac") {
                LocalModelsSection(local: model.localModels, app: model)
            }
            Section("API key") {
                field("Key for an API model (saved in your Keychain)", $apiKey, secure: true)
                Button("Save key for the API model above") { saveKey() }.disabled(apiKey.isEmpty)
                note("Only needed for “Anthropic API key” and “OpenAI-compatible” models. Subscriptions use the tool's own login.")
            }
        }
    }

    private func saveKey() {
        if model.config.assistant.provider == .anthropic || model.config.assistant.provider == .openaiCompatible {
            let account = "assistant-app"
            try? Keychain.set(apiKey, account: account)
            model.update { $0.assistant.keyAccount = account }
        }
        apiKey = ""
    }
}

/// Small models on this Mac through Ollama: get Ollama, download the suggested models, choose which reads
/// notifications and which finds earlier cases, and compare an embedder with the one in use before choosing it.
private struct LocalModelsSection: View {
    @ObservedObject var local: LocalModelsModel
    @ObservedObject var app: AppModel

    var body: some View {
        Group {
            switch local.server {
            case .checking:
                Text("Looking for Ollama…").font(.callout).foregroundStyle(.secondary)
            case .starting:
                Text("Starting Ollama…").font(.callout).foregroundStyle(.secondary)
            case .notRunning where OllamaLauncher.isInstalled:
                Text("Ollama is installed but not running.").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Start Ollama") { Task { await local.start() } }
                    Button("Check again") { Task { await local.refresh() } }
                }
            case .notRunning:
                note("Small models can run on this Mac through Ollama, a free app. Double taps and notification offers need one to read the screen and notifications, here and nowhere else; an embedding model finds earlier cases across Chinese and English.")
                HStack {
                    Button("Get Ollama") { NSWorkspace.shared.open(OllamaClient.downloadPage) }
                    Button("Check again") { Task { await local.refresh() } }
                }
            case .running(let version):
                Text("Ollama \(version) is running.").font(.callout).foregroundStyle(.secondary)
                ForEach(RecommendedLocalModel.all) { suggestion in row(suggestion) }
                Picker("Reads notifications and the screen", selection: Binding(get: { app.localIntentModel }, set: { app.setIntentModel($0) })) {
                    Text("None (double taps and offers off)").tag(String?.none)
                    ForEach(Self.options(local.chatModels, current: app.localIntentModel), id: \.self) { Text($0).tag(String?.some($0)) }
                }
                note("Double taps and notification offers need a model here: the assistant's model never reads notifications or the screen. It answers in a second or two and keeps them on this Mac. Answers and tasks keep the assistant's model.")
                Picker("Finds earlier cases", selection: Binding(get: { app.localEpisodeEmbedder }, set: { app.setEpisodeEmbedder($0) })) {
                    Text("The index's (built in)").tag(String?.none)
                    ForEach(Self.options(local.embeddingModels, current: app.localEpisodeEmbedder), id: \.self) { Text($0).tag(String?.some($0)) }
                }
                comparison
            }
            if app.localIntentModel != nil || app.localEpisodeEmbedder != nil {
                Toggle("Start Ollama when Offload needs it", isOn: Binding(get: { app.config.startOllama }, set: { app.setStartOllama($0) }))
                note("When Offload opens, and when a request finds it stopped. While it isn't running, notifications are not offered, a double tap says it can't reach the model, and earlier cases are found by their words.")
            }
        }
        .task { await local.refresh() }
    }

    /// A suggested model: what it is for, and its download state.
    private func row(_ suggestion: RecommendedLocalModel) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.title)
                Text(suggestion.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if local.isInstalled(suggestion.id) {
                Label("Downloaded", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.secondary)
            } else if let d = local.downloads[suggestion.id] {
                VStack(alignment: .trailing, spacing: 4) {
                    if let error = d.error {
                        Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
                        Button("Try again") { local.download(suggestion.id) }
                    } else {
                        if let f = d.fraction { ProgressView(value: f).frame(width: 150) } else { ProgressView().controlSize(.small) }
                        HStack(spacing: 6) {
                            Text(d.status).font(.caption).foregroundStyle(.secondary)
                            Button("Cancel") { local.cancelDownload(suggestion.id) }.controlSize(.small)
                        }
                    }
                }
            } else {
                Button("Download (\(suggestion.download))") { local.download(suggestion.id) }
            }
        }
    }

    /// Comparing a downloaded embedder with the one in use, and its result.
    @ViewBuilder private var comparison: some View {
        if let name = local.comparing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Comparing \(name) with the one in use…").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            if let c = local.comparison {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(c.candidate) against the one in use").font(.caption.weight(.semibold))
                    ForEach(c.lines, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    if app.localEpisodeEmbedder != c.candidate { Button("Use \(c.candidate)") { app.setEpisodeEmbedder(c.candidate) } }
                }
            }
            if let candidate = local.embeddingModels.first(where: { $0 != app.localEpisodeEmbedder }) {
                Button(local.comparison?.candidate == candidate ? "Compare again" : "Compare \(candidate) with the one in use") {
                    local.compare(candidate, runtime: app.runtime)
                }
            }
        }
    }

    /// The models to offer, with the one set kept even if Ollama no longer lists it, so the picker shows it.
    static func options(_ models: [String], current: String?) -> [String] {
        guard let current, !models.contains(current) else { return models }
        return models + [current]
    }
}

private struct ModelPicker: View {
    let title: String
    @Binding var profile: ModelProfile
    /// Whether to show the Claude subscription's tool options (look-ups, tasks, screenshots).
    var offersLookups = false
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Picker("", selection: Binding(get: { profile.provider }, set: { p in
                    profile.provider = p
                    if p == .openaiCompatible, profile.baseURL == nil { profile.baseURL = "http://localhost:11434/v1" }
                })) {
                    Text("Built in (on this Mac)").tag(ModelProfile.Provider.apple)
                    Text("Claude subscription").tag(ModelProfile.Provider.claudeCLI)
                    Text("ChatGPT subscription").tag(ModelProfile.Provider.codexCLI)
                    Text("OpenAI-compatible / Ollama").tag(ModelProfile.Provider.openaiCompatible)
                    Text("Anthropic API key").tag(ModelProfile.Provider.anthropic)
                }.labelsHidden().frame(width: 230)
            }
            switch profile.provider {
            case .claudeCLI, .codexCLI:
                Text(status.isEmpty ? "Checking…" : status).font(.caption).foregroundStyle(status.hasPrefix("Logged in") ? Color.primary : Color.secondary)
                field("Model (optional, e.g. sonnet)", Binding(get: { profile.model ?? "" }, set: { profile.model = $0.isEmpty ? nil : $0 }))
                if offersLookups, profile.provider == .claudeCLI {
                    Toggle("Let Claude look things up itself", isOn: Binding(get: { profile.memoryTools == true }, set: { profile.memoryTools = $0 ? true : nil }))
                    Text("When you ask a question, Claude may search what Offload indexed and read your profile through Offload's read-only helper, instead of only seeing the excerpts Offload picked. It has no other tools, and what it reads is cleaned of card numbers and passwords first.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Let Claude carry out “Do” tasks itself", isOn: Binding(get: { profile.agentTools == true }, set: { profile.agentTools = $0 ? true : nil }))
                    Text("Claude plans and calls the same tools Offload's own assistant has (search, the web if you turned it on, connected apps, operating your Mac). Every call still runs inside Offload, which asks you before anything risky, shows progress in the notch, and cleans what Claude reads.")
                        .font(.caption).foregroundStyle(.secondary)
                    if profile.agentTools == true {
                        Toggle("Let Claude see screenshots", isOn: Binding(get: { profile.vision == true }, set: { profile.vision = $0 ? true : nil }))
                        Text("Without this Claude can only read the screen as text, so it cannot tell where to click on an ordinary page. With it, screenshots of your whole screen are sent to Anthropic. Unlike text, a picture cannot be cleaned of card numbers or passwords first: close anything private before a task.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            case .openaiCompatible:
                field("Model name", Binding(get: { profile.model ?? "" }, set: { profile.model = $0 }))
                field("Base URL", Binding(get: { profile.baseURL ?? "" }, set: { profile.baseURL = $0 }))
            case .anthropic:
                field("Model name", Binding(get: { profile.model ?? "" }, set: { profile.model = $0 }))
            case .apple: EmptyView()
            }
        }
        .padding(.vertical, 2)
        .task(id: profile.provider) {
            switch profile.provider {
            case .claudeCLI: let s = await ClaudeCLIModel.authStatus(); status = s.loggedIn ? "Logged in via \(s.method ?? "claude")" : s.detail
            case .codexCLI: let s = await CodexCLIModel.loginStatus(); status = s.loggedIn ? "Logged in" : s.detail
            default: status = ""
            }
        }
    }
}

// MARK: - Privacy

private struct PrivacyTab: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Form {
            Section("Cloud models") {
                note("A cloud model (a subscription or an API) can read excerpts from your files and messages, with card numbers, ID numbers, passports and passwords already removed. Those excerpts are sent to the provider when they are used to answer, draft or act. Models on this Mac send nothing anywhere.")
                note("What you wrote on the Profile page is sent with every request to the assistant's model, as you wrote it.")
            }
            Section("Where your data lives") {
                row("Search index and settings", model.paths.support)
                note("The index is excluded from Time Machine and Spotlight. API keys and the Google sign-in are in your Keychain.")
                note("What you ask the assistant, and a draft you edit before sending it, are also kept there, with card numbers, passwords and the like removed, so Offload can learn how you work. If you hand a notification to the assistant, what you send it is kept like any other request.")
            }
            Section("What is never kept") {
                note("Card numbers, ID numbers, passports and passwords are removed from text before it is stored. No model reads your items to judge or summarize them, so everything else in the sources you chose is indexed as it is: leave out folders and chats you do not want searchable.")
                note("Notifications: a few fixed rules read the text on this Mac. For the apps you switch on, a model then reads it to see whether to offer help (Models says where that model runs). The text is dropped afterwards; only who it came from, as a code only this Mac can read, and what you then did about it are kept. A small model on this Mac learns from those answers (codes for words, senders and apps); it never sees what was said.")
            }
        }
    }

    private func row(_ title: String, _ url: URL?) -> some View {
        LabeledContent(title) {
            HStack {
                Text(url?.path ?? "—").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).frame(maxWidth: 260, alignment: .trailing)
                if let url { Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(PlainLinkButtonStyle()) }
            }
        }
    }
}

// MARK: - Nightly schedule

private struct ScheduleTab: View {
    @ObservedObject var model: AppModel
    @State private var message = ""
    @State private var installed = LaunchAgent.isInstalled

    var body: some View {
        Form {
            Section {
                LabeledContent("Run every night at \(String(format: "%02d:00", model.config.scheduleHour))") {
                    Stepper("Hour", value: config(model, \.scheduleHour), in: 0...23).labelsHidden()
                }
                HStack {
                    Button(installed ? "Update schedule" : "Turn on nightly run") { install() }
                    if installed { Button("Turn off") { remove() } }
                }
                Text(message.isEmpty ? (installed ? "Scheduled." : "Not scheduled.") : message).font(.callout).foregroundStyle(.secondary)
            }
            Section("While the app is open") {
                Toggle("Keep search up to date as files change", isOn: config(model, \.liveSync))
                note("New, edited, moved and deleted files are reflected in search within seconds, and changes made while the app was closed are caught up when it starts. Only folders you have already read in full are followed; a read you stopped halfway is not resumed on its own. No model is involved.")
            }
            Section("Good to know") {
                note("It reads what's new and prepares suggestions, while your Mac is awake and plugged in. A sleeping Mac is not woken: to also wake it each night, run this once in Terminal (it asks for your password):")
                Text(LaunchAgent.wakeCommand(hour: model.config.scheduleHour)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        }
    }

    private func install() {
        do {
            let exe = Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.bundlePath + "/Contents/MacOS/offload" : CommandLine.arguments[0]
            try LaunchAgent.install(executable: exe, hour: model.config.scheduleHour, logDir: model.paths.logs.path)
            installed = true; message = "Scheduled for \(String(format: "%02d:00", model.config.scheduleHour)) every night."
        } catch { message = "Couldn't schedule it: \(error)" }
    }

    private func remove() {
        do { try LaunchAgent.uninstall(); installed = false; message = "Turned off." } catch { message = "Couldn't turn it off: \(error)" }
    }
}

// MARK: - Advanced

private struct AdvancedTab: View {
    @ObservedObject var model: AppModel
    @State private var health: [HealthItem] = []
    @State private var confirming: Reset.Options?
    @State private var failure: String?

    var body: some View {
        Form {
            Section("Health") {
                if health.isEmpty { ProgressView().controlSize(.small) }
                ForEach(health) { h in
                    HStack(alignment: .top, spacing: 10) {
                        StatusDot(HealthStatus(rawValue: h.status.rawValue) ?? .optional)
                        VStack(alignment: .leading, spacing: 1) { Text(h.title); Text(h.detail).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if h.status == .needsAction || (h.status == .optional && h.settingsURL != nil), let url = h.settingsURL { Button("Open Settings") { model.openURL(url) }.buttonStyle(PlainLinkButtonStyle()) }
                    }
                }
                Button("Check again") { Task { await load() } }
            }
            Section("Reset") {
                Button("Rebuild the search index…") { confirming = [.index] }
                note("Deletes what was read and indexed; the next run reads everything again. Your original files are untouched.")
                Button("Remove all Offload data…", role: .destructive) { confirming = .everything }
                note("Removes the index, settings, keys and the nightly schedule. Your original files are never touched.")
            }
            Section("Troubleshooting") {
                Button("Show log files") {
                    try? FileManager.default.createDirectory(at: model.paths.logs, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(model.paths.logs)
                }
                note("Logs hold events and error messages, never the contents of your files or messages.")
            }
        }
        .task { await load() }
        .alert("That didn't work", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
        .confirmationDialog(confirming == .everything ? "Remove all Offload data?" : "Rebuild the search index?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
            Button(confirming == .everything ? "Remove everything" : "Rebuild", role: .destructive) { perform() }
        } message: {
            Text(confirming == .everything ? "Your settings and profile go too. This can't be undone from inside Offload." : "The next run will read everything again.")
        }
    }

    private func load() async { health = await SystemHealth.check(config: model.config) }

    private func perform() {
        guard let options = confirming else { return }
        confirming = nil
        do {
            try Reset.perform(options, paths: model.paths)
            model.reload()
            if options == .everything { model.showOnboarding(restart: true) }
            model.refreshHome()
        } catch {
            AppLog.shared.error("reset failed: \(error)")
            failure = ErrorText.friendly(error)
        }
    }
}
