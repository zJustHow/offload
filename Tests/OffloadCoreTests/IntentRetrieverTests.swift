import XCTest
@testable import OffloadCore

/// Predicting the user's request from earlier cases like the current one, without a model: vectors kept with the
/// context, ranking, what may be suggested as it is, the replay, and the cases handed to the recognizer.
final class IntentRetrieverTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let embedder = HashingEmbedder()
    override func setUp() async throws { store = try T.store() }

    /// Logs a notification that passed the rules, as the decider does, and resolves it a minute later with `asked`.
    @discardableResult
    func logged(_ title: String, _ body: String, app: String = "com.test.chat", daysAgo: Double, outcome: EpisodeOutcome,
                asked: String? = nil, intent: String? = "reply") throws -> String {
        let e = NotificationEvent(date: now.addingTimeInterval(-daysAgo * 86_400), app: app, title: title, body: body)
        let id = "notification:" + e.id
        try store.recordEpisode(Episode(id: id, createdAt: e.date, origin: "notification", app: app, sender: try store.senderKey(title),
                                        proposed: "offer: reply", verdict: "intervene", intent: intent,
                                        context: KnowledgeStore.notificationContext(e)), titleAndBody: (title, body))
        if outcome != .pending { try store.resolveEpisode(id: id, outcome: outcome, at: e.date.addingTimeInterval(60), action: asked) }
        return id
    }

    func predict(_ title: String, _ body: String, app: String = "com.test.chat", at date: Date? = nil) async throws -> IntentRetriever.Prediction {
        let event = NotificationEvent(date: date ?? now, app: app, title: title, body: body)
        return try await IntentRetriever(store: store, embedder: embedder).predict(try .notification(event, store: store, now: date ?? now))
    }

    func testWhatTheUserAskedAboutSimilarMessagesIsSuggestedAgain() async throws {
        try logged("Alice", "Can you send me the slides from the planning meeting?", daysAgo: 3, outcome: .accepted, asked: "send them the slides")
        try logged("Bob", "Could you send me the slides from the planning meeting today?", daysAgo: 10, outcome: .accepted, asked: "Send them the slides.")
        try logged("Carol", "Lunch on the terrace tomorrow?", daysAgo: 5, outcome: .accepted, asked: "say yes to lunch")
        try logged("Deals Daily", "50% off all shoes this weekend", app: "com.test.shop", daysAgo: 2, outcome: .dismissed)

        let p = try await predict("Dan", "Please send me the slides from the planning meeting")
        let best = try XCTUnwrap(p.best)
        XCTAssertEqual(best.task, "send them the slides", "two wordings of one request are one candidate, worded as most recently")
        XCTAssertEqual(best.support, 2)
        XCTAssertEqual(best.kind, .reply)
        XCTAssertTrue(best.isGeneric)
        XCTAssertTrue(p.confident, "\(p.candidates)")
        XCTAssertFalse(p.candidates.contains { $0.task == "say yes to lunch" }, "an unrelated case is not counted")
    }

    func testARequestTiedToItsCaseIsNotSuggestedConfidently() async throws {
        try logged("Carol", "Lunch on the terrace this week?", daysAgo: 5, outcome: .accepted, asked: "reply that Friday at noon works")
        try logged("Carol", "Lunch on the terrace next week?", daysAgo: 20, outcome: .accepted, asked: "reply that Friday at noon works")
        let p = try await predict("Carol", "Lunch on the terrace again?")
        XCTAssertEqual(p.best?.task, "reply that Friday at noon works")
        XCTAssertEqual(p.best?.isGeneric, false)
        XCTAssertFalse(p.confident, "it names a day and a time that belong to the earlier lunch")
    }

    func testDeclinedHelpWeighsAgainstASuggestion() async throws {
        for day in [2.0, 4, 6] { try logged("Team Bot", "Build finished for the nightly release branch", daysAgo: day, outcome: .dismissed) }
        try logged("Team Bot", "Build finished for the nightly release branch", daysAgo: 8, outcome: .accepted, asked: "summarize the build log")
        let p = try await predict("Team Bot", "Build finished for the nightly release branch")
        XCTAssertGreaterThan(p.declineShare, 0.5)
        XCTAssertFalse(p.confident, "the user mostly turned this down")
    }

    func testOnlyCasesAnsweredBeforeTheQueryCount() async throws {
        try logged("Alice", "Can you send me the slides from the planning meeting?", daysAgo: 1, outcome: .accepted, asked: "send them the slides")
        let before = try await predict("Dan", "Please send me the slides from the planning meeting", at: now.addingTimeInterval(-2 * 86_400))
        XCTAssertTrue(before.candidates.isEmpty, "a case from the future says nothing")
        let after = try await predict("Dan", "Please send me the slides from the planning meeting")
        XCTAssertEqual(after.best?.task, "send them the slides")
    }

    func testAVectorLastsAsLongAsItsContext() async throws {
        let old = try logged("Alice", "Can you send me the slides?", daysAgo: 200, outcome: .accepted, asked: "send them the slides")
        try logged("Bob", "Lunch tomorrow?", daysAgo: 1, outcome: .accepted, asked: "say yes")
        try await store.syncAllEpisodeVectors(embedder: embedder)
        XCTAssertEqual(try store.episodeVectorCount(embedder: embedder.name), 2)
        let again = try await store.syncEpisodeVectors(embedder: embedder)
        XCTAssertEqual(again, 0, "nothing is embedded twice")

        try store.pruneEpisodeContext(now: now)
        try await store.syncAllEpisodeVectors(embedder: embedder)
        XCTAssertEqual(try store.episodeVectorCount(embedder: embedder.name), 1, "the vector goes with the context it was made from")
        XCTAssertNil(try store.episode(id: old)?.context)

        try await store.syncAllEpisodeVectors(embedder: Renamed())
        XCTAssertEqual(try store.episodeVectorCount(embedder: embedder.name), 1, "another embedder's vectors sit beside them")
        try store.pruneEpisodeVectors(keeping: "hash.renamed")
        XCTAssertEqual(try store.episodeVectorCount(embedder: embedder.name), 0, "until the ones not in use are pruned")
    }

    func testWhatIsEmbeddedLeavesOutLabelsSendersAndMenus() {
        let note = KnowledgeStore.notificationContext(NotificationEvent(app: "a", title: "Priya", subtitle: "Orion", body: "Can we move\nthe call?"))
        XCTAssertEqual(EpisodeContext.embeddable(note, origin: "notification"), "Orion\nCan we move\nthe call?")
        XCTAssertEqual(EpisodeContext.words(note), "Priya\nOrion\nCan we move\nthe call?")
        let screen = "File\nEdit\nView\nInbox\nPriya: can you send the deck?\nOK"
        XCTAssertEqual(EpisodeContext.embeddable(screen, origin: "screen"), "File\nEdit\nView\nInbox\nPriya: can you send the deck?")
        XCTAssertEqual(EpisodeContext.embeddable(String(repeating: "word ", count: 400), origin: "screen").count, 600, "only the newest text")
    }

    func testScreensAreComparedWithScreensOfTheSameKind() async throws {
        for (i, ask) in ["summarize this article", "summarize this article"].enumerated() {
            let id = "screen:\(i)"
            try store.recordEpisode(Episode(id: id, createdAt: now.addingTimeInterval(Double(-i - 1) * 86_400), origin: "screen", app: "com.apple.Safari",
                                            proposed: "offer: research", intent: "research",
                                            context: "Reader\nThe economics of container shipping and why freight rates rose \(i)"))
            try store.resolveEpisode(id: id, outcome: .accepted, at: now.addingTimeInterval(Double(-i - 1) * 86_400 + 60), action: ask)
        }
        let retriever = IntentRetriever(store: store, embedder: embedder)
        let p = try await retriever.predict(.screen("Reader\nThe economics of container shipping and freight rates", appKey: "com.apple.Safari", now: now))
        XCTAssertEqual(p.best?.task, "summarize this article")
        XCTAssertEqual(p.best?.kind, .research)
        let precedents = await retriever.precedents(for: .screen("Reader\nThe economics of container shipping and freight rates", appKey: "com.apple.Safari", now: now))
        XCTAssertEqual(precedents.first?.relation, .similarContext)
        XCTAssertEqual(precedents.first?.request, "summarize this article")
    }

    func testOnlyRequestsFreeOfParticularsAreGeneric() {
        for generic in ["summarize this", "reply politely that I can't make it", "翻译成中文", "帮我回复"] {
            XCTAssertTrue(IntentRetriever.isGeneric(generic), generic)
        }
        for particular in ["reply that Friday works", "回复说明天可以", "call me at 3pm", "check https://example.com", "reply \"see you\"",
                           "email Barack Obama the deck", "[REDACTED:email] about it", String(repeating: "long ", count: 20)] {
            XCTAssertFalse(IntentRetriever.isGeneric(particular), particular)
        }
    }

    func testTwoWordingsOfOneRequestAreAlike() {
        XCTAssertEqual(IntentRetriever.similarity("send them the slides", "Send them the slides!"), 1)
        XCTAssertGreaterThanOrEqual(IntentRetriever.similarity("帮我回复他说好的", "帮我回复他好的"), 0.6)
        XCTAssertLessThan(IntentRetriever.similarity("send them the slides", "book a table for two"), 0.2)
    }

    func testTheReplayPredictsEachRequestFromEarlierCasesOnly() async throws {
        for (day, who) in [(30.0, "Alice"), (20, "Bob"), (10, "Erin")] {
            try logged(who, "Can you send me the slides from the planning meeting?", daysAgo: day, outcome: .accepted, asked: "send them the slides")
        }
        try logged("Carol", "Lunch on the terrace?", daysAgo: 5, outcome: .accepted, asked: "say yes to lunch")
        let report = try await IntentPredictionEval.run(store: store, embedder: embedder, samples: 2)
        XCTAssertEqual(report.cases, 4)
        XCTAssertEqual(report.embedded, 4)
        XCTAssertEqual(report.close1, 2, "the first slides request and the lunch had nothing before them like them")
        XCTAssertEqual(report.samples.map(\.sent), ["send them the slides", "say yes to lunch"])
        XCTAssertTrue(IntentPredictionEval.format(report).contains("cases          : 4"))
        XCTAssertTrue(IntentPredictionEval.format(.init()).hasPrefix("No requests to replay yet"))
    }

    func testTheRecognizerShowsSimilarCasesAfterTheSameSenderAndOnlyOnce() async throws {
        let sameSender = IntentPrecedent(relation: .samePerson, outcome: .accepted, request: "say yes", date: now)
        let sameApp = IntentPrecedent(relation: .sameApp, outcome: .accepted, request: "ignore it", date: now.addingTimeInterval(-60))
        let similar = IntentPrecedent(relation: .similarContext, outcome: .accepted, request: "send them the slides",
                                      context: "text: can I get the slides?", date: now.addingTimeInterval(-120))
        XCTAssertEqual(IntentRecognizer.merge([sameSender, sameApp], [similar, sameApp], limit: 4), [sameSender, similar, sameApp])
        XCTAssertEqual(IntentRecognizer.merge([sameSender, sameApp], [similar], limit: 2), [sameSender, similar])

        let seen = Box<[CompletionRequest]>([])
        let r = IntentRecognizer(model: MockModel(contextChars: 40_000) { req in seen.mutate { $0.append(req) }; return #"{"help":false}"# })
        r.history = { _ in [sameSender] }
        r.similarCases = { _ in [similar] }
        _ = try await r.recognize(NotificationEvent(app: "com.test.chat", title: "Dan", body: "Slides please"))
        let user = try XCTUnwrap(seen.value.first?.messages.last?.text)
        XCTAssertTrue(user.contains("- a similar case, it said: \"text: can I get the slides?\", the user accepted, and asked: \"send them the slides\""), user)
    }

    // MARK: - Before the model

    private func prediction(confident: Bool, generic: Bool = true) -> IntentRetriever.Prediction {
        let c = IntentRetriever.Candidate(task: "send them the slides", kind: .reply, share: 0.8, support: 3, similarity: 0.9,
                                          isGeneric: generic, episodeIDs: ["notification:old"])
        return IntentRetriever.Prediction(candidates: [c], neighbors: [], declineShare: 0, confident: confident, fallback: generic ? c : nil)
    }

    func testEarlierCasesAnswerAloneWhenConfidentAndStandInWhenTheModelFails() async {
        struct Down: Error {}
        let calls = Box(0)
        let modelTask = NotificationIntent(worthHelping: true, kind: .booking, task: "book the room")
        func answer(_ intent: NotificationIntent) -> @Sendable () async throws -> NotificationIntent { { calls.mutate { $0 += 1 }; return intent } }

        var c = await IntentRetriever.choose(prediction(confident: true), recognize: answer(modelTask))
        XCTAssertEqual(c.intent?.task, "send them the slides")
        XCTAssertEqual(c.predictor, .retrieval)
        XCTAssertEqual(calls.value, 0, "a confident prediction is the answer: the model is not asked")

        c = await IntentRetriever.choose(prediction(confident: false), recognize: answer(modelTask))
        XCTAssertEqual(c.intent, modelTask)
        XCTAssertEqual(c.predictor, .model)

        c = await IntentRetriever.choose(prediction(confident: false), recognize: answer(NotificationIntent(worthHelping: true, kind: .booking)))
        XCTAssertEqual(c.intent, NotificationIntent(worthHelping: true, kind: .booking, task: "send them the slides"), "the model's kind, an earlier task")
        XCTAssertEqual(c.predictor, .retrieval)

        c = await IntentRetriever.choose(prediction(confident: false), recognize: answer(NotificationIntent(worthHelping: false)))
        XCTAssertEqual(c.intent, NotificationIntent(worthHelping: false), "the model's no stands")
        XCTAssertNil(c.predictor)

        c = await IntentRetriever.choose(prediction(confident: false)) { throw Down() }
        XCTAssertEqual(c.intent?.task, "send them the slides")
        XCTAssertEqual(c.predictor, .retrieval)
        XCTAssertNotNil(c.modelError)

        c = await IntentRetriever.choose(prediction(confident: false)) { throw CancellationError() }
        XCTAssertNil(c.intent, "a cancelled request stays cancelled")

        c = await IntentRetriever.choose(prediction(confident: false, generic: false)) { throw Down() }
        XCTAssertNil(c.intent, "a request tied to its own case does not stand in")

        c = await IntentRetriever.choose(prediction(confident: false), recognize: nil)
        XCTAssertEqual(c.predictor, .retrieval, "no model at all: the close earlier request")
        c = await IntentRetriever.choose(nil, recognize: nil)
        XCTAssertNil(c.intent)
    }

    func testWhatWasKeptIsCountedByWhoWroteTheTask() async throws {
        let rows: [(String, String, TaskPredictor, Bool)] = [("Alice", "send them the slides", .retrieval, true),
                                                             ("Bob", "reply later", .model, false), ("Erin", "say yes", .model, true)]
        for (i, (who, task, predictor, kept)) in rows.enumerated() {
            let id = try logged(who, "message \(i)", daysAgo: Double(3 - i), outcome: .accepted, asked: task)
            try store.setIntent(id: id, NotificationIntent(worthHelping: true, kind: .reply, task: task))
            try store.setPredictor(id: id, predictor)
            try store.setTaskKept(id: id, kept)
        }
        XCTAssertEqual(try store.taskKeptByPredictor().map { "\($0.predictor.rawValue) \($0.shown) \($0.kept)" }, ["model 2 1", "retrieval 1 1"])
        let report = try await IntentPredictionEval.run(store: store, embedder: embedder)
        XCTAssertEqual(report.modelCases, 2, "a task earlier cases wrote is not the model's baseline")
        let text = IntentPredictionEval.format(report)
        XCTAssertTrue(text.contains("shown, from language model: 2 answered, sent unchanged 50%"), text)
        XCTAssertTrue(text.contains("shown, from earlier cases: 1 answered, sent unchanged 100%"), text)
    }
}


/// Another embedder, as far as stored vectors are concerned.
private struct Renamed: Embedder {
    let name = "hash.renamed"
    func embed(_ texts: [String]) async throws -> [EmbeddedVector?] { try await HashingEmbedder(dimension: 64).embed(texts) }
}
