import AppKit
import EventKit
import Foundation
import OffloadCore
import OffloadUI
import ServiceManagement
import SwiftUI

enum SettingsTab: String, CaseIterable { case general, sources, models, privacy, schedule, advanced }

/// The app's one shared state: configuration, the runtime built from it, the cycle that reads your
/// data, and the windows. Everything is on the main actor; long work runs in tasks that report back.
@MainActor
final class AppModel: ObservableObject {
    let paths = AppPaths()
    @Published private(set) var runtime: Runtime?
    @Published private(set) var startupError: String?
    @Published private(set) var config = OffloadConfig()
    @Published private(set) var counts: [String: Int] = [:]
    @Published private(set) var cards: [Card] = []
    @Published private(set) var cycleRunning = false
    @Published var settingsTab: SettingsTab = .general
    @Published var doubleTapEnabled = UserDefaults.standard.bool(forKey: "doubleTapEnabled") {
        didSet { UserDefaults.standard.set(doubleTapEnabled, forKey: "doubleTapEnabled"); updateDoubleTap() }
    }

    /// Off until the user turns it on: reading every notification is the user's call.
    @Published var notificationWatchEnabled = UserDefaults.standard.bool(forKey: "notificationWatchEnabled") {
        didSet { UserDefaults.standard.set(notificationWatchEnabled, forKey: "notificationWatchEnabled"); restartNotificationWatch() }
    }
    @Published private(set) var notificationStatus = NotificationMonitor.Status()

    let notch = NotchModel()
    let home = HomeModel()
    let windows = WindowManager()
    var onboarding: OnboardingModel?
    var ollamaModels: [String] = []
    private(set) lazy var knowledge = KnowledgeModel(app: self)

    var analysis = AnalysisState()
    private var cycleTask: Task<Void, Never>?
    private var liveSync: LiveSync?
    private var notificationMonitor: NotificationMonitor?
    private var runtimeIsStale = false
    private let editing = AtomicFlag()
    private let doubleTap = DoubleTapMonitor()
    private lazy var notchController = NotchWindowController(model: notch)
    private let edgeGlow = ScreenEdgeGlowController()
    private var assistantTask: Task<Void, Never>?
    private var hotkeyMonitors: [Any] = []
    var permissionTask: Task<Void, Never>?

    init() {
        AppLog.shared.configure(directory: paths.logs)
        AppLog.shared.info("Offload launched")
        reload()
        // Windows are NOT created here. This initializer runs while SwiftUI is computing the App's
        // state, and building an NSHostingView inside that update re-enters SwiftUI and aborts the
        // process. Setting up on the next run-loop turn is safely outside it.
        DispatchQueue.main.async { [weak self] in self?.finishSetup() }
    }

    private func finishSetup() {
        notchController.install()
        notchController.onNotchClick = { [weak self] in self?.notch.present() }
        notch.onSubmit = { [weak self] text, mode in self?.runAssistant(text, mode: mode) }
        notch.onDraftAction = { [weak self] action, text in self?.handleDraft(action, text) }
        notch.onStop = { [weak self] in self?.assistantTask?.cancel() }
        windows.onClose = { [weak self] id in self?.windowClosed(id) }
        wireHome()
        installHotkey()
        updateDoubleTap()
        #if DEBUG
        debugHooks()
        #endif
        if !config.onboardingCompleted { showOnboarding() }
    }

    // MARK: Configuration and runtime

    func reload() {
        do {
            let cfg = try paths.loadConfig()
            config = cfg
            runtime = try Runtime(paths: paths, config: cfg)
            startupError = nil
            refreshCounts()
            restartLiveSync()
            restartNotificationWatch()
        } catch { startupError = "\(error)"; AppLog.shared.error("could not start: \(error)") }
    }

