import Foundation

/// An earlier case shown to the intent recognizer beside a new notification or screen: the help offered, the outcome,
/// the user's own redacted request, and, while it is kept, the redacted context the case was decided on.
public struct IntentPrecedent: Sendable, Equatable {
    public enum Relation: String, Sendable {
        case samePerson
        case sameApp
        /// A request to the assistant sharing words with the notification.
        case similarRequest
        /// An earlier double tap on the same app's screen.
        case sameScreen
        /// A case whose context resembles this one, whoever sent it (`IntentRetriever`).
        case similarContext
    }
    public var relation: Relation
    public var outcome: EpisodeOutcome
    public var offered: NotificationIntent.Kind?
    public var request: String?
    /// What the notification or screen said (`Episode.context`), or nil.
    public var context: String?
    public var date: Date

    public init(relation: Relation, outcome: EpisodeOutcome, offered: NotificationIntent.Kind? = nil, request: String? = nil,
                context: String? = nil, date: Date) {
        self.relation = relation; self.outcome = outcome; self.offered = offered; self.request = request
        self.context = context; self.date = date
    }
}

extension KnowledgeStore {
    /// Up to `limit` earlier cases relevant to `event`, most informative first; often none.
    ///
    /// Selective, after IntPro (arXiv 2603.03325): most notifications are clear alone and a small model prefers a short
    /// prompt. Order: same sender (≤3), requests scoring ≥ `minPoints` (≤2), same app. Pending cases are excluded.
    public func intentHistory(for event: NotificationEvent, limit: Int = 4, minPoints: Int = 3, now: Date = Date()) throws -> [IntentPrecedent] {
        guard limit > 0 else { return [] }
        let sender = try senderKey(event.title)
        let ownID = "notification:" + event.id

        var samePerson: [IntentPrecedent] = [], sameApp: [IntentPrecedent] = []
        var samePersonIDs: [String] = [], sameAppIDs: [String] = []
        for e in try precedents(app: event.app, sender: sender, limit: 12) where e.origin == "notification" && e.id != ownID {
            let p = IntentPrecedent(relation: !sender.isEmpty && e.sender == sender ? .samePerson : .sameApp,
                                    outcome: e.outcome, offered: e.intent.flatMap { NotificationIntent.Kind(rawValue: $0) } ?? Self.offeredKind(e.proposed), request: e.action,
                                    context: e.context, date: e.createdAt)
            if p.relation == .samePerson { samePerson.append(p); samePersonIDs.append(e.id) } else { sameApp.append(p); sameAppIDs.append(e.id) }
        }
        // Cases that may be shown as the same sender or app are not offered again as similar requests.
        let shown = Set([ownID] + samePersonIDs.prefix(3) + sameAppIDs)

        // Only the last 180 days: habits change, and the scan stays cheap.
        let salt = try episodeSalt()
        let terms = EpisodeTerms.encode(title: event.title, body: event.body, salt: salt)
        let since = now.addingTimeInterval(-180 * 86_400)
        // Every request the user sent, whatever opened the input: typed, an accepted offer, a double tap. A case already
        // shown above is not shown twice.
        let similar = try requestEpisodes(since: since, limit: 400)
            .compactMap { e -> (IntentPrecedent, Int)? in
                guard !shown.contains(e.id), let request = e.action, !request.isEmpty else { return nil }
                let points = EpisodeTerms.score(task: request, stored: terms, salt: salt)
                guard points >= minPoints else { return nil }
                return (IntentPrecedent(relation: .similarRequest, outcome: e.outcome, request: request, date: e.createdAt), points)
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.date > $1.0.date }
            .map(\.0)

        let picked = Array(samePerson.prefix(3)) + Array(similar.prefix(2))
        return Array((picked + sameApp).prefix(limit))
    }

    /// Up to `limit` earlier double taps on `app`'s screen that the user answered (sent a task, or closed the
    /// suggestion), newest first, within `contextRetention`.
    public func screenHistory(app: String, limit: Int = 3, now: Date = Date()) throws -> [IntentPrecedent] {
        guard limit > 0, !app.isEmpty else { return [] }
        return try precedents(app: app, sender: "", origin: "screen", limit: limit)
            .filter { $0.createdAt >= now.addingTimeInterval(-Self.contextRetention) }
            .map { IntentPrecedent(relation: .sameScreen, outcome: $0.outcome, offered: $0.intent.flatMap { NotificationIntent.Kind(rawValue: $0) },
                                   request: $0.action, context: $0.context, date: $0.createdAt) }
    }

    /// The help kind in a verdict like `offer: reply` (written by `NotificationWatcher.recordIntent`).
    static func offeredKind(_ verdict: String?) -> NotificationIntent.Kind? {
        guard let verdict, verdict.hasPrefix("offer: ") else { return nil }
        let word = verdict.dropFirst("offer: ".count).prefix { $0.isLetter }.lowercased()
        return NotificationIntent.Kind.allCases.first { $0.rawValue.lowercased() == word && $0 != .other }
    }

    // MARK: History consent

    /// Whether the intent recognizer may see history. Unset: on for a local model, off for a hosted one (which would
    /// receive the history with every notification).
    public func notificationHistoryEnabled(modelIsLocal: Bool) -> Bool {
        switch (try? metaString("notifications.history")) ?? nil {
        case "1": return true
        case "0": return false
        default: return modelIsLocal
        }
    }
    public func setNotificationHistory(_ on: Bool) throws { try setMetaString("notifications.history", on ? "1" : "0") }
}
