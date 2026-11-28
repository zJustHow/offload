import XCTest
@testable import OffloadCore

final class ReplyDetectionTests: XCTestCase {
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    let messages = "com.apple.MobileSMS"
    var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-rd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: Identity

    func testIdentityFormsSplitThreadIDsAndNormalisePhoneNumbers() {
        let forms = ConversationIdentity.forms("iMessage;-;+8613800138000")
        XCTAssertTrue(forms.contains("+8613800138000"))
        XCTAssertTrue(forms.contains("tel:3800138000"))
        XCTAssertFalse(forms.contains("imessage"), "the service name says nothing about who")
        XCTAssertFalse(forms.contains("-"))
        XCTAssertTrue(ConversationIdentity.forms("iMessage;+;chat123456789").contains("chat123456789"))
        XCTAssertTrue(ConversationIdentity.forms("10010").contains("tel:10010"))
        XCTAssertEqual(ConversationIdentity.forms("  "), [])
    }

    func testTheSamePersonMeetsInDifferentFormsAndStrangersDoNot() {
        XCTAssertTrue(ConversationIdentity.overlap(["+86 138-0013-8000"], ["13800138000"]))
        XCTAssertTrue(ConversationIdentity.overlap(["iMessage;-;+15551234567"], ["+1 (555) 123-4567"]))
        XCTAssertTrue(ConversationIdentity.overlap(["Alice@Example.com"], ["alice@example.com"]))
        XCTAssertTrue(ConversationIdentity.overlap(["Orion team"], ["orion team"]))
        XCTAssertFalse(ConversationIdentity.overlap(["+15551234567"], ["+15557654321"]))
        XCTAssertFalse(ConversationIdentity.overlap(["me"], ["me"]), "names that short are not evidence of anything")
        XCTAssertFalse(ConversationIdentity.overlap([], ["+15551234567"]))
    }

    func testAShapeKeepsTheFormatAndDropsTheContent() {
        XCTAssertEqual(ConversationIdentity.shape("iMessage;-;+8610010"), "aaaaaaaa;-;+9999999")
        XCTAssertEqual(ConversationIdentity.shape("Priya Shah"), "aaaaa aaaa")
        XCTAssertFalse(ConversationIdentity.shape("alice@example.com").contains("alice"))
    }

    // MARK: Resolving

    private func notification(_ store: KnowledgeStore, id: String, app: String? = nil, at minutes: Double = 0, links: [String]) throws {
        try store.recordEpisode(
            Episode(id: id, createdAt: base.addingTimeInterval(minutes * 60), origin: "notification", app: app ?? messages, sender: try store.senderKey("Priya"), proposed: "digest"),
            links: links)
    }
    private func reply(_ minutes: Double, to identities: [String]) -> SentMessage { SentMessage(date: base.addingTimeInterval(minutes * 60), identities: identities) }
    private let priya = ["iMessage;-;+8613800138000", "+8613800138000"]

    func testAReplyToTheSameConversationClosesTheNotificationAsHandledManually() throws {
        let store = try T.store()
        try notification(store, id: "n1", links: ["iMessage;-;+8613800138000", "Priya"])
        let closed = try store.resolveHandledManually(apps: [messages], sent: [reply(5, to: priya)], now: base.addingTimeInterval(600))
        XCTAssertEqual(closed, ["n1"])
        let e = try XCTUnwrap(try store.episode(id: "n1"))
        XCTAssertEqual(e.outcome, .handledManually)
        XCTAssertEqual(e.action, "replied")
        XCTAssertEqual(e.outcomeAt, base.addingTimeInterval(300), "when the user wrote back, not when it was noticed")
    }