    /// (Re)starts following the chosen folders, if the user turned that on. Always stops the old
    /// watcher first: it holds the previous runtime, which is being replaced.
    private func restartLiveSync() {
        liveSync?.stop()
        liveSync = nil
        guard config.liveSync, let rt = runtime else { return }
        if !rt.triageModel.capabilities.isLocal {
            AppLog.shared.warning("live sync: triage uses a hosted model (\(rt.triageModel.name)), so files are sent to that provider as they change.")
        }
        let sync = LiveSync(runtime: rt) { [weak self] report in
            Task { @MainActor in
                AppLog.shared.info("live sync: \(report.survivors) kept, \(report.junk + report.sensitive) skipped, \(report.deleted) removed, \(report.failed) failed")
                for (bucket, error) in report.sourceErrors { AppLog.shared.warning("live sync \(SourceNames.friendly(bucket)): \(error)") }
                self?.refreshCounts()
            }
        }
        if sync.start() { liveSync = sync } else { AppLog.shared.info("live sync is on, but there is no folder to watch yet") }
    }

    /// Whether the assistant model runs on this Mac. Notifications are decided by it, so with a hosted one their
    /// text (cleaned of card numbers, passwords and the like first) would go to that provider.
    var assistantIsLocal: Bool { runtime?.assistantModel.capabilities.isLocal ?? true }

    /// (Re)starts reading notifications in the background, if the user turned that on. Always stops the old
    /// monitor first: it holds the previous runtime, which is being replaced.
    private func restartNotificationWatch() {
        notificationMonitor?.stop()
        notificationMonitor = nil
        notificationStatus = NotificationMonitor.Status()
        guard notificationWatchEnabled, let rt = runtime else { return }
        if !rt.assistantModel.capabilities.isLocal {
            AppLog.shared.warning("notifications: the assistant uses a hosted model (\(rt.assistantModel.name)), so notification text is sent to that provider.")
        }
        let monitor = NotificationMonitor(runtime: rt) { [weak self] status in Task { @MainActor in self?.notificationStatus = status } }
        monitor.start()
        notificationMonitor = monitor
    }

