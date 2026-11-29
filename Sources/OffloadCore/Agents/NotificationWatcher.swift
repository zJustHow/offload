import Foundation

extension KnowledgeStore {
    func metaString(_ key: String) throws -> String? { try db.scalarText("SELECT value FROM meta WHERE key = ?", [.text(key)]) }
    func setMetaString(_ key: String, _ value: String) throws {
        try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?, ?)", [.text(key), .text(value)])
    }

    /// The notifications already dealt with, by key (see `StoredNotification.key`), nil before the first poll.
    /// Only keys still in the system database are kept, so this stays as small as that database.
    public func notificationsSeen() throws -> Set<String>? {
        try metaString("notifications.seen").map { Set($0.split(separator: "\n").map(String.init)) }
    }
    func setNotificationsSeen(_ keys: Set<String>) throws { try setMetaString("notifications.seen", keys.sorted().joined(separator: "\n")) }

    /// Which process is watching the notification centre, and until when. Two watchers (the app and a
    /// terminal) would decide every notification twice, so a long-running one holds this lease and
    /// refreshes it every poll; another that finds it held stands aside. A watcher that dies leaves a
    /// lease that simply runs out.
    /// Returns nil when `owner` now holds the lease, or the current holder's name when somebody else does.
    func claimNotificationWatch(owner: String, ttl: TimeInterval, now: Date = Date()) throws -> String? {
        try db.transaction {
            if let held = try notificationWatchLease(now: now), held.owner != owner { return held.owner }
            try setMetaString("notifications.lease", "\(owner)|\(Clock.epoch(now) + ttl)")
            return nil
        }
    }

    /// The holder of the lease and when it runs out, nil when there is none or it has run out.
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

    /// Who is watching the notification centre right now, if anyone.
    public func notificationWatcher(now: Date = Date()) throws -> String? { try notificationWatchLease(now: now)?.owner }

    /// Apps the assistant acts on for real: a notification from one of them that no rule skips is offered to the
    /// user, and what they do about it is logged. Every other app is only watched and logged (the shadow), which
    /// is how it can be seen what switching one on would do before it is. None until the user chooses.
    public func notificationLiveApps() throws -> Set<String> {
        Set((try metaString("notifications.live") ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
    public func setNotificationLive(_ apps: Set<String>) throws {
        try setMetaString("notifications.live", apps.sorted().joined(separator: ","))
    }

    /// The apps that have sent a notification Offload decided about, for the user to choose among.
    public func notificationAppsSeen() throws -> [String] {
        try db.query("SELECT DISTINCT app FROM episodes WHERE origin = 'notification' ORDER BY app", [], { $0.text(0) })
    }

    /// Apps whose notifications are not looked at and not logged at all.
    public func notificationIgnoredApps() throws -> Set<String> {
        Set((try metaString("notifications.ignored") ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
    public func setNotificationIgnored(_ apps: Set<String>) throws {
        try setMetaString("notifications.ignored", apps.sorted().joined(separator: ","))
    }
}

/// Feeds new entries from the system notification database to the decider in shadow mode: each is
/// decided and logged, nothing is shown. The decider and the decision log do the thinking; this keeps
/// track of what it has already dealt with, so a notification is handled once, across runs.
///
///  - What is "already dealt with" is a set of notification identities, not a position in the database:
///    the system deletes a row when you clear the notification, and later numbers new rows from the
///    lowest free number, so a position would hide new notifications after a clear.
///  - The first poll only marks what is there now (and handles nothing), so history from before you
///    turned this on is not decided. `backfill` looks back that far instead.
///  - Offload's own notifications, system alerts and apps you ignore are skipped without being logged.
///    Entries older than `maxAge` are skipped too: after a long sleep a backlog of old notifications is
///    not worth deciding as if it had just arrived.
///  - A notification that fails to be decided is skipped once a later one succeeds (one that cannot be
///    decided must not block the rest), but failures at the end of a batch are retried on the next
///    poll, so a failing store does not eat notifications.
public final class NotificationWatcher: @unchecked Sendable {
    /// Notifications from these are Offload's own and never looked at.
    public static let ownApps: Set<String> = ["dev.offload"]
    /// The system's own alerts (a disk was ejected, …) come with this prefix and are not about anything the assistant does.
    public static let systemPrefix = "_SYSTEM_CENTER_:"

    public struct Handled: Sendable {
        public var notification: StoredNotification
        public var decision: NotificationDecision
    }

    public struct Report: Sendable {
        /// First poll: what was already there was marked as seen and nothing was handled.
        public var started = false
        public var handled: [Handled] = []
        public var skippedOld = 0, skippedIgnored = 0, skippedEmpty = 0, alreadyLogged = 0
        public var unreadable = 0
        /// Another process holds the watch (see `claimNotificationWatch`): nothing was done.
        public var heldBy: String?
        public var failures: [String] = []
        /// More rows were waiting beyond the limit.
        public var more = false
    }

    private let reader: NotificationCenterReader
    private let store: KnowledgeStore
    private let decider: NotificationDeciding
    /// Names this watcher when it holds the lease; nil for one-off use (a single `poll`), which does not.
    public let owner: String?
    public var leaseTTL: TimeInterval = 60
    /// A notification older than this when it is read is not decided.
    public var maxAge: TimeInterval = 6 * 3_600
    private var lastSignature: String?
    private let lock = NSLock()

    public init(
        reader: NotificationCenterReader = NotificationCenterReader(), store: KnowledgeStore, decider: NotificationDeciding, owner: String? = nil
    ) {
        self.reader = reader; self.store = store; self.decider = decider; self.owner = owner
    }

    /// The apps the user has switched on (see `KnowledgeStore.notificationLiveApps`).
    public func liveApps() throws -> Set<String> { try store.notificationLiveApps() }

    /// Writes down what a closer look made of a notification the rules let through: that there was nothing to help
    /// with, or what sort of help was offered. The category only, never what the notification said.
    /// The kind of help and the predicted task also go in columns of their own (see `KnowledgeStore.setIntent`).
    public func recordIntent(_ intent: NotificationIntent, for handled: Handled) {
        note(intent.worthHelping ? "offer: \(intent.kind.rawValue)" : "skip: nothing to help with", for: handled)
        try? store.setIntent(id: "notification:" + handled.notification.event.id, intent)
    }

    /// Writes down what was decided about a notification, in a few words: the verdict, never what was said.
    public func note(_ text: String, for handled: Handled) {
        try? store.setProposed(id: "notification:" + handled.notification.event.id, text)
    }

    /// What the personal model (see `PersonalIntentModel`) makes of a notification. nil if it cannot be worked out.
    public struct Assessment: Sendable, Equatable {
        public var probability: Double
        /// Whether it has seen enough answers to be relied on.
        public var ready: Bool
        public var examples: Int
    }

    public func assess(_ event: NotificationEvent) -> Assessment? {
        guard let model = try? store.personalModel(), let features = try? store.personalFeatures(for: event) else { return nil }
        return Assessment(probability: model.probability(features), ready: model.isReady, examples: model.examples)
    }

    public func recordScore(_ score: Double, for handled: Handled) {
        try? store.setScore(id: "notification:" + handled.notification.event.id, score)
    }

    /// Whether the user let the personal model decide (see `KnowledgeStore.notificationLearned`).
    public func learnedDecisions() -> Bool { (try? store.notificationLearned()) ?? false }

    /// Gives up the lease (a long-running watcher calls this when it stops).
    public func release() { if let owner { try? store.releaseNotificationWatch(owner: owner) } }

    /// Handles what is new. `dry` decides without logging or marking anything as seen.
    /// `skipIfUnchanged` returns an empty report, without reading, when the database has not been written
    /// since the last poll that used it (for loops; it never skips when the files cannot be examined).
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
            // First run: what is there now is history.
            if !dry { try store.setNotificationsSeen(batch.present); setSignature(signature) }
            report.started = true
            return report
        }
        report.more = batch.waiting > 0
        report.unreadable = batch.unreadable.count
        let ignored = try store.notificationIgnoredApps().union(Self.ownApps)

        var retry: [String] = []        // failures that no later success has covered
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
                known.formUnion(retry)  // a success covers the failures before it: they were that notification's problem
                retry = []
            } catch {
                report.failures.append("\(e.app): \(error)")
                retry.append(n.key)
            }
        }
        known.formUnion(batch.unreadable)
        // Failures with nothing after them were never added, so they are tried again next time.
        // Keys of the rows we have seen on earlier polls need only be remembered while the system still holds them.
        if !dry {
            try store.setNotificationsSeen(known.intersection(batch.present))
            setSignature(report.more || !retry.isEmpty ? nil : signature)
        }
        return report
    }

    private func currentSignature() -> String? { lock.lock(); defer { lock.unlock() }; return lastSignature }
    private func setSignature(_ s: String?) { lock.lock(); lastSignature = s; lock.unlock() }
}