    func testRepliesElsewhereBeforeTheNotificationOrMuchLaterDoNotCount() throws {
        let store = try T.store()
        try notification(store, id: "n1", at: 10, links: ["iMessage;-;+8613800138000"])
        let sent = [
            reply(20, to: ["iMessage;-;+15557654321"]),                       // someone else
            reply(5, to: priya),                                              // before the notification
            reply(10 + 7 * 60, to: priya),                                    // seven hours later
        ]
        XCTAssertEqual(try store.resolveHandledManually(apps: [messages], sent: sent, now: base.addingTimeInterval(8 * 3_600)), [])
        XCTAssertEqual(try store.episode(id: "n1")?.outcome, .pending)
    }

    func testOnlyOpenNotificationsOfTheRightAppAreTouched() throws {
        let store = try T.store()
        try notification(store, id: "mine", links: ["+8613800138000"])
        try notification(store, id: "other-app", app: "com.other.chat", links: ["+8613800138000"])
        try notification(store, id: "closed", links: ["+8613800138000"])
        try store.resolveEpisode(id: "closed", outcome: .dismissed, at: base)
        let closed = try store.resolveHandledManually(apps: [messages], sent: [reply(5, to: priya)], now: base.addingTimeInterval(600))
        XCTAssertEqual(closed, ["mine"])
        XCTAssertEqual(try store.episode(id: "other-app")?.outcome, .pending)
        XCTAssertEqual(try store.episode(id: "closed")?.outcome, .dismissed, "an answer already given is never undone")
    }

    func testOneReplyToABurstCountsOnceOnTheLatestAndTheEarlierOnesAreSetAside() throws {
        let store = try T.store()
        for i in 0..<5 { try notification(store, id: "n\(i)", at: Double(i), links: ["+8613800138000"]) }
        let closed = try store.resolveHandledManually(apps: [messages], sent: [reply(10, to: priya)], now: base.addingTimeInterval(1_200))
        XCTAssertEqual(closed, ["n4"])
        XCTAssertEqual(try store.episode(id: "n4")?.outcome, .handledManually)
        for i in 0..<4 { XCTAssertEqual(try store.episode(id: "n\(i)")?.outcome, .superseded, "n\(i)") }
        let estimate = try store.preferenceModel(now: base.addingTimeInterval(1_200)).estimate(app: messages)
        XCTAssertEqual(estimate.evidence, 1, accuracy: 0.01, "five notifications, one answer: one case")
    }

    func testRepliesAtDifferentTimesAnswerTheirOwnNotifications() throws {
        let store = try T.store()
        try notification(store, id: "a", at: 0, links: ["+8613800138000"])
        try notification(store, id: "b", at: 30, links: ["+8613800138000"])
        let closed = try store.resolveHandledManually(apps: [messages], sent: [reply(5, to: priya), reply(35, to: priya)], now: base.addingTimeInterval(3_600))
        XCTAssertEqual(Set(closed), ["a", "b"])
        XCTAssertEqual(try store.episode(id: "a")?.outcome, .handledManually)
    }

    func testAnsweredNotificationsRaiseTheEstimateForThatSender() throws {
        let store = try T.store()
        let sender = try store.senderKey("Priya")
        for i in 0..<8 { try notification(store, id: "n\(i)", at: Double(i * 20), links: ["+8613800138000"]) }
        let later = base.addingTimeInterval(150 * 60)
        let closed = try store.resolveHandledManually(apps: [messages], sent: (0..<8).map { reply(Double($0 * 20 + 5), to: priya) }, window: 3 * 3_600, now: later)
        XCTAssertEqual(closed.count, 8)
        let estimate = try store.preferenceModel(now: later).estimate(app: messages, sender: sender)
        XCTAssertGreaterThan(estimate.probability, 0.6, estimate.summary)
        // The same notifications left to expire would have counted against her.
        let other = try T.store()
        for i in 0..<8 { try notification(other, id: "n\(i)", at: Double(i * 20), links: ["+8613800138000"]) }
        try other.closeStaleEpisodes(origin: "notification", olderThan: base.addingTimeInterval(9 * 3_600), at: base.addingTimeInterval(9 * 3_600))
        let ignored = try other.preferenceModel(now: base.addingTimeInterval(10 * 3_600)).estimate(app: messages, sender: try other.senderKey("Priya"))
        XCTAssertLessThan(ignored.probability, 0.3, ignored.summary)
    }

