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
        /// Since this monitor started: notifications decided, and notifications found answered by the user.
        public var handled = 0
        public var answered = 0
        /// Why the user's own replies cannot be seen, when they cannot (notifications are still handled).
        public var replyProblem: String?
        public init() {}
    }

    private let watcher: NotificationWatcher
    private let interval: TimeInterval
    private let maxBackoff: TimeInterval
    private let accessRetry: TimeInterval
    private let onChange: (@Sendable (Status) -> Void)?
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var current = Status()

    public init(
        watcher: NotificationWatcher, interval: TimeInterval = 10, maxBackoff: TimeInterval = 300, accessRetry: TimeInterval = 30,
        onChange: (@Sendable (Status) -> Void)? = nil
    ) {
        self.watcher = watcher; self.interval = interval; self.maxBackoff = maxBackoff; self.accessRetry = accessRetry; self.onChange = onChange
    }

    /// The monitor the app uses: decisions by the assistant model, replies seen in Messages, the watch held as "app:<pid>".
    public convenience init(runtime: Runtime, interval: TimeInterval = 10, onChange: (@Sendable (Status) -> Void)? = nil) {
        self.init(
            watcher: NotificationWatcher(
                store: runtime.store,
                decider: NotificationDecider(store: runtime.store, memory: runtime.memory, model: runtime.assistantModel),
                replies: IMessageSentReader(), owner: "app:\(ProcessInfo.processInfo.processIdentifier)"),
            interval: interval, onChange: onChange)
    }

    deinit { task?.cancel() }

    public var status: Status { lock.lock(); defer { lock.unlock() }; return current }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    /// Stops polling and gives the watch back, so another process can take it at once.
    public func stop() {
        lock.lock(); let running = task; task = nil; lock.unlock()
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
                    s.answered += report.repliesFound
                    if let problem = report.replyProblem { s.replyProblem = problem } else if report.repliesChecked { s.replyProblem = nil }
                }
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
