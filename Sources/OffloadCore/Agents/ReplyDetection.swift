import Foundation

/// Something the user sent themself, in an app the assistant also sees notifications from: when, and
/// the identities of the conversation it went to. Never the text.
public struct SentMessage: Sendable, Equatable {
    public var date: Date
    /// Raw strings that name the conversation: a thread id, a chat identifier, a group's name, the
    /// other person's number or address. Compared in the forms `ConversationIdentity` gives them.
    public var identities: [String]
    public init(date: Date, identities: [String]) { self.date = date; self.identities = identities }
}

/// Somewhere the user's own replies can be seen. One per app (Messages; later others).
public protocol SentMessageSource: Sendable {
    /// The notification apps (bundle identifiers) whose notifications this source can tell the user answered.
    var apps: Set<String> { get }
    /// What the user sent since `date`: metadata only.
    func sent(since date: Date) throws -> [SentMessage]
    /// Changes whenever the source has been written to, without reading it (nil: cannot tell).
    func signature() -> String?
    /// The identities of every conversation the source holds, whether or not the user has written in it
    /// (names and numbers, never messages). Only for checking that notifications can be tied to them.
    func conversations() throws -> [[String]]
}

extension SentMessageSource {
    public func conversations() throws -> [[String]] { [] }
}

/// How a notification and a sent message are recognised as being about the same conversation, without
/// either app's id format being known in advance: both sides give every string that could name the
/// conversation (a thread id like `iMessage;-;+15551234567`, a phone number, an address, a name), each is
/// reduced to the forms it can take elsewhere, and any form in common links them.
public enum ConversationIdentity {
    /// Pieces of a thread id that say nothing about who it is.
    private static let noise: Set<String> = ["imessage", "sms", "rcs", "any"]

    /// The forms `raw` can take in another place: itself, the parts of a `;`-separated thread id, and
    /// for anything that is a phone number its last ten digits (so `+86 138-0013-8000` and `13800138000`
    /// meet). Lowercase; nothing shorter than three characters.
    public static func forms(_ raw: String) -> [String] {
        let whole = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !whole.isEmpty, whole.count <= 200 else { return [] }
        var found: Set<String> = [whole]
        for part in whole.split(separator: ";") { found.insert(String(part).trimmingCharacters(in: .whitespaces)) }
        for form in found { if let tel = telephone(form) { found.insert(tel) } }
        return found.filter { $0.count >= 3 && !noise.contains($0) }.sorted()
    }

    /// `tel:` and the last ten digits, for a string that is only a phone number.
    static func telephone(_ s: String) -> String? {
        let digits = s.filter(\.isNumber)
        guard digits.count >= 5, digits.count <= 20, s.allSatisfy({ $0.isNumber || " +-()._".contains($0) }) else { return nil }
        return "tel:" + String(digits.suffix(10))
    }

    /// True when the two lists of raw identities share a form.
    public static func overlap(_ a: [String], _ b: [String]) -> Bool {
        !Set(a.flatMap(forms)).isDisjoint(with: b.flatMap(forms))
    }

    /// What a string looks like with its content removed (letters become `a`, digits `9`, the rest is
    /// kept), for describing an identity format without revealing anyone.
    public static func shape(_ raw: String) -> String {
        String(raw.prefix(60).map { $0.isLetter ? "a" : ($0.isNumber ? "9" : $0) })
    }
}

extension KnowledgeStore {
    /// Salted hashes of every form of every identity, for storing with a notification and comparing
    /// later without keeping the names or numbers themselves.
    func linkKeys(_ identities: [String], limit: Int = 40) throws -> [String] {
        var seen = Set<String>(), keys: [String] = []
        for identity in identities {
            for form in ConversationIdentity.forms(identity) {
                let key = String(try senderKey(form).prefix(12))
                if seen.insert(key).inserted { keys.append(key) }
            }
        }
        return Array(keys.prefix(limit))
    }

