import XCTest
@testable import OffloadCore

final class EpisodeTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws { store = try T.store() }

    private func episode(
        _ id: String, app: String = "com.test.chat", sender: String = "", kind: String = "", outcome: EpisodeOutcome,
        daysAgo: Double = 0, origin: String = "notification"
    ) -> Episode {
        let date = now.addingTimeInterval(-daysAgo * 86_400)
        return Episode(id: id, createdAt: date, origin: origin, app: app, sender: sender, kind: kind, outcome: outcome, outcomeAt: date)
    }

    // MARK: Log

    func testRecordingTwiceKeepsTheAnswer() throws {
        try store.recordEpisode(episode("a", outcome: .pending))
        try store.resolveEpisode(id: "a", outcome: .dismissed, at: now)
        try store.recordEpisode(episode("a", outcome: .pending))
        XCTAssertEqual(try store.episode(id: "a")?.outcome, .dismissed)
    }

    func testExpiryNeverUndoesAnAnswer() throws {
        try store.recordEpisode(episode("a", outcome: .pending))
        try store.resolveEpisode(id: "a", outcome: .accepted, at: now)
        XCTAssertFalse(try store.resolveEpisode(id: "a", outcome: .expiredSeen, at: now, onlyIfPending: true))
        XCTAssertEqual(try store.episode(id: "a")?.outcome, .accepted)
    }

    func testTextIsRedactedAndCapped() throws {
        var e = episode("a", outcome: .pending)
        e.proposed = "Reply to 4111 1111 1111 1111 " + String(repeating: "x", count: 500)
        try store.recordEpisode(e)
        let stored = try XCTUnwrap(store.episode(id: "a")?.proposed)
        XCTAssertFalse(stored.contains("4111"))
        XCTAssertLessThanOrEqual(stored.count, 200)
    }

    func testSenderKeyIsStableSaltedAndHidesTheName() throws {
        let a = try store.senderKey("Mom"), b = try store.senderKey("  mom ")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, try store.senderKey("Dad"))
        XCTAssertFalse(a.localizedCaseInsensitiveContains("mom"))
        XCTAssertNotEqual(a, Hashing.stableID("sender", "", "mom"), "salted: not derivable from the name alone")
        XCTAssertEqual(try store.senderKey(""), "")
        let other = try T.store()
        XCTAssertNotEqual(a, try other.senderKey("Mom"), "each database has its own salt")
    }

    func testEditedTextIsToldFromAcceptedAndKeepsTheFinalVersion() throws {
        try store.recordEpisode(episode("same", outcome: .pending))
        try store.recordEpisode(episode("changed", outcome: .pending))
        try store.resolveEpisode(id: "same", proposedText: "See you at 7.", finalText: "See you at 7.", at: now)
        try store.resolveEpisode(id: "changed", proposedText: "See you at 7.", finalText: "Running late, start without me!", at: now)
        XCTAssertEqual(try store.episode(id: "same")?.outcome, .accepted)
        let changed = try XCTUnwrap(store.episode(id: "changed"))
        XCTAssertEqual(changed.outcome, .edited)
        XCTAssertEqual(changed.action, "Running late, start without me!")
        XCTAssertGreaterThan(changed.editRatio ?? 0, 0.5)
    }

    func testStaleNotificationsCloseAsNothingButAnsweredOnesStay() throws {
        try store.recordEpisode(episode("old", outcome: .pending, daysAgo: 1))
        try store.recordEpisode(episode("answered", outcome: .pending, daysAgo: 1))
        try store.recordEpisode(episode("fresh", outcome: .pending, daysAgo: 0))
        try store.resolveEpisode(id: "answered", outcome: .handledManually, at: now)
        XCTAssertEqual(try store.closeStaleEpisodes(origin: "notification", olderThan: now.addingTimeInterval(-3_600), at: now), 1)
        XCTAssertEqual(try store.episode(id: "old")?.outcome, .nothing)
        XCTAssertEqual(try store.episode(id: "answered")?.outcome, .handledManually)
        XCTAssertEqual(try store.episode(id: "fresh")?.outcome, .pending)
    }

    // MARK: Self-issued tasks

    private func notify(_ title: String, _ body: String, minutesAgo: Double, id: String) throws {
        var e = episode(id, outcome: .pending); e.createdAt = now.addingTimeInterval(-minutesAgo * 60)
        try store.recordEpisode(e, titleAndBody: (title, body))
    }

    func testATaskAboutANotificationLinksBackToIt() throws {
        try notify("Priya Shah", "Can you send the Orion term sheet before Friday?", minutesAgo: 10, id: "orion")
        try notify("Deals Daily", "50% off headphones today only", minutesAgo: 5, id: "promo")
        let linked = try store.linkSelfTask("Draft a reply to Priya about the Orion term sheet", at: now)
        XCTAssertEqual(linked, "orion")
        let e = try XCTUnwrap(store.episode(id: "orion"))
        XCTAssertEqual(e.outcome, .selfTask)
        XCTAssertEqual(e.action, "Draft a reply to Priya about the Orion term sheet")
        XCTAssertEqual(try store.episode(id: "promo")?.outcome, .pending)
    }

    func testChineseNotificationsLinkThroughTheirNameAndWords() throws {
        try notify("妈妈", "周日晚上回家吃饭吗？", minutesAgo: 5, id: "mom")
        try notify("美团外卖", "您的订单已送达", minutesAgo: 4, id: "food")
        XCTAssertEqual(try store.linkSelfTask("回复妈妈，周日回家吃饭", at: now), "mom")
        XCTAssertEqual(try store.episode(id: "food")?.outcome, .pending)
        XCTAssertEqual(EpisodeTerms.words("Hello Orion, 周日吃饭 12345"), ["orion", "周日", "日吃", "吃饭"], "filler and bare numbers are dropped, Chinese is paired")
    }

    func testAnUnrelatedTaskOrAnOldNotificationDoesNotLink() throws {
        try notify("Priya Shah", "Can you send the Orion term sheet before Friday?", minutesAgo: 10, id: "orion")
        try notify("Mom", "Dinner on Sunday with grandma?", minutesAgo: 120, id: "dinner")
        XCTAssertNil(try store.linkSelfTask("Summarize this week's calendar", at: now), "nothing in common")
        XCTAssertNil(try store.linkSelfTask("Reply to Mom about dinner on Sunday", at: now), "arrived two hours ago, outside the window")
        XCTAssertNil(try store.linkSelfTask("Please reply", at: now), "only filler words in common")
    }

    func testNotificationTextIsNotKept() throws {
        try notify("Priya Shah", "Wire the money to account 12345678 tonight", minutesAgo: 1, id: "n")
        let dump = try store.db.query("SELECT group_concat(id||proposed||sender||thread||kind||COALESCE(action,'')||terms, ' ') FROM episodes") { $0.text(0) }.joined()
        for secret in ["Priya", "Wire", "money", "12345678", "tonight"] { XCTAssertFalse(dump.localizedCaseInsensitiveContains(secret), secret) }
    }

    // MARK: Cards

    private func card(_ title: String, kind: Card.Kind = .reply) -> Card {
        Card(id: Hashing.stableID("c", title), createdAt: now, kind: kind, title: title, why: "w", preparedContent: "Hi, confirming the term sheet.", sources: [], confidence: .medium, status: "ready")
    }

    func testCardsAreLoggedAndAnsweredThroughTheirStatus() throws {
        let a = card("A"), b = card("B"), c = card("C")
        try store.replaceReadyCards([a, b, c], now: now)
        XCTAssertEqual(try store.episodes(origin: "card").count, 3)
        try store.setCardStatus(id: a.id, status: "dismissed", now: now)
        try store.setCardStatus(id: b.id, status: "done", now: now)
        XCTAssertEqual(try store.episode(id: "card:" + a.id)?.outcome, .dismissed)
        XCTAssertEqual(try store.episode(id: "card:" + b.id)?.outcome, .accepted)
        XCTAssertEqual(try store.episode(id: "card:" + c.id)?.outcome, .pending)
    }

    func testAcceptingADraftWithEditsIsRecordedAsEdited() throws {
        let a = card("A")
        try store.replaceReadyCards([a], now: now)
        try store.setCardStatus(id: a.id, status: "done", finalText: "Confirmed. Sending the signed copy tomorrow morning.", now: now)
        let e = try XCTUnwrap(store.episode(id: "card:" + a.id))
        XCTAssertEqual(e.outcome, .edited)
        XCTAssertEqual(e.action, "Confirmed. Sending the signed copy tomorrow morning.")
    }

    func testAnIgnoredCardLeavesATraceOnlyIfItWasSeen() throws {
        let seen = card("Seen"), unseen = card("Unseen")
        try store.replaceReadyCards([seen, unseen], now: now)
        try store.markCardsShown(ids: [seen.id])
        try store.replaceReadyCards([card("Tomorrow's")], now: now.addingTimeInterval(86_400))
        XCTAssertEqual(try store.episode(id: "card:" + seen.id)?.outcome, .expiredSeen)
        XCTAssertEqual(try store.episode(id: "card:" + unseen.id)?.outcome, .expiredUnseen)
        let model = PreferenceModel(episodes: try store.episodes(), now: now)
        let est = model.estimate(origin: "card", app: "offload.cards", kind: "reply")
        XCTAssertEqual(est.evidence, 0.5, accuracy: 0.05, "only the seen one counts, as half a no")
    }

    func testARegeneratedCardKeepsItsPendingEpisode() throws {
        let a = card("A")
        try store.replaceReadyCards([a], now: now)
        try store.markCardsShown(ids: [a.id])
        try store.replaceReadyCards([a], now: now.addingTimeInterval(3_600))
        let e = try XCTUnwrap(store.episode(id: "card:" + a.id))
        XCTAssertEqual(e.outcome, .pending)
        XCTAssertTrue(e.shown)
    }

    func testCardsAnsweredBeforeTheLogExistedAreBackfilledOnce() throws {
        let db = try Database.inMemory()
        try Schema.apply(to: db)
        for (id, status) in [("x", "done"), ("y", "dismissed"), ("z", "ready")] {
            try db.run("INSERT INTO cards(id,created_at,kind,title,payload,status) VALUES(?,?,?,?,?,?)", [.text(id), .double(1_700_000_000), .text("reply"), .text(id), .text("{}"), .text(status)])
        }
        let store = try KnowledgeStore(db: db)
        XCTAssertEqual(try store.episode(id: "card:x")?.outcome, .accepted)
        XCTAssertEqual(try store.episode(id: "card:y")?.outcome, .dismissed)
        XCTAssertNil(try store.episode(id: "card:z"), "an unanswered card is not a label")
        _ = try KnowledgeStore(db: db)
        XCTAssertEqual(try store.episodes(origin: "card").count, 2, "opening again does not repeat it")
    }

    // MARK: Preference model

    func testWithNoHistoryTheEstimateIsThePrior() {
        let est = PreferenceModel(episodes: [], now: now).estimate(app: "com.test.chat", sender: "s")
        XCTAssertEqual(est.probability, 0.35, accuracy: 1e-9)
        XCTAssertEqual(est.level, .prior)
    }

    func testASparseSenderBorrowsFromItsAppAndADenseOneSpeaksForItself() {
        var episodes: [Episode] = []
        for i in 0..<20 { episodes.append(episode("app\(i)", sender: "other\(i)", outcome: .dismissed)) }      // the app: never acted on
        episodes.append(episode("once", sender: "vip", outcome: .selfTask))                                     // one yes
        let appLevel = PreferenceModel(episodes: episodes, now: now).estimate(app: "com.test.chat", sender: "stranger")
        let sparse = PreferenceModel(episodes: episodes, now: now).estimate(app: "com.test.chat", sender: "vip")
        XCTAssertEqual(appLevel.level, .app)
        XCTAssertLessThan(appLevel.probability, 0.1)
        XCTAssertEqual(sparse.level, .sender)
        XCTAssertGreaterThan(sparse.probability, appLevel.probability, "the one unprompted request counts")
        XCTAssertLessThan(sparse.probability, 0.5, "but one case is pulled toward what the app is like, not trusted outright")

        for i in 0..<12 { episodes.append(episode("vip\(i)", sender: "vip", outcome: .accepted)) }
        let dense = PreferenceModel(episodes: episodes, now: now).estimate(app: "com.test.chat", sender: "vip")
        XCTAssertGreaterThan(dense.probability, 0.7)
    }

    func testTopicLevelOutranksSenderLevelWhenItHasHistory() {
        var episodes: [Episode] = []
        for i in 0..<8 { episodes.append(episode("r\(i)", sender: "boss", kind: "reply", outcome: .accepted)) }
        for i in 0..<8 { episodes.append(episode("u\(i)", sender: "boss", kind: "research", outcome: .dismissed)) }
        let m = PreferenceModel(episodes: episodes, now: now)
        let reply = m.estimate(app: "com.test.chat", sender: "boss", kind: "reply")
        let research = m.estimate(app: "com.test.chat", sender: "boss", kind: "research")
        XCTAssertEqual(reply.level, .kind)
        XCTAssertGreaterThan(reply.probability, 0.6)
        XCTAssertLessThan(research.probability, 0.3)
    }

    func testOldAnswersFadeSoAChangedHabitTakesOver() {
        var episodes: [Episode] = []
        for i in 0..<10 { episodes.append(episode("old\(i)", sender: "s", outcome: .dismissed, daysAgo: 300)) }
        for i in 0..<4 { episodes.append(episode("new\(i)", sender: "s", outcome: .accepted, daysAgo: 1)) }
        XCTAssertGreaterThan(PreferenceModel(episodes: episodes, now: now).estimate(app: "com.test.chat", sender: "s").probability, 0.5)
    }

    func testUnlabelledOutcomesAreIgnoredAndSelfTasksOutweighAcceptance() {
        let none = PreferenceModel(episodes: [episode("a", sender: "s", outcome: .pending), episode("b", sender: "s", outcome: .expiredUnseen)], now: now)
        XCTAssertEqual(none.estimate(app: "com.test.chat", sender: "s").level, .prior)
        let task = PreferenceModel(episodes: [episode("a", sender: "s", outcome: .selfTask)], now: now).estimate(app: "com.test.chat", sender: "s")
        let accepted = PreferenceModel(episodes: [episode("a", sender: "s", outcome: .accepted)], now: now).estimate(app: "com.test.chat", sender: "s")
        XCTAssertGreaterThan(task.probability, accepted.probability)
    }

    func testSourcesAreKeptApart() {
        let episodes = (0..<10).map { episode("c\($0)", app: "offload.cards", kind: "reply", outcome: .accepted, origin: "card") }
        let m = PreferenceModel(episodes: episodes, now: now)
        XCTAssertGreaterThan(m.estimate(origin: "card", app: "offload.cards", kind: "reply").probability, 0.6)
        XCTAssertEqual(m.estimate(origin: "notification", app: "com.test.chat").level, .prior, "cards say nothing about notifications")
    }
}
