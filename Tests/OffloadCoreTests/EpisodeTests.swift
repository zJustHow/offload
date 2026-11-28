import XCTest
@testable import OffloadCore

final class EpisodeTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws { store = try T.store() }

    private func episode(
        _ id: String, app: String = "com.test.chat", sender: String = "", outcome: EpisodeOutcome,
        daysAgo: Double = 0, origin: String = "notification"
    ) -> Episode {
        let date = now.addingTimeInterval(-daysAgo * 86_400)
        return Episode(id: id, createdAt: date, origin: origin, app: app, sender: sender, outcome: outcome, outcomeAt: date)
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
        XCTAssertFalse(try store.resolveEpisode(id: "a", outcome: .expired, at: now, onlyIfPending: true))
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
        let dump = try store.db.query("SELECT group_concat(id||proposed||sender||thread||COALESCE(action,'')||terms, ' ') FROM episodes") { $0.text(0) }.joined()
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

    func testAnEditedDraftIsAcceptedAndOnlyTheEditedTextIsKept() throws {
        let edited = card("Edited"), same = card("Same"), plain = card("Plain")
        try store.replaceReadyCards([edited, same, plain], now: now)
        try store.setCardStatus(id: edited.id, status: "done", finalText: "Confirmed. Sending the signed copy tomorrow morning.", now: now)
        try store.setCardStatus(id: same.id, status: "done", finalText: "  Hi, confirming the term sheet.  ", now: now)   // the prepared text: no edit
        try store.setCardStatus(id: plain.id, status: "done", now: now)
        let e = try XCTUnwrap(store.episode(id: "card:" + edited.id))
        XCTAssertEqual(e.outcome, .accepted, "there is no separate outcome for an edit")
        XCTAssertEqual(e.action, "Confirmed. Sending the signed copy tomorrow morning.")
        for other in [same, plain] {
            let unedited = try XCTUnwrap(store.episode(id: "card:" + other.id))
            XCTAssertEqual(unedited.outcome, .accepted)
            XCTAssertNil(unedited.action, "nothing was changed, so there is nothing to keep: the card holds the draft")
        }
        let everything = try store.db.query("SELECT group_concat(COALESCE(proposed,'')||COALESCE(action,'')||sender||terms, ' ') FROM episodes") { $0.text(0) }.joined()
        XCTAssertFalse(everything.contains("confirming the term sheet"), "the draft before the edit is not kept")
    }

    func testAnEditedDraftWithNothingLeftIsJustAccepted() throws {
        let a = card("A")
        try store.replaceReadyCards([a], now: now)
        try store.setCardStatus(id: a.id, status: "done", finalText: "   ", now: now)
        let e = try XCTUnwrap(store.episode(id: "card:" + a.id))
        XCTAssertEqual(e.outcome, .accepted)
        XCTAssertNil(e.action)
    }

    func testACardThatLeavesTheDeckUnansweredIsClosedAsExpired() throws {
        let a = card("A"), b = card("B")
        try store.replaceReadyCards([a, b], now: now)
        try store.setCardStatus(id: b.id, status: "dismissed", now: now)
        try store.replaceReadyCards([card("Tomorrow's")], now: now.addingTimeInterval(86_400))
        let e = try XCTUnwrap(store.episode(id: "card:" + a.id))
        XCTAssertEqual(e.outcome, .expired)
        XCTAssertEqual(e.outcomeAt, now.addingTimeInterval(86_400))
        XCTAssertEqual(try store.episode(id: "card:" + b.id)?.outcome, .dismissed, "an answer is never overwritten by the expiry")
    }

    func testALogFromWhenSuggestionsWereTrackedAsSeenIsUpgraded() throws {
        let db = try Database.inMemory()
        try db.exec(
            """
            CREATE TABLE episodes(id TEXT PRIMARY KEY, created_at REAL NOT NULL, origin TEXT NOT NULL, app TEXT NOT NULL,
                sender TEXT NOT NULL DEFAULT '', thread TEXT NOT NULL DEFAULT '', kind TEXT NOT NULL DEFAULT '', proposed TEXT,
                shown INTEGER NOT NULL DEFAULT 0, outcome TEXT NOT NULL DEFAULT 'pending', outcome_at REAL, action TEXT,
                edit_ratio REAL, score REAL, terms TEXT NOT NULL DEFAULT '', links TEXT NOT NULL DEFAULT '');
            CREATE INDEX episodes_key ON episodes(app, sender, kind);
            INSERT INTO episodes(id, created_at, origin, app, proposed, shown, outcome, kind) VALUES
                ('a', 1700000000, 'card', 'offload.cards', 'A', 1, 'expiredSeen', 'reply'),
                ('b', 1700000000, 'card', 'offload.cards', 'B', 0, 'expiredUnseen', 'reply'),
                ('c', 1700000000, 'card', 'offload.cards', 'C', 1, 'accepted', 'reply'),
                ('d', 1700000000, 'card', 'offload.cards', 'D', 1, 'pending', 'reply');
            INSERT INTO episodes(id, created_at, origin, app, proposed, shown, outcome, kind, action, edit_ratio) VALUES
                ('e', 1700000000, 'card', 'offload.cards', 'E', 1, 'edited', 'reply', 'What I sent', 0.6);
            INSERT INTO episodes(id, created_at, origin, app, proposed, shown, outcome, links) VALUES
                ('f', 1700000000, 'notification', 'com.test.chat', 'digest', 0, 'handledManually', 'abc def'),
                ('g', 1700000000, 'notification', 'com.test.chat', 'digest', 0, 'superseded', 'abc'),
                ('h', 1700000000, 'notification', 'com.test.chat', 'digest', 0, 'nothing', 'abc');
            """)
        let store = try KnowledgeStore(db: db)
        let columns = try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) })
        for gone in ["shown", "kind", "edit_ratio", "links"] { XCTAssertFalse(columns.contains(gone), gone) }
        // What watching for replies had concluded: an answer stays an answer, and a guess goes back to waiting.
        XCTAssertEqual(try ["f", "g", "h"].map { try store.episode(id: $0)?.outcome }, [.accepted, .accepted, .pending])
        XCTAssertEqual(try db.scalarText("SELECT outcome FROM episodes WHERE id = 'h'"), "pending")
        XCTAssertNil(try store.episode(id: "h")?.outcomeAt)
        XCTAssertEqual(try ["a", "b", "c", "d", "e"].map { try store.episode(id: $0)?.outcome }, [.expired, .expired, .accepted, .pending, .accepted])
        XCTAssertEqual(try store.episode(id: "e")?.action, "What I sent", "an edited draft keeps its final text and is now accepted")
        XCTAssertEqual(try db.scalarText("SELECT outcome FROM episodes WHERE id = 'e'"), "accepted")
        XCTAssertEqual(try store.episode(id: "a")?.proposed, "A", "nothing else was lost")
        XCTAssertEqual(try db.query("SELECT outcome FROM episodes WHERE id IN ('a', 'b') ORDER BY id", [], { $0.text(0) }), ["expired", "expired"], "rewritten in the table, not just read that way")
        _ = try KnowledgeStore(db: db)                       // opening it again changes nothing
        XCTAssertEqual(try store.episode(id: "a")?.outcome, .expired)
        // A stray row written in the old words, before the upgrade reached it, is still read as what they became.
        try db.run("INSERT INTO episodes(id, created_at, origin, app, outcome) VALUES('x', 1700000000, 'card', 'offload.cards', 'expiredSeen')")
        try db.run("INSERT INTO episodes(id, created_at, origin, app, outcome) VALUES('y', 1700000000, 'card', 'offload.cards', 'edited')")
        try db.run("INSERT INTO episodes(id, created_at, origin, app, outcome) VALUES('z', 1700000000, 'notification', 'com.test.chat', 'handledManually')")
        XCTAssertEqual(try store.episode(id: "x")?.outcome, .expired)
        XCTAssertEqual(try store.episode(id: "y")?.outcome, .accepted)
        XCTAssertEqual(try store.episode(id: "z")?.outcome, .accepted)
    }

    func testARegeneratedCardKeepsItsPendingEpisode() throws {
        let a = card("A")
        try store.replaceReadyCards([a], now: now)
        try store.replaceReadyCards([a], now: now.addingTimeInterval(3_600))
        let e = try XCTUnwrap(store.episode(id: "card:" + a.id))
        XCTAssertEqual(e.outcome, .pending)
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

    // MARK: Instructions

    func testAnInstructionIsRecordedAsAcceptedInTheUsersOwnWords() throws {
        let id = try XCTUnwrap(try store.recordInstruction("Book a table for four on Friday. Card 4111 1111 1111 1111", surface: "offload.do", at: now))
        let e = try XCTUnwrap(store.episode(id: id))
        XCTAssertEqual(e.origin, "instruction")
        XCTAssertEqual(e.app, "offload.do")
        XCTAssertEqual(e.outcome, .accepted, "nobody proposed it: the user asked")
        XCTAssertEqual(e.outcomeAt, now)
        XCTAssertEqual(e.createdAt, now)
        let action = try XCTUnwrap(e.action)
        XCTAssertTrue(action.hasPrefix("Book a table for four on Friday."))
        XCTAssertFalse(action.contains("4111"), "redacted like everything else kept here")
    }

    func testEveryInstructionIsItsOwnEpisodeAndEmptyOnesAreNotRecorded() throws {
        let a = try store.recordInstruction("Summarise my week", surface: "offload.ask", at: now)
        let b = try store.recordInstruction("Summarise my week", surface: "offload.ask", at: now)
        XCTAssertNotEqual(a, b, "asking twice is two cases")
        XCTAssertNil(try store.recordInstruction("   \n ", surface: "offload.draft"))
        XCTAssertNil(try store.recordInstruction("", surface: "offload.draft"))
        XCTAssertEqual(try store.episodes(origin: "instruction").count, 2)
        XCTAssertEqual(Set(try store.episodes(origin: "instruction").map(\.app)), ["offload.ask"])
    }

    func testWhatTheUserSentIsKeptWholeUpToTheLimit() throws {
        let reply = String(repeating: "word ", count: 300)          // 1,500 characters: a long reply
        try store.recordEpisode(episode("long", outcome: .pending))
        try store.resolveEpisode(id: "long", outcome: .accepted, at: now, action: reply)
        XCTAssertEqual(try store.episode(id: "long")?.action?.count, 1_500)
        let huge = try XCTUnwrap(try store.recordInstruction(String(repeating: "x", count: 5_000), surface: "offload.do", at: now))
        XCTAssertEqual(try store.episode(id: huge)?.action?.count, KnowledgeStore.actionLimit)
    }

    func testInstructionsSayNothingAboutNotifications() throws {
        for i in 0..<10 { _ = try store.recordInstruction("Task \(i) for the assistant", surface: "offload.do", at: now) }
        XCTAssertEqual(try store.precedents(app: "com.test.chat", sender: "").count, 0, "and they are not precedents for one")
        // A task about something that just arrived still marks that notification, not the instruction.
        try notify("Priya Shah", "Orion term sheet needs your confirmation", minutesAgo: 2, id: "n")
        XCTAssertEqual(try store.linkSelfTask("Confirm the Orion term sheet with Priya", at: now), "n")
        XCTAssertEqual(try store.episode(id: "n")?.outcome, .selfTask)
    }

    func testScoresFromTheOldPreferenceModelAreClearedOnceAndNewOnesStay() throws {
        let db = try Database.inMemory()
        _ = try KnowledgeStore(db: db)
        try db.exec("DELETE FROM meta WHERE key = 'episodes.personal-scores'")                       // a log from before the change
        try db.run("INSERT INTO episodes(id, created_at, origin, app, outcome, score) VALUES('old', 1700000000, 'notification', 'com.test.chat', 'accepted', 0.77)")
        let store = try KnowledgeStore(db: db)
        XCTAssertNil(try store.episode(id: "old")?.score, "what the old model estimated is not the new model's estimate")
        try store.setScore(id: "old", 0.42)
        _ = try KnowledgeStore(db: db)                                                              // opened again later
        XCTAssertEqual(try store.episode(id: "old")?.score ?? 0, 0.42, accuracy: 0.0001, "scores written since are kept")
    }

    func testDecisionsLoggedUnderTheOldNameAreRenamed() throws {
        let db = try Database.inMemory()
        _ = try KnowledgeStore(db: db)
        try db.run("INSERT INTO episodes(id, created_at, origin, app, proposed) VALUES('a', 1700000000, 'notification', 'com.test.chat', 'notify_now')")
        try db.run("INSERT INTO episodes(id, created_at, origin, app, proposed) VALUES('b', 1700000000, 'notification', 'com.test.chat', 'ignore')")
        let store = try KnowledgeStore(db: db)
        XCTAssertEqual(try store.episode(id: "a")?.proposed, "intervene")
        XCTAssertEqual(try store.episode(id: "b")?.proposed, "ignore", "the other verdict is untouched")
    }
}
