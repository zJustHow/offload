import XCTest
@testable import OffloadCore

/// What notification suggestions may keep and use, and how long a notification episode keeps what it said.
final class NotificationHistoryTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    override func setUp() async throws { store = try T.store() }

    func testTheSettingIsOnUntilTheUserTurnsItOff() throws {
        XCTAssertTrue(store.notificationHistoryEnabled(), "only a model on this Mac reads notifications")
        try store.setNotificationHistory(false)
        XCTAssertFalse(store.notificationHistoryEnabled())
        try store.setNotificationHistory(true)
        XCTAssertTrue(store.notificationHistoryEnabled())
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

    func testTheVectorsAndWeightsEarlierMatchingKeptAreDropped() throws {
        let db = try Database.inMemory()
        _ = try KnowledgeStore(db: db)
        try db.exec("CREATE TABLE episode_vec(episode_id TEXT, embedder TEXT, space TEXT, vec BLOB)")
        try db.exec("INSERT INTO meta(key, value) VALUES('retrieval.ranker', '{}')")
        _ = try KnowledgeStore(db: db)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name = 'episode_vec'"), 0)
        XCTAssertNil(try db.scalarText("SELECT value FROM meta WHERE key = 'retrieval.ranker'"))
    }
}
