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
    /// Whether the intent recognizer may see past episodes (see `KnowledgeStore.intentHistory`).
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
    /// The model refining a double tap's early suggestion, and the deadline that ends it (`refine`).
    private var refineTask: Task<Void, Never>?
    private var refineTimer: Task<Void, Never>?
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
        notch.onStop = { [weak self] in self?.assistantTask?.cancel() }   // Stop then dismisses
        notch.onContinue = { [weak self] in self?.continueAssistant() }
        notch.onPromptEnd = { [weak self] prompt, outcome in self?.promptEnded(prompt, outcome) }
        notch.onDismiss = { [weak self] in   // closed without sending
            self?.stopRefining()
            self?.pausedRun = nil
            self?.acceptedOffer = nil
            self?.closeScreenEpisode()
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
    /// Whether a model on this Mac reads notifications and the screen (`Runtime.intentModel`). Without one, double taps
    /// and notification offers are off; the assistant's model never reads them.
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
            onIntervene: { [weak self] handled, intent in Task { @MainActor in self?.offerHelp(with: handled, intent: intent) } })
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
        notificationHistory = store.notificationHistoryEnabled(modelIsLocal: true)   // only a model on this Mac reads them
        notificationApps = seen.map { NotificationAppChoice(id: $0, name: Self.appName($0)) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func setNotificationHistory(_ on: Bool) {
        try? runtime?.store.setNotificationHistory(on)
        notificationHistory = on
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
    /// The episode a double tap logged, kept until the input it opened is sent or closed. `suggested` is the task put
    /// in the input, or "" when it opened empty.
    private struct ScreenEpisode { var id: String; var suggested: String }
    private var screenEpisode: ScreenEpisode?
    /// Separates an offer's suggested task from the appended notification text.
    private static let offerContextMark = " — about this "

    /// Offers help in the notch with a notification the recognizer flagged (or could not classify). The task is the
    /// predicted request, if the recognizer gave one, plus the notification text, which exists only on screen.
    private func offerHelp(with handled: NotificationWatcher.Handled, intent: NotificationIntent?) {
        let e = handled.notification.event
        let source = Self.appName(e.app)
        let who = e.title.isEmpty ? source : e.title
        let said = e.body.isEmpty ? e.subtitle : e.body
        let summary = intent?.summary ?? ""
        // No prediction, no request: the user writes it. The mark stays so the notification text is never logged.
        let suggested = intent?.task ?? ""
        let context = Self.offerContextMark + "\(source) notification from \(who): \(String(said.prefix(1_000)))"
        // Other requests made about notifications like this one, each with the same notification text after it.
        let offered = ([suggested] + (intent?.alternatives ?? [])).filter { !$0.isEmpty }.map { NotchModel.Suggestion($0, input: $0 + context) }
        notch.offer(NotchModel.Prompt(
            id: "notification:" + e.id, title: who, detail: String((summary.isEmpty ? said : summary).prefix(300)), source: source,
            task: suggested + context, group: e.app + "\u{1F}" + e.title, suggestions: offered))
    }

    /// Records the prompt's outcome. Accepting puts the task in the notch input; nothing runs until it is sent.
    private func promptEnded(_ prompt: NotchModel.Prompt, _ outcome: NotchModel.PromptOutcome) {
        let recorded: EpisodeOutcome
        switch outcome { case .accepted: recorded = .accepted; case .dismissed: recorded = .dismissed; case .expired: recorded = .expired }
        _ = try? runtime?.store.resolveEpisode(id: prompt.id, outcome: recorded, onlyIfPending: true)
        if outcome == .accepted {
            screenEpisode = nil
            notch.present()
            notch.input = prompt.task
            notch.offerSuggestions(prompt.suggestions)
            // Parsed from the task: merged prompts keep the first id but the newest task.
            acceptedOffer = AcceptedOffer(id: prompt.id, suggested: Self.request(in: prompt.task))
        }
    }

    /// Returns the request part of an offer's task, i.e. the text before `offerContextMark`.
    private static func request(in task: String) -> String {
        let head = task.range(of: offerContextMark).map { String(task[..<$0.lowerBound]) } ?? task
        return head.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves the offer's episode with the sent request as its `action` (without the notification text, which is
    /// never logged) and records whether the suggested task was sent unchanged.
    private func recordAcceptedOffer(_ offer: AcceptedOffer, sent text: String, in store: KnowledgeStore) {
        let request = Self.request(in: text)
        let kept = request == offer.suggested
        _ = try? store.resolveEpisode(id: offer.id, outcome: .accepted, action: request.isEmpty ? nil : request)
        if !offer.suggested.isEmpty { try? store.setTaskKept(id: offer.id, kept) }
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
        stopRefining()
        pausedRun = nil
        assistantTask?.cancel()
        assistantTask = Task { @MainActor in await body() }
    }

    private static func elapsed(since start: Date) -> String { String(format: "%.1fs", Date().timeIntervalSince(start)) }
    /// The total, then each part `phases` measured: "19.0s: screenshot 0.3s, OCR 0.5s". Just the total when none was.
    private static func elapsed(since start: Date, _ phases: PhaseClock) -> String {
        let parts = phases.summary
        return elapsed(since: start) + (parts.isEmpty ? "" : ": " + parts)
    }

    /// Runs the agent on a notch request. Computer control requires Screen Recording and Accessibility; sending and
    /// entering sensitive data need the user's approval.
    private func runAssistant(_ text: String) {
        guard let rt = runtime else { notch.fail("Not ready: \(startupError ?? "no configuration")"); return }
        // The run is logged against the episode of what opened the input (an accepted offer, a double tap), or a new
        // instruction episode; one request is one row.
        let episodeID: String?
        if let offer = acceptedOffer {
            acceptedOffer = nil
            recordAcceptedOffer(offer, sent: text, in: rt.store)
            episodeID = offer.id
        } else if let episode = screenEpisode {
            screenEpisode = nil
            // Sending the suggestion (changed or not) accepts it; typing into an empty input is a request of their own.
            let sent = text.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try? rt.store.resolveEpisode(id: episode.id, outcome: episode.suggested.isEmpty ? .selfTask : .accepted, action: sent.isEmpty ? nil : sent)
            if !episode.suggested.isEmpty { try? rt.store.setTaskKept(id: episode.id, sent == episode.suggested) }
            episodeID = episode.id
        } else {
            episodeID = try? rt.store.recordInstruction(text, surface: "offload.assistant")
        }
        startNotchTask { [self] in
            let canSee = ComputerPermissions.screenRecording
            let canAct = canSee && ComputerPermissions.accessibility
            _ = try? rt.store.linkSelfTask(text)   // marks a matching recent notification as a missed case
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
            if let toolNotice { AppLog.shared.warning(toolNotice) }
            let paused = PausedRun(agent: agent, continuation: nil, episodeID: episodeID, canSee: canSee, canAct: canAct)
            await drive(paused, in: rt, recording: true) { onEvent in await agent.run(task: task, maxSteps: Self.assistantTurns, onEvent: onEvent) }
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

    /// Notch steps for a double tap.
    private static let lookingStep = (title: "Looking at your screen", symbol: "eye")
    private static let recognizingStep = (title: "Working out what you need", symbol: "sparkles")

    /// Reads the screen (without Offload's windows), showing steps and Stop in the notch, and asks the recognizer what
    /// the user wants. The input then opens with the predicted task, if any; nothing runs until the user sends it.
    /// Without a model on this Mac to read the screen, the notch says so and nothing is read.
    private func startHelpWithScreen() {
        let log = AppLog.shared
        log.info("double-tap: triggered")
        guard let rt = runtime else { log.warning("double-tap: ignored, Offload has not started"); return }
        guard !cycleRunning else { log.info("double-tap: ignored, a sync cycle is running"); return }
        guard let recognizer = NotificationMonitor.recognizer(rt) else {
            log.info("double-tap: ignored, no model on this Mac reads the screen")
            notch.present(); notch.fail(Self.noLocalModel)
            return
        }
        guard ComputerPermissions.screenRecording, ComputerPermissions.accessibility else {
            log.warning("double-tap: missing permission (screen recording \(ComputerPermissions.screenRecording), accessibility \(ComputerPermissions.accessibility))")
            ComputerPermissions.requestScreenRecording(); ComputerPermissions.requestAccessibility()
            notch.present(); notch.fail("To help with what is on your screen I need Screen Recording and Accessibility permission. Allow them in System Settings, then try again.")
            return
        }
        // Read before the notch appears, while the user's app is still frontmost.
        let front = NSWorkspace.shared.frontmostApplication
        let app = front?.localizedName ?? "", appKey = front?.bundleIdentifier ?? app
        guard notch.beginWork(status: Self.lookingStep.title) else { log.info("double-tap: ignored, the notch is in use"); return }
        screenEpisode = nil
        startNotchTask { [self] in await helpWithScreen(rt, recognizer, app: app, appKey: appKey) }
    }

    private static let noLocalModel = "To help with what is on your screen I need a model on this Mac to read it. Choose one in Settings → Models → Models on this Mac, then try again."

    /// Closes the double tap's episode without a send: a suggestion closed is turned down; an empty input says nothing.
    private func closeScreenEpisode() {
        guard let episode = screenEpisode else { return }
        screenEpisode = nil
        if !episode.suggested.isEmpty { _ = try? runtime?.store.resolveEpisode(id: episode.id, outcome: .dismissed, onlyIfPending: true) }
    }

    /// Logs a double tap: the screen text it read (redacted, its end kept, cleared after the retention), what the
    /// recognizer or earlier cases made of it, and which of them wrote the suggested task. Answered when the input it
    /// opened is sent or closed.
    private func recordScreenEpisode(_ rt: Runtime, appKey: String, visible: String, intent: NotificationIntent?, suggested: String,
                                     predictor: TaskPredictor? = nil) {
        let text = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let id = "screen:" + UUID().uuidString
        do {
            try rt.store.recordEpisode(Episode(id: id, origin: "screen", app: appKey, proposed: intent.map { $0.worthHelping ? "offer: \($0.kind.rawValue)" : "skip: nothing to help with" },
                                               context: String(text.suffix(2_500))))
            if let intent { try rt.store.setIntent(id: id, intent) }
            if let predictor, !suggested.isEmpty { try rt.store.setPredictor(id: id, predictor) }
            screenEpisode = ScreenEpisode(id: id, suggested: suggested)
        } catch {
            AppLog.shared.warning("double-tap: could not log the episode: \(error)")
        }
    }

    private func helpWithScreen(_ rt: Runtime, _ recognizer: IntentRecognizer, app: String, appKey: String) async {
        // Logs counts, kinds and durations only, never screen content or the task.
        let log = AppLog.shared, started = Date(), phases = PhaseClock()
        func elapsed() -> String { Self.elapsed(since: started) }
        // The total, then each part so far: "19.0s: screenshot 0.3s, OCR 0.5s, earlier cases 0.9s, …".
        func breakdown() -> String { Self.elapsed(since: started, phases) }
        // True once cancelled or the notch no longer shows the work (Stop does both).
        func stopped() -> Bool {
            guard Task.isCancelled || !notch.isShowingWork else { return false }
            log.info("double-tap: stopped (\(breakdown()))")
            return true
        }

        notch.beginStep(Self.lookingStep.title, symbol: Self.lookingStep.symbol)
        let shot: Data, visible: String
        do {
            shot = try await phases.measure("screenshot") { try await MacComputerController(excludingOwnWindows: true).screenshot() }
            // Vision OCR is synchronous and slow on first use; off the main actor, the notch keeps animating.
            visible = await phases.measure("OCR") {
                await Task.detached(priority: .userInitiated) { (try? OCR.recognize(imageData: shot)) ?? "" }.value
            }
        } catch {
            log.error("double-tap: could not read the screen after \(breakdown()): \(error)")
            notch.fail("Couldn't read your screen: \(ErrorText.friendly(error))")
            return
        }
        if stopped() { return }

        notch.beginStep(Self.recognizingStep.title, symbol: Self.recognizingStep.symbol)
        // Earlier cases first (milliseconds): a confident prediction is the answer and the model is not asked; a close
        // one stands in when the model fails or gives no task.
        let prediction = await phases.measure("earlier cases") { await NotificationMonitor.screenPrediction(rt, text: visible, appKey: appKey) }
        // Other requests made in cases like this one, then common ones it looks like, offered under the input.
        let alternatives = (prediction?.offerable ?? []).map { NotchModel.Suggestion($0.task) }
        if stopped() { return }
        // Not sure enough to answer alone, but close enough to start with: the input opens on it at once, and the model
        // may still replace it while the user leaves it untouched.
        if let prediction, !prediction.confident, let early = prediction.fallback {
            recordScreenEpisode(rt, appKey: appKey, visible: visible, intent: early.intent, suggested: early.task, predictor: early.predictor)
            notch.finishWork(input: early.task, suggestions: alternatives, refining: true)
            let source = early.preset.map { "the common request \($0)" } ?? "earlier cases"
            log.info("double-tap: opened the notch with an early task from \(source) (\(breakdown())); the model may still refine it")
            refine(rt, recognizer, early: early.task, alternatives: alternatives, visible: visible, shot: shot, app: app, appKey: appKey)
            return
        }
        let choice = await IntentRetriever.choose(prediction) {
            try await recognizer.recognize(screen: visible, screenshot: shot, app: app, appKey: appKey, phases: phases)
        }
        if let error = choice.modelError, !Task.isCancelled {
            log.warning("double-tap: intent recognition failed after \(breakdown()): \(error)")
            // The model on this Mac is not there (Ollama not running, the model not downloaded): no other reads the screen.
            if LLMError.isUnreachable(error) {
                notch.fail("Couldn't reach the model on this Mac that reads your screen (\(ErrorText.friendly(error))). Check Settings → Models → Models on this Mac, then try again.")
                return
            }
        }
        let intent = choice.intent
        if let intent {
            let source = choice.predictor == .retrieval ? ", task from earlier cases" : choice.predictor == .preset ? ", a common request" : ""
            log.info("double-tap: intent \(intent.worthHelping ? intent.kind.rawValue : "none")\(source) (\(visible.count) characters on screen, \(breakdown()))")
        }
        if stopped() { return }

        // Nothing further runs until the user sends the input.
        guard let intent, intent.worthHelping else {
            recordScreenEpisode(rt, appKey: appKey, visible: visible, intent: intent, suggested: "")
            notch.finishWork(suggestions: alternatives)
            log.info("double-tap: opened the notch empty (\(elapsed()))")
            return
        }
        let suggested = intent.task
        recordScreenEpisode(rt, appKey: appKey, visible: visible, intent: intent, suggested: suggested, predictor: choice.predictor)
        notch.finishWork(input: suggested, suggestions: [NotchModel.Suggestion(suggested)] + alternatives)
        log.info("double-tap: opened the notch with a suggested \(intent.kind.rawValue) task (\(elapsed()))")
    }

    /// Seconds the model has to replace an early suggestion; after that the user has been reading it, and the model's
    /// request is cancelled.
    private static let refineWindow: TimeInterval = 10

    /// Asks the model about the screen in the background while the input shows `early` from earlier cases. Its task
    /// replaces `early` only if it is a different one, comes within `refineWindow`, and the field still holds `early` as
    /// it was put there (`NotchModel.refine`); the episode then records the model's task. Sending or closing the input
    /// stops it (`stopRefining`). A model that fails, unreachable included, leaves `early` as it is.
    private func refine(_ rt: Runtime, _ recognizer: IntentRecognizer, early: String, alternatives: [NotchModel.Suggestion], visible: String, shot: Data,
                        app: String, appKey: String) {
        stopRefining()
        let log = AppLog.shared, started = Date(), phases = PhaseClock()
        guard let episodeID = screenEpisode?.id else { notch.endRefining(); return }
        refineTask = Task { [weak self] in
            let intent = try? await recognizer.recognize(screen: visible, screenshot: shot, app: app, appKey: appKey, phases: phases)
            guard let self, !Task.isCancelled else { return }
            self.refineTimer?.cancel()
            let took = Self.elapsed(since: started, phases)
            guard let intent, intent.worthHelping, !intent.task.isEmpty, intent.task != early, self.screenEpisode?.id == episodeID,
                  self.notch.refine(input: intent.task, suggestions: [NotchModel.Suggestion(intent.task), NotchModel.Suggestion(early)] + alternatives)
            else {
                self.notch.endRefining()
                log.info("double-tap: kept the early task; the model answered in \(took)")
                return
            }
            self.screenEpisode?.suggested = intent.task
            try? rt.store.setIntent(id: episodeID, intent)
            try? rt.store.setPredictor(id: episodeID, .model)
            log.info("double-tap: the model replaced the early task (\(took))")
        }
        refineTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.refineWindow * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.refineTask?.cancel()
            self.notch.endRefining()
            let done = phases.summary
            log.info("double-tap: kept the early task; the model took longer than \(Int(Self.refineWindow))s\(done.isEmpty ? "" : " (done by then: \(done))")")
        }
    }

    private func stopRefining() {
        refineTask?.cancel(); refineTimer?.cancel()
        refineTask = nil; refineTimer = nil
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