    func testNoNameOrNumberIsKeptOnlySaltedHashes() throws {
        let store = try T.store()
        try notification(store, id: "n1", links: ["iMessage;-;+8613800138000", "Priya Shah", "alice@example.com"])
        let links = try XCTUnwrap(try store.db.scalarText("SELECT links FROM episodes WHERE id = 'n1'"))
        XCTAssertFalse(links.isEmpty)
        for secret in ["8613800138000", "priya", "Priya", "alice", "example", "iMessage"] { XCTAssertFalse(links.contains(secret), secret) }
        // The hashes are the same each time, so they can be compared later: one number in two spellings shares exactly its phone form.
        XCTAssertEqual(try store.linkKeys(["+8613800138000"]), try store.linkKeys(["+8613800138000"]))
        XCTAssertEqual(Set(try store.linkKeys(["+8613800138000"])).intersection(try store.linkKeys(["13800138000"])).count, 1)
    }

    func testAnEpisodesTableFromBeforeThisColumnExistedIsUpgraded() throws {
        let db = try Database.inMemory()
        _ = try KnowledgeStore(db: db)
        try db.exec("ALTER TABLE episodes DROP COLUMN links")
        XCTAssertFalse(try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("links"))
        let store = try KnowledgeStore(db: db)
        XCTAssertTrue(try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("links"))
        try notification(store, id: "n1", links: ["+8613800138000"])
        XCTAssertEqual(try store.resolveHandledManually(apps: [messages], sent: [reply(5, to: priya)], now: base.addingTimeInterval(600)), ["n1"])
    }

    // MARK: Messages database

    private func chatDB(handleJoin: Bool = true) throws -> (db: Database, url: URL) {
        let url = dir.appendingPathComponent("chat.db")
        let db = try Database(path: url.path)
        try db.exec(
            """
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, guid TEXT, display_name TEXT, chat_identifier TEXT, style INTEGER);
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, text TEXT, attributedBody BLOB, is_from_me INTEGER, date INTEGER, handle_id INTEGER,
                                 associated_message_type INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            \(handleJoin ? "CREATE TABLE chat_handle_join(chat_id INTEGER, handle_id INTEGER);" : "")
            INSERT INTO handle VALUES(1, '+8613800138000'), (2, 'alice@example.com'), (3, 'bob@example.com');
            INSERT INTO chat VALUES(1, 'iMessage;-;+8613800138000', '', '+8613800138000', 45), (2, 'iMessage;+;chat777', 'Orion team', 'chat777', 43);
            """)
        if handleJoin { try db.exec("INSERT INTO chat_handle_join VALUES(1, 1), (2, 2), (2, 3);") }
        return (db, url)
    }

    private func message(_ db: Database, chat: Int64, mine: Bool = true, minutes: Double, text: String = "SECRET", item: Int = 0, associated: Int = 0) throws {
        let ns = Int64(base.addingTimeInterval(minutes * 60).timeIntervalSinceReferenceDate * 1_000_000_000)
        try db.run("INSERT INTO message(text, is_from_me, date, associated_message_type, item_type) VALUES(?, ?, ?, ?, ?)",
                   [.text(text), .bool(mine), .int(ns), .int(associated), .int(item)])
        try db.run("INSERT INTO chat_message_join VALUES(?, ?)", [.int(chat), .int(db.lastInsertRowID)])
    }

