import AppKit
import EventKit
import Foundation
import OffloadCore
import OffloadUI
import ServiceManagement
import SwiftUI

enum SettingsTab: String, CaseIterable { case general, profile, sources, apps, models, privacy, schedule, advanced }

/// An app that has sent notifications, as listed in Settings.
struct NotificationAppChoice: Identifiable, Equatable { var id: String; var name: String }

/// The app's shared state: configuration, runtime, sync cycle, notch, and windows. Long work runs in tasks that report
/// back to the main actor.
@MainActor
final class AppModel: ObservableObject {
    let paths = AppPaths()
    @Published private(set) var runtime: Runtime? {
        // Request tools get a read-only screen view, only with Screen Recording and Accessibility.
        didSet {
            runtime?.requestComputer = {
                ComputerPermissions.screenRecording && ComputerPermissions.accessibility ? MacComputerController(excludingOwnWindows: true) : nil
            }
        }
    }
    @Published private(set) var startupError: String?
    @Published private(set) var config = OffloadConfig()
    @Published private(set) var counts: [String: Int] = [:]
    @Published private(set) var cards: [Card] = []
    @Published private(set) var cycleRunning = false
    @Published var settingsTab: SettingsTab = .general
    @Published var doubleTapEnabled = UserDefaults.standard.bool(forKey: "doubleTapEnabled") {
        didSet { UserDefaults.standard.set(doubleTapEnabled, forKey: "doubleTapEnabled"); updateDoubleTap() }
    }
    @Published var assistantContextHistory = UserDefaults.standard.object(forKey: "assistantContextHistory") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(assistantContextHistory, forKey: "assistantContextHistory")
            if !assistantContextHistory { stopUsingTaskHistory(.screen) }
        }
    }

    /// Opt-in, since it reads every notification.
    @Published var notificationWatchEnabled = UserDefaults.standard.bool(forKey: "notificationWatchEnabled") {
        didSet { UserDefaults.standard.set(notificationWatchEnabled, forKey: "notificationWatchEnabled"); restartNotificationWatch() }
    }
    @Published private(set) var notificationStatus = NotificationMonitor.Status()
    /// Bundle IDs that get offers of help; other apps' notifications are only logged.
    @Published private(set) var notificationLiveApps: Set<String> = []
    @Published private(set) var notificationApps: [NotificationAppChoice] = []
    /// Whether the personal model may decide on its own when confident.
    @Published private(set) var notificationLearned = false
    /// Whether notification suggestions keep and use earlier notification requests (`KnowledgeStore.notificationHistoryEnabled`).
    @Published private(set) var notificationHistory = true
    /// Settings › Apps: what the last check of each connected app found, which remote apps are signed in, and which
    /// are being checked or signed in to, all by app name.
    @Published var appChecks: [String: MCPCheckResult] = [:]
    @Published var appSignedIn: Set<String> = []
    @Published var appBusy: Set<String> = []

    let notch = NotchModel()
    let home = HomeModel()
    /// Models on this Mac through Ollama, for Settings.
    let localModels = LocalModelsModel()
    let windows = WindowManager()
    var onboarding: OnboardingModel?
    var ollamaModels: [String] = []

    var analysis = AnalysisState()
    private var cycleTask: Task<Void, Never>?
    private var liveSync: LiveSync?
    private var notificationMonitor: NotificationMonitor?
    private var runtimeIsStale = false
    private let doubleTap = DoubleTapMonitor()
    private lazy var notchController = NotchWindowController(model: notch)
    private let edgeGlow = ScreenEdgeGlowController()
    private var assistantTask: Task<Void, Never>?
    private var taskPredictionWork: Task<Void, Never>?
    private var taskPredictionTimer: Task<Void, Never>?
    private var hotkeyMonitors: [Any] = []
    var permissionTask: Task<Void, Never>?

    init() {
        AppLog.shared.configure(directory: paths.logs)
        AppLog.shared.info("Offload launched")
        reload()
        // Windows are created on the next run-loop turn: this initializer runs inside a SwiftUI graph update, and
        // creating an NSHostingView there re-enters SwiftUI and aborts the process.
        DispatchQueue.main.async { [weak self] in self?.finishSetup() }
    }

    private func finishSetup() {
        notchController.install()
        notchController.onNotchClick = { [weak self] in self?.notch.present() }
        localModels.onDownloaded = { [weak self] name in self?.localModelDownloaded(name) }
        notch.onSubmit = { [weak self] text in self?.submitted(text) }
        notch.onSuggestionSelected = { [weak self] suggestion in self?.selectedTaskSuggestion(suggestion) }
        notch.onStop = { [weak self] in self?.assistantTask?.cancel() }   // Stop then dismisses
        notch.onContinue = { [weak self] in self?.continueAssistant() }
        notch.onPromptEnd = { [weak self] prompt, outcome in self?.promptEnded(prompt, outcome) }
        notch.onDismiss = { [weak self] in   // closed without sending
            self?.pausedRun = nil
            self?.acceptedOffer = nil
            self?.endTaskPredictionInput(.dismissed)
        }
        windows.onClose = { [weak self] id in self?.windowClosed(id) }
        wireHome()
        installHotkey()
        updateDoubleTap()
        #if DEBUG
        debugHooks()
        #endif
        if !config.onboardingCompleted { showOnboarding() }
    }

    // MARK: - Configuration and runtime

    func reload() {
        do {
            let cfg = try paths.loadConfig()
            config = cfg
            retire(runtime)
            runtime = try Runtime(paths: paths, config: cfg)
            startupError = nil
            refreshCounts()
            restartLiveSync()
            restartNotificationWatch()
            startOllamaIfUsed()
        } catch { startupError = "\(error)"; AppLog.shared.error("could not start: \(error)") }
    }

    /// Restarts live folder sync if enabled. The old watcher is always stopped: it holds the replaced runtime.
    private func restartLiveSync() {
        liveSync?.stop()
        liveSync = nil
        guard config.liveSync, let rt = runtime else { return }
        let sync = LiveSync(runtime: rt) { [weak self] report in
            Task { @MainActor in
                AppLog.shared.info("live sync: \(report.survivors) indexed, \(report.junk) skipped, \(report.deleted) removed, \(report.failed) failed")
                for (bucket, error) in report.sourceErrors { AppLog.shared.warning("live sync \(SourceNames.friendly(bucket)): \(error)") }
                self?.refreshCounts()
            }
        }
        if sync.start() { liveSync = sync } else { AppLog.shared.info("live sync is on, but there is no folder to watch yet") }
    }

    /// Whether the assistant model is local. If not, what it is given (redacted) goes to the provider.
    var assistantIsLocal: Bool { runtime?.assistantModel.capabilities.isLocal ?? true }
    /// Whether a model is configured on this Mac for notification offers and screen task predictions.
    var intentModelReady: Bool { runtime?.intentModel != nil }

    /// Restarts the notification monitor if enabled. The old monitor is always stopped: it holds the replaced runtime.
    private func restartNotificationWatch() {
        notificationMonitor?.stop()
        notificationMonitor = nil
        notificationStatus = NotificationMonitor.Status()
        guard notificationWatchEnabled, let rt = runtime else { return }
        let monitor = NotificationMonitor(
            runtime: rt,
            onChange: { [weak self] status in Task { @MainActor in self?.notificationStatus = status } },
            onIntervene: { [weak self] handled, snapshot, candidates in
                Task { @MainActor in self?.offerHelp(with: handled, snapshot: snapshot, candidates: candidates) }
            })
        monitor.start()
        notificationMonitor = monitor
        refreshNotificationApps()
    }

    // MARK: - Offering help with a notification

    /// Reloads the notification app list and related toggles shown in Settings.
    func refreshNotificationApps() {
        guard let store = runtime?.store else { return }
        let live = (try? store.notificationLiveApps()) ?? []
        let seen = Set((try? store.notificationAppsSeen()) ?? []).union(live)
            .filter { !NotificationWatcher.ownApps.contains($0) && !$0.hasPrefix(NotificationWatcher.systemPrefix) }
        notificationLiveApps = live
        notificationLearned = (try? store.notificationLearned()) ?? false
        notificationHistory = store.notificationHistoryEnabled()
        notificationApps = seen.map { NotificationAppChoice(id: $0, name: Self.appName($0)) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func setNotificationHistory(_ on: Bool) {
        try? runtime?.store.setNotificationHistory(on)
        notificationHistory = on
        if !on { stopUsingTaskHistory(.notification) }
    }

    func setNotificationLearned(_ on: Bool) {
        try? runtime?.store.setNotificationLearned(on)
        notificationLearned = on
    }

    func setNotificationLive(_ app: String, _ on: Bool) {
        guard let store = runtime?.store else { return }
        var live = (try? store.notificationLiveApps()) ?? []
        if on { live.insert(app) } else { live.remove(app) }
        try? store.setNotificationLive(live)
        refreshNotificationApps()
    }

    /// An accepted offer, kept until its task is sent (and recorded as the episode's action) or the notch closes.
    private struct AcceptedOffer { var id: String; var suggested: String }
    private var acceptedOffer: AcceptedOffer?
    /// What each offer shown or queued was suggested for, by the prompt's `group`: merged prompts keep the newest.
    private struct PendingOffer { var snapshot: TaskContextSnapshot; var candidates: [TaskPredictionCandidate] }
    private var pendingOffers: [String: PendingOffer] = [:]
    /// Separates an offer's suggested task from the appended notification text.
    private static let offerContextMark = " — about this "

    /// Offers help in the notch with a notification the rules (and the personal model) let through. The task is the
    /// first suggested request, if any, plus the notification text, which exists only on screen; the other suggestions
    /// are offered under the input, each with the same notification text after it.
    private func offerHelp(with handled: NotificationWatcher.Handled, snapshot: TaskContextSnapshot,
                           candidates: [TaskPredictionCandidate]) {
        let e = handled.notification.event
        let source = Self.appName(e.app)
        let who = e.title.isEmpty ? source : e.title
        let said = e.body.isEmpty ? e.subtitle : e.body
        // No suggestion, no request: the user writes it. The mark stays so the notification text is never logged.
        let suggested = candidates.first?.task ?? ""
        let context = Self.offerContextMark + "\(source) notification from \(who): \(String(said.prefix(1_000)))"
        let offered = candidates.map { NotchModel.Suggestion($0.task, input: $0.task + context, candidateID: $0.id) }
        let group = e.app + "\u{1F}" + e.title
        pendingOffers[group] = PendingOffer(snapshot: snapshot, candidates: candidates)
        notch.offer(NotchModel.Prompt(
            id: "notification:" + e.id, title: who, detail: String(said.prefix(300)), source: source,
            task: suggested + context, group: group, suggestions: offered))
    }

    /// Records the prompt's outcome. Accepting puts the task in the notch input; nothing runs until it is sent.
    private func promptEnded(_ prompt: NotchModel.Prompt, _ outcome: NotchModel.PromptOutcome) {
        let recorded: EpisodeOutcome
        switch outcome { case .accepted: recorded = .accepted; case .dismissed: recorded = .dismissed; case .expired: recorded = .expired }
        _ = try? runtime?.store.resolveEpisode(id: prompt.id, outcome: recorded, onlyIfPending: true)
        let pending = pendingOffers.removeValue(forKey: prompt.group)
        if outcome == .accepted {
            endTaskPredictionInput(.superseded)
            notch.present()
            notch.input = prompt.task
            notch.offerSuggestions(prompt.suggestions)
            // Parsed from the task: merged prompts keep the first id but the newest task.
            acceptedOffer = AcceptedOffer(id: prompt.id, suggested: Self.request(in: prompt.task))
            if let pending { startNotificationInput(pending) }
        }
    }

    /// Tracks the input an accepted offer opened like a double tap's: its suggestions are recorded as shown, and the
    /// first, which the input holds, as chosen. Nothing is kept while the notification history setting is off.
    private func startNotificationInput(_ offer: PendingOffer) {
        guard let rt = runtime else { return }
        var input = TaskPredictionInput(store: rt.store, origin: .notification, keepsHistory: notificationHistory)
        input.capture = (offer.snapshot, nil)
        input.shown = offer.candidates
        input.hasPresented = true
        input.selectedID = offer.candidates.first?.id
        if input.keepsHistory {
            do {
                try rt.store.recordTaskContext(offer.snapshot)
                let modelName = offer.candidates.contains { $0.source == .model } ? rt.intentModel?.name : nil
                try rt.store.recordTaskPrediction(snapshotID: offer.snapshot.id, candidates: offer.candidates, modelName: modelName)
                input.recorded = true
            } catch {
                AppLog.shared.warning("notification suggestions: could not record the offer")
            }
        }
        taskPredictionInput = input
        if let first = input.selectedID { recordTaskFeedback(.selected, in: input, candidateID: first) }
    }

    /// Returns the request part of an offer's task, i.e. the text before `offerContextMark`.
    private static func request(in task: String) -> String {
        let head = task.range(of: offerContextMark).map { String(task[..<$0.lowerBound]) } ?? task
        return head.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves the offer's episode with the sent request as its `action` (without the notification text, which is
    /// never logged). Whether a suggestion was sent as it was is the input's feedback (`recordTaskFeedback`).
    private func recordAcceptedOffer(_ offer: AcceptedOffer, sent text: String, in store: KnowledgeStore) {
        let request = Self.request(in: text)
        _ = try? store.resolveEpisode(id: offer.id, outcome: .accepted, action: request.isEmpty ? nil : request)
    }

    /// Returns an app's display name for a bundle identifier, falling back to the identifier's last component.
    static func appName(_ bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }

    /// Applies and saves `change`, then rebuilds the runtime (deferred while a cycle runs).
    func update(_ change: (inout OffloadConfig) -> Void) {
        var new = config
        change(&new)
        guard new != config else { return }
        config = new
        do { try paths.save(new) } catch { startupError = "Couldn't save your settings: \(error.localizedDescription)" }
        if cycleRunning { runtimeIsStale = true } else { rebuildRuntime() }
    }

    private func rebuildRuntime() {
        runtimeIsStale = false
        retire(runtime)
        do { runtime = try Runtime(paths: paths, config: config); startupError = nil } catch { startupError = "\(error)" }
        refreshCounts()
        restartLiveSync()
        restartNotificationWatch()
        startOllamaIfUsed()
    }

    /// Stops a replaced runtime's connected apps; their processes and sessions would otherwise outlive it.
    private func retire(_ old: Runtime?) {
        guard let old else { return }
        Task { await old.shutdownAssistantTools() }
    }

    func refreshCounts() {
        guard let rt = runtime else { return }
        counts = (try? rt.store.counts()) ?? [:]
        cards = (try? rt.store.cards()) ?? []
    }

    // MARK: - Sync cycle (reading, indexing, suggestions)

    func startCycle() {
        guard let rt = runtime, !cycleRunning else { return }
        cycleRunning = true
        var a = AnalysisState(); a.phase = .running; a.stage = "Starting"
        publish(a)
        cycleTask = Task { [weak self] in
            let report = await rt.runCycle(progress: { p in Task { @MainActor in self?.apply(p) } })
            await MainActor.run { self?.finishCycle(report) }
        }
    }

    func stopCycle() { cycleTask?.cancel() }

    private func apply(_ p: CycleProgress) {
        guard cycleRunning else { return }   // a late update must not undo "finished"
        var a = analysis
        a.phase = .running; a.stage = p.message; a.source = p.source; a.done = p.done; a.total = p.total
        a.currentTitle = p.currentTitle; a.kept = p.kept; a.skipped = p.skipped
        publish(a)
    }

    private func finishCycle(_ report: CycleReport) {
        cycleRunning = false
        AppLog.shared.info("cycle \(report.cancelled ? "stopped" : "finished") in \(Int(report.seconds))s: \(report.ingest.survivors) indexed, \(report.ingest.junk) skipped, \(report.ingest.failed) failed")
        for w in report.warnings { AppLog.shared.warning(w) }
        var a = analysis
        a.phase = report.cancelled ? .stopped : .finished
        a.kept = report.ingest.survivors; a.skipped = report.ingest.junk; a.warnings = report.warnings
        publish(a)
        if runtimeIsStale { rebuildRuntime() } else { refreshCounts() }
        refreshHome()
    }

    private func publish(_ a: AnalysisState) {
        analysis = a
        home.data.analysis = a
        onboarding?.analysis = a
    }


    /// `finalText` is the user's edited draft, if any; the original draft is not kept.
    func setCard(_ card: Card, status: String, finalText: String? = nil) {
        try? runtime?.store.setCardStatus(id: card.id, status: status, finalText: finalText)
        refreshCounts()
        refreshHome()
    }

    // MARK: - Windows

    func showHome() {
        refreshHome()
        windows.show("home", title: "Offload", size: HomeView.size, immersive: true, resizable: false) { HomeView(model: home) }
    }

    func showSuggestions() {
        refreshCounts()
        windows.show("suggestions", title: "Suggestions", size: CGSize(width: 680, height: 600), immersive: true, minSize: CGSize(width: 540, height: 420)) { SuggestionsView(model: self) }
    }

    func showChatPicker() {
        windows.show("chats", title: "Choose chats", size: CGSize(width: 540, height: 600), immersive: true, minSize: CGSize(width: 440, height: 400)) { ChatPickerView(model: self) }
    }

    func openSettings(tab: SettingsTab? = nil) {
        if let tab { settingsTab = tab }
        windows.show("settings", title: "Settings", size: SettingsView.size, immersive: true, resizable: false) { SettingsView(model: self) }
    }

    func openAssistant() { notch.present() }

    func openURL(_ url: URL) { NSWorkspace.shared.open(url) }

    private func windowClosed(_ id: String) {
        if id == "onboarding" { permissionTask?.cancel(); onboarding = nil }
    }

    // MARK: - Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { startupError = "Couldn't change the login item: \(error.localizedDescription)" }
            objectWillChange.send()
        }
    }

    // MARK: - Assistant (notch)

    private func installHotkey() {
        // ⌘⇧Space types no character, which matters because a global monitor cannot swallow key presses.
        let match: (NSEvent) -> Bool = { $0.keyCode == 49 && $0.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift] }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in if match(e) { Task { @MainActor in self?.notch.present() } } }) { hotkeyMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            if match(e) { Task { @MainActor in self?.notch.present() }; return nil }
            return e
        }) { hotkeyMonitors.append(l) }
    }

    /// Tools that act on the Mac; using one turns on the screen-edge glow.
    private static let computerActions: Set<String> = ["click", "type", "key", "scroll", "press", "set_value", "open_app", "open_url", "open_source"]

    /// Every request sent from the notch, whatever opened it, goes to the assistant.
    private func submitted(_ text: String) { runAssistant(text) }

    /// Cancels the notch's current task and runs `body` instead. A task waiting to continue is dropped.
    private func startNotchTask(_ body: @escaping @MainActor () async -> Void) {
        cancelTaskPredictionWork()
        pausedRun = nil
        assistantTask?.cancel()
        assistantTask = Task { @MainActor in await body() }
    }

    private static func elapsed(since start: Date) -> String { String(format: "%.1fs", Date().timeIntervalSince(start)) }
    /// Runs the agent on a notch request. Computer control requires Screen Recording and Accessibility; sending and
    /// entering sensitive data need the user's approval.
    private func runAssistant(_ text: String) {
        guard let rt = runtime else { notch.fail("Not ready: \(startupError ?? "no configuration")"); return }
        let offer = acceptedOffer
        acceptedOffer = nil
        let predictionInput = taskPredictionInput
        taskPredictionInput = nil
        startNotchTask { [self] in
            var recordedFeedback = false
            defer {
                if !recordedFeedback, let predictionInput { recordTaskFeedback(.superseded, in: predictionInput) }
            }
            let canSee = ComputerPermissions.screenRecording
            let canAct = canSee && ComputerPermissions.accessibility
            // `/app:prompt arguments` runs a connected app's prompt template.
            var task = text
            if text.hasPrefix("/") {
                do { if let expanded = try await rt.expandAppPrompt(text) { task = expanded } } catch { notch.fail("\(error)"); return }
            }

            let (agent, toolNotice) = await rt.makeAgent(
                computer: canAct ? MacComputerController() : nil,
                confirm: { [notch] description in await notch.requestConfirmation(description) },
                ask: { [notch] question in await notch.requestAnswer(question: question) },
                approval: { [notch] request in await notch.requestApproval(.init(request)) },
                askQuestions: { [notch] questions in await notch.requestAnswers(questions.map { .init($0.question, options: $0.options) }) })
            guard !Task.isCancelled else { return }
            if let toolNotice { AppLog.shared.warning(toolNotice) }
            var observation: TaskContextSnapshot?
            if let predictionInput, let capture = predictionInput.capture {
                // A notification has no window to change; its text is already in the request.
                let current = await capture.target?.isCurrent() ?? true
                guard !Task.isCancelled else { return }
                if current {
                    if capture.target != nil { observation = capture.snapshot }
                    let request = predictionInput.origin == .notification ? Self.request(in: text) : text
                    if request.isEmpty {
                        recordTaskFeedback(.superseded, in: predictionInput)
                    } else {
                        recordTaskFeedback(.submitted, in: predictionInput, candidateID: predictionInput.selectedID, request: request)
                    }
                    recordedFeedback = true
                } else {
                    recordTaskFeedback(.superseded, in: predictionInput)
                    recordedFeedback = true
                    if predictionInput.selectedID != nil {
                        notch.input = text
                        notch.fail("The window or selection changed. Reopen the assistant to review and send your request.")
                        return
                    }
                }
            }
            let episodeID: String?
            if let offer {
                recordAcceptedOffer(offer, sent: text, in: rt.store)
                episodeID = offer.id
            } else {
                episodeID = try? rt.store.recordInstruction(text, surface: "offload.assistant")
                if predictionInput == nil { _ = try? rt.store.linkSelfTask(text) }
            }
            let paused = PausedRun(agent: agent, continuation: nil, episodeID: episodeID, canSee: canSee, canAct: canAct)
            await drive(paused, in: rt, recording: true) { onEvent in
                await agent.run(task: task, observedContext: observation, maxSteps: Self.assistantTurns, onEvent: onEvent)
            }
        }
    }

    /// Turns a notch task may take before it stops and offers Continue, which gives it as many again.
    private static let assistantTurns = 25

    /// A notch task that stopped at its turn limit, kept until Continue resumes it or another task takes the notch.
    private struct PausedRun {
        var agent: Agent
        var continuation: AgentContinuation?
        var episodeID: String?
        var canSee: Bool
        var canAct: Bool
    }
    private var pausedRun: PausedRun?

    /// Resumes the notch task that stopped at its turn limit. Continuing is not recorded in the run log.
    private func continueAssistant() {
        guard let rt = runtime, let paused = pausedRun, let continuation = paused.continuation else { notch.fail("There is nothing to continue."); return }
        startNotchTask { [self] in
            await drive(paused, in: rt, recording: false) { onEvent in await paused.agent.resume(continuation, maxSteps: Self.assistantTurns, onEvent: onEvent) }
        }
    }

    /// Runs a notch task (`start` begins or resumes it with the event handler given), showing its steps, then its
    /// answer. One that stops at its turn limit shows where it got to and offers Continue. With `recording`, the run is
    /// written to the run log.
    private func drive(_ context: PausedRun, in rt: Runtime, recording: Bool, _ start: (@escaping @Sendable (AgentEvent) -> Void) async -> AgentResult) async {
        // Events arrive on separate tasks, possibly after the run; they must not re-enable the glow.
        let run = RunFlag()
        defer { run.ended = true; edgeGlow.hide() }
        let recorder = recording ? AgentRunRecorder(store: rt.store, surface: "offload.assistant", episodeID: context.episodeID) : nil
        let result = await start { [notch, edgeGlow] event in
            recorder?.handle(event)
            switch event {
            case .action(let a):
                Task { @MainActor in
                    if !run.ended, Self.computerActions.contains(a.tool) { edgeGlow.show() }
                    if let step = AgentActivity.describe(a) { notch.beginStep(step.title, symbol: step.symbol) }
                }
            case .actionEnded(let failed): Task { @MainActor in notch.endStep(failed: failed) }
            case .todos(let items): Task { @MainActor in notch.setChecklist(items.map(NotchModel.ChecklistItem.init)) }
            default: break
            }
        }
        if Task.isCancelled { return }
        switch result.status {
        case .done: notch.finish(answer: result.summary.isEmpty ? "Done." : result.summary)
        case .maxSteps where result.continuation != nil:
            var paused = context
            paused.continuation = result.continuation
            pausedRun = paused
            let note = result.continuation?.note ?? ""
            notch.finish(answer: "I stopped after \(Self.assistantTurns) turns." + (note.isEmpty ? "" : " " + note), canContinue: true)
        case .couldNot, .maxSteps:
            var answer = "I couldn't finish this. " + result.summary
            if !context.canAct {
                answer += context.canSee
                    ? " To operate your Mac I need Accessibility permission too."
                    : " To operate your Mac I need Screen Recording and Accessibility permission."
            }
            notch.finish(answer: answer)
        case .cancelled: break
        case .failed(let why): notch.fail(why)
        }
    }

    @MainActor private final class RunFlag { var ended = false }

    // MARK: - Double tap (help with what is on screen)

    private func updateDoubleTap() {
        if doubleTapEnabled {
            doubleTap.start { [weak self] in Task { @MainActor in self?.startHelpWithScreen() } }
        } else { doubleTap.stop() }
    }

    /// The input a double tap or an accepted offer opened, while it is open: what it was captured for, what was
    /// suggested, and which suggestion was chosen. A notification has no window, so no `target`.
    private struct TaskPredictionInput {
        let id = UUID()
        let store: KnowledgeStore
        let origin: TaskContextSnapshot.Origin
        let keepsHistory: Bool
        var capture: (snapshot: TaskContextSnapshot, target: TaskContextCapture.Target?)?
        var recorded = false
        var shown: [TaskPredictionCandidate] = []
        var hasPresented = false
        var selectedID: String?
    }

    private var taskPredictionInput: TaskPredictionInput?

    /// Opens an editable composer immediately. The source is captured before the notch can take focus.
    private func startHelpWithScreen() {
        guard [.hidden, .prompt, .answer, .error].contains(notch.phase) else { return }
        let started = Date()
        let source = TaskContextCapture.frontmost()
        let canTakeScreenshot = ComputerPermissions.screenRecording
        endTaskPredictionInput(.superseded)
        notch.present()
        guard notch.phase == .input, let rt = runtime, let source else { return }

        let input = TaskPredictionInput(store: rt.store, origin: .screen, keepsHistory: assistantContextHistory)
        let originalText = notch.input
        taskPredictionInput = input
        taskPredictionWork = Task { [weak self] in
            guard let capture = await source.capture(at: started, allowScreenshot: canTakeScreenshot),
                  !Task.isCancelled, let self, self.taskPredictionInput?.id == input.id, self.notch.phase == .input
            else { return }
            self.taskPredictionInput?.capture = (capture.snapshot, capture.target)
            if input.keepsHistory {
                do {
                    try input.store.recordTaskContext(capture.snapshot)
                    self.taskPredictionInput?.recorded = true
                } catch {
                    AppLog.shared.warning("screen prediction: could not record the context")
                }
            }

            let presets = TaskPredictionEngine.presets(for: capture.snapshot)
            if !presets.isEmpty { self.showTaskSuggestions(presets, startedAt: started) }
            let engine = TaskPredictionEngine(store: rt.store, model: rt.intentModel)
            let result = (try? await engine.suggest(for: capture.snapshot, image: capture.image, useHistory: input.keepsHistory)) ?? []
            guard !Task.isCancelled, self.taskPredictionInput?.id == input.id, self.notch.phase == .input else { return }
            let current = await capture.target.isCurrent(checkVisual: false)
            guard !Task.isCancelled, self.taskPredictionInput?.id == input.id, self.notch.phase == .input else { return }
            self.taskPredictionTimer?.cancel()
            if current, let active = self.taskPredictionInput {
                guard !active.hasPresented || (active.selectedID == nil && self.notch.input == originalText) else { return }
                self.showTaskSuggestions(result, modelName: rt.intentModel?.name, startedAt: started)
            } else {
                self.notch.offerSuggestions([])
                if self.taskPredictionInput?.selectedID == nil { self.endTaskPredictionInput(.superseded) }
            }
        }
        taskPredictionTimer = Task { [weak self] in
            try? await Task.sleep(for: TaskPredictionEngine.presentationBudget)
            guard !Task.isCancelled, let self, self.taskPredictionInput?.id == input.id, self.notch.phase == .input else { return }
            self.taskPredictionWork?.cancel()
            if self.taskPredictionInput?.hasPresented == false { self.showTaskSuggestions([], startedAt: started) }
        }
    }

    private func showTaskSuggestions(_ candidates: [TaskPredictionCandidate], modelName: String? = nil, startedAt: Date) {
        guard let input = taskPredictionInput, let capture = input.capture else { return }
        var seen = Set([notch.input])
        let shown = Array(candidates.filter { !$0.task.isEmpty && seen.insert($0.task).inserted }.prefix(NotchModel.maxSuggestions))
        guard !input.hasPresented || shown.map(\.task) != input.shown.map(\.task) else { return }
        var tracked = true
        if input.recorded {
            do {
                try input.store.recordTaskPrediction(snapshotID: capture.snapshot.id, candidates: shown, modelName: modelName)
            } catch {
                tracked = false
                AppLog.shared.warning("screen prediction: could not record the offered suggestions")
            }
        }
        // Preserve the selection identity for the target check, even if this session's history is disabled.
        taskPredictionInput?.shown = shown
        taskPredictionInput?.hasPresented = true
        if !tracked { taskPredictionInput?.recorded = false }
        notch.offerSuggestions(shown.map { .init($0.task, candidateID: $0.id) })
        AppLog.shared.info("screen prediction: \(shown.count) suggestions (\(Self.elapsed(since: startedAt)))")
    }

    private func selectedTaskSuggestion(_ suggestion: NotchModel.Suggestion) {
        guard let id = suggestion.candidateID, let input = taskPredictionInput, input.shown.contains(where: { $0.id == id }) else { return }
        taskPredictionInput?.selectedID = id
        recordTaskFeedback(.selected, in: input, candidateID: id)
    }

    private func recordTaskFeedback(_ kind: TaskPredictionFeedbackKind, in input: TaskPredictionInput,
                                    candidateID: String? = nil, request: String? = nil) {
        guard input.recorded, let snapshot = input.capture?.snapshot else { return }
        do {
            try input.store.recordTaskPredictionFeedback(snapshotID: snapshot.id, kind: kind, candidateID: candidateID, request: request)
        } catch {
            AppLog.shared.warning("screen prediction: could not record \(kind) feedback")
        }
    }

    private func endTaskPredictionInput(_ outcome: TaskPredictionFeedbackKind) {
        cancelTaskPredictionWork()
        guard let input = taskPredictionInput else { return }
        taskPredictionInput = nil
        recordTaskFeedback(outcome, in: input)
        notch.offerSuggestions([])
    }

    /// Stops keeping the open input's history when its origin's setting is turned off.
    private func stopUsingTaskHistory(_ origin: TaskContextSnapshot.Origin) {
        guard let input = taskPredictionInput, input.origin == origin else { return }
        cancelTaskPredictionWork()
        recordTaskFeedback(.superseded, in: input)
        taskPredictionInput?.recorded = false
        taskPredictionInput?.shown = []
        notch.offerSuggestions([])
    }

    private func cancelTaskPredictionWork() {
        taskPredictionWork?.cancel()
        taskPredictionTimer?.cancel()
        taskPredictionWork = nil
        taskPredictionTimer = nil
    }

    #if DEBUG
    /// Launch hooks for inspecting real windows: `OFFLOAD_DEBUG_NOTCH=input|thinking|answer` (no model is called),
    /// `OFFLOAD_DEBUG_WINDOW=home|onboarding|suggestions|settings[:<tab>]|chats`, `OFFLOAD_DEBUG_DUMP` (prints
    /// windows and activation policy to stderr), `OFFLOAD_DEBUG_APP_EDITOR=<app name>|new` (Settings › Apps opens its
    /// editor), and `OFFLOAD_DEBUG_SNAPSHOT=<file.png>` (after `OFFLOAD_DEBUG_SNAPSHOT_DELAY` seconds, 4 by default,
    /// draws the frontmost window into the file and quits; needs no Screen Recording).
    private func debugHooks() {
        let env = ProcessInfo.processInfo.environment
        if let path = env["OFFLOAD_DEBUG_SNAPSHOT"] {
            let delay = env["OFFLOAD_DEBUG_SNAPSHOT_DELAY"].flatMap(Double.init) ?? 4
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let window = NSApp.windows.first { $0.isVisible && $0.title == "Settings" } ?? NSApp.keyWindow
                if let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                NSApp.terminate(nil)
            }
        }
        if let state = env["OFFLOAD_DEBUG_NOTCH"] {
            notch.onSubmit = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let notch = self?.notch else { return }
                notch.present()
                if state != "input" { notch.input = "when is my flight"; notch.submit() }
                if state == "answer" { notch.finish(answer: "Your flight is UA 837 on March 3 at 11:40, seat 24A. The confirmation code is K7P2QX.", sources: ["Flight Booking"]) }
            }
        }
        if env["OFFLOAD_DEBUG_DUMP"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                for w in NSApp.windows where w.isVisible || w.title != "" {
                    FileHandle.standardError.write(Data("WINDOW title=\"\(w.title)\" visible=\(w.isVisible) frame=\(w.frame) level=\(w.level.rawValue) key=\(w.isKeyWindow)\n".utf8))
                }
                FileHandle.standardError.write(Data("POLICY \(NSApp.activationPolicy().rawValue)\n".utf8))
            }
        }
        if let window = env["OFFLOAD_DEBUG_WINDOW"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                switch window {
                case "home": self?.showHome()
                case "onboarding": self?.showOnboarding()
                case "suggestions": self?.showSuggestions()
                case "settings": self?.openSettings()
                case let w where w.hasPrefix("settings:"): self?.openSettings(tab: SettingsTab(rawValue: String(w.dropFirst("settings:".count))))
                case "chats": self?.showChatPicker()
                default: break
                }
            }
        }
    }
    #endif
}

// MARK: - Helpers

/// Detects two quick presses of the right Command key with no other key in between.
final class DoubleTapMonitor {
    private var monitor: Any?
    private var lastRelease: TimeInterval = 0
    private var rightCommandDown = false
    private var otherKeyPressed = false
    private let window: TimeInterval = 0.35

    func start(_ onTrigger: @escaping () -> Void) {
        stop()
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self else { return }
            if event.type == .keyDown { self.otherKeyPressed = true; self.lastRelease = 0; return }
            guard event.keyCode == 54 else { return }   // right Command
            if event.modifierFlags.contains(.command) {
                self.rightCommandDown = true; self.otherKeyPressed = false
            } else if self.rightCommandDown {
                self.rightCommandDown = false
                let now = ProcessInfo.processInfo.systemUptime
                if !self.otherKeyPressed, now - self.lastRelease < self.window { self.lastRelease = 0; onTrigger() } else { self.lastRelease = now }
            }
        }
    }

    func stop() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
}
