import XCTest
@testable import OffloadCore

/// Weights for earlier cases learned from the user's log: what they learn, when they are used, and when not.
final class IntentRankerTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let embedder = HashingEmbedder()
    override func setUp() async throws { store = try T.store() }

    /// Logs an accepted notification with what the user then asked, as the decider and the app do.
    @discardableResult
    func logged(_ title: String, _ body: String, daysAgo: Double, asked: String) throws -> String {
        let e = NotificationEvent(date: now.addingTimeInterval(-daysAgo * 86_400), app: "com.test.chat", title: title, body: body)
        let id = "notification:" + e.id
        try store.recordEpisode(Episode(id: id, createdAt: e.date, origin: "notification", app: e.app, sender: try store.senderKey(title),
                                        proposed: "offer: reply", verdict: "intervene", intent: "reply",
                                        context: KnowledgeStore.notificationContext(e)), titleAndBody: (title, body))
        try store.resolveEpisode(id: id, outcome: .accepted, at: e.date.addingTimeInterval(60), action: asked)
        return id
    }

    /// Four people who each always want the same thing done, writing the same three messages: what they wrote says
    /// nothing about the request, who wrote it says everything.
    static let people = [("Ann", "reply briefly"), ("Ben", "translate it"), ("Cat", "summarize it"), ("Dan", "say thanks")]
    static let messages = ["Can you look at the quarterly budget report", "Here is the draft of the onboarding guide",
                           "The client sent new comments on the proposal"]

    func logPeople(_ count: Int) throws {
        for i in 0..<count {
            let (who, ask) = Self.people[i % 4]
            try logged(who, Self.messages[(i / 4) % 3], daysAgo: Double(count - i), asked: ask)
        }
    }

    func testTheFitFindsTheFeatureThatTellsTheRequest() {
        var examples: [(x: [Double], y: Bool)] = []
        for i in 0..<400 {
            let same = i % 4 == 0
            examples.append(([Double(i % 7) / 7, 0, 0.5, same ? 1 : 0, 1, 0.3], same))
        }
        let (w, b) = LearnedRanker.fit(examples)
        XCTAssertGreaterThan(w[3], 2, "the same sender is what predicts a match")
        XCTAssertLessThan(abs(w[0]), w[3] / 3, "the cosine says little here")
        XCTAssertGreaterThan(LearnedRanker.probability([0.5, 0, 0.5, 1, 1, 0.3], w, b), 0.8)
        XCTAssertLessThan(LearnedRanker.probability([0.5, 0, 0.5, 0, 1, 0.3], w, b), 0.2)
    }

    func testWithTooFewRequestsTheHandSetWeightsStay() async throws {
        try logPeople(10)
        let r = try await IntentRanker.train(store: store, embedder: embedder, now: now)
        XCTAssertFalse(r.active)
        XCTAssertEqual(r.reason, "10 requests to learn from; it needs 40")
        XCTAssertEqual(try store.learnedRanker(), r, "the attempt is kept, to show")
        XCTAssertNil(IntentRetriever(store: store, embedder: embedder).ranker())
    }

    func testLearnedWeightsAreUsedWhenTheyDoAtLeastAsWellOnTheNewestRequests() async throws {
        try logPeople(60)
        let r = try await IntentRanker.train(store: store, embedder: embedder, now: now)
        XCTAssertTrue(r.active, r.reason)
        XCTAssertEqual(r.cases, 60)
        XCTAssertEqual(r.check.heldOut, 18)
        XCTAssertGreaterThanOrEqual(r.check.learnedRight, r.check.handRight)
        XCTAssertEqual(r.check.learnedConfidentWrong, 0)
        let weight = Dictionary(uniqueKeysWithValues: zip(LearnedRanker.featureNames, r.weights))
        XCTAssertGreaterThan(weight["same sender"]!, weight["cosine"]!, "\(weight)")

        // The retriever now ranks with them: Ben's message, whatever it says, is Ben's usual request.
        let event = NotificationEvent(date: now, app: "com.test.chat", title: "Ben", body: Self.messages[0])
        let p = try await IntentRetriever(store: store, embedder: embedder).predict(try .notification(event, store: store, now: now))
        XCTAssertTrue(p.learned)
        XCTAssertEqual(p.best?.task, "translate it")
        XCTAssertTrue(p.confident, "\(p.candidates)")

        let report = try await IntentPredictionEval.run(store: store, embedder: embedder)
        XCTAssertTrue(report.ranking.hasPrefix("learned"), report.ranking)
        let hand = try await IntentPredictionEval.run(store: store, embedder: embedder, ranking: .handSet)
        XCTAssertEqual(hand.ranking, "hand-set")
        XCTAssertGreaterThanOrEqual(report.confidentRight, hand.confidentRight)
    }

    func testOnlyActiveWeightsFromTheSameEmbedderAreUsed() throws {
        var r = LearnedRanker(weights: [1, 0, 0, 2, 0, 0], bias: -1, embedder: embedder.name, trainedAt: now, cases: 50, pairs: 900,
                              matches: 200, check: .init(), active: true, reason: "used")
        try store.setLearnedRanker(r)
        let retriever = IntentRetriever(store: store, embedder: embedder)
        XCTAssertEqual(retriever.ranker(), r)
        retriever.ranking = .handSet
        XCTAssertNil(retriever.ranker())
        retriever.ranking = .stored
        r.embedder = "apple.contextual"
        try store.setLearnedRanker(r)
        XCTAssertNil(retriever.ranker(), "another embedder's cosines mean something else")
        r.embedder = embedder.name
        r.active = false
        try store.setLearnedRanker(r)
        XCTAssertNil(retriever.ranker(), "weights that did worse than the hand-set ones are only shown")
        retriever.ranking = .learned(r)
        XCTAssertEqual(retriever.ranker(), r, "unless asked for, to compare")
    }
}
