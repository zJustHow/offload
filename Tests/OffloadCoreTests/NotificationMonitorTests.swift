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
        private let lock = NSLock(); private var items: [String] = []; private var intents: [NotificationIntent?] = []
        func add(_ s: String, _ intent: NotificationIntent?) { lock.lock(); items.append(s); intents.append(intent); lock.unlock() }
        var value: [String] { lock.lock(); defer { lock.unlock() }; return items }
        var intent: [NotificationIntent?] { lock.lock(); defer { lock.unlock() }; return intents }
    }

    /// A monitor polling every 30 ms. Without a model the rules' verdict stands and all they let through is offered.
    private func monitor(_ store: KnowledgeStore, offered: Offered, model: LanguageModel? = nil,
                         predict: (@Sendable (NotificationEvent) async -> IntentRetriever.Prediction?)? = nil) -> NotificationMonitor {
        NotificationMonitor(
            watcher: watcher(store, owner: "app:1"), interval: 0.03, recognizer: model.map { IntentRecognizer(model: $0) },
            onIntervene: { h, intent in offered.add("\(h.notification.event.app)|\(h.notification.event.title)", intent) }, predict: predict)
    }

    private func answering(_ json: String, calls: Box<Int> = Box(0)) -> LanguageModel {
        MockModel(contextChars: 40_000) { _ in calls.mutate { $0 += 1 }; return json }
    }
    private let yes = ##"{"help":true,"kind":"reply","summary":"Priya is waiting for the deck"}"##
    private let no = ##"{"help":false,"kind":"other","summary":""}"##

    /// A model that answers after `seconds`, honouring cancellation.
    private struct SlowModel: LanguageModel {
        let seconds: Double, json: String
        var name: String { "slow" }
        var capabilities: ModelCapabilities { ModelCapabilities(contextChars: 40_000, isLocal: true) }
        func complete(_ request: CompletionRequest) async throws -> String { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); return json }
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

    // MARK: Recognizing intent for what the rules let through

    func testSomethingWithNothingToHelpWithIsNotOfferedAndTheLogSaysSo() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, model: answering(no))
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "ok thanks!")
        _ = await eventually { m.status.handled == 1 }
        let logged = await eventually { (try? store.episodes(origin: "notification").first?.proposed) == "skip: nothing to help with" }
        XCTAssertTrue(logged)
        XCTAssertTrue(offered.value.isEmpty)
        XCTAssertEqual(try store.episodes(origin: "notification").first?.outcome, .pending, "no offer was made, so there is no answer to count")
    }

    func testSomethingToHelpWithIsOfferedWithWhatWasMadeOfIt() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, model: answering(yes))
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you send the deck?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(offered.value, ["com.test.chat|Priya Shah"])
        XCTAssertEqual(offered.intent.first??.kind, .reply)
        XCTAssertEqual(offered.intent.first??.summary, "Priya is waiting for the deck")
        let logged = await eventually { (try? store.episodes(origin: "notification").first?.proposed) == "offer: reply" }
        XCTAssertTrue(logged, "the kind of help is logged; what was said is not")
        let e = try XCTUnwrap(store.episodes(origin: "notification").first)
        XCTAssertEqual(e.verdict, "intervene", "what the rules said is kept beside it")
        XCTAssertEqual(e.intent, "reply")
        XCTAssertNil(e.predictedTask, "the model predicted no task")
        let everything = try store.db.query("SELECT group_concat(COALESCE(proposed,'')||COALESCE(action,'')||terms||COALESCE(verdict,'')||COALESCE(intent,''), ' ') FROM episodes") { $0.text(0) }.joined()
        XCTAssertFalse(everything.contains("deck"))
    }

    func testWhenTheModelCannotSayTheRulesVerdictStandsAndHelpIsOffered() async throws {
        struct Down: Error {}
        let store = try T.store()
        try store.setNotificationLive([chat])
        for broken: LanguageModel in [MockModel(contextChars: 40_000) { _ in throw Down() }, answering("I think you should reply!")] {
            let offered = Offered()
            let m = monitor(store, offered: offered, model: broken)
            m.start()
            _ = await eventually { m.status.lastPoll != nil }
            try add("Priya Shah", "Can you send the deck? \(UUID().uuidString)")
            let shown = await eventually { !offered.value.isEmpty }
            m.stop()
            XCTAssertTrue(shown, "a model that is down must not switch the feature off")
            XCTAssertNil(offered.intent.first ?? nil)
        }
        XCTAssertTrue(try store.episodes(origin: "notification").allSatisfy { $0.proposed == "intervene" })
    }

    func testAModelThatCannotBeReachedOffersNothingAndTheLogSaysSo() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, model: MockModel(contextChars: 40_000) { _ in throw URLError(.cannotConnectToHost) })
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you send the deck?")
        let logged = await eventually { (try? store.episodes(origin: "notification").first?.proposed) == "skip: model unavailable" }
        XCTAssertTrue(logged, "no other model is asked, and no offer is made without one")
        XCTAssertTrue(offered.value.isEmpty)
        XCTAssertEqual(try store.episodes(origin: "notification").first?.verdict, "intervene", "what the rules said is kept")
    }

    func testTheModelOnlyReadsNotificationsFromAppsSwitchedOnThatNoRuleSkipped() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let calls = Box(0)
        let offered = Offered()
        let m = monitor(store, offered: offered, model: answering(yes, calls: calls))
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Bank", "Your verification code is 482913")                  // a rule skips it
        try add("Sam", "Lunch?", app: "com.test.other")                       // not switched on
        try add("Priya Shah", "Can you send the deck?")                      // the one
        _ = await eventually { m.status.handled == 3 }
        _ = await eventually { !offered.value.isEmpty }
        XCTAssertEqual(calls.value, 1, "no other notification was shown to the model")
    }

    func testASlowModelDoesNotHoldUpTheNextPoll() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, model: SlowModel(seconds: 1.5, json: yes))
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "first")
        try add("Sam", "second")
        let both = await eventually(1) { m.status.handled == 2 }
        XCTAssertTrue(both, "both were decided while the model was still thinking")
        XCTAssertTrue(offered.value.isEmpty)
    }

    func testNothingIsOfferedAfterTheMonitorStops() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, model: SlowModel(seconds: 0.3, json: yes))
        m.start()
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you send the deck?")
        _ = await eventually { m.status.handled == 1 }
        m.stop()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(offered.value.isEmpty, "the answer came after the user switched it off")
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

    private func liveMonitor(_ store: KnowledgeStore, calls: Box<Int>, explore: Double? = nil) throws -> (NotificationMonitor, Offered) {
        try store.setNotificationLive([chat])
        let offered = Offered()
        let m = monitor(store, offered: offered, model: answering(yes, calls: calls))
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

    func testSwitchedOffTheSmallModelOnlyWritesItsGuessAndTheLanguageModelDecides() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12)
        let calls = Box(0)
        let (m, offered) = try liveMonitor(store, calls: calls)
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you confirm the revised term sheet?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(calls.value, 1, "the language model still decides")
        let recent = try XCTUnwrap(try store.episodes(origin: "notification").first { $0.createdAt.timeIntervalSinceNow > -60 })
        XCTAssertGreaterThan(recent.score ?? 0, 0.8, "the guess is written beside the decision, to be checked later")
    }

    func testSwitchedOnAndSureItOffersWithoutAskingTheLanguageModel() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12)
        try store.setNotificationLearned(true)
        let calls = Box(0)
        let (m, offered) = try liveMonitor(store, calls: calls)
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you confirm the revised term sheet?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(calls.value, 0)
        XCTAssertNil(offered.intent.first ?? nil, "no reading by the model, so the prompt shows the notification as it is")
        let logged = await proposed(store, title: "Priya Shah")
        XCTAssertEqual(logged, "offer: learned")
    }

    func testSwitchedOnAndSureItIsNotOfferedAndMostlyNotAskedEither() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12, deals: 20, dealsAccepted: 1)
        try store.setNotificationLearned(true)
        let calls = Box(0)
        let (m, offered) = try liveMonitor(store, calls: calls, explore: 0.99)           // never explores
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Deals Daily", "Flash sale again: half price this weekend")
        _ = await eventually { m.status.handled == 1 }
        let logged = await proposed(store, title: "Deals Daily")
        XCTAssertEqual(logged, "skip: learned")
        XCTAssertTrue(offered.value.isEmpty)
        XCTAssertEqual(calls.value, 0)
    }

    func testAFewOfTheOnesItWouldSkipAreOfferedAnywaySoItCanFindOutIfItIsWrong() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12, deals: 20, dealsAccepted: 1)
        try store.setNotificationLearned(true)
        let (m, offered) = try liveMonitor(store, calls: Box(0), explore: 0.0)           // always explores
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Deals Daily", "Flash sale again: half price this weekend")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        let logged = await proposed(store, title: "Deals Daily")
        XCTAssertEqual(logged, "offer: explore")
    }

    func testWhenItIsNotSureTheLanguageModelDecides() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 12)
        try store.setNotificationLearned(true)
        let calls = Box(0)
        let (m, offered) = try liveMonitor(store, calls: calls)
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Stranger", "xyzzy plugh")                                                // nothing it has met before
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(offered.intent.first??.kind, .reply)
    }

    func testWithTooFewAnswersItIsLeftOutEntirely() async throws {
        let store = try T.store()
        try answeredHistory(store, each: 4, deals: 4, dealsAccepted: 1)                    // 8 answers
        try store.setNotificationLearned(true)
        let calls = Box(0)
        let (m, offered) = try liveMonitor(store, calls: calls)
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Deals Daily", "Flash sale again: half price this weekend")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown, "not enough to go on: the language model decides, as before")
        XCTAssertEqual(calls.value, 1)
        let recent = try XCTUnwrap(try store.episodes(origin: "notification").first { $0.createdAt.timeIntervalSinceNow > -60 })
        XCTAssertNil(recent.score)
    }

    // MARK: Earlier cases before the model

    /// A prediction from earlier cases, as `IntentRetriever` gives it: one generic candidate.
    private static func earlier(_ task: String, confident: Bool) -> IntentRetriever.Prediction {
        let c = IntentRetriever.Candidate(task: task, kind: .reply, share: 0.8, support: 3, similarity: 0.9, isGeneric: true, episodeIDs: ["notification:old"])
        return IntentRetriever.Prediction(candidates: [c], neighbors: [], declineShare: 0, confident: confident, fallback: c)
    }

    func testAConfidentPredictionFromEarlierCasesIsOfferedWithoutAskingTheModel() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered(), calls = Box(0)
        let m = monitor(store, offered: offered, model: answering(yes, calls: calls), predict: { _ in Self.earlier("send them the deck", confident: true) })
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you send the deck?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(offered.intent.first??.task, "send them the deck")
        XCTAssertEqual(calls.value, 0, "the model is not asked")
        let e = try XCTUnwrap(store.episodes(origin: "notification").first)
        XCTAssertEqual(e.proposed, "offer: reply")
        XCTAssertEqual(e.predictedTask, "send them the deck")
        XCTAssertEqual(try store.predictor(id: e.id), .retrieval, "so whether it was kept counts for earlier cases, not the model")
    }

    func testOtherwiseTheModelAnswersAndACloseEarlierRequestStandsInWhenItFails() async throws {
        struct Down: Error {}
        let withTask = ##"{"help":true,"kind":"reply","summary":"","task":"tell Priya the deck is coming"}"##
        for (model, expected, predictor) in [(answering(withTask), "tell Priya the deck is coming", TaskPredictor.model),
                                             (MockModel(contextChars: 40_000) { _ in throw Down() }, "send them the deck", .retrieval),
                                             (answering(yes), "send them the deck", .retrieval)] {
            let store = try T.store()
            try store.setNotificationLive([chat])
            let offered = Offered()
            let m = monitor(store, offered: offered, model: model, predict: { _ in Self.earlier("send them the deck", confident: false) })
            m.start()
            _ = await eventually { m.status.lastPoll != nil }
            try add("Priya Shah", "Can you send the deck? \(UUID().uuidString)")
            let shown = await eventually { !offered.value.isEmpty }
            m.stop()
            XCTAssertTrue(shown)
            XCTAssertEqual(offered.intent.first??.task, expected)
            XCTAssertEqual(try store.predictor(id: XCTUnwrap(store.episodes(origin: "notification").first).id), predictor)
        }
    }

    func testAnOfferCarriesOtherRequestsFromEarlierCasesThatCanBeReusedAsTheyAre() async throws {
        let store = try T.store()
        try store.setNotificationLive([chat])
        let offered = Offered()
        let main = IntentRetriever.Candidate(task: "send them the deck", kind: .reply, share: 0.6, support: 3, similarity: 0.9, isGeneric: true, episodeIDs: ["a"])
        let other = IntentRetriever.Candidate(task: "say thanks", kind: .reply, share: 0.2, support: 1, similarity: 0.7, isGeneric: true, episodeIDs: ["b"])
        let tied = IntentRetriever.Candidate(task: "reply that Friday works", kind: .reply, share: 0.2, support: 1, similarity: 0.7, isGeneric: false, episodeIDs: ["c"])
        let prediction = IntentRetriever.Prediction(candidates: [main, other, tied], neighbors: [], declineShare: 0, confident: true, fallback: main)
        let m = monitor(store, offered: offered, model: answering(yes), predict: { _ in prediction })
        m.start()
        defer { m.stop() }
        _ = await eventually { m.status.lastPoll != nil }
        try add("Priya Shah", "Can you send the deck?")
        let shown = await eventually { !offered.value.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(offered.intent.first??.task, "send them the deck")
        XCTAssertEqual(offered.intent.first??.alternatives, ["say thanks"], "not the task itself, nor one tied to its own case")
    }
}
