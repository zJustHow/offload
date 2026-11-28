import XCTest
@testable import OffloadCore

/// The monitor and the watch lease, against a fixture of the system notification database. These use real
/// (short) pauses, because what they check is a loop that runs by itself.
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
    private func add(to db: Database? = nil, _ title: String = "Priya Shah", _ body: String = "Can you send the deck?") throws -> Int64 {
        let db = db ?? self.db!
        if try db.scalarInt("SELECT COUNT(*) FROM app") == 0 { try db.run("INSERT INTO app(identifier, badge) VALUES(?, 0)", [.text(chat)]) }
        let date = Date().timeIntervalSinceReferenceDate
        let uuid = Data(UUID().uuidString.utf8)
        let payload: [String: Any] = ["app": chat, "date": date, "req": ["titl": title, "body": body, "thre": "SMS;-;" + title], "uuid": uuid]
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        try db.run("INSERT INTO record(app_id, uuid, data, delivered_date, presented) VALUES(1, ?, ?, ?, 1)", [.blob(uuid), .blob(data), .double(date)])
        return db.lastInsertRowID
    }

    private let digest = ##"{"action":"digest","kind":"none","urgency":"low","why":"w","confidence":"high"}"##

    private func watcher(_ store: KnowledgeStore, owner: String?, calls: Box<Int> = Box(0), reader: URL? = nil) -> NotificationWatcher {
        let model = MockModel(contextChars: 40_000) { [digest] _ in calls.mutate { $0 += 1 }; return digest }
        return NotificationWatcher(
            reader: NotificationCenterReader(databaseURL: reader ?? path), store: store,
            decider: NotificationDecider(store: store, memory: nil, model: model), owner: owner)
    }

    private func eventually(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if condition() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
        return condition()
    }

    // MARK: Lease

    func testOnlyOneWatcherHoldsTheWatchAtATime() async throws {
        let store = try T.store()
        let calls = Box(0)
        let app = watcher(store, owner: "app:1", calls: calls), terminal = watcher(store, owner: "terminal:2", calls: calls)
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
        XCTAssertEqual(calls.value, 1, "decided once, not once per watcher")

        // The holder goes quiet (it crashed): the lease runs out and the other takes over.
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
}
