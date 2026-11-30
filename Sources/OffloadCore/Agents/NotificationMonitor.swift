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
    private let recognizer: IntentRecognizer?
    /// Earlier cases' prediction for a notification (`IntentRetriever`), or nil; asked before the recognizer.
    private let predict: (@Sendable (NotificationEvent) async -> IntentRetriever.Prediction?)?
    private let onIntervene: (@Sendable (NotificationWatcher.Handled, NotificationIntent?) -> Void)?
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
        recognizer: IntentRecognizer? = nil, onChange: (@Sendable (Status) -> Void)? = nil,
        onIntervene: (@Sendable (NotificationWatcher.Handled, NotificationIntent?) -> Void)? = nil,
        predict: (@Sendable (NotificationEvent) async -> IntentRetriever.Prediction?)? = nil
    ) {
        self.watcher = watcher; self.interval = interval; self.maxBackoff = maxBackoff; self.accessRetry = accessRetry
        self.recognizer = recognizer; self.predict = predict; self.onChange = onChange; self.onIntervene = onIntervene
    }

    /// Creates the app's monitor: rules-based decider, watch owner "app:<pid>", the history-aware recognizer, and the
    /// prediction from earlier cases. Without a model on this Mac to read notifications (`Runtime.intentModel`) it only
    /// reads and logs them: `onIntervene` is never called, since nothing would judge what to offer.
    public convenience init(
        runtime: Runtime, interval: TimeInterval = 10, onChange: (@Sendable (Status) -> Void)? = nil,
        onIntervene: (@Sendable (NotificationWatcher.Handled, NotificationIntent?) -> Void)? = nil
    ) {
        let recognizer = Self.recognizer(runtime)
        self.init(
            watcher: NotificationWatcher(
                store: runtime.store,
                decider: NotificationDecider(store: runtime.store), owner: "app:\(ProcessInfo.processInfo.processIdentifier)"),
            interval: interval, recognizer: recognizer, onChange: onChange, onIntervene: recognizer == nil ? nil : onIntervene,
            predict: Self.predictor(runtime))
    }

    /// Returns earlier cases' prediction for a notification, or nil if it fails. It is worked out on this Mac from the
    /// log alone, like the personal model, so it does not wait for the history setting, which governs what the model
    /// is shown.
    public static func predictor(_ runtime: Runtime) -> @Sendable (NotificationEvent) async -> IntentRetriever.Prediction? {
        let store = runtime.store
        let retriever = IntentRetriever(store: store, embedder: runtime.episodeEmbedder)
        return { event in
            guard let query = try? IntentRetriever.Query.notification(event, store: store) else { return nil }
            return try? await retriever.predict(query)
        }
    }

    /// Earlier cases' prediction for the screen a double tap read (`appKey`: the front app's bundle identifier), or nil
    /// if it fails. On this Mac, like `predictor`.
    public static func screenPrediction(_ runtime: Runtime, text: String, appKey: String) async -> IntentRetriever.Prediction? {
        guard !appKey.isEmpty else { return nil }
        return try? await IntentRetriever(store: runtime.store, embedder: runtime.episodeEmbedder).predict(.screen(text, appKey: appKey))
    }

    /// Returns a recognizer on the model on this Mac that reads notifications and the screen (`Runtime.intentModel`)
    /// that includes history, for notifications and for the screen, when the setting allows; nil without that model.
    /// The assistant's model never stands in for it. The setting is read per request, so changes apply immediately.
    public static func recognizer(_ runtime: Runtime) -> IntentRecognizer? {
        runtime.intentModel.map { recognizer(runtime, model: $0) }
    }

    static func recognizer(_ runtime: Runtime, model: LanguageModel) -> IntentRecognizer {
        let r = IntentRecognizer(model: model)
        let store = runtime.store, local = model.capabilities.isLocal
        r.history = { event in
            guard store.notificationHistoryEnabled(modelIsLocal: local) else { return [] }
            return (try? store.intentHistory(for: event)) ?? []
        }
        r.screenHistory = { app in
            guard store.notificationHistoryEnabled(modelIsLocal: local) else { return [] }
            return (try? store.screenHistory(app: app)) ?? []
        }
        let retriever = IntentRetriever(store: store, embedder: runtime.episodeEmbedder)
        r.similarCases = { subject in
            guard store.notificationHistoryEnabled(modelIsLocal: local) else { return [] }
            switch subject {
            case .notification(let event):
                guard let query = try? IntentRetriever.Query.notification(event, store: store) else { return [] }
                return await retriever.precedents(for: query)
            case .screen(let text, let appKey):
                return await retriever.precedents(for: .screen(text, appKey: appKey))
            }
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

    /// Decides whether to offer help, and with what task. Earlier cases are asked first (milliseconds): a confident
    /// prediction is the answer and the recognizer is not asked. Otherwise, if the recognizer says nothing is needed,
    /// nothing is shown and the intent is logged. If its model cannot be reached (Ollama not running, the model not
    /// downloaded), nothing is offered either, as without a model. If it answers badly or late (or there is no
    /// recognizer, in tests), help is offered anyway, so a flaky model neither disables the feature nor makes it noisier
    /// than the rules alone; a close earlier request, if any, is then the task.
    private func consider(_ handled: NotificationWatcher.Handled) async {
        let prediction = await predict?(handled.notification.event)
        // Personal model first (free). Its score is always recorded once it is ready; it decides only if the user
        // enabled learned decisions and the score is past a threshold. Uncertain cases go to the recognizer.
        if let assessment = watcher.assess(handled.notification.event), assessment.ready {
            watcher.recordScore(assessment.probability, for: handled)
            if watcher.learnedDecisions() {
                if assessment.probability >= policy.offerAbove {
                    guard !isStopped else { return }
                    watcher.note("offer: learned", for: handled)
                    // The personal model says whether; an earlier request like this one, if any, says what.
                    let chosen = prediction.flatMap { $0.confident ? $0.best : $0.fallback }
                    var task = chosen?.intent
                    if let t = task, let chosen { watcher.recordTask(t, predictor: chosen.predictor, for: handled) }
                    let others = Self.alternatives(prediction, besides: task?.task ?? "")
                    task?.alternatives = others
                    onIntervene?(handled, task)
                    return
                }
                if assessment.probability <= policy.skipBelow {
                    guard !isStopped else { return }
                    if policy.random() < policy.exploreRate {         // explore, so wrong skips can be corrected
                        watcher.note("offer: explore", for: handled)
                        onIntervene?(handled, nil)
                    } else {
                        watcher.note("skip: learned", for: handled)
                    }
                    return
                }
            }
        }
        let event = handled.notification.event
        let choice = await IntentRetriever.choose(prediction, recognize: recognizer.map { r in { try await r.recognize(event) } })
        guard !isStopped else { return }
        if let error = choice.modelError, LLMError.isUnreachable(error) {
            watcher.note("skip: model unavailable", for: handled)
            return
        }
        var intent = choice.intent
        if let i = intent {
            watcher.recordIntent(i, for: handled, predictor: choice.predictor)
            if !i.worthHelping { return }
            intent?.alternatives = Self.alternatives(prediction, besides: i.task)
        }
        onIntervene?(handled, intent)
    }

    /// Requests made in earlier cases like this one that can be offered as they are, then common ones it looks like
    /// (`IntentPreset`), other than `task`, at most three.
    static func alternatives(_ prediction: IntentRetriever.Prediction?, besides task: String) -> [String] {
        Array((prediction?.offerable ?? []).filter { $0.task != task }.map(\.task).prefix(3))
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
