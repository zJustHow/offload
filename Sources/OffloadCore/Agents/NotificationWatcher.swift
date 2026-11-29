import Foundation

extension KnowledgeStore {
    func metaString(_ key: String) throws -> String? { try db.scalarText("SELECT value FROM meta WHERE key = ?", [.text(key)]) }
    func setMetaString(_ key: String, _ value: String) throws {
        try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?, ?)", [.text(key), .text(value)])
    }

    /// Keys (`StoredNotification.key`) of notifications already handled; nil before the first poll. Pruned to keys
    /// still in the system database, so it never outgrows it.
    public func notificationsSeen() throws -> Set<String>? {
        try metaString("notifications.seen").map { Set($0.split(separator: "\n").map(String.init)) }
    }
    func setNotificationsSeen(_ keys: Set<String>) throws { try setMetaString("notifications.seen", keys.sorted().joined(separator: "\n")) }

    /// Claims or renews the watch lease for `ttl` seconds. Two watchers (app and terminal) would decide every
    /// notification twice, so a long-running watcher renews the lease each poll and others stand aside; a dead
    /// watcher's lease expires. Returns nil if `owner` now holds the lease, otherwise the current holder.
    func claimNotificationWatch(owner: String, ttl: TimeInterval, now: Date = Date()) throws -> String? {
        try db.transaction {
            if let held = try notificationWatchLease(now: now), held.owner != owner { return held.owner }
            try setMetaString("notifications.lease", "\(owner)|\(Clock.epoch(now) + ttl)")
            return nil
        }
    }

    /// Returns the current lease holder and expiry, or nil if none is active.
    func notificationWatchLease(now: Date = Date()) throws -> (owner: String, until: Date)? {
        guard let raw = try metaString("notifications.lease"), let bar = raw.lastIndex(of: "|"),
              let until = Double(raw[raw.index(after: bar)...]), until > Clock.epoch(now) else { return nil }
        return (String(raw[..<bar]), Clock.date(until))
    }

    func releaseNotificationWatch(owner: String) throws {
        try db.transaction {
            if try notificationWatchLease()?.owner == owner { try db.run("DELETE FROM meta WHERE key = 'notifications.lease'") }
        }
    }

    /// Returns the current watcher's owner name, if any.
    public func notificationWatcher(now: Date = Date()) throws -> String? { try notificationWatchLease(now: now)?.owner }

    /// Apps whose notifications may lead to offers. All other apps are only logged (shadow mode), which shows what
    /// enabling one would do. Empty until the user picks apps.
    public func notificationLiveApps() throws -> Set<String> {
        Set((try metaString("notifications.live") ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
    public func setNotificationLive(_ apps: Set<String>) throws {
        try setMetaString("notifications.live", apps.sorted().joined(separator: ","))
    }

    /// Returns the apps with logged notification decisions, for the app picker.
    public func notificationAppsSeen() throws -> [String] {
        try db.query("SELECT DISTINCT app FROM episodes WHERE origin = 'notification' ORDER BY app", [], { $0.text(0) })
    }

    /// Apps whose notifications are skipped without being decided or logged.
    public func notificationIgnoredApps() throws -> Set<String> {
        Set((try metaString("notifications.ignored") ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
    public func setNotificationIgnored(_ apps: Set<String>) throws {
        try setMetaString("notifications.ignored", apps.sorted().joined(separator: ","))
    }
}

/// Feeds new rows from the system notification database to the decider in shadow mode (decided and logged, nothing
/// shown), tracking what was handled so each notification is handled once across runs.
///
///  - Progress is a set of notification keys, not a row position: the system deletes rows when notifications are
///    cleared and reuses the lowest free row ids, so a position would hide new notifications.
///  - The first poll only records existing rows as seen, so earlier history is not decided; `backfill` overrides this.
///  - Offload's own notifications, system alerts, and ignored apps are skipped without logging. Rows older than
///    `maxAge` are skipped too, so a backlog after sleep is not treated as new.
///  - A failed notification is skipped once a later one succeeds, so one bad row cannot block the rest; failures at
///    the end of a batch are retried next poll, so a failing store does not drop notifications.
public final class NotificationWatcher: @unchecked Sendable {
    /// Offload's own bundle ids; their notifications are always skipped.
    public static let ownApps: Set<String> = ["dev.offload"]
    /// App-id prefix of system alerts (e.g. disk ejected), which are always skipped.
    public static let systemPrefix = "_SYSTEM_CENTER_:"

    /// A notification and the rules decision made for it in this poll.
    public struct Handled: Sendable {
        public var notification: StoredNotification
        public var decision: NotificationDecision
    }

    /// Summary of one poll.
    public struct Report: Sendable {
        /// True on the first poll, which only marks existing rows as seen.
        public var started = false
        public var handled: [Handled] = []
        public var skippedOld = 0, skippedIgnored = 0, skippedEmpty = 0, alreadyLogged = 0
        public var unreadable = 0
        /// Holder of the watch lease when another process has it; nothing was done.
        public var heldBy: String?
        public var failures: [String] = []
        /// Whether more rows remain beyond `limit`.
        public var more = false
    }

    private let reader: NotificationCenterReader
    private let store: KnowledgeStore
    private let decider: NotificationDeciding
    /// Lease owner name; nil for one-off polls, which take no lease.
    public let owner: String?
    public var leaseTTL: TimeInterval = 60
    /// Maximum age, in seconds, of a notification to be decided.
    public var maxAge: TimeInterval = 6 * 3_600
    private var lastSignature: String?
    private let lock = NSLock()

    public init(
        reader: NotificationCenterReader = NotificationCenterReader(), store: KnowledgeStore, decider: NotificationDeciding, owner: String? = nil
    ) {
        self.reader = reader; self.store = store; self.decider = decider; self.owner = owner
    }

    /// Returns the user-enabled apps (`KnowledgeStore.notificationLiveApps`).
    public func liveApps() throws -> Set<String> { try store.notificationLiveApps() }

    /// Logs the recognizer's result for a notification: the help kind or "nothing to help with" in `proposed`, never
    /// its text, plus the intent columns (`KnowledgeStore.setIntent`).
    public func recordIntent(_ intent: NotificationIntent, for handled: Handled, predictor: TaskPredictor? = nil) {
        note(intent.worthHelping ? "offer: \(intent.kind.rawValue)" : "skip: nothing to help with", for: handled)
        recordTask(intent, predictor: predictor, for: handled)
    }

    /// Stores the help kind and predicted task, and who predicted it, without changing `proposed` (an offer the personal
    /// model made keeps `offer: learned`).
    public func recordTask(_ intent: NotificationIntent, predictor: TaskPredictor?, for handled: Handled) {
        let id = "notification:" + handled.notification.event.id
        try? store.setIntent(id: id, intent)
        if let predictor, !intent.task.isEmpty { try? store.setPredictor(id: id, predictor) }
    }

    /// Sets the episode's `proposed` field to a short verdict; never notification content.
    public func note(_ text: String, for handled: Handled) {
        try? store.setProposed(id: "notification:" + handled.notification.event.id, text)
    }

    /// The personal model's (`PersonalIntentModel`) estimate for a notification.
    public struct Assessment: Sendable, Equatable {
        public var probability: Double
        /// Whether the model has enough answers to be relied on (`isReady`).
        public var ready: Bool
        public var examples: Int
    }

    /// Trains the personal model on the current log and scores `event`; nil on failure.
    public func assess(_ event: NotificationEvent) -> Assessment? {
        guard let model = try? store.personalModel(), let features = try? store.personalFeatures(for: event) else { return nil }
        return Assessment(probability: model.probability(features), ready: model.isReady, examples: model.examples)
    }

    public func recordScore(_ score: Double, for handled: Handled) {
        try? store.setScore(id: "notification:" + handled.notification.event.id, score)
    }

    /// Whether the user enabled personal-model decisions (`KnowledgeStore.notificationLearned`).
    public func learnedDecisions() -> Bool { (try? store.notificationLearned()) ?? false }

    /// Releases the lease if this watcher holds it; called when a long-running watcher stops.
    public func release() { if let owner { try? store.releaseNotificationWatch(owner: owner) } }

    /// Decides up to `limit` new notifications. `dry` decides without logging, marking as seen, or taking the lease.
    /// `skipIfUnchanged` returns an empty report without reading when the database and WAL are unchanged since the
    /// last complete poll; it never skips if the files cannot be examined.
    public func poll(
        now: Date = Date(), limit: Int = 50, backfill: TimeInterval? = nil, dry: Bool = false, skipIfUnchanged: Bool = false
    ) async throws -> Report {
        var report = Report()
        if let owner, !dry, let other = try store.claimNotificationWatch(owner: owner, ttl: leaseTTL, now: now) {
            report.heldBy = other
            return report
        }
        let signature = reader.signature()
        var seen = try store.notificationsSeen()
        if skipIfUnchanged, let signature, signature == currentSignature(), seen != nil { return report }

        var oldest = maxAge
        if seen == nil, let backfill { seen = []; oldest = backfill }
        let batch = try reader.read(excluding: seen ?? [], limit: seen == nil ? 0 : limit)
        guard var known = seen else {
            // First run: existing rows are history.
            if !dry { try store.setNotificationsSeen(batch.present); setSignature(signature) }
            report.started = true
            return report
        }
        report.more = batch.waiting > 0
        report.unreadable = batch.unreadable.count
        let ignored = try store.notificationIgnoredApps().union(Self.ownApps)

        var retry: [String] = []        // failures not yet followed by a success
        for n in batch.items {
            let e = n.event
            if ignored.contains(e.app) || e.app.hasPrefix(Self.systemPrefix) { report.skippedIgnored += 1; known.insert(n.key); continue }
            if e.title.isEmpty, e.subtitle.isEmpty, e.body.isEmpty { report.skippedEmpty += 1; known.insert(n.key); continue }
            if now.timeIntervalSince(e.date) > oldest { report.skippedOld += 1; known.insert(n.key); continue }
            do {
                if let decision = dry ? try decider.decide(e, now: now) : try decider.shadow(e, now: now) {
                    report.handled.append(Handled(notification: n, decision: decision))
                } else {
                    report.alreadyLogged += 1
                }
                known.insert(n.key)
                known.formUnion(retry)  // a later success means the earlier failures were row-specific
                retry = []
            } catch {
                report.failures.append("\(e.app): \(error)")
                retry.append(n.key)
            }
        }
        known.formUnion(batch.unreadable)
        // Trailing failures are not marked seen, so they are retried. Keys are kept only while their rows exist.
        if !dry {
            try store.setNotificationsSeen(known.intersection(batch.present))
            setSignature(report.more || !retry.isEmpty ? nil : signature)
        }
        return report
    }

    private func currentSignature() -> String? { lock.lock(); defer { lock.unlock() }; return lastSignature }
    private func setSignature(_ s: String?) { lock.lock(); lastSignature = s; lock.unlock() }
}
