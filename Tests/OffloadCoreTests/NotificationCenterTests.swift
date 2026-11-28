import XCTest
@testable import OffloadCore

/// The fixture follows the layout the reader documents (`app`, `record` with a binary property list in
/// `data`), which `offload notifications probe` showed to be what a real macOS 27.2 database looks
/// like. What these tests pin down is the reader's and the watcher's behaviour against that layout.
final class NotificationCenterTests: XCTestCase {
    var dir: URL!
    var path: URL!
    /// Kept open, like the notification service keeps its own: new rows sit in the write-ahead log.
    var db: Database!
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let chat = "com.test.chat"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-nc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("db")
        db = try Database(path: path.path)
        try db.exec(
            """
            CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier VARCHAR, badge INTEGER);
            CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, uuid BLOB, data BLOB, request_date REAL,
                                 request_last_date REAL, delivered_date REAL, presented Bool, style INTEGER, snooze_fire_date REAL);
            """)
    }

    override func tearDown() async throws {
        db = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixture

    private func appID(_ identifier: String) throws -> Int64 {
        if let id = try db.scalarInt("SELECT app_id FROM app WHERE identifier = ?", [.text(identifier)]) { return id }
        try db.run("INSERT INTO app(identifier, badge) VALUES(?, 0)", [.text(identifier)])
        return db.lastInsertRowID
    }

    /// A notification from the default chat app.
    @discardableResult
    private func add(
        title: String = "Priya Shah", body: String = "Can you confirm the term sheet by Friday?", subtitle: String = "", thread: String = "", minutesAgo: Double = 1,
        people: [String] = []
    ) throws -> Int64 {
        try add(chat, title, body, subtitle: subtitle, thread: thread, minutesAgo: minutesAgo, people: people)
    }

    @discardableResult
    private func add(
        _ app: String, _ title: String, _ body: String,
        subtitle: String = "", thread: String = "", minutesAgo: Double = 1, appInPayload: Bool = true, dateInPayload: Bool = true,
        people: [String] = []
    ) throws -> Int64 {
        var req: [String: Any] = ["titl": title, "body": body]
        if !people.isEmpty { req["peop"] = people }
        if !subtitle.isEmpty { req["subt"] = subtitle }
        if !thread.isEmpty { req["thre"] = thread }
        let date = now.addingTimeInterval(-minutesAgo * 60)
        let uuid = Data(UUID().uuidString.utf8)
        var payload: [String: Any] = ["req": req, "uuid": uuid]
        if appInPayload { payload["app"] = app }
        if dateInPayload { payload["date"] = date.timeIntervalSinceReferenceDate }      // a number, as on a real Mac
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        try db.run(
            "INSERT INTO record(app_id, uuid, data, delivered_date, request_date, presented) VALUES(?, ?, ?, ?, ?, 1)",
            [.int(try appID(app)), .blob(uuid), .blob(data), .double(date.timeIntervalSinceReferenceDate), .double(date.timeIntervalSinceReferenceDate)])
        return db.lastInsertRowID
    }

    private func key(of row: Int64) throws -> String { try XCTUnwrap(try db.scalarText("SELECT hex(uuid) FROM record WHERE rec_id = ?", [.int(row)])) }

    private var reader: NotificationCenterReader { NotificationCenterReader(databaseURL: path) }

    // MARK: Reader

    func testReadsNewNotificationsOldestFirstAndSkipsThoseAlreadySeen() throws {
        let a = try add(title: "Priya Shah", body: "first", subtitle: "Orion", thread: "t1")
        let b = try add("com.test.mail", "Sam", "second")
        let c = try add(body: "third")
        let all = try reader.read()
        XCTAssertEqual(all.items.map(\.rowID), [a, b, c])
        XCTAssertEqual(all.total, 3)
        XCTAssertEqual(all.waiting, 0)
        let first = all.items[0].event
        XCTAssertEqual([first.app, first.title, first.subtitle, first.body, first.thread], ["com.test.chat", "Priya Shah", "Orion", "first", "t1"])
        XCTAssertEqual(all.items[1].event.app, "com.test.mail")

        XCTAssertEqual(try reader.read(excluding: [all.items[0].key]).items.map(\.rowID), [b, c])
        let limited = try reader.read(limit: 1)
        XCTAssertEqual(limited.items.map(\.rowID), [a])
        XCTAssertEqual(limited.waiting, 2)
        XCTAssertEqual(limited.present.count, 3, "what is there is reported whatever the limit")
        let measure = try reader.read(limit: 0)
        XCTAssertTrue(measure.items.isEmpty)
        XCTAssertEqual([measure.waiting, measure.total], [3, 3])
    }

    func testANotificationIsIdentifiedByItsUUIDNotByItsRowNumber() throws {
        let first = try add(body: "before the clear")
        let oldKey = try XCTUnwrap(try reader.read().items.first).key
        try db.run("DELETE FROM record")                 // "Clear All"
        let reused = try add(body: "after the clear")
        XCTAssertEqual(reused, first, "the system hands the lowest free row number to a new notification")
        let batch = try reader.read(excluding: [oldKey])
        XCTAssertEqual(batch.items.map(\.event.body), ["after the clear"], "it is new, though its row number is not")
        XCTAssertNotEqual(batch.items.first?.key, oldKey)
    }

    func testTheAppAndDateFallBackToTheDatabaseColumns() throws {
        let id = try add("com.test.mail", "Sam", "hi", minutesAgo: 5, appInPayload: false, dateInPayload: false)
        let e = try XCTUnwrap(try reader.read().items.first { $0.rowID == id }).event
        XCTAssertEqual(e.app, "com.test.mail", "from the app table")
        XCTAssertEqual(e.date.timeIntervalSince1970, now.addingTimeInterval(-300).timeIntervalSince1970, accuracy: 1, "from delivered_date")
    }

    func testTheDateInThePayloadIsReadAsACoreDataTimestamp() throws {
        let id = try add(minutesAgo: 30)
        let e = try XCTUnwrap(try reader.read().items.first { $0.rowID == id }).event
        XCTAssertEqual(e.date.timeIntervalSince1970, now.addingTimeInterval(-1_800).timeIntervalSince1970, accuracy: 1)
    }

    func testRowsThatCannotBeDecodedAreReportedAndCanBePassedOver() throws {
        let good = try add(body: "fine")
        try db.run("INSERT INTO record(app_id, data) VALUES(1, ?)", [.blob(Data([0xde, 0xad, 0xbe, 0xef]))])
        let bad = db.lastInsertRowID
        let batch = try reader.read()
        XCTAssertEqual(batch.items.map(\.rowID), [good])
        XCTAssertEqual(batch.unreadable, ["r\(bad)"], "no uuid on this row: its number stands in")
        XCTAssertTrue(batch.present.contains("r\(bad)"))
        XCTAssertTrue(try reader.read(excluding: Set(batch.items.map(\.key) + batch.unreadable)).items.isEmpty)
    }

    /// The payload shapes `probe` printed on a real macOS 27.2 Mac (names and types; the values are made up).
    func testDecodesThePayloadShapesSeenOnARealMac() throws {
        func plist(_ value: Any) throws -> Data { try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0) }
        let blob = Data([1, 2, 3])
        let stamp = 800_000_000.0

        // A message: everything the system adds around title, body and thread.
        let message = try XCTUnwrap(NotificationCenterReader.decode(try plist([
            "app": "com.apple.MobileSMS", "date": stamp, "intl": true, "itbh": 1, "itsp": 0, "orig": 1, "srce": blob, "styl": 1, "uuid": blob, "sum": "summary",
            "req": ["body": "Are you free?", "cate": "MessageExtension", "date": stamp, "dest": 7, "durl": "x", "iden": "I", "peop": ["p1"],
                    "soun": ["alt": 0, "tid": "T"], "thre": "chat-1", "titl": "Priya", "uncc": blob, "unct": "x", "usda": blob] as [String: Any],
        ] as [String: Any])))
        XCTAssertEqual([message.app, message.title, message.body, message.thread, message.subtitle], ["com.apple.MobileSMS", "Priya", "Are you free?", "chat-1", ""])
        XCTAssertEqual(message.date, Date(timeIntervalSinceReferenceDate: stamp))
        XCTAssertEqual(message.people, ["p1"], "who the notification says it is about")

        // A title and subtitle with no body.
        let subtitleOnly = try XCTUnwrap(NotificationCenterReader.decode(try plist([
            "app": "com.test.x", "date": stamp, "orig": 1, "srce": blob, "styl": 1, "uuid": blob,
            "req": ["dest": 1, "iden": "I", "subt": "Build finished", "titl": "Xcode"] as [String: Any],
        ] as [String: Any])))
        XCTAssertEqual([subtitleOnly.title, subtitleOnly.subtitle, subtitleOnly.body], ["Xcode", "Build finished", ""])

        // A scheduled one: a body only, no title, no thread and no date at the top; the date can sit in `req`.
        let scheduled = try XCTUnwrap(NotificationCenterReader.decode(try plist([
            "app": "com.test.reminders", "orig": 1, "srce": blob, "uuid": blob,
            "req": ["body": "Stand-up in 5", "dest": 1, "iden": "I", "soun": [String: Any](), "trig": ["timi": 300, "type": 1], "usda": blob, "date": stamp] as [String: Any],
        ] as [String: Any])))
        XCTAssertEqual([scheduled.title, scheduled.body, scheduled.thread], ["", "Stand-up in 5", ""])
        XCTAssertEqual(scheduled.date, Date(timeIntervalSinceReferenceDate: stamp))
    }

    func testDecodingToleratesVariantsAndRejectsNonPayloads() throws {
        func plist(_ value: Any) throws -> Data { try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0) }
        let flat = try XCTUnwrap(NotificationCenterReader.decode(try plist(["app": "x.y", "titl": " Hi ", "body": "there", "date": 800_000_000.0])))
        XCTAssertEqual([flat.app, flat.title, flat.body], ["x.y", "Hi", "there"], "fields at the top level, trimmed")
        let unix = try XCTUnwrap(NotificationCenterReader.decode(try plist(["req": ["body": "b"], "date": 1_800_000_000.0])))
        XCTAssertEqual(unix.date, Date(timeIntervalSince1970: 1_800_000_000), "a Unix-sized number is taken as Unix time")
        let dated = try XCTUnwrap(NotificationCenterReader.decode(try plist(["req": ["body": "b"], "date": Date(timeIntervalSinceReferenceDate: 5)])))
        XCTAssertEqual(dated.date, Date(timeIntervalSinceReferenceDate: 5), "a property list date works too")
        let silent = try XCTUnwrap(NotificationCenterReader.decode(try plist(["app": "x.y", "req": ["titl": ["loc": "KEY"]]])))
        XCTAssertEqual([silent.title, silent.body], ["", ""], "a title that is not text is empty, not a crash")
        XCTAssertNil(NotificationCenterReader.decode(try plist(["not", "a", "dictionary"])))
        XCTAssertNil(NotificationCenterReader.decode(Data("plain text".utf8)))
    }

    func testAnUnexpectedLayoutSaysWhatWasFound() throws {
        let other = dir.appendingPathComponent("other.db")
        let odd = try Database(path: other.path)
        try odd.exec("CREATE TABLE notes(id INTEGER PRIMARY KEY, blob BLOB);")
        XCTAssertThrowsError(try NotificationCenterReader(databaseURL: other).read()) { error in
            guard case ConnectorError.unreadable(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("notes(id,blob)"), message)
            XCTAssertTrue(message.contains("probe"), message)
        }
    }

    func testAMissingDatabaseIsReportedAsMissingNotAsAPermissionProblem() throws {
        XCTAssertThrowsError(try NotificationCenterReader(databaseURL: dir.appendingPathComponent("nope")).read()) { error in
            guard case ConnectorError.unreadable(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("not found"), message)
        }
    }

    func testTheProbeShowsStructureAndNeverText() throws {
        try add("com.test.chat", "SECRET-NAME", "SECRET-BODY", subtitle: "SECRET-SUB", thread: "SECRET-THREAD", minutesAgo: 30)
        try add("com.test.chat", "SECRET-NAME", "SECRET-BODY-2", minutesAgo: 20)
        try add("com.test.mail", "SECRET-NAME", "SECRET-BODY-3", minutesAgo: 10)
        let p = try reader.probe()
        XCTAssertEqual(p.rows, 3)
        XCTAssertEqual(p.decoded, 3)
        XCTAssertEqual([p.firstRow, p.lastRow], [1, 3])
        XCTAssertEqual(p.tables["record"]?.contains("data"), true)
        XCTAssertTrue(p.shapes.contains("{app: String, date: Number, req: {body: String, subt: String, thre: String, titl: String}, uuid: Data}"), "\(p.shapes)")
        XCTAssertEqual(p.apps.map(\.app), ["com.test.chat", "com.test.mail"])
        XCTAssertEqual(p.apps.map(\.count), [2, 1])
        let tenMinutesAgo = now.addingTimeInterval(-600).timeIntervalSince1970
        XCTAssertEqual(try XCTUnwrap(p.newestPayloadDate).timeIntervalSince1970, tenMinutesAgo, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(p.newestColumnDate).timeIntervalSince1970, tenMinutesAgo, accuracy: 1)
        XCTAssertFalse(String(describing: p).contains("SECRET"), "the probe must carry no message text")
    }

    func testTheSignatureChangesWhenTheDatabaseIsWritten() throws {
        try add()
        let before = try XCTUnwrap(reader.signature())
        XCTAssertEqual(reader.signature(), before, "stable while nothing is written")
        try add(body: "another one")
        XCTAssertNotEqual(reader.signature(), before)
        XCTAssertNil(NotificationCenterReader(databaseURL: dir.appendingPathComponent("nope")).signature())
    }

    // MARK: Watcher

    private func ok(_ action: String = "digest") -> String {
        ##"{"action":"\##(action)","kind":"none","urgency":"low","why":"w","confidence":"high"}"##
    }

    private struct Refused: Error {}

    private func watcher(
        _ store: KnowledgeStore, calls: Box<[String]> = Box([]), refuse: Box<String?> = Box(nil), reply: String? = nil, replies: SentMessageSource? = nil
    ) -> NotificationWatcher {
        let answer = reply ?? ok()
        let model = MockModel(contextChars: 40_000) { req in
            let text = req.messages.last!.text
            calls.mutate { $0.append(text) }
            if let word = refuse.value, text.contains(word) { throw Refused() }
            return answer
        }
        return NotificationWatcher(reader: reader, store: store, decider: NotificationDecider(store: store, memory: nil, model: model), replies: replies)
    }

    func testTheFirstPollOnlyMarksWhatIsThereAndLaterOnesAreHandled() async throws {
        let store = try T.store()
        let calls = Box<[String]>([])
        try add(body: "old news"); try add(body: "older news")
        let w = watcher(store, calls: calls)

        let first = try await w.poll(now: now)
        XCTAssertTrue(first.started)
        XCTAssertTrue(first.handled.isEmpty)
        XCTAssertTrue(calls.value.isEmpty, "history from before is not run through a model")
        XCTAssertEqual(try store.notificationsSeen()?.count, 2)

        try add(body: "Can you send the deck?")
        let second = try await w.poll(now: now)
        XCTAssertFalse(second.started)
        XCTAssertEqual(second.handled.count, 1)
        XCTAssertEqual(second.handled[0].decision.action, .digest)
        XCTAssertEqual(try store.episodes(origin: "notification").count, 1)
        XCTAssertEqual(calls.value.count, 1)
    }

    func testANotificationIsHandledOnceEvenAcrossRestarts() async throws {
        let store = try T.store()
        _ = try await watcher(store).poll(now: now)
        try add(body: "once")
        let handledOnce = try await watcher(store).poll(now: now)
        XCTAssertEqual(handledOnce.handled.count, 1)
        let again = try await watcher(store).poll(now: now)          // a new process, same database and log
        XCTAssertTrue(again.handled.isEmpty)
        XCTAssertEqual(try store.episodes(origin: "notification").count, 1)
    }

    func testADryRunDecidesWithoutLoggingOrMarkingAnythingSeen() async throws {
        let store = try T.store()
        _ = try await watcher(store).poll(now: now)
        let before = try store.notificationsSeen()
        try add(body: "look at this")
        let dry = try await watcher(store).poll(now: now, dry: true)
        XCTAssertEqual(dry.handled.count, 1)
        XCTAssertEqual(try store.episodes(origin: "notification").count, 0)
        XCTAssertEqual(try store.notificationsSeen(), before)
        let real = try await watcher(store).poll(now: now)
        XCTAssertEqual(real.handled.count, 1, "still there for the real run")
    }

    func testOwnSystemAndIgnoredAppsAreSkippedWithoutBeingLogged() async throws {
        let store = try T.store()
        let calls = Box<[String]>([])
        let w = watcher(store, calls: calls)
        _ = try await w.poll(now: now)
        try store.setNotificationIgnored(["com.test.noise"])
        try add("dev.offload", "Offload", "3 suggestions are ready")
        try add("_SYSTEM_CENTER_:com.apple.DiskArbitration.DiskArbitrationAgent", "Disk Not Ejected Properly", "Eject before disconnecting")
        try add("com.test.noise", "Promo", "Flash sale")
        try add(chat, "Priya Shah", "Are you free at 4?")
        let report = try await w.poll(now: now)
        XCTAssertEqual(report.handled.count, 1)
        XCTAssertEqual(report.skippedIgnored, 3)
        XCTAssertEqual(calls.value.count, 1)
        XCTAssertEqual(try store.episodes(origin: "notification").map(\.app), [chat])
    }

    func testOldAndEmptyNotificationsAreSkippedAndBackfillLooksFurtherBack() async throws {
        let store = try T.store()
        let w = watcher(store)
        _ = try await w.poll(now: now)
        try add(body: "from yesterday", minutesAgo: 10 * 60)
        try add("com.test.badge", "", "")
        let report = try await w.poll(now: now)
        XCTAssertTrue(report.handled.isEmpty)
        XCTAssertEqual([report.skippedOld, report.skippedEmpty], [1, 1])

        let other = try T.store()
        let looked = try await watcher(other).poll(now: now, backfill: 12 * 3_600)
        XCTAssertFalse(looked.started)
        XCTAssertEqual(looked.handled.count, 1, "the 10-hour-old one is within a 12-hour look-back")
        XCTAssertEqual(looked.skippedEmpty, 1)
    }

    func testClearingTheNotificationCentreDoesNotHideNewNotificationsThatReuseItsRowNumbers() async throws {
        let store = try T.store()
        let w = watcher(store)
        _ = try await w.poll(now: now)
        try add(body: "one"); try add(body: "two"); try add(body: "three")
        let before = try await w.poll(now: now)
        XCTAssertEqual(before.handled.count, 3)

        // Cleared, and two new ones arrive before the next poll: they take row numbers 1 and 2 again.
        try db.run("DELETE FROM record")
        let a = try add(body: "four"), b = try add(body: "five")
        XCTAssertEqual([a, b], [1, 2])
        let after = try await w.poll(now: now)
        XCTAssertEqual(after.handled.map(\.notification.event.body), ["four", "five"])
        XCTAssertEqual(try store.episodes(origin: "notification").count, 5)
    }

    func testWhatTheSystemDroppedIsForgottenSoTheListStaysAsSmallAsItsDatabase() async throws {
        let store = try T.store()
        let w = watcher(store)
        _ = try await w.poll(now: now)
        try add(body: "one"); try add(body: "two")
        _ = try await w.poll(now: now)
        XCTAssertEqual(try store.notificationsSeen()?.count, 2)
        try db.run("DELETE FROM record")
        let empty = try await w.poll(now: now)
        XCTAssertTrue(empty.handled.isEmpty)
        XCTAssertEqual(try store.notificationsSeen(), [])
    }

    func testOneTimeCodesAreHandledByRuleAndNeverReachTheModel() async throws {
        let store = try T.store()
        let calls = Box<[String]>([])
        let w = watcher(store, calls: calls)
        _ = try await w.poll(now: now)
        try add("com.test.bank", "Bank", "Your verification code is 482913")
        let report = try await w.poll(now: now)
        XCTAssertEqual(report.handled.first?.decision.decidedBy, "rule")
        XCTAssertTrue(calls.value.isEmpty)
        XCTAssertFalse(String(describing: try store.episodes(origin: "notification")).contains("482913"))
    }

    func testAFailureAtTheEndIsRetriedButOneInTheMiddleDoesNotBlockTheRest() async throws {
        let store = try T.store()
        let refuse = Box<String?>("BAD")
        let w = watcher(store, refuse: refuse)
        _ = try await w.poll(now: now)

        // A refusal in the middle is skipped once a later one works.
        let bad = try add(body: "BAD first"), good = try add(body: "fine")
        let middle = try await w.poll(now: now)
        XCTAssertEqual(middle.handled.count, 1)
        XCTAssertEqual(middle.failures.count, 1)
        let seen = try XCTUnwrap(try store.notificationsSeen())
        let badKey = try key(of: bad), goodKey = try key(of: good)
        XCTAssertTrue(seen.contains(badKey) && seen.contains(goodKey))

        // A failure with nothing after it stays, and is picked up when the model works again.
        let tail = try add(body: "BAD last")
        let stuck = try await w.poll(now: now)
        XCTAssertTrue(stuck.handled.isEmpty)
        XCTAssertEqual(stuck.failures.count, 1)
        XCTAssertFalse(try XCTUnwrap(try store.notificationsSeen()).contains(try key(of: tail)), "not marked as dealt with")
        refuse.mutate { $0 = nil }
        let retried = try await w.poll(now: now)
        XCTAssertEqual(retried.handled.map(\.notification.rowID), [tail])
        XCTAssertTrue(try XCTUnwrap(try store.notificationsSeen()).contains(try key(of: tail)))
    }

    func testAPollSkipsReadingWhenNothingWasWritten() async throws {
        let store = try T.store()
        try add()
        let w = watcher(store)
        _ = try await w.poll(now: now, skipIfUnchanged: true)
        let opened = DatabaseSnapshot.openCount
        let quiet = try await w.poll(now: now, skipIfUnchanged: true)
        XCTAssertTrue(quiet.handled.isEmpty)
        XCTAssertEqual(DatabaseSnapshot.openCount, opened, "the database was not copied again")
        try add(body: "now something")
        let busy = try await w.poll(now: now, skipIfUnchanged: true)
        XCTAssertEqual(busy.handled.count, 1)
        XCTAssertGreaterThan(DatabaseSnapshot.openCount, opened)
    }

    func testRowsBeyondTheLimitAreReportedAndPickedUpNext() async throws {
        let store = try T.store()
        let w = watcher(store)
        _ = try await w.poll(now: now)
        for i in 0..<5 { try add(body: "message \(i)") }
        let one = try await w.poll(now: now, limit: 3)
        XCTAssertEqual(one.handled.count, 3)
        XCTAssertTrue(one.more)
        let two = try await w.poll(now: now, limit: 3)
        XCTAssertEqual(two.handled.count, 2)
        XCTAssertFalse(two.more)
    }

    func testIgnoredAppsListRoundTrips() throws {
        let store = try T.store()
        XCTAssertEqual(try store.notificationIgnoredApps(), [])
        try store.setNotificationIgnored(["b.app", "a.app"])
        XCTAssertEqual(try store.notificationIgnoredApps(), ["a.app", "b.app"])
        try store.setNotificationIgnored([])
        XCTAssertEqual(try store.notificationIgnoredApps(), [])
    }

    // MARK: Replies

    private final class FakeReplies: SentMessageSource, @unchecked Sendable {
        var apps: Set<String> { ["com.apple.MobileSMS"] }
        var messages: [SentMessage] = []
        var signatureValue: String?
        var failure: Error?
        private(set) var calls = 0
        func sent(since date: Date) throws -> [SentMessage] { calls += 1; if let failure { throw failure }; return messages.filter { $0.date > date } }
        func signature() -> String? { signatureValue }
    }

    private let sms = "com.apple.MobileSMS"
    private let priyaThread = "iMessage;-;+8613800138000"
    private func youWrote(_ date: Date) -> SentMessage { SentMessage(date: date, identities: [priyaThread, "+8613800138000"]) }

    func testAReplyTheUserTypesClosesTheNotificationOnALaterPoll() async throws {
        let store = try T.store()
        let replies = FakeReplies()
        let w = watcher(store, replies: replies); w.replyInterval = 0
        _ = try await w.poll(now: now)
        try add(sms, "Priya Shah", "Are you free at 4?", thread: priyaThread)
        let first = try await w.poll(now: now)
        XCTAssertEqual(first.handled.count, 1)
        let episode = try XCTUnwrap(try store.episodes(origin: "notification").first)
        XCTAssertEqual(episode.outcome, .pending)
        let links = try XCTUnwrap(try store.db.scalarText("SELECT links FROM episodes WHERE id = ?", [.text(episode.id)]))
        XCTAssertFalse(links.isEmpty)
        XCTAssertFalse(links.contains("8613800138000") || links.contains("Priya"), "only hashes are kept")

        replies.messages = [youWrote(now.addingTimeInterval(120))]
        let later = try await w.poll(now: now.addingTimeInterval(300))
        XCTAssertEqual(later.repliesFound, 1)
        let closed = try XCTUnwrap(try store.episode(id: episode.id))
        XCTAssertEqual(closed.outcome, .handledManually)
        XCTAssertEqual(closed.outcomeAt, now.addingTimeInterval(120))
    }

    func testThePeopleAFieldNamesAlsoTieTheNotificationToAConversation() async throws {
        let store = try T.store()
        let replies = FakeReplies()
        let w = watcher(store, replies: replies); w.replyInterval = 0
        _ = try await w.poll(now: now)
        try add(sms, "Priya Shah", "hi", people: ["+86 138 0013 8000"])       // no thread id at all
        _ = try await w.poll(now: now)
        replies.messages = [youWrote(now.addingTimeInterval(60))]
        let report = try await w.poll(now: now.addingTimeInterval(120))
        XCTAssertEqual(report.repliesFound, 1)
    }

    func testARepliesSourceIsAskedAtMostOnceAnIntervalAndNotWhenNothingIsWaiting() async throws {
        let store = try T.store()
        let replies = FakeReplies()
        let w = watcher(store, replies: replies)                              // the default interval: 90 s
        _ = try await w.poll(now: now)
        _ = try await w.poll(now: now.addingTimeInterval(200))
        XCTAssertEqual(replies.calls, 0, "no open notification, nothing to look for")

        try add(sms, "Priya Shah", "hi", thread: priyaThread)
        _ = try await w.poll(now: now)                                        // arrives; the check ran before it was known
        _ = try await w.poll(now: now.addingTimeInterval(400))
        XCTAssertEqual(replies.calls, 1)
        _ = try await w.poll(now: now.addingTimeInterval(430))
        XCTAssertEqual(replies.calls, 1, "30 s later: too soon")
        _ = try await w.poll(now: now.addingTimeInterval(520))
        XCTAssertEqual(replies.calls, 2)
    }

    func testAnUnchangedMessagesDatabaseIsNotReadAgain() async throws {
        let store = try T.store()
        let replies = FakeReplies(); replies.signatureValue = "v1"
        let w = watcher(store, replies: replies); w.replyInterval = 0
        _ = try await w.poll(now: now)
        try add(sms, "Priya Shah", "hi", thread: priyaThread)
        _ = try await w.poll(now: now)
        _ = try await w.poll(now: now.addingTimeInterval(10))
        XCTAssertEqual(replies.calls, 1)
        _ = try await w.poll(now: now.addingTimeInterval(20))
        XCTAssertEqual(replies.calls, 1, "same signature: nothing was written, so nothing new can have been typed")
        replies.signatureValue = "v2"
        _ = try await w.poll(now: now.addingTimeInterval(30))
        XCTAssertEqual(replies.calls, 2)
    }

    func testAProblemReadingMessagesIsReportedAndTheNotificationsStillGetHandled() async throws {
        struct Denied: Error {}
        let store = try T.store()
        let replies = FakeReplies()
        let w = watcher(store, replies: replies); w.replyInterval = 0
        _ = try await w.poll(now: now)
        try add(sms, "Priya Shah", "first", thread: priyaThread)
        _ = try await w.poll(now: now)
        replies.failure = Denied()
        try add(sms, "Sam", "second", thread: "iMessage;-;+15550000000")
        let report = try await w.poll(now: now)
        XCTAssertNotNil(report.replyProblem)
        XCTAssertEqual(report.handled.count, 1)
        XCTAssertEqual(report.repliesFound, 0)
    }

    func testADryRunDoesNotLookForReplies() async throws {
        let store = try T.store()
        let replies = FakeReplies()
        let w = watcher(store, replies: replies); w.replyInterval = 0
        _ = try await w.poll(now: now)
        try add(sms, "Priya Shah", "hi", thread: priyaThread)
        _ = try await w.poll(now: now)
        _ = try await w.poll(now: now.addingTimeInterval(60), dry: true)
        XCTAssertEqual(replies.calls, 0)
    }

    func testAReplyIsFoundEvenWhenTheWatcherWasNotRunningUntilLongAfterwardsAndBeatsTheSweep() async throws {
        let store = try T.store()
        let replies = FakeReplies()
        let w = watcher(store, replies: replies); w.replyInterval = 0
        _ = try await w.poll(now: now)
        try add(sms, "Priya Shah", "hi", thread: priyaThread)
        _ = try await w.poll(now: now)
        let id = try XCTUnwrap(try store.episodes(origin: "notification").first).id
        // The Mac slept; she was answered an hour later; a new notification wakes things up seven hours on.
        replies.messages = [youWrote(now.addingTimeInterval(3_600))]
        let wake = now.addingTimeInterval(7 * 3_600)
        try add(sms, "Sam", "later", thread: "iMessage;-;+15550000000", minutesAgo: -7 * 60)
        let report = try await w.poll(now: wake)
        XCTAssertEqual(report.handled.count, 1)
        XCTAssertEqual(try store.episode(id: id)?.outcome, .handledManually, "found before the sweep could close it as nothing")
    }
}
