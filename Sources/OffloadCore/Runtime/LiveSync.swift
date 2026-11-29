import Foundation

/// Re-indexes files in the configured folders within seconds of being added, edited, moved or deleted, while the app
/// runs.
///
/// On start it optionally enqueues every existing root once, to catch up on changes made while nothing was watching.
/// Changes are applied by `Runtime.syncChanged`, which is serialized with the nightly cycle; paths arriving during a
/// sync are merged into the next batch. Folders that cannot be watched are left to the cycle, which remains the
/// authoritative full reconciliation.
public final class LiveSync: @unchecked Sendable {
    private let runtime: Runtime
    private let quietPeriod: TimeInterval
    private let catchUpOnStart: Bool
    private let onSynced: (@Sendable (IngestReport) -> Void)?
    private var watcher: FolderWatcher?
    private let lock = NSLock()
    private var pending = Set<String>()
    private var draining: Task<Void, Never>?

    /// `quietPeriod` is the event debounce in seconds. `onSynced` is called after each batch that changed something or
    /// reported a source error.
    public init(runtime: Runtime, quietPeriod: TimeInterval = 5, catchUpOnStart: Bool = true, onSynced: (@Sendable (IngestReport) -> Void)? = nil) {
        self.runtime = runtime
        self.quietPeriod = quietPeriod
        self.catchUpOnStart = catchUpOnStart
        self.onSynced = onSynced
    }

    deinit { stop() }

    /// Starts watching the configured folders. Returns false when there is nothing to watch.
    @discardableResult
    public func start() -> Bool {
        guard watcher == nil else { return true }
        let roots = runtime.folderConnectors().map(\.root.path)
        let w = FolderWatcher(roots: roots, quietPeriod: quietPeriod) { [weak self] paths in self?.enqueue(paths) }
        guard w.start() else { return false }
        watcher = w
        // Enqueued after the watcher starts so changes made during the catch-up land in the next batch.
        if catchUpOnStart { enqueue(roots.filter { FileManager.default.fileExists(atPath: $0) }) }
        return true
    }

    /// Stops watching and cancels any in-flight batch.
    public func stop() {
        watcher?.stop()
        watcher = nil
        lock.lock(); pending.removeAll(); let task = draining; draining = nil; lock.unlock()
        task?.cancel()
    }

    var isWatching: Bool { watcher != nil }

    /// Queues paths under the configured folders for the next batch and starts draining if idle. Tests call it
    /// directly in place of file system events.
    func enqueue(_ paths: [String]) {
        let connectors = runtime.folderConnectors()
        let relevant = paths.filter { p in connectors.contains { $0.scopedPath(for: p) != nil } }
        guard !relevant.isEmpty else { return }
        lock.lock()
        pending.formUnion(relevant)
        if draining == nil { draining = Task { [weak self] in await self?.drain() } }
        lock.unlock()
    }

    /// Returns and clears the queued paths, or clears `draining` and returns nil when the queue is empty. Doing both
    /// under the lock guarantees `enqueue` either joins this drain or starts a new one.
    private func takeBatch() -> [String]? {
        lock.lock(); defer { lock.unlock() }
        if pending.isEmpty { draining = nil; return nil }
        defer { pending.removeAll() }
        return Array(pending)
    }

    private func drain() async {
        while !Task.isCancelled, let batch = takeBatch() {
            let report = await runtime.syncChanged(paths: batch)
            let touched = report.survivors + report.junk + report.failed + report.deleted
            if touched > 0 || !report.sourceErrors.isEmpty { onSynced?(report) }
        }
    }
}
