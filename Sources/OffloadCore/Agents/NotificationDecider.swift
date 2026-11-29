import Foundation

/// One notification, as some source reports it. How the notification is obtained (the system's
/// notification store, an Accessibility observer, a test) is the source's business; everything below
/// only needs this.
public struct NotificationEvent: Sendable, Equatable {
    public var date: Date
    /// The app's bundle identifier, e.g. `com.apple.MobileSMS`.
    public var app: String
    /// Normally the sender or the conversation.
    public var title: String
    public var subtitle: String
    public var body: String
    public var thread: String

    public init(date: Date = Date(), app: String, title: String, subtitle: String = "", body: String, thread: String = "") {
        self.date = date; self.app = app; self.title = title; self.subtitle = subtitle; self.body = body; self.thread = thread
    }

    /// Stable for the same notification, so seeing it twice does not count twice. A hash: the text is not in it.
    public var id: String {
        Hashing.stableID("notification", app, thread, title, subtitle, body, "\(Int(date.timeIntervalSince1970))")
    }
}

public enum NotificationAction: String, Sendable, Codable, CaseIterable {
    /// Not worth the assistant stepping in: skipped.
    case ignore
    /// Cleared by the rules for the assistant to step in. Whether it does is for the steps after the rules (is the app switched
    /// on, is there anything to help with, does the user usually take up offers like this); what became of it is then written
    /// in the log's `proposed`.
    case intervene

    public var intervenes: Bool { self == .intervene }
}

public struct NotificationDecision: Sendable, Equatable {
    public var action: NotificationAction
    /// In a sentence, which rule decided and on what.
    public var why: String
    /// "rule" when a rule said to skip it; "default" when none did.
    public var decidedBy: String
}

/// The rules, and the numbers in them. A notification is skipped when any of them says so; otherwise it is not.
public struct NotificationRules: Sendable {
    /// Apps never worth a look.
    public var ignoredApps: Set<String> = []
    /// Skip a sender whose offers the user turns down: when this sender in this app has at least `minDecisions` offers that
    /// were accepted or dismissed, and fewer than `maxAcceptedShare` of those were accepted.
    public var minDecisions = 3
    public var maxAcceptedShare = 0.05
    public init() {}
}

/// Decides what to do with a notification, and what to log about it. Anything that decides it.
public protocol NotificationDeciding: Sendable {
    func decide(_ event: NotificationEvent, now: Date) throws -> NotificationDecision
    /// Decides and records the case in the log without showing anything. Returns nil when this exact notification
    /// was already logged.
    @discardableResult
    func shadow(_ event: NotificationEvent, now: Date) throws -> NotificationDecision?
}

/// Decides, by rules alone, whether a notification is worth the user's attention. No model reads it and nothing
/// is guessed: it is skipped when
///
///  1. its app is on the ignore list,
///  2. there is nothing in it,
///  3. it is a one-time code (which is also why its text must never be passed on), or
///  4. the user turns this sender's offers down: at least three of the offers about the sender (in this app) were
///     accepted or dismissed, and fewer than 5% of those were accepted.
///
/// Only `accepted` and `dismissed` are counted, the two things the user actually did about an offer. Nothing is read into
/// silence: an offer still `pending` or one that lapsed (`expired`) is not counted, and a notification the user did
/// nothing about stays `pending`, because not replying does not mean nothing is needed (the assistant does more than
/// reply). So the rule only has something to go on once the assistant shows offers and the user answers them; until then
/// it waits. Skipped notifications are logged like any other, which is what lets the rule let a sender back in: once
/// the user takes up an offer, the share rises.
///
/// `shadow` decides and logs without showing anything: the log of what it decided, set against what the user then
/// did, is what the fourth rule reads, and how a rule can be checked before anyone is interrupted by it.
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
                thread: try store.senderKey(event.thread), proposed: decision.action.rawValue, verdict: decision.action.rawValue),
            titleAndBody: (event.title, event.body))
        return decision
    }

    // MARK: One-time codes

    private static let codeWords = try! NSRegularExpression(
        pattern: "(verification|security|login|log-in|sign-in|one[- ]?time|otp|passcode|code|验证码|校验码|动态码|驗證碼|驗證)", options: [.caseInsensitive])
    private static let digits = try! NSRegularExpression(pattern: "(?<![0-9])[0-9]{4,8}(?![0-9])")

    /// A short digit group next to a word that says it is a code. Such a notification is never worth a
    /// model's time, and its content is exactly what must not leave the notification centre.
    static func isOneTimeCode(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return codeWords.firstMatch(in: text, range: range) != nil && digits.firstMatch(in: text, range: range) != nil
    }
}
