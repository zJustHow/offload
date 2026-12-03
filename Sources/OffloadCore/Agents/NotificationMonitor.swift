import Foundation

/// Polls a `NotificationWatcher` in the background while the app runs and publishes its status: running, needs
/// access, failing, or held by another process (e.g. `offload notifications watch`).
///
/// Polls skip reading when neither the database nor its WAL changed, so idle cost is two `stat` calls per interval.
/// Errors never stop it: a missing permission is retried every `accessRetry` seconds, other errors with exponential
/// backoff up to `maxBackoff`, and the status clears on the next successful poll.
public final class NotificationMonitor: @unchecked Sendable {
    public struct Status: Sendable, Equatable {
        public enum State: Sendable, Equatable {
            case stopped
            case running
            /// Reading the notification database was denied (needs Full Disk Access).
            case needsAccess(String)
            case failing(String)
            /// Another process holds the watch; this one idles until it is released.
            case heldElsewhere(String)
        }
        public var state: State = .stopped
        public var lastPoll: Date?
        /// Notifications decided since start.
        public var handled = 0
        public init() {}
    }

    private let watcher: NotificationWatcher
    private let interval: TimeInterval
    private let maxBackoff: TimeInterval
    private let accessRetry: TimeInterval
    private let onChange: (@Sendable (Status) -> Void)?
    /// Requests to suggest with an offer (`TaskPredictionEngine`); none without it.
    private let suggest: (@Sendable (TaskContextSnapshot) async -> [TaskPredictionCandidate])?
    private let onIntervene: (@Sendable (NotificationWatcher.Handled, TaskContextSnapshot, [TaskPredictionCandidate]) -> Void)?
    private var stopped = false
    /// Maximum notification age, in seconds, for an offer; older ones (e.g. from before wake) are not offered.
    public var maxInterventionAge: TimeInterval = 10 * 60
    /// Thresholds for personal-model decisions, used when the user enables them.
    public var policy = PersonalPolicy()
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var current = Status()

    public init(
        watcher: NotificationWatcher, interval: TimeInterval = 10, maxBackoff: TimeInterval = 300, accessRetry: TimeInterval = 30,
        onChange: (@Sendable (Status) -> Void)? = nil,
        onIntervene: (@Sendable (NotificationWatcher.Handled, TaskContextSnapshot, [TaskPredictionCandidate]) -> Void)? = nil,
        suggest: (@Sendable (TaskContextSnapshot) async -> [TaskPredictionCandidate])? = nil
    ) {
        self.watcher = watcher; self.interval = interval; self.maxBackoff = maxBackoff; self.accessRetry = accessRetry
        self.suggest = suggest; self.onChange = onChange; self.onIntervene = onIntervene
    }

    /// Creates the app's monitor: rules-based decider, watch owner "app:<pid>", and suggestions from the model on this
    /// Mac (`Runtime.intentModel`) and earlier notification requests. Whether to offer help is the rules' and the
    /// personal model's decision alone, so offers are made without a model too.
    public convenience init(
        runtime: Runtime, interval: TimeInterval = 10, onChange: (@Sendable (Status) -> Void)? = nil,
        onIntervene: (@Sendable (NotificationWatcher.Handled, TaskContextSnapshot, [TaskPredictionCandidate]) -> Void)? = nil
    ) {
        self.init(
            watcher: NotificationWatcher(
                store: runtime.store,
                decider: NotificationDecider(store: runtime.store), owner: "app:\(ProcessInfo.processInfo.processIdentifier)"),
            interval: interval, onChange: onChange, onIntervene: onIntervene, suggest: Self.suggester(runtime))
    }

    /// Suggests requests for a notification with `TaskPredictionEngine`. Earlier notification requests are used while
    /// the notification history setting is on; it is read per request, so changes apply immediately.
    public static func suggester(_ runtime: Runtime) -> @Sendable (TaskContextSnapshot) async -> [TaskPredictionCandidate] {
        let store = runtime.store
        let engine = TaskPredictionEngine(store: store, model: runtime.intentModel)
        return { snapshot in
            (try? await engine.suggest(for: snapshot, useHistory: store.notificationHistoryEnabled())) ?? []
        }
    }

    deinit { task?.cancel() }

    public var status: Status { lock.lock(); defer { lock.unlock() }; return current }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        stopped = false
        task = Task { [weak self] in await self?.run() }
    }

    /// Stops polling and releases the watch so another process can take it immediately.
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
                guard !Task.isCancelled else { return }       // stopped during the poll; keep the stopped status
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

    /// Dispatches notifications that passed the rules, come from an enabled app, and are recent enough. Each is
    /// considered in its own task so a slow model never delays the next poll.
    private func actOn(_ report: NotificationWatcher.Report) {
        guard onIntervene != nil, !report.handled.isEmpty, let live = try? watcher.liveApps(), !live.isEmpty else { return }
        for handled in report.handled where handled.decision.action.intervenes && live.contains(handled.notification.event.app)
            && Date().timeIntervalSince(handled.notification.event.date) <= maxInterventionAge {
            Task { [weak self] in await self?.consider(handled) }
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// Decides whether to offer help: the rules let it through, and the personal model, once ready and switched on,
    /// may offer or skip on its own. Every offer then gets suggested requests (`suggest`), which never decide whether.
    private func consider(_ handled: NotificationWatcher.Handled) async {
        // Personal model first (free). Its score is always recorded once it is ready; it decides only if the user
        // enabled learned decisions and the score is past a threshold.
        if let assessment = watcher.assess(handled.notification.event), assessment.ready {
            watcher.recordScore(assessment.probability, for: handled)
            if watcher.learnedDecisions() {
                if assessment.probability >= policy.offerAbove {
                    await offer(handled, verdict: "offer: learned")
                    return
                }
                if assessment.probability <= policy.skipBelow {
                    if policy.random() < policy.exploreRate {         // explore, so wrong skips can be corrected
                        await offer(handled, verdict: "offer: explore")
                    } else if !isStopped {
                        watcher.note("skip: learned", for: handled)
                    }
                    return
                }
            }
        }
        await offer(handled, verdict: "offer: rules")
    }

    /// Suggests requests for the notification, then offers help with them, unless the monitor stopped meanwhile.
    private func offer(_ handled: NotificationWatcher.Handled, verdict: String) async {
        let snapshot = TaskContextCapture.snapshot(of: handled.notification.event)
        let candidates = await suggest?(snapshot) ?? []
        guard !isStopped else { return }
        watcher.note(verdict, for: handled)
        onIntervene?(handled, snapshot, candidates)
    }

    /// Applies `change` and notifies `onChange` only if the status changed.
    private func update(_ change: (inout Status) -> Void) {
        lock.lock()
        let before = current
        change(&current)
        let after = current
        lock.unlock()
        if after != before { onChange?(after) }
    }
}