    /// Changes the configuration, saves it, and rebuilds what depends on it (after a running cycle
    /// finishes, never underneath it).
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
        do { runtime = try Runtime(paths: paths, config: config); startupError = nil } catch { startupError = "\(error)" }
        refreshCounts()
        restartLiveSync()
        restartNotificationWatch()
    }

    func refreshCounts() {
        guard let rt = runtime else { return }
        counts = (try? rt.store.counts()) ?? [:]
        cards = (try? rt.store.cards()) ?? []
    }

    // MARK: The cycle (reading, indexing, writing notes)

    func startCycle() {
        guard let rt = runtime, !cycleRunning else { return }
        cycleRunning = true
        var a = AnalysisState(); a.phase = .running; a.stage = "Starting"
        publish(a)
        let flag = editing
        cycleTask = Task { [weak self] in
            let report = await rt.runCycle(shouldSkipVault: { flag.value }, progress: { p in Task { @MainActor in self?.apply(p) } })
            await MainActor.run { self?.finishCycle(report) }
        }
    }

    func stopCycle() { cycleTask?.cancel() }

    private func apply(_ p: CycleProgress) {
        guard cycleRunning else { return }   // a late update must not undo "finished"
        var a = analysis
        a.phase = .running; a.stage = p.message; a.source = p.source; a.done = p.done; a.total = p.total
        a.currentTitle = p.currentTitle; a.kept = p.kept; a.skipped = p.skipped; a.sensitive = p.sensitive
        publish(a)
    }

    private func finishCycle(_ report: CycleReport) {
        cycleRunning = false
        AppLog.shared.info("cycle \(report.cancelled ? "stopped" : "finished") in \(Int(report.seconds))s: \(report.ingest.survivors) kept, \(report.ingest.junk) skipped, \(report.ingest.sensitive) sensitive, \(report.vault.notesInVault) notes")
        for w in report.warnings { AppLog.shared.warning(w) }
        var a = analysis
        a.phase = report.cancelled ? .stopped : .finished
        a.kept = report.ingest.survivors; a.skipped = report.ingest.junk; a.sensitive = report.ingest.sensitive
        a.notes = report.vault.notesInVault; a.warnings = report.warnings
        publish(a)
        if runtimeIsStale { rebuildRuntime() } else { refreshCounts() }
        knowledge.reload()
        refreshHome()
    }

    private func publish(_ a: AnalysisState) {
        analysis = a
        home.data.analysis = a
        onboarding?.analysis = a
    }

    func setEditing(_ value: Bool) { editing.value = value }

    /// The suggestions window is open: whatever expires unanswered from now on was seen.
    func cardsShown() {
        try? runtime?.store.markCardsShown(ids: cards.map(\.id))
    }

    func setCard(_ card: Card, status: String) {
        try? runtime?.store.setCardStatus(id: card.id, status: status)
        refreshCounts()
        refreshHome()
    }

    // MARK: Windows

    func showHome() {
        refreshHome()
        windows.show("home", title: "Offload", size: HomeView.size, immersive: true, resizable: false) { HomeView(model: home) }
    }

    func showKnowledge(select path: String? = nil) {
        knowledge.reload()
        if let path { knowledge.select(path) }
        windows.show("knowledge", title: "Knowledge", size: CGSize(width: 1020, height: 680), immersive: true, minSize: CGSize(width: 800, height: 500)) { KnowledgeView(model: knowledge) }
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
        if id == "knowledge" { knowledge.windowClosed() }
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { startupError = "Couldn't change the login item: \(error.localizedDescription)" }
            objectWillChange.send()
        }
    }

    // MARK: Assistant (notch)

    private func installHotkey() {
        // ⌘⇧Space: a combination that types no character, because a global monitor can observe a key
        // press but cannot swallow it.
        let match: (NSEvent) -> Bool = { $0.keyCode == 49 && $0.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift] }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in if match(e) { Task { @MainActor in self?.notch.present() } } }) { hotkeyMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            if match(e) { Task { @MainActor in self?.notch.present() }; return nil }
            return e
        }) { hotkeyMonitors.append(l) }
    }

    private func runAssistant(_ text: String, mode: NotchModel.Mode) {
        guard let rt = runtime else { notch.fail("Not ready: \(startupError ?? "no configuration")"); return }
        assistantTask?.cancel()
        assistantTask = Task { @MainActor in
            switch mode {
            case .ask:
                do {
                    let answer = try await MemoryQA(memory: rt.memory, model: rt.assistantModel).ask(text)
                    if !Task.isCancelled { notch.finish(answer: answer.text, sources: answer.sources) }
                } catch { AppLog.shared.error("question failed: \(error)"); if !Task.isCancelled { notch.fail(ErrorText.friendly(error)) } }
            case .reply:
                // Reading the screen needs Screen Recording; Accessibility is only needed later, to
                // insert the draft, and without it the draft can still be copied.
                guard ComputerPermissions.screenRecording else {
                    ComputerPermissions.requestScreenRecording()
                    notch.fail("To read the message on your screen I need Screen Recording permission. Allow it in System Settings, then try again.")
                    return
                }
                do {
                    let draft = try await draftReply(rt, instruction: text)
                    if !Task.isCancelled { notch.finishDraft(draft.text, sources: Self.sourceNames(for: draft, in: rt)) }
                } catch { AppLog.shared.error("reply draft failed: \(error)"); if !Task.isCancelled { notch.fail("Couldn't draft a reply: \(ErrorText.friendly(error))") } }
            case .act:
                guard ComputerPermissions.screenRecording, ComputerPermissions.accessibility else {
                    ComputerPermissions.requestScreenRecording(); ComputerPermissions.requestAccessibility()
                    notch.fail("To operate your Mac I need Screen Recording and Accessibility permission. Allow them in System Settings, then try again.")
                    return
                }
                edgeGlow.show()                       // the whole display glows while the assistant has the mouse
                defer { edgeGlow.hide() }
                _ = try? rt.store.linkSelfTask(text)   // a task about something that just arrived: a notification worth noticing
                let (agent, toolNotice) = await rt.makeAgent(
                    computer: MacComputerController(),
                    confirm: { [notch] description in await notch.requestConfirmation(description) },
                    ask: { [notch] question in await notch.requestAnswer(question: question) },
                    approval: { [notch] request in await notch.requestApproval(.init(request)) },
                    askChoice: { [notch] question, options in await notch.requestAnswer(question: question, options: options) })
                if let toolNotice { AppLog.shared.warning(toolNotice) }
                let result = await agent.run(task: text) { [notch] event in
                    switch event {
                    case .action(let a): Task { @MainActor in notch.addStep(Dashboard.stepDescription(a)) }
                    case .todos(let items): Task { @MainActor in notch.setChecklist(items.map(NotchModel.ChecklistItem.init)) }
                    default: break
                    }
                }
                if Task.isCancelled { return }
                switch result.status {
                case .done: notch.finish(answer: result.summary.isEmpty ? "Done." : result.summary)
                case .couldNot, .maxSteps: notch.finish(answer: "I couldn't finish this. " + result.summary)
                case .cancelled: break
                case .failed(let why): notch.fail(why)
                }
            }
        }
    }

    // MARK: Double tap (reply drafting)

    private func updateDoubleTap() {
        if doubleTapEnabled {
            doubleTap.start { [weak self] in Task { @MainActor in await self?.draftFromScreen() } }
        } else { doubleTap.stop() }
    }

    func draftFromScreen() async {
        guard let rt = runtime, !cycleRunning else { return }
        guard ComputerPermissions.screenRecording, ComputerPermissions.accessibility else {
            ComputerPermissions.requestScreenRecording(); ComputerPermissions.requestAccessibility()
            notch.present(); notch.fail("To draft a reply I need Screen Recording and Accessibility permission. Allow them in System Settings, then try again.")
            return
        }
        notch.showBackground(status: "Drafting reply…")
        defer { if notch.phase == .compact { notch.dismiss() } }
        do {
            let draft = try await draftReply(rt, instruction: nil)
            Paster.paste(draft.text)   // an unsent draft in the focused field; the user reviews and sends
        } catch {
            if notch.phase == .compact { notch.dismiss() }
            notch.present(); notch.fail("Couldn't draft a reply: \(ErrorText.friendly(error))")
        }
    }

    /// Reads what is on screen (without the assistant's own windows in the picture) and drafts a
    /// reply to it, guided by the user's instruction if they gave one.
    private func draftReply(_ rt: Runtime, instruction: String?) async throws -> Draft {
        let shot = try await MacComputerController(excludingOwnWindows: true).screenshot()
        let visible = try OCR.recognize(imageData: shot)
        let ws = rt.workspace
        let drafter = ReplyDrafter(memory: rt.memory, model: rt.assistantModel, writingStyle: { WritingStyle.read(in: ws) })
        return try await drafter.draft(visibleText: visible, screenshot: shot, instruction: instruction)
    }

    /// The names shown under a draft: the notes and the items it drew on.
    private static func sourceNames(for draft: Draft, in rt: Runtime) -> [String] {
        let items = draft.usedItems.compactMap { (try? rt.store.item(id: $0))?.title }
        var seen = Set<String>()
        return (draft.usedNotes + items).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Copy puts the draft on the clipboard. Insert pastes it into the field the user was in, once the
    /// notch has let go of the keyboard; without Accessibility permission it falls back to the
    /// clipboard (and asks for the permission), so the text is never lost.
    private func handleDraft(_ action: NotchModel.DraftAction, _ text: String) {
        switch action {
        case .copy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .insert:
            guard ComputerPermissions.accessibility else {
                ComputerPermissions.requestAccessibility()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                return
            }
            // The notch is still the key window until its collapse animation ends (0.45 s); ⌘V sent
            // before that would land on the notch instead of in the user's field.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 650_000_000)
                Paster.paste(text)
            }
        }
    }

    #if DEBUG
    /// Debug builds only: `OFFLOAD_DEBUG_NOTCH=input|thinking|answer` shows the notch a moment after
    /// launch (without calling any model), and `OFFLOAD_DEBUG_WINDOW=home|onboarding|knowledge|suggestions|settings|chats`
    /// opens a window, so the real windows can be inspected.
    private func debugHooks() {
        let env = ProcessInfo.processInfo.environment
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
                case "knowledge": self?.showKnowledge()
                case "suggestions": self?.showSuggestions()
                case "settings": self?.openSettings()
                case "chats": self?.showChatPicker()
                default: break
                }
            }
        }
    }
    #endif
}

// MARK: - Helpers

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}

/// Puts text in the focused field via the pasteboard (and restores the previous clipboard).
enum Paster {
    @MainActor static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        pb.clearContents(); pb.setString(text, forType: .string)
        let v: CGKeyCode = 9
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: v, keyDown: down)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            pb.clearContents()
            if let saved { pb.setString(saved, forType: .string) }
        }
    }
}

/// Detects two quick presses of the right Command key (and nothing else in between).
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