    /// Notifications from `apps` still unanswered that the user then replied to themself, after they
    /// arrived and within `window`, are closed as `handledManually` (the strongest "yes, I wanted this
    /// handled", and it says how: a reply). `horizon` is how old an open notification may be and still be
    /// looked at: the sweep that closes old ones as "nothing" only runs when a new one arrives, so a quiet
    /// stretch (or a Mac that slept) can leave them open for longer than `window`. Returns the notifications
    /// that now count as answered (one per reply, the latest it answers); the earlier ones are closed as `superseded`.
    @discardableResult
    public func resolveHandledManually(
        apps: Set<String>, sent: [SentMessage], window: TimeInterval = 6 * 3_600, horizon: TimeInterval = 48 * 3_600, now: Date = Date()
    ) throws -> [String] {
        guard !sent.isEmpty, !apps.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: apps.count).joined(separator: ",")
        let pending = try db.query(
            "SELECT id, created_at, links FROM episodes WHERE origin = 'notification' AND outcome = 'pending' AND links != '' AND created_at >= ? AND app IN (\(marks))",
            [SQLValue.double(Clock.epoch(now) - horizon)] + apps.sorted().map { SQLValue.text($0) }
        ) { (id: $0.text(0), at: Clock.date($0.double(1)), keys: Set($0.text(2).split(separator: " ").map(String.init))) }
        guard !pending.isEmpty else { return [] }
        let replies = try sent.sorted { $0.date < $1.date }.map { (at: $0.date, keys: Set(try linkKeys($0.identities))) }
        // Each open notification belongs to the first reply after it. A reply that answers several of them
        // (a burst from one conversation, then one answer) is one yes: it counts once, on the latest, and
        // the earlier ones are closed as `superseded` so that a burst does not look like many separate cases.
        var byReply: [Date: [(id: String, at: Date)]] = [:]
        for p in pending {
            guard let reply = replies.first(where: { $0.at > p.at && $0.at <= p.at.addingTimeInterval(window) && !$0.keys.isDisjoint(with: p.keys) }) else { continue }
            byReply[reply.at, default: []].append((p.id, p.at))
        }
        var closed: [String] = []
        for (at, group) in byReply {
            let ordered = group.sorted { $0.at < $1.at }
            for (i, episode) in ordered.enumerated() {
                let latest = i == ordered.count - 1
                let ok = try resolveEpisode(id: episode.id, outcome: latest ? .handledManually : .superseded, at: at, action: "replied", onlyIfPending: true)
                if ok, latest { closed.append(episode.id) }
            }
        }
        return closed
    }

    /// When the oldest still-open notification from `apps` arrived: how far back sent messages matter.
    func oldestPendingNotification(apps: Set<String>, since: Date) throws -> Date? {
        guard !apps.isEmpty else { return nil }
        let marks = Array(repeating: "?", count: apps.count).joined(separator: ",")
        return try db.query(
            "SELECT MIN(created_at) FROM episodes WHERE origin = 'notification' AND outcome = 'pending' AND links != '' AND created_at >= ? AND app IN (\(marks))",
            [SQLValue.double(Clock.epoch(since))] + apps.sorted().map { SQLValue.text($0) }
        ) { $0.optDouble(0).map(Clock.date) }.first ?? nil
    }
}

/// Whether notifications can be tied to the conversations in an app, on this Mac, and which identifier
/// did it. For checking the matching against real data (`offload notifications replies`): it holds
/// identifiers in memory to compare them, and what it reports is for printing as `shape`s.
public struct ReplyCheck: Sendable {
    public struct Item: Sendable {
        public var date: Date
        /// Which of the notification's identifiers matched a conversation: "thread", "person", "title".
        public var via: Set<String>
        /// How long after the notification the user first wrote in that conversation, within the window.
        public var repliedAfter: TimeInterval?
        /// When the user last wrote in that conversation, relative to the notification: positive is after it
        /// (however long after), negative is before it. nil when they never did (within the look-back).
        public var latestWrite: TimeInterval?
        public var thread: String, people: [String], title: String
    }
    public var items: [Item]
    /// The identifiers of the conversations compared against: every one the source holds, plus the ones the user wrote in.
    public var conversations: [[String]]

    public static func run(
        _ notifications: [NotificationEvent], source: SentMessageSource, lookback: TimeInterval = 30 * 86_400, window: TimeInterval = 6 * 3_600,
        now: Date = Date()
    ) throws -> ReplyCheck {
        let mine = notifications.filter { source.apps.contains($0.app) }
        let sent = try source.sent(since: now.addingTimeInterval(-lookback))
        var seen = Set<[String]>()
        let conversations = (try source.conversations() + sent.map(\.identities)).filter { seen.insert($0).inserted }
        let known = Set(conversations.flatMap { $0.flatMap(ConversationIdentity.forms) })
        // When the user wrote, by every form of the conversation's identity.
        var wrote: [String: [Date]] = [:]
        for s in sent.sorted(by: { $0.date < $1.date }) { for form in Set(s.identities.flatMap(ConversationIdentity.forms)) { wrote[form, default: []].append(s.date) } }

        let items = mine.map { n -> Item in
            let fields: [(String, [String])] = [("thread", [n.thread]), ("person", n.people), ("title", [n.title, n.subtitle])]
            var via = Set<String>(), first: TimeInterval?, latest: Date?
            for (way, raw) in fields {
                let forms = Set(raw.flatMap(ConversationIdentity.forms))
                if !forms.isDisjoint(with: known) { via.insert(way) }
                for form in forms {
                    if let last = wrote[form]?.last, latest == nil || last > latest! { latest = last }
                    guard let lag = wrote[form]?.first(where: { $0 > n.date }).map({ $0.timeIntervalSince(n.date) }), lag <= window else { continue }
                    if first == nil || lag < first! { first = lag }
                }
            }
            return Item(date: n.date, via: via, repliedAfter: first, latestWrite: latest.map { $0.timeIntervalSince(n.date) }, thread: n.thread, people: n.people, title: n.title)
        }
        return ReplyCheck(items: items, conversations: conversations)
    }
}
