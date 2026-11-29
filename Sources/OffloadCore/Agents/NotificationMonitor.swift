import Foundation

/// Runs a `NotificationWatcher` in the background for as long as the app is open, and reports how it is
/// doing so the app can say so: working, waiting for a permission, failing, or standing aside because
/// another process (a terminal's `offload notifications watch`) already holds the watch.
///
/// It polls cheaply: when neither the notification database nor its log was written since the last poll
/// nothing is read, so an idle Mac costs two `stat` calls every few seconds. Trouble never stops it: a
/// missing permission is retried slowly (the user may be granting it right now), anything else with a
/// growing pause up to `maxBackoff`, and either clears itself the moment a poll works.
public final class NotificationMonitor: @unchecked Sendable {
    public struct Status: Sendable, Equatable {
        public enum State: Sendable, Equatable {
            case stopped
            case running
            /// macOS refuses to let this program read the notification database (Full Disk Access).
            case needsAccess(String)
            case failing(String)
            /// Another process holds the watch: this one does nothing until it lets go.
            case heldElsewhere(String)
        }
        public var state: State = .stopped
        public var lastPoll: Date?
        /// Notifications decided since this monitor started.
        public var handled = 0
        public init() {}
    }

    private let watcher: NotificationWatcher
    private let interval: TimeInterval
    private let maxBackoff: TimeInterval
    private let accessRetry: TimeInterval
    private let onChange: (@Sendable (Status) -> Void)?
    private let recognizer: IntentRecognizer?
    private let onIntervene: (@Sendable (NotificationWatcher.Handled, NotificationIntent?) -> Void)?
    private var stopped = false
    /// A notification older than this when it is decided is not offered: help with something from before the Mac woke is noise.
    public var maxInterventionAge: TimeInterval = 10 * 60
    /// How far the personal model may decide for itself, when the user has let it.
    public var policy = PersonalPolicy()
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var current = Status()

    public init(
        watcher: NotificationWatcher, interval: TimeInterval = 10, maxBackoff: TimeInterval = 300, accessRetry: TimeInterval = 30,
        recognizer: IntentRecognizer? = nil, onChange: (@Sendable (Status) -> Void)? = nil,
        onIntervene: (@Sendable (NotificationWatcher.Handled, NotificationIntent?) -> Void)? = nil
    ) {
        self.watcher = watcher; self.interval = interval; self.maxBackoff = maxBackoff; self.accessRetry = accessRetry
        self.recognizer = recognizer; self.onChange = onChange; self.onIntervene = onIntervene
    }

    /// The monitor the app uses: decisions by the rules, the watch held as "app:<pid>".
    public convenience init(
        runtime: Runtime, interval: TimeInterval = 10, onChange: (@Sendable (Status) -> Void)? = nil,
        onIntervene: (@Sendable (NotificationWatcher.Handled, NotificationIntent?) -> Void)? = nil
    ) {
        self.init(
            watcher: NotificationWatcher(
                store: runtime.store,
                decider: NotificationDecider(store: runtime.store), owner: "app:\(ProcessInfo.processInfo.processIdentifier)"),
            interval: interval, recognizer: Self.recognizer(runtime), onChange: onChange, onIntervene: onIntervene)
    }

    /// The app's recognizer: the assistant model, shown the user's history when the setting allows it (asked each time,
    /// so turning it off takes effect with the next notification).
    static func recognizer(_ runtime: Runtime) -> IntentRecognizer {
        let r = IntentRecognizer(model: runtime.assistantModel)
        let store = runtime.store, local = runtime.assistantModel.capabilities.isLocal
        r.history = { event in
            guard store.notificationHistoryEnabled(modelIsLocal: local) else { return [] }
            return (try? store.intentHistory(for: event)) ?? []
        }
        return r
    }

    deinit { task?.cancel() }

    public var status: Status { lock.lock(); defer { lock.unlock() }; return current }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        stopped = false
        task = Task { [weak self] in await self?.run() }
    }

    /// Stops polling and gives the watch back, so another process can take it at once.
    public func stop() {
        lock.lock(); let running = task; task = nil; stopped = true; lock.unlock()
        running?.cancel()
        watcher.release()
        update { $0 = Status() }
    }

    static func classify(_ error: Error) -> Status.State {
        if case ConnectorError.permissionDenied(let message) = error { return .needsAccess(message) }
        return .failing("\(error)")
    }

    private func run() async {
        var pause = interval
        while !Task.isCancelled {
            do {
                let report = try await watcher.poll(skipIfUnchanged: true)
                guard !Task.isCancelled else { return }       // stopped meanwhile: do not undo "stopped"
                update { s in
                    s.lastPoll = Date()
                    s.state = report.heldBy.map { .heldElsewhere($0) } ?? .running
                    s.handled += report.handled.count
                }
                actOn(report)
                pause = interval
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let state = Self.classify(error)
                update { $0.state = state; $0.lastPoll = Date() }
                if case .needsAccess = state { pause = accessRetry } else { pause = min(max(pause * 2, interval), maxBackoff) }
            }
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, pause) * 1_000_000_000))
        }
    }

    /// The decisions to act on: the rules did not skip it, it is from an app the user switched on, and it is recent.
    /// The decision is the rules' alone; which apps get acted on is the user's. Each is then looked at once by the
    /// recognizer, off the polling loop so a slow model never holds up the next poll.
    private func actOn(_ report: NotificationWatcher.Report) {
        guard onIntervene != nil, !report.handled.isEmpty, let live = try? watcher.liveApps(), !live.isEmpty else { return }
        for handled in report.handled where handled.decision.action.intervenes && live.contains(handled.notification.event.app)
            && Date().timeIntervalSince(handled.notification.event.date) <= maxInterventionAge {
            Task { [weak self] in await self?.consider(handled) }
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// Asks the recognizer whether there is anything to help with. Nothing needed: nothing is shown, and the log says so.
    /// If it cannot say (no model, an unreadable answer, too slow), the rules' verdict stands and help is offered:
    /// a model that is down must not turn the feature off, or make it louder than before.
    private func consider(_ handled: NotificationWatcher.Handled) async {
        // First the personal model, which costs nothing: it learns from what this user took up and turned down. Its estimate is
        // always written beside the decision. Only when the user has let it, and it has seen enough answers, and it is sure
        // does it decide; whatever it is unsure about goes to the language model, as before.
        if let assessment = watcher.assess(handled.notification.event), assessment.ready {
            watcher.recordScore(assessment.probability, for: handled)
            if watcher.learnedDecisions() {
                if assessment.probability >= policy.offerAbove {
                    guard !isStopped else { return }
                    watcher.note("offer: learned", for: handled)
                    onIntervene?(handled, nil)
                    return
                }
                if assessment.probability <= policy.skipBelow {
                    guard !isStopped else { return }
                    if policy.random() < policy.exploreRate {         // let a few through, or it could never learn it was wrong
                        watcher.note("offer: explore", for: handled)
                        onIntervene?(handled, nil)
                    } else {
                        watcher.note("skip: learned", for: handled)
                    }
                    return
                }
            }
        }
        var intent: NotificationIntent?
        if let recognizer { intent = try? await recognizer.recognize(handled.notification.event) }
        guard !isStopped else { return }
        if let intent {
            watcher.recordIntent(intent, for: handled)
            if !intent.worthHelping { return }
        }
        onIntervene?(handled, intent)
    }

    /// Applies a change and tells the observer, but only when something actually differs.
    private func update(_ change: (inout Status) -> Void) {
        lock.lock()
        let before = current
        change(&current)
        let after = current
        lock.unlock()
        if after != before { onChange?(after) }
    }
}
