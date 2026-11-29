import XCTest
@testable import OffloadCore

/// History shown to the intent recognizer: selected and ordered by relevance, with the context each case was decided on
/// while it is kept.
final class IntentHistoryTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    override func setUp() async throws { store = try T.store() }

    /// Logs a notification episode and resolves it with `outcome`, as the watcher and the app do.
    @discardableResult
    func logged(_ title: String, _ body: String, app: String = "com.test.chat", minutesAgo: Double, outcome: EpisodeOutcome,
                verdict: String = "offer: reply", asked: String? = nil) throws -> NotificationEvent {
        let e = NotificationEvent(date: now.addingTimeInterval(-minutesAgo * 60), app: app, title: title, body: body)
        try store.recordEpisode(Episode(id: "notification:" + e.id, createdAt: e.date, origin: "notification", app: app,
                                        sender: try store.senderKey(title), proposed: verdict), titleAndBody: (title, body))
        if outcome != .pending { try store.resolveEpisode(id: "notification:" + e.id, outcome: outcome, at: e.date, action: asked) }
        return e
    }

    func testSamePersonComesFirstThenSimilarRequestsThenTheApp() throws {
        try logged("Priya Shah", "Can we move the Orion call?", minutesAgo: 300, outcome: .accepted, asked: "reply briefly in English that Thursday works")
        try logged("Priya Shah", "lol", minutesAgo: 200, outcome: .dismissed, verdict: "offer: other")
        try logged("Deals Daily", "50% off", minutesAgo: 100, outcome: .dismissed, verdict: "offer: other")
        try logged("Priya Shah", "still waiting", minutesAgo: 50, outcome: .pending)
        try store.recordInstruction("Draft the Orion term sheet reply for Priya", surface: "offload.assistant", at: now.addingTimeInterval(-3_600))
        try store.recordInstruction("Book a dentist appointment", surface: "offload.assistant", at: now.addingTimeInterval(-3_600))

        let new = NotificationEvent(date: now, app: "com.test.chat", title: "Priya Shah", body: "Can you confirm the Orion term sheet by Friday?")
        let history = try store.intentHistory(for: new, now: now)
        XCTAssertEqual(history.map(\.relation), [.samePerson, .samePerson, .similarRequest, .sameApp])
        XCTAssertEqual(history[0].outcome, .dismissed, "newest first within the same person")
        XCTAssertEqual(history[1].outcome, .accepted)
        XCTAssertEqual(history[1].offered, .reply)
        XCTAssertEqual(history[1].request, "reply briefly in English that Thursday works")
        XCTAssertNil(history[0].offered, "\"other\" says nothing about what was offered")
        XCTAssertEqual(history[2].request, "Draft the Orion term sheet reply for Priya", "it shares the sender's name and the subject")
        XCTAssertFalse(history.contains { $0.outcome == .pending }, "an unanswered case says nothing")
        XCTAssertFalse(history.contains { $0.request == "Book a dentist appointment" }, "an unrelated request is not shown")
    }

    func testNothingRelevantMeansNoHistory() throws {
        try logged("Mom", "Dinner Sunday?", app: "com.other.app", minutesAgo: 60, outcome: .accepted)
        try store.recordInstruction("Summarise my week", surface: "offload.assistant", at: now)
        let new = NotificationEvent(date: now, app: "com.test.chat", title: "Priya Shah", body: "Can you confirm the term sheet?")
        XCTAssertEqual(try store.intentHistory(for: new, now: now), [], "another app, an unrelated request: the prompt stays as it was")
    }

    func testTheLimitHolds() throws {
        for i in 0..<8 { try logged("Priya Shah", "message \(i)", minutesAgo: Double(100 - i), outcome: .dismissed) }
        let new = NotificationEvent(date: now, app: "com.test.chat", title: "Priya Shah", body: "hi")
        XCTAssertEqual(try store.intentHistory(for: new, limit: 4, now: now).count, 3, "at most three cases about the same person, and no one else wrote")
        XCTAssertEqual(try store.intentHistory(for: new, limit: 2, now: now).count, 2)
    }

    func testTheSettingFollowsWhereTheModelRunsUntilTheUserChooses() throws {
        XCTAssertTrue(store.notificationHistoryEnabled(modelIsLocal: true))
        XCTAssertFalse(store.notificationHistoryEnabled(modelIsLocal: false), "a provider's model does not get the history by default")
        try store.setNotificationHistory(true)
        XCTAssertTrue(store.notificationHistoryEnabled(modelIsLocal: false))
        try store.setNotificationHistory(false)
        XCTAssertFalse(store.notificationHistoryEnabled(modelIsLocal: true))
    }

    func testSimilarRequestsComeFromEveryWayTheUserAsked() throws {
        // An accepted offer from someone else in another app, and a double tap: both hold a request the user sent.
        try logged("Ops Bot", "deploy done", app: "com.test.work", minutesAgo: 300, outcome: .accepted, asked: "tell Priya the Orion deck is ready")
        try store.recordEpisode(Episode(id: "screen:1", createdAt: now.addingTimeInterval(-200 * 60), origin: "screen", app: "com.apple.mail",
                                        outcome: .selfTask, action: "draft the Orion reply to Priya"))
        let new = NotificationEvent(date: now, app: "com.test.chat", title: "Priya Shah", body: "Is the Orion deck ready?")
        let requests = try store.intentHistory(for: new, now: now).filter { $0.relation == .similarRequest }.compactMap(\.request)
        XCTAssertEqual(Set(requests), ["tell Priya the Orion deck is ready", "draft the Orion reply to Priya"])
    }

    func testASameSenderCaseIsNotRepeatedAsASimilarRequest() throws {
        try logged("Priya Shah", "Orion deck?", minutesAgo: 60, outcome: .accepted, asked: "tell Priya the Orion deck is ready")
        let new = NotificationEvent(date: now, app: "com.test.chat", title: "Priya Shah", body: "Is the Orion deck ready?")
        XCTAssertEqual(try store.intentHistory(for: new, now: now).map(\.relation), [.samePerson])
    }

    func testACaseCarriesWhatTheNotificationSaid() throws {
        let e = NotificationEvent(date: now.addingTimeInterval(-3_600), app: "com.test.chat", title: "Priya Shah", body: "Can we move the Orion call?")
        try store.recordEpisode(Episode(id: "notification:" + e.id, createdAt: e.date, origin: "notification", app: e.app,
                                        sender: try store.senderKey(e.title), proposed: "offer: reply",
                                        context: KnowledgeStore.notificationContext(e)), titleAndBody: (e.title, e.body))
        try store.resolveEpisode(id: "notification:" + e.id, outcome: .accepted, at: e.date, action: "say Thursday works")
        let new = NotificationEvent(date: now, app: "com.test.chat", title: "Priya Shah", body: "Any news?")
        let history = try store.intentHistory(for: new, now: now)
        XCTAssertEqual(history.first?.context, "from: Priya Shah\ntext: Can we move the Orion call?")
        XCTAssertEqual(history.first?.request, "say Thursday works")
    }

    func testContextIsClearedAfterTheRetentionButTheCaseStays() throws {
        let old = now.addingTimeInterval(-KnowledgeStore.contextRetention - 86_400)
        try store.recordEpisode(Episode(id: "screen:old", createdAt: old, origin: "screen", app: "com.test.mail", outcome: .accepted, context: "an old screen"))
        try store.recordEpisode(Episode(id: "screen:new", createdAt: now, origin: "screen", app: "com.test.mail", outcome: .accepted, context: "a new screen"))
        XCTAssertEqual(try store.pruneEpisodeContext(now: now), 1)
        XCTAssertNil(try store.episode(id: "screen:old")?.context)
        XCTAssertEqual(try store.episode(id: "screen:old")?.outcome, .accepted, "only the context goes")
        XCTAssertEqual(try store.episode(id: "screen:new")?.context, "a new screen")
    }

    func testScreenHistoryIsTheSameAppsAnsweredDoubleTaps() throws {
        func screen(_ id: String, app: String = "com.test.mail", minutesAgo: Double, outcome: EpisodeOutcome, origin: String = "screen") throws {
            try store.recordEpisode(Episode(id: id, createdAt: now.addingTimeInterval(-minutesAgo * 60), origin: origin, app: app,
                                            outcome: outcome, action: "reply in Chinese", intent: "reply", context: "screen \(id)"))
        }
        try screen("a", minutesAgo: 30, outcome: .accepted)
        try screen("b", minutesAgo: 20, outcome: .dismissed)
        try screen("c", minutesAgo: 10, outcome: .pending)
        try screen("d", app: "com.test.other", minutesAgo: 5, outcome: .accepted)
        try screen("e", minutesAgo: 1, outcome: .accepted, origin: "notification")
        let history = try store.screenHistory(app: "com.test.mail", now: now)
        XCTAssertEqual(history.map(\.context), ["screen b", "screen a"], "answered, this app, double taps only, newest first")
        XCTAssertEqual(history.map(\.relation), [.sameScreen, .sameScreen])
        XCTAssertEqual(history.last?.offered, .reply)
        XCTAssertEqual(try store.screenHistory(app: "", now: now), [])
    }

    func testTheVerdictNamesWhatWasOffered() {
        XCTAssertEqual(KnowledgeStore.offeredKind("offer: followUp · task kept"), .followUp)
        XCTAssertNil(KnowledgeStore.offeredKind("offer: learned"))
        XCTAssertNil(KnowledgeStore.offeredKind("skip: nothing to help with"))
        XCTAssertNil(KnowledgeStore.offeredKind(nil))
    }
}
