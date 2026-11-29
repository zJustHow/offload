import XCTest
@testable import OffloadCore

/// The history the intent recognizer may be shown: chosen selectively, never holding what a notification said.
final class IntentHistoryTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    override func setUp() async throws { store = try T.store() }

    /// A notification the log has seen, answered with `outcome`, the way the watcher and the app write it.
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

    func testTheVerdictNamesWhatWasOffered() {
        XCTAssertEqual(KnowledgeStore.offeredKind("offer: followUp · task kept"), .followUp)
        XCTAssertNil(KnowledgeStore.offeredKind("offer: learned"))
        XCTAssertNil(KnowledgeStore.offeredKind("skip: nothing to help with"))
        XCTAssertNil(KnowledgeStore.offeredKind(nil))
    }
}
