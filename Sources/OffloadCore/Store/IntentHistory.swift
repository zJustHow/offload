import Foundation

/// One earlier case shown to the intent recognizer beside a new notification: what the user did when the same person
/// (or the same app) wrote before, or something they asked the assistant for that is about the same thing.
///
/// Nothing here holds what a notification said: the log never kept it. A case carries what was offered (a kind of
/// help), what the user answered, and what they asked for in their own words (`request`, redacted when it was stored).
public struct IntentPrecedent: Sendable, Equatable {
    public enum Relation: String, Sendable {
        /// A notification from the same sender in the same app.
        case samePerson
        /// A notification from someone else in the same app.
        case sameApp
        /// Something the user asked the assistant for that shares words with the new notification.
        case similarRequest
    }
    public var relation: Relation
    public var outcome: EpisodeOutcome
    /// The kind of help that was offered, when the log says (`reply`, `followUp`…).
    public var offered: NotificationIntent.Kind?
    /// What the user asked the assistant for, in their own words.
    public var request: String?
    public var date: Date

    public init(relation: Relation, outcome: EpisodeOutcome, offered: NotificationIntent.Kind? = nil, request: String? = nil, date: Date) {
        self.relation = relation; self.outcome = outcome; self.offered = offered; self.request = request; self.date = date
    }
}

extension KnowledgeStore {
    /// The few earlier cases worth showing beside `event`, most telling first, or none.
    ///
    /// The lookup is selective, after IntPro (arXiv 2603.03325): most notifications are clear on their own, and a small
    /// model reads a short prompt better than a long one, so history is added only where there is some that bears on
    /// this notification. Same person comes first (what they did about this sender is the best evidence), then requests
    /// that share words with it (a shared name counts double, and it takes `minPoints`), then the same app. Cases still
    /// pending say nothing and are left out.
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

        // What the user asked for by hand, scored against the new notification's words. Only recent requests are read:
        // habits change, and the scan stays cheap.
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

    /// The kind of help a notification's verdict (`offer: reply`, written by `NotificationWatcher.recordIntent`) names.
    static func offeredKind(_ verdict: String?) -> NotificationIntent.Kind? {
        guard let verdict, verdict.hasPrefix("offer: ") else { return nil }
        let word = verdict.dropFirst("offer: ".count).prefix { $0.isLetter }.lowercased()
        return NotificationIntent.Kind.allCases.first { $0.rawValue.lowercased() == word && $0 != .other }
    }

    // MARK: Whether history may be used

    /// Whether the intent recognizer may see the user's history. Unset, it follows where the model runs: on for a
    /// model on this Mac, off for one at a provider, since the history would go there with each notification.
    public func notificationHistoryEnabled(modelIsLocal: Bool) -> Bool {
        switch (try? metaString("notifications.history")) ?? nil {
        case "1": return true
        case "0": return false
        default: return modelIsLocal
        }
    }
    public func setNotificationHistory(_ on: Bool) throws { try setMetaString("notifications.history", on ? "1" : "0") }
}
