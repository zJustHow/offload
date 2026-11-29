import Foundation

/// A notification as reported by any source (system notification database, tests).
public struct NotificationEvent: Sendable, Equatable {
    public var date: Date
    /// The app's bundle identifier, e.g. `com.apple.MobileSMS`.
    public var app: String
    /// Usually the sender or conversation name.
    public var title: String
    public var subtitle: String
    public var body: String
    public var thread: String

    public init(date: Date = Date(), app: String, title: String, subtitle: String = "", body: String, thread: String = "") {
        self.date = date; self.app = app; self.title = title; self.subtitle = subtitle; self.body = body; self.thread = thread
    }

    /// Stable hash identifying the notification for deduplication; contains no text.
    public var id: String {
        Hashing.stableID("notification", app, thread, title, subtitle, body, "\(Int(date.timeIntervalSince1970))")
    }
}

/// The rules' verdict on a notification.
public enum NotificationAction: String, Sendable, Codable, CaseIterable {
    /// Skipped by a rule.
    case ignore
    /// Passed the rules. Later steps (app enabled, intent, personal model) decide whether help is actually offered;
    /// the result is logged in the episode's `proposed`.
    case intervene

    public var intervenes: Bool { self == .intervene }
}

/// A rules decision with its explanation.
public struct NotificationDecision: Sendable, Equatable {
    public var action: NotificationAction
    /// One sentence naming the deciding rule and its reason.
    public var why: String
    /// "rule" if a rule skipped it, "default" otherwise.
    public var decidedBy: String
}

/// Rule parameters for `NotificationDecider`. A notification is skipped if any rule matches.
public struct NotificationRules: Sendable {
    /// Bundle ids that are always skipped.
    public var ignoredApps: Set<String> = []
    /// Skip a sender (per app) with at least `minDecisions` answered offers of which fewer than `maxAcceptedShare` were
    /// accepted.
    public var minDecisions = 3
    public var maxAcceptedShare = 0.05
    public init() {}
}

/// Decides whether a notification passes the rules, and logs the decision.
public protocol NotificationDeciding: Sendable {
    func decide(_ event: NotificationEvent, now: Date) throws -> NotificationDecision
    /// Decides and records an episode without showing anything. Returns nil if this notification was already logged.
    @discardableResult
    func shadow(_ event: NotificationEvent, now: Date) throws -> NotificationDecision?
}

/// Rule-based notification filter; no model is involved. A notification is skipped if:
///
///  1. its app is in `ignoredApps`,
///  2. its title and body are empty,
///  3. it is a one-time code (whose text must never be passed on), or
///  4. the user declines this sender's offers in this app (by default ≥ 3 answered, < 5% accepted).
///
/// Rule 4 counts only explicit `accepted`/`dismissed` answers; `pending` and `expired` offers are not evidence, since
/// not replying does not mean nothing is needed. Skipped notifications are still logged, so a sender can recover once
/// the user accepts an offer. `shadow` logs decisions without showing anything, which feeds rule 4 and lets rules be
/// evaluated before they interrupt anyone.
public final class NotificationDecider: NotificationDeciding, @unchecked Sendable {
    private let store: KnowledgeStore
    public var rules: NotificationRules

    public init(store: KnowledgeStore, rules: NotificationRules = NotificationRules()) {
        self.store = store; self.rules = rules
    }

    public func decide(_ event: NotificationEvent, now: Date = Date()) throws -> NotificationDecision {
        func skip(_ why: String) -> NotificationDecision { NotificationDecision(action: .ignore, why: why, decidedBy: "rule") }
        if rules.ignoredApps.contains(event.app) { return skip("this app is on the ignore list") }
        if event.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, event.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return skip("nothing in it")
        }
        if Self.isOneTimeCode(event.title + " " + event.subtitle + " " + event.body) { return skip("a one-time code") }
        let sender = try store.senderKey(event.title)
        if !sender.isEmpty {
            let record = try store.senderRecord(app: event.app, sender: sender)
            let answered = record.accepted + record.dismissed
            if answered >= rules.minDecisions, Double(record.accepted) / Double(answered) < rules.maxAcceptedShare {
                return skip("you accepted \(record.accepted) of the \(answered) offers of help with this sender")
            }
        }
        return NotificationDecision(action: .intervene, why: "no rule says to skip it", decidedBy: "default")
    }

    @discardableResult
    public func shadow(_ event: NotificationEvent, now: Date = Date()) throws -> NotificationDecision? {
        let id = "notification:" + event.id
        if try store.episode(id: id) != nil { return nil }
        let decision = try decide(event, now: now)
        try store.recordEpisode(
            Episode(
                id: id, createdAt: event.date, origin: "notification", app: event.app, sender: try store.senderKey(event.title),
                thread: try store.senderKey(event.thread), proposed: decision.action.rawValue, verdict: decision.action.rawValue,
                // Only what passed the rules is kept: a skipped notification (a one-time code among them) never is.
                context: decision.action.intervenes ? KnowledgeStore.notificationContext(event) : nil),
            titleAndBody: (event.title, event.body))
        return decision
    }

    // MARK: - One-time codes

    private static let codeWords = try! NSRegularExpression(
        pattern: "(verification|security|login|log-in|sign-in|one[- ]?time|otp|passcode|code|验证码|校验码|动态码|驗證碼|驗證)", options: [.caseInsensitive])
    private static let digits = try! NSRegularExpression(pattern: "(?<![0-9])[0-9]{4,8}(?![0-9])")

    /// Returns whether the text contains a code keyword and a standalone 4–8 digit group. Such content must never
    /// leave Notification Center.
    static func isOneTimeCode(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return codeWords.firstMatch(in: text, range: range) != nil && digits.firstMatch(in: text, range: range) != nil
    }
}