    func testTheMessagesReaderReturnsWhenAndWhereNeverWhat() throws {
        let (db, url) = try chatDB()
        try message(db, chat: 1, minutes: 1)                                  // before the window
        try message(db, chat: 1, minutes: 10, text: "SECRET-ONE")
        try message(db, chat: 1, mine: false, minutes: 11, text: "SECRET-IN")   // theirs
        try message(db, chat: 2, minutes: 12, text: "SECRET-GROUP")
        try message(db, chat: 1, minutes: 13, item: 1)                        // a chat event, not a message
        try message(db, chat: 1, minutes: 14, associated: 2000)               // a reaction counts as answering
        let sent = try IMessageSentReader(databaseURL: url).sent(since: base.addingTimeInterval(5 * 60))
        XCTAssertEqual(sent.map(\.date), [10, 12, 14].map { base.addingTimeInterval(Double($0) * 60) })
        XCTAssertTrue(sent[0].identities.contains("iMessage;-;+8613800138000"))
        XCTAssertTrue(sent[0].identities.contains("+8613800138000"), "a one-to-one chat is tied to the other person")
        XCTAssertTrue(sent[1].identities.contains("Orion team"))
        XCTAssertFalse(sent[1].identities.contains("alice@example.com"), "answering a group is not answering each member")
        XCTAssertFalse(String(describing: sent).contains("SECRET"))
    }

