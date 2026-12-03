import XCTest
@testable import OffloadCore

/// `NotificationMonitor` and the watch lease on a fixture database; uses real short sleeps, as the monitor self-polls.
final class NotificationMonitorTests: XCTestCase {
    var dir: URL!
    var path: URL!
    var db: Database!
    let chat = "com.test.chat"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-nm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("db")
        db = try makeDatabase(at: path)
    }
    override func tearDown() async throws { db = nil; try? FileManager.default.removeItem(at: dir) }

    private func makeDatabase(at url: URL) throws -> Database {
        let db = try Database(path: url.path)
        try db.exec(
            """
            CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier VARCHAR, badge INTEGER);
            CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, uuid BLOB, data BLOB, request_date REAL,
                                 request_last_date REAL, delivered_date REAL, presented Bool, style INTEGER, snooze_fire_date REAL);
            """)
        return db
    }

    @discardableResult
    private func add(
        to db: Database? = nil, _ title: String = "Priya Shah", _ body: String = "Can you send the deck?", app: String? = nil, minutesAgo: Double = 0
    ) throws -> Int64 {
        let db = db ?? self.db!
        let app = app ?? chat
        var appID = try db.scalarInt("SELECT app_id FROM app WHERE identifier = ?", [.text(app)])
        if appID == nil { try db.run("INSERT INTO app(identifier, badge) VALUES(?, 0)", [.text(app)]); appID = db.lastInsertRowID }
        let date = Date().addingTimeInterval(-minutesAgo * 60).timeIntervalSinceReferenceDate
        let uuid = Data(UUID().uuidString.utf8)
        let payload: [String: Any] = ["app": app, "date": date, "req": ["titl": title, "body": body, "thre": "SMS;-;" + title], "uuid": uuid]
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        try db.run("INSERT INTO record(app_id, uuid, data, delivered_date, presented) VALUES(?, ?, ?, ?, 1)", [.int(appID!), .blob(uuid), .blob(data), .double(date)])
        return db.lastInsertRowID
    }

    private func watcher(_ store: KnowledgeStore, owner: String?, reader: URL? = nil) -> NotificationWatcher {
        NotificationWatcher(
            reader: NotificationCenterReader(databaseURL: reader ?? path), store: store, decider: NotificationDecider(store: store), owner: owner)
    }

    private func eventually(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if condition() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
        return condition()
    }

    // MARK: Lease

    func testOnlyOneWatcherHoldsTheWatchAtATime() async throws {
        let store = try T.store()
        let app = watcher(store, owner: "app:1"), terminal = watcher(store, owner: "terminal:2")
        let t0 = Date()
        let first = try await app.poll(now: t0)
        XCTAssertNil(first.heldBy)
        try add()
        let opened = DatabaseSnapshot.openCount
        let blocked = try await terminal.poll(now: t0.addingTimeInterval(5))
        XCTAssertEqual(blocked.heldBy, "app:1")
        XCTAssertTrue(blocked.handled.isEmpty)
        XCTAssertEqual(DatabaseSnapshot.openCount, opened, "a watcher that stands aside reads nothing")
        XCTAssertEqual(try store.notificationWatcher(now: t0.addingTimeInterval(5)), "app:1")
        let handled = try await app.poll(now: t0.addingTimeInterval(10))
        XCTAssertEqual(handled.handled.count, 1)
        XCTAssertEqual(try store.episodes(origin: "notification").count, 1, "decided once, not once per watcher")

        // The holder stops renewing (crashed): the lease expires and the other watcher takes over.
        let later = t0.addingTimeInterval(200)
        let takeover = try await terminal.poll(now: later)
        XCTAssertNil(takeover.heldBy)
        let displaced = try await app.poll(now: later.addingTimeInterval(5))
        XCTAssertEqual(displaced.heldBy, "terminal:2")
    }

    func testReleasingTheWatchLetsAnotherInAtOnce() async throws {
        let store = try T.store()
        let a = watcher(store, owner: "app:1"), b = watcher(store, owner: "terminal:2")
        let now = Date()
        _ = try await a.poll(now: now)
        let held = try await b.poll(now: now)
        XCTAssertEqual(held.heldBy, "app:1")
        a.release()
        XCTAssertNil(try store.notificationWatcher(now: now))
        let free = try await b.poll(now: now)
        XCTAssertNil(free.heldBy)
    }

    func testOneOffAndDryPollsNeverTakeTheWatch() async throws {
        let store = try T.store()
        _ = try await watcher(store, owner: nil).poll()
        XCTAssertNil(try store.notificationWatcher())
        _ = try await watcher(store, owner: "app:1").poll(dry: true)
        XCTAssertNil(try store.notificationWatcher())
        try add()
        let held = try await watcher(store, owner: "app:1").poll()
        XCTAssertNil(held.heldBy)
        XCTAssertEqual(try store.notificationWatcher(), "app:1")
        let oneOff = try await watcher(store, owner: nil).poll()
        XCTAssertNil(oneOff.heldBy, "a single `poll` is not stopped by a running watcher")
    }

    // MARK: Monitor

    func testTheMonitorHandlesNewNotificationsAndSaysSo() async throws {
        let store = try T.store()
        let seen = Box<[NotificationMonitor.Status]>([])
        let monitor = NotificationMonitor(watcher: watcher(store, owner: "app:1"), interval: 0.03) { s in seen.mutate { $0.append(s) } }
        monitor.start()
        defer { monitor.stop() }
        let started = await eventually { monitor.status.state == .running && monitor.status.lastPoll != nil }
        XCTAssertTrue(started)
        try add(); try add("Sam", "Lunch tomorrow?")
        let handled = await eventually { monitor.status.handled == 2 }
        XCTAssertTrue(handled, "\(monitor.status)")
        XCTAssertEqual(try store.episodes(origin: "notification").count, 2)
        XCTAssertEqual(seen.value.last, monitor.status, "every change was announced")
    }

    func testTroubleIsReportedAndClearsItselfWhenItEnds() async throws {
        let store = try T.store()
        let later = dir.appendingPathComponent("not-yet")
        let monitor = NotificationMonitor(watcher: watcher(store, owner: "app:1", reader: later), interval: 0.03, maxBackoff: 0.1)
        monitor.start()
        defer { monitor.stop() }
        let failing = await eventually { if case .failing(let m) = monitor.status.state { return m.contains("not found") } else { return false } }
        XCTAssertTrue(failing, "\(monitor.status.state)")
        let other = try makeDatabase(at: later)
        try add(to: other, "Priya Shah", "hello")
        let recovered = await eventually { monitor.status.state == .running }
        XCTAssertTrue(recovered, "\(monitor.status.state)")
    }

    func testAMissingPermissionIsToldApartFromOtherTrouble() {
        XCTAssertEqual(NotificationMonitor.classify(ConnectorError.permissionDenied("no")), .needsAccess("no"))
        if case .failing = NotificationMonitor.classify(ConnectorError.unreadable("gone")) {} else { XCTFail("an unreadable file is not a permission problem") }
        if case .failing = NotificationMonitor.classify(DatabaseError.open("x")) {} else { XCTFail() }
    }

    func testStoppingGivesTheWatchBackAndNothingMoreHappens() async throws {
        let store = try T.store()
        let monitor = NotificationMonitor(watcher: watcher(store, owner: "app:1"), interval: 0.03)
        monitor.start()
        let up = await eventually { monitor.status.state == .running }
        XCTAssertTrue(up)
        XCTAssertEqual(try store.notificationWatcher(), "app:1")
        monitor.stop()
        XCTAssertEqual(monitor.status.state, .stopped)
        XCTAssertNil(try store.notificationWatcher())
        try add()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(monitor.status.state, .stopped, "a stopped monitor stays stopped")
        XCTAssertEqual(try store.episodes(origin: "notification").count, 0)
    }

    func testAMonitorStandsAsideForAnotherHolderThenTakesOver() async throws {
        let store = try T.store()
        XCTAssertNil(try store.claimNotificationWatch(owner: "terminal:9", ttl: 0.4))
        let monitor = NotificationMonitor(watcher: watcher(store, owner: "app:1"), interval: 0.03)
        monitor.start()
        defer { monitor.stop() }
        let waiting = await eventually { monitor.status.state == .heldElsewhere("terminal:9") }
        XCTAssertTrue(waiting, "\(monitor.status.state)")
        let running = await eventually { monitor.status.state == .running }
        XCTAssertTrue(running, "the other's lease ran out: \(monitor.status.state)")
    }

    // MARK: Acting on decisions

    private final class Offered: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        private var offers: [(snapshot: TaskContextSnapshot, candidates: [TaskPredictionCandidate])] = []
        func add(_ s: String, _ snapshot: TaskContextSnapshot, _ candidates: [TaskPredictionCandidate]) {
            lock.lock(); items.append(s); offers.append((snapshot, candidates)); lock.unlock()
        }
        var value: [String] { lock.lock(); defer { lock.unlock() }; return items }
        var snapshots: [TaskContextSnapshot] { lock.lock(); defer { lock.unlock() }; return offers.map(\.snapshot) }
        var tasks: [[String]] { lock.lock(); defer { lock.unlock() }; return offers.map { $0.candidates.map(\.task) } }
    }

    /// A monitor polling every 30 ms. What the rules let through is offered, with what `suggest` makes of it.
    private func monitor(_ store: KnowledgeStore, offered: Offered,
                         suggest: (@Sendable (TaskContextSnapshot) async -> [TaskPredictionCandidate])? = nil) -> NotificationMonitor {
        NotificationMonitor(
            watcher: watcher(store, owner: "app:1"), interval: 0.03,
            onIntervene: { h, snapshot, candidates in offered.add("\(h.notification.event.app)|\(h.notification.event.title)", snapshot, candidates) },
            suggest: suggest)
    }

    /// Suggests `tasks` after `seconds`, honouring cancellation, and counts what it was asked about.
    private func suggesting(_ tasks: [String], after seconds: Double = 0, asked: Box<[TaskContextSnapshot]> = Box([]))
        -> @Sendable (TaskContextSnapshot) async -> [TaskPredictionCandidate] {
        { snapshot in
            asked.mutate { $0.append(snapshot) }
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
            return tasks.map { TaskPredictionCandidate(task: $0, source: .model) }
        }
    }

    func testOnlyAppsTheUserSwitchedOnAreActedOn() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered)
        m.start()
        defer { m.stop() }
        let up = await eventually { m.status.state == .running && m.status.lastPoll != nil }
        XCTAssertTrue(up)
        try add("Priya Shah", "Can you send the deck?")
        try add("Sam", "Lunch?", app: "com.test.other")
        let both = await eventually { m.status.handled == 2 }
        XCTAssertTrue(both)
        XCTAssertEqual(offered.value, ["com.test.chat|Priya Shah"], "the other app is decided and logged, and nothing more")
        XCTAssertEqual(try store.episodes(origin: "notification").count, 2, "its decision is still in the log: that is what shows what switching it on would do")
    }

    func testNothingIsActedOnUntilTheUserChoosesAnApp() async throws {
        let store = try T.store()
        let offered = Offered()
        let m = monitor(store, offered: offered)
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add()
        let handled = await eventually { m.status.handled == 1 }
        XCTAssertTrue(handled)
        XCTAssertTrue(offered.value.isEmpty)
    }

    func testSwitchingAnAppOnTakesEffectWithoutRestarting() async throws {
        let store = try T.store()
        let offered = Offered()
        let m = monitor(store, offered: offered)
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "first")
        _ = await eventually { m.status.handled == 1 }
        try store.setNotificationLive([chat])
        try add("Priya Shah", "second")
        _ = await eventually { m.status.handled == 2 }
        XCTAssertEqual(offered.value.count, 1, "only what arrived after the switch")
    }

    func testSkippedAndOldNotificationsAreNotActedOn() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered)
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Bank", "Your verification code is 482913")                  // a rule skips it
        try add("Priya Shah", "from before the Mac woke", minutesAgo: 20)    // decided and logged, but too old to be worth offering
        _ = await eventually { m.status.handled == 2 }
        XCTAssertTrue(offered.value.isEmpty)
        XCTAssertEqual(try store.episodes(origin: "notification").count, 2)
    }

    func testTheChoiceOfAppsIsKeptAndTheAppsSeenAreListed() throws {
        let store = try T.store()
        XCTAssertEqual(try store.notificationLiveApps(), [], "none until the user chooses")
        try store.setNotificationLive(["b.app", "a.app"])
        XCTAssertEqual(try store.notificationLiveApps(), ["a.app", "b.app"])
        try store.setNotificationLive([])
        XCTAssertEqual(try store.notificationLiveApps(), [])
        for app in ["com.test.zed", "com.test.alpha", "com.test.zed"] {
            try store.recordEpisode(Episode(id: "e\(UUID().uuidString)", origin: "notification", app: app))
        }
        try store.recordEpisode(Episode(id: "card", origin: "card", app: "offload.cards"))
        XCTAssertEqual(try store.notificationAppsSeen(), ["com.test.alpha", "com.test.zed"])
    }

    // MARK: Offering what the rules let through

    func testWhatTheRulesLetThroughIsOfferedEvenWithoutSuggestions() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered)
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "ok thanks!")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown, "no model decides whether: the rules and the personal model do")
        XCTAssertEqual(offered.tasks, [[]])
        let logged = await eventually { (try? store.episodes(origin: "notification").first?.proposed) == "offer: rules" }
        XCTAssertTrue(logged)
        XCTAssertEqual(try store.episodes(origin: "notification").first?.verdict, "intervene", "what the rules said is kept")
    }

    func testAnOfferCarriesTheSuggestionsMadeForTheNotification() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let asked = Box<[TaskContextSnapshot]>([])
        let m = monitor(store, offered: offered, suggest: suggesting(["send Priya the deck", "ask which deck"], asked: asked))
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you send the deck?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(offered.tasks, [["send Priya the deck", "ask which deck"]])
        let snapshot = try XCTUnwrap(asked.value.first)
        XCTAssertEqual(snapshot.origin, .notification)
        XCTAssertEqual(snapshot.appID, chat)
        XCTAssertEqual(snapshot.title, "Priya Shah")
        XCTAssertEqual(snapshot.visibleText, "Can you send the deck?")
        XCTAssertEqual(offered.snapshots.first?.id, snapshot.id, "the offer is tied to what was suggested for")
    }

    func testOnlyNotificationsFromAppsSwitchedOnThatNoRuleSkippedAreSuggestedFor() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let asked = Box<[TaskContextSnapshot]>([])
        let offered = Offered()
        let m = monitor(store, offered: offered, suggest: suggesting(["send Priya the deck"], asked: asked))
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Bank", "Your verification code is 482913")                  // a rule skips it
        try add("Sam", "Lunch?", app: "com.test.other")                       // not switched on
        try add("Priya Shah", "Can you send the deck?")                      // the one
        _ = await eventually { m.status.handled == 3 }
        _ = await eventually { !offered.value.isEmpty }
        XCTAssertEqual(asked.value.map(\.title), ["Priya Shah"], "no other notification was shown to the model")
    }

    func testASlowSuggestionDoesNotHoldUpTheNextPoll() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, suggest: suggesting(["reply"], after: 1.5))
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "first")
        try add("Sam", "second")
        let both = await eventually(1) { m.status.handled == 2 }
        XCTAssertTrue(both, "both were decided while the suggestions were still coming")
        XCTAssertTrue(offered.value.isEmpty)
    }

    func testNothingIsOfferedAfterTheMonitorStops() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, suggest: suggesting(["reply"], after: 0.3))
        m.start()
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you send the deck?")
        _ = await eventually { m.status.handled == 1 }
        m.stop()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(offered.value.isEmpty, "the suggestions came after the user switched it off")
    }

    // MARK: The personal model learned from the user's answers

    /// Answered offers: `each` from Priya, all accepted; `deals` (default `each`) from Deals Daily, dismissed except
    /// `dealsAccepted`. One in twenty is too many for the sender rule to skip them, so the personal model decides.
    private func answeredHistory(_ store: KnowledgeStore, each: Int, deals: Int? = nil, dealsAccepted: Int = 0) throws {
        func record(_ title: String, _ body: String, _ outcome: EpisodeOutcome, _ n: Int) throws {
            let id = "notification:h\(n)"
            try store.recordEpisode(
                Episode(id: id, createdAt: Date().addingTimeInterval(Double(n - 1_000)), origin: "notification", app: chat, sender: try store.senderKey(title), proposed: "intervene"),
                titleAndBody: (title, body))
            try store.resolveEpisode(id: id, outcome: outcome)
        }
        for n in 0..<each { try record("Priya Shah", "Can you confirm the Orion term sheet number \(n) by Friday?", .accepted, 2 * n) }
        for n in 0..<(deals ?? each) { try record("Deals Daily", "Flash sale \(n): half price this weekend only", n < dealsAccepted ? .accepted : .dismissed, 2 * n + 1) }
    }

    private func liveMonitor(_ store: KnowledgeStore, asked: Box<[TaskContextSnapshot]>, explore: Double? = nil) throws -> (NotificationMonitor, Offered) {
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, suggest: suggesting(["send Priya the deck"], asked: asked))
        if let explore { m.policy.random = { explore } }
        m.start()
        return (m, offered)
    }

    private func proposed(_ store: KnowledgeStore, title: String) async -> String? {
        for _ in 0..<150 {
            if let e = try? store.episodes(origin: "notification").first(where: { $0.createdAt.timeIntervalSinceNow > -60 }), e.proposed != "intervene" { return e.proposed }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return try? store.episodes(origin: "notification").first(where: { $0.createdAt.timeIntervalSinceNow > -60 })?.proposed
    }

    func testSwitchedOffTheSmallModelOnlyWritesItsGuessAndTheRulesStand() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12)
        let (m, offered) = try liveMonitor(store, asked: Box([]))
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you confirm the revised term sheet?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        let logged = await proposed(store, title: "Priya Shah")
        XCTAssertEqual(logged, "offer: rules")
        let recent = try XCTUnwrap(try store.episodes(origin: "notification").first { $0.createdAt.timeIntervalSinceNow > -60 })
        XCTAssertGreaterThan(recent.score ?? 0, 0.8, "the guess is written beside the decision, to be checked later")
    }

    func testSwitchedOnAndSureItOffersWithSuggestions() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12)
        try store.setNotificationLearned(true)
        let asked = Box<[TaskContextSnapshot]>([])
        let (m, offered) = try liveMonitor(store, asked: asked)
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you confirm the revised term sheet?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(offered.tasks, [["send Priya the deck"]], "the personal model says whether; the suggestions say what")
        let logged = await proposed(store, title: "Priya Shah")
        XCTAssertEqual(logged, "offer: learned")
    }

    func testSwitchedOnAndSureItIsNotOfferedOrSuggestedFor() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12, deals: 20, dealsAccepted: 1)
        try store.setNotificationLearned(true)
        let asked = Box<[TaskContextSnapshot]>([])
        let (m, offered) = try liveMonitor(store, asked: asked, explore: 0.99)           // never explores
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Deals Daily", "Flash sale again: half price this weekend")
        _ = await eventually { m.status.handled == 1 }
        let logged = await proposed(store, title: "Deals Daily")
        XCTAssertEqual(logged, "skip: learned")
        XCTAssertTrue(offered.value.isEmpty)
        XCTAssertTrue(asked.value.isEmpty)
    }

    func testAFewOfTheOnesItWouldSkipAreOfferedAnywaySoItCanFindOutIfItIsWrong() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12, deals: 20, dealsAccepted: 1)
        try store.setNotificationLearned(true)
        let (m, offered) = try liveMonitor(store, asked: Box([]), explore: 0.0)           // always explores
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Deals Daily", "Flash sale again: half price this weekend")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        let logged = await proposed(store, title: "Deals Daily")
        XCTAssertEqual(logged, "offer: explore")
    }

    func testWhenItIsNotSureTheRulesStand() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12)
        try store.setNotificationLearned(true)
        let (m, offered) = try liveMonitor(store, asked: Box([]))
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Stranger", "xyzzy plugh")                                                // nothing it has met before
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        let logged = await proposed(store, title: "Stranger")
        XCTAssertEqual(logged, "offer: rules")
    }

    func testWithTooFewAnswersItIsLeftOutEntirely() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 4, deals: 4, dealsAccepted: 1)                    // 8 answers
        try store.setNotificationLearned(true)
        let (m, offered) = try liveMonitor(store, asked: Box([]))
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Deals Daily", "Flash sale again: half price this weekend")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown, "not enough to go on: the rules' verdict stands")
        let recent = try XCTUnwrap(try store.episodes(origin: "notification").first { $0.createdAt.timeIntervalSinceNow > -60 })
        XCTAssertNil(recent.score)
    }
}
