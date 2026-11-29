import CoreServices
import Foundation

/// Reports changed paths under the roots once each has been quiet for `quietPeriod`, so files mid-save or
/// mid-download are not indexed half-written. Debouncing is per path, so one busy file cannot starve the rest. When
/// FSEvents drops events, the affected folder is reported for rescanning; a full cycle remains the safety net.
public final class FolderWatcher: @unchecked Sendable {
    public let roots: [String]
    private let quietPeriod: TimeInterval
    private let onChange: @Sendable ([String]) -> Void
    private let queue = DispatchQueue(label: "offload.folder-watcher")
    private var stream: FSEventStreamRef?
    private var lastSeen: [String: Date] = [:]
    private var timer: DispatchWorkItem?

    /// `onChange` is called on a private queue with the settled paths, sorted.
    public init(roots: [String], quietPeriod: TimeInterval = 5, onChange: @escaping @Sendable ([String]) -> Void) {
        self.roots = roots
        self.quietPeriod = quietPeriod
        self.onChange = onChange
    }

    deinit { stop() }

    /// Starts watching the roots that exist. Returns false if none could be watched.
    @discardableResult
    public func start() -> Bool {
        guard stream == nil else { return true }
        let existing = roots.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return false }

        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            watcher.record(paths: Array(paths.prefix(count)), flags: (0..<min(count, paths.count)).map { eventFlags[$0] })
        }
        guard let s = FSEventStreamCreate(
            nil, callback, &context, existing as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags)
        else { return false }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s); FSEventStreamRelease(s)
            return false
        }
        stream = s
        return true
    }

    public func stop() {
        if let s = stream {
            FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
            stream = nil
        }
        queue.sync { timer?.cancel(); timer = nil; lastSeen.removeAll() }
    }

    // MARK: - Debouncing (runs on `queue`)

    /// Records events as FSEvents delivers them. Internal so tests can call it directly.
    func record(paths: [String], flags: [FSEventStreamEventFlags]) {
        queue.async { [self] in
            let now = Date()
            for (path, flag) in zip(paths, flags) where Self.isRelevant(flag) { lastSeen[path] = now }
            schedule(after: quietPeriod)
        }
    }

    /// Ignores a folder's plain "modified" event (its entries report their own changes); keeps structural changes and
    /// dropped-event flags.
    static func isRelevant(_ flags: FSEventStreamEventFlags) -> Bool {
        let isDirectory = flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0
        guard isDirectory else { return true }
        let structural = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
        let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
        return flags & (structural | lost) != 0
    }

    private func schedule(after delay: TimeInterval) {
        guard timer == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        timer = item
        queue.asyncAfter(deadline: .now() + max(delay, 0.01), execute: item)
    }

    private func flush() {
        timer = nil
        let now = Date()
        var ready: [String] = []
        var nextDue: Date?
        for (path, seen) in lastSeen {
            let due = seen.addingTimeInterval(quietPeriod)
            if due <= now { ready.append(path) } else { nextDue = min(nextDue ?? due, due) }
        }
        for path in ready { lastSeen[path] = nil }
        if let nextDue { schedule(after: nextDue.timeIntervalSince(now)) }
        if !ready.isEmpty { onChange(ready.sorted()) }
    }
}