    func testTheMessagesReaderWorksWithoutTheHandleTable() throws {
        let (db, url) = try chatDB(handleJoin: false)
        try message(db, chat: 1, minutes: 10)
        let sent = try IMessageSentReader(databaseURL: url).sent(since: base)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].identities.contains("iMessage;-;+8613800138000"))
    }

    func testTheMessagesReaderReportsAnUnreadableDatabaseAsAnError() {
        XCTAssertThrowsError(try IMessageSentReader(databaseURL: dir.appendingPathComponent("nope")).sent(since: base))
    }

    // MARK: Check

    func testTheCheckSaysHowEachNotificationWasTiedAndWhetherYouWroteBack() throws {
        struct Fake: SentMessageSource {
            var apps: Set<String> { ["com.apple.MobileSMS"] }
            var all: [SentMessage]
            func sent(since date: Date) throws -> [SentMessage] { all.filter { $0.date > date } }
            func signature() -> String? { nil }
        }
        let source = Fake(all: [
            SentMessage(date: base.addingTimeInterval(600), identities: ["iMessage;-;+8613800138000", "+8613800138000"]),
            SentMessage(date: base.addingTimeInterval(700), identities: ["iMessage;+;chat777", "Orion team"]),
        ])
        let events = [
            NotificationEvent(date: base, app: messages, title: "Priya", body: "x", thread: "iMessage;-;+8613800138000"),                          // by thread, answered
            NotificationEvent(date: base, app: messages, title: "Priya", body: "x", people: ["+86 138 0013 8000"]),                                 // by person
            NotificationEvent(date: base, app: messages, title: "Orion team", body: "x"),                                                           // by title
            NotificationEvent(date: base, app: messages, title: "Stranger", body: "x", thread: "iMessage;-;+15550000000"),                          // not tied
            NotificationEvent(date: base, app: "com.other", title: "Priya", body: "x"),                                                             // another app
        ]
        let check = try ReplyCheck.run(events, source: source, now: base.addingTimeInterval(3_600))
        XCTAssertEqual(check.items.count, 4, "only the source's own app")
        XCTAssertEqual(check.items.map(\.via), [["thread"], ["person"], ["title"], []])
        XCTAssertEqual(check.items.map { $0.repliedAfter.map(Int.init) }, [600, 600, 700, nil])
        XCTAssertEqual(check.items.map { $0.latestWrite.map(Int.init) }, [600, 600, 700, nil], "the latest message there, however long after")
        XCTAssertEqual(check.conversations.count, 2)
    }

    func testTheCheckShowsAMessageYouWroteBeforeTheNotificationAsEarlierNotAsAReply() throws {
        struct Fake: SentMessageSource {
            var apps: Set<String> { ["com.apple.MobileSMS"] }
            var base: Date
            func sent(since date: Date) throws -> [SentMessage] { [SentMessage(date: base.addingTimeInterval(-3 * 3_600), identities: ["SMS;-;10010", "10010"])] }
            func signature() -> String? { nil }
        }
        let n = NotificationEvent(date: base, app: messages, title: "10010", body: "x", thread: "SMS;-;10010")
        let item = try XCTUnwrap(try ReplyCheck.run([n], source: Fake(base: base), now: base).items.first)
        XCTAssertNil(item.repliedAfter)
        XCTAssertEqual(item.latestWrite, -3 * 3_600)
    }

    func testTheCheckTiesANotificationToAConversationYouHaveNeverWrittenIn() throws {
        struct Fake: SentMessageSource {
            var apps: Set<String> { ["com.apple.MobileSMS"] }
            func sent(since date: Date) throws -> [SentMessage] { [] }
            func signature() -> String? { nil }
            func conversations() throws -> [[String]] { [["SMS;-;10010", "10010", "10010"], ["iMessage;+;chat777", "chat777", "Orion team"]] }
        }
        let events = [
            NotificationEvent(date: base, app: messages, title: "10010", body: "x", thread: "SMS;-;10010", people: ["10010"]),
            NotificationEvent(date: base, app: messages, title: "Unknown", body: "x", thread: "SMS;-;10086"),
        ]
        let check = try ReplyCheck.run(events, source: Fake(), now: base)
        XCTAssertEqual(check.items.map(\.via), [["thread", "person", "title"], []], "a one-way sender is still found: tying does not need a reply")
        XCTAssertEqual(check.items.map(\.repliedAfter), [nil, nil])
        XCTAssertEqual(check.conversations.count, 2)
    }

    func testTheMessagesReaderListsConversationsWithoutTheirMessages() throws {
        let (db, url) = try chatDB()
        try message(db, chat: 1, minutes: 10, text: "SECRET-ONE")
        let conversations = try IMessageSentReader(databaseURL: url).conversations()
        XCTAssertEqual(conversations.count, 2)
        XCTAssertTrue(conversations.contains { $0.contains("+8613800138000") && $0.contains("iMessage;-;+8613800138000") })
        let group = try XCTUnwrap(conversations.first { $0.contains("Orion team") })
        XCTAssertFalse(group.contains("alice@example.com"))
        XCTAssertFalse(String(describing: conversations).contains("SECRET"))
    }

    func testTheTraceShowsWhoSentWhatKindAndWhenButNeverTheText() throws {
        let (db, url) = try chatDB()
        try message(db, chat: 1, minutes: 10, text: "SECRET-MINE")
        try message(db, chat: 1, mine: false, minutes: 11, text: "SECRET-THEIRS")
        try message(db, chat: 2, minutes: 12, text: "SECRET-GROUP")
        let trace = try IMessageSentReader(databaseURL: url).recentMessages(inConversationsMatching: ["iMessage;-;+8613800138000"])
        XCTAssertEqual(trace.conversations, 1, "only the conversation that matches")
        XCTAssertEqual(trace.messages.map(\.fromMe), [false, true], "newest first")
        XCTAssertEqual(trace.messages.first?.date, base.addingTimeInterval(11 * 60))
        XCTAssertFalse(String(describing: trace).contains("SECRET"))
        XCTAssertEqual(try IMessageSentReader(databaseURL: url).recentMessages(inConversationsMatching: ["+15559999999"]).conversations, 0)
    }

    func testLongNumericIdentifiersAreNormalisedLikePhoneNumbers() {
        XCTAssertTrue(ConversationIdentity.forms("SMS;-;1069001234567890").contains { $0.hasPrefix("tel:") })
        XCTAssertTrue(ConversationIdentity.overlap(["SMS;-;1069001234567890"], ["+1069001234567890"]))
    }
}
