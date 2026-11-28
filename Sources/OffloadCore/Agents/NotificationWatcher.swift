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
///    turned this on is not run through a model. `backfill` looks back that far instead.
///  - Offload's own notifications, system alerts and apps you ignore are skipped without being logged.
///    Entries older than the decider's stale limit are skipped too: they would be closed as unanswered at once.
///  - With a `replies` source, a notification the user then answers themself is closed as handled manually
///    (checked at most every `replyInterval`, before anything else in the poll).
///  - A notification that fails to be decided is skipped once a later one succeeds (one the model
///    refuses must not block the rest), but failures at the end of a batch are retried on the next
///    poll, so a model that is down does not eat notifications.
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
        /// Notifications the user was found to have answered themself since the last check.
        public var repliesFound = 0
        /// Why replies could not be checked, when they could not (the poll itself went on).
        public var replyProblem: String?
        /// A check of the replies ran and worked (nothing to look for counts).
        public var repliesChecked = false
        /// Another process holds the watch (see `claimNotificationWatch`): nothing was done.
        public var heldBy: String?
        public var failures: [String] = []
        /// More rows were waiting beyond the limit.
        public var more = false
    }

    private let reader: NotificationCenterReader
    private let store: KnowledgeStore
    private let decider: NotificationDecider
    private let replies: SentMessageSource?
    /// Names this watcher when it holds the lease; nil for one-off use (a single `poll`), which does not.
    public let owner: String?
    public var leaseTTL: TimeInterval = 60
    /// How old an open notification may be and still be matched to a reply.
    static let replyHorizon: TimeInterval = 48 * 3_600
    /// Replies are looked for at most this often: reading the messages database is the costly part.
    public var replyInterval: TimeInterval = 90
    private var lastSignature: String?
    private var lastReplyCheck: Date?
    private var lastReplySignature: String?
    private let lock = NSLock()

    /// `replies`: where to see what the user sends themself, so a notification they answered is closed as
    /// handled manually instead of as "nothing happened" (without it, every answered notification counts
    /// as a no).
    public init(
        reader: NotificationCenterReader = NotificationCenterReader(), store: KnowledgeStore, decider: NotificationDecider,
        replies: SentMessageSource? = nil, owner: String? = nil
    ) {
        self.reader = reader; self.store = store; self.decider = decider; self.replies = replies; self.owner = owner
    }

    /// Gives up the lease (a long-running watcher calls this when it stops).
    public func release() { if let owner { try? store.releaseNotificationWatch(owner: owner) } }

    /// Closes notifications the user has replied to since they arrived. Runs before anything else in a poll:
    /// handling a new notification sweeps old unanswered ones into "nothing", and a reply must win that race.
    private func detectReplies(now: Date, into report: inout Report) {
        guard let replies else { return }
        lock.lock(); let last = lastReplyCheck, previous = lastReplySignature; lock.unlock()
        if let last, now.timeIntervalSince(last) < replyInterval { return }
        func done(signature: String?, ok: Bool = true) {
            lock.lock(); lastReplyCheck = now; lastReplySignature = signature; lock.unlock()
            if ok { report.repliesChecked = true }
        }
        do {
            guard let oldest = try store.oldestPendingNotification(apps: replies.apps, since: now.addingTimeInterval(-Self.replyHorizon)) else { return done(signature: previous) }
            let signature = replies.signature()
            if let signature, signature == previous { return done(signature: signature) }   // nothing written since: no new reply
            let sent = try replies.sent(since: oldest)
            report.repliesFound = try store.resolveHandledManually(apps: replies.apps, sent: sent, window: decider.staleAfter, horizon: Self.replyHorizon, now: now).count
            done(signature: signature)
        } catch {
            report.replyProblem = "\(error)"
            done(signature: nil, ok: false)
        }
    }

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
        if !dry { detectReplies(now: now, into: &report) }
        let signature = reader.signature()
        var seen = try store.notificationsSeen()
        if skipIfUnchanged, let signature, signature == currentSignature(), seen != nil { return report }

        var maxAge = decider.staleAfter
        if seen == nil, let backfill { seen = []; maxAge = backfill }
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
            if now.timeIntervalSince(e.date) > maxAge { report.skippedOld += 1; known.insert(n.key); continue }
            do {
                if let decision = dry ? try await decider.decide(e, now: now) : try await decider.shadow(e, now: now) {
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
