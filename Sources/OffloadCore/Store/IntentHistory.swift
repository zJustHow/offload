import Foundation

/// An earlier case shown to the intent recognizer beside a new notification. Holds no notification text (the log
/// never stores it): only the help offered, the outcome, and the user's own redacted request.
public struct IntentPrecedent: Sendable, Equatable {
    public enum Relation: String, Sendable {
        case samePerson
        case sameApp
        /// A request to the assistant sharing words with the notification.
        case similarRequest
    }
    public var relation: Relation
    public var outcome: EpisodeOutcome
    public var offered: NotificationIntent.Kind?
    public var request: String?
    public var date: Date

    public init(relation: Relation, outcome: EpisodeOutcome, offered: NotificationIntent.Kind? = nil, request: String? = nil, date: Date) {
        self.relation = relation; self.outcome = outcome; self.offered = offered; self.request = request; self.date = date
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
        for e in try precedents(app: event.app, sender: sender, limit: 12) where e.origin == "notification" && e.id != ownID {
            let p = IntentPrecedent(relation: !sender.isEmpty && e.sender == sender ? .samePerson : .sameApp,
                                    outcome: e.outcome, offered: e.intent.flatMap { NotificationIntent.Kind(rawValue: $0) } ?? Self.offeredKind(e.proposed), request: e.action, date: e.createdAt)
            if p.relation == .samePerson { samePerson.append(p) } else { sameApp.append(p) }
        }

        // Only the last 180 days: habits change, and the scan stays cheap.
        let salt = try episodeSalt()
        let terms = EpisodeTerms.encode(title: event.title, body: event.body, salt: salt)
        let since = now.addingTimeInterval(-180 * 86_400)
        let similar = try episodes(since: since, origin: "instruction", limit: 400)
            .compactMap { e -> (IntentPrecedent, Int)? in
                guard let request = e.action, !request.isEmpty else { return nil }
                let points = EpisodeTerms.score(task: request, stored: terms, salt: salt)
                guard points >= minPoints else { return nil }
                return (IntentPrecedent(relation: .similarRequest, outcome: e.outcome, request: request, date: e.createdAt), points)
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.date > $1.0.date }
            .map(\.0)

        let picked = Array(samePerson.prefix(3)) + Array(similar.prefix(2))
        return Array((picked + sameApp).prefix(limit))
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
