import XCTest
@testable import OffloadCore

final class PersonalModelTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let app = "com.test.chat"

    // MARK: The model by itself

    private func ex(_ features: [String], _ accepted: Bool) -> PersonalIntentModel.Example { .init(features: features, accepted: accepted) }

    /// Priya's messages are taken up, the deal sender's turned down, whatever they say.
    private func twoSenders(_ n: Int = 12) -> [PersonalIntentModel.Example] {
        (0..<n).flatMap { i in [
            ex(["S:priya", "A:chat", "bconfirm", "bdeck\(i % 3)"], true),
            ex(["S:deals", "A:chat", "bsale", "boff\(i % 3)"], false),
        ] }
    }

    func testItLearnsWhichSendersAndWordsAreTakenUp() {
        let m = PersonalIntentModel.train(twoSenders())
        XCTAssertGreaterThan(m.probability(["S:priya", "A:chat", "bhello"]), 0.8)
        XCTAssertLessThan(m.probability(["S:deals", "A:chat", "bhello"]), 0.2)
        XCTAssertGreaterThan(m.probability(["S:newperson", "A:chat", "bconfirm"]), 0.65, "an unknown sender with a word that has been taken up")
        XCTAssertLessThan(m.probability(["S:newperson", "A:chat", "bsale"]), 0.35, "and one with a word that has been turned down")
    }

    func testOnlyAnUnseenCaseShowsWhetherItLearnedOrJustRemembered() {
        // The sender is the clue here, but a word the model has only met in accepted offers also pulls up.
        let train = twoSenders()
        let m = PersonalIntentModel.train(train)
        let unseenButSimilar = m.probability(["S:stranger", "A:chat", "bconfirm", "bdeck1"])
        let unseenAndOdd = m.probability(["S:stranger", "A:chat", "bsale", "boff1"])
        XCTAssertGreaterThan(unseenButSimilar, unseenAndOdd + 0.4)
    }

    func testReadyOnlyWithEnoughAnswersOfBothKinds() {
        XCTAssertFalse(PersonalIntentModel.train([]).isReady)
        XCTAssertFalse(PersonalIntentModel.train(twoSenders(5)).isReady, "10 answers")
        let lopsided = (0..<30).map { ex(["S:a\($0)"], $0 < 28) }
        XCTAssertFalse(PersonalIntentModel.train(lopsided).isReady, "30 answers but only 2 turned down")
        XCTAssertTrue(PersonalIntentModel.train(twoSenders(10)).isReady, "20 answers, 10 of each")
        let m = PersonalIntentModel.train(twoSenders(10))
        XCTAssertEqual([m.accepted, m.dismissed, m.examples], [10, 10, 20])
    }

    func testTheSameAnswersAlwaysGiveTheSameModelAndSaneNumbers() {
        let a = PersonalIntentModel.train(twoSenders()), b = PersonalIntentModel.train(twoSenders())
        XCTAssertEqual(a.weights, b.weights)
        XCTAssertEqual(a.bias, b.bias)
        for features in [[], ["S:priya"], ["S:priya", "S:deals", "bconfirm", "bsale"], (0..<500).map { "x\($0)" }] {
            let p = a.probability(features)
            XCTAssertTrue(p >= 0 && p <= 1 && p.isFinite, "\(features.count) features -> \(p)")
        }
        XCTAssertEqual(PersonalIntentModel.train([]).probability(["S:x"]), 0.5, accuracy: 0.001, "no answers, no opinion")
    }

    func testWithoutAnythingToGoOnItFollowsTheUsualAnswer() {
        let mostlyNo = (0..<20).map { ex(["S:s\($0)"], $0 < 3) }
        let m = PersonalIntentModel.train(mostlyNo)
        XCTAssertLessThan(m.probability(["S:never-seen"]), 0.3, "most offers were turned down")
    }

    func testCheckingItOnAnswersItHasNotSeenBeatsGuessingWhenThereIsAPatternAndNotWhenThereIsNone() {
        let pattern = PersonalIntentModel.evaluate(twoSenders(15))
        XCTAssertEqual(pattern?.folds, 5)
        XCTAssertEqual(pattern?.examples, 30)
        XCTAssertEqual(pattern?.beatsBaseline, true)
        XCTAssertGreaterThan(pattern?.accuracy ?? 0, 0.95)
        // The answers have nothing to do with what the notifications look like.
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<40).map { i in ex(["S:s\(i % 4)", "b\(i)"], Bool.random(using: &generator)) }
        let flat = PersonalIntentModel.evaluate(noise)
        XCTAssertLessThan(flat?.accuracy ?? 1, 0.85, "it cannot find a pattern that is not there")
        XCTAssertNil(PersonalIntentModel.evaluate(twoSenders(3)), "6 answers cannot be split five ways")
    }

    func testTheCheckDoesNotDependOnTheOrderOfTheLog() {
        // Five senders in turn, answered by who they are: taking every fifth row for a fold would hold out one sender whole.
        let senders = [("a", true), ("b", true), ("c", false), ("d", false), ("e", true)]
        let cycling = (0..<40).map { i -> PersonalIntentModel.Example in
            let (name, takenUp) = senders[i % 5]
            return ex(["S:\(name)", "A:chat", "bw\(i % 7)"], takenUp)
        }
        let result = PersonalIntentModel.evaluate(cycling)
        XCTAssertGreaterThan(result?.accuracy ?? 0, 0.9)
        XCTAssertEqual(result?.beatsBaseline, true)
        XCTAssertEqual(PersonalIntentModel.evaluate(cycling), PersonalIntentModel.evaluate(cycling), "the same log, the same check")
        let reversed = PersonalIntentModel.evaluate(Array(cycling.reversed()))
        XCTAssertEqual(reversed?.accuracy ?? 0, result?.accuracy ?? 1, accuracy: 0.15, "and reading it the other way round gives much the same answer")
    }

    // MARK: Learning from the real log

    private func store() throws -> KnowledgeStore { try T.store() }

    /// A notification as the decider would log it, then answered.
    @discardableResult
    private func answered(_ store: KnowledgeStore, _ title: String, _ body: String, _ outcome: EpisodeOutcome, app: String? = nil, _ n: Int) throws -> String {
        let id = "notification:t\(n)-\(title)"
        try store.recordEpisode(
            Episode(id: id, createdAt: now.addingTimeInterval(Double(n)), origin: "notification", app: app ?? self.app, sender: try store.senderKey(title), proposed: "intervene"),
            titleAndBody: (title, body))
        if outcome != .pending { try store.resolveEpisode(id: id, outcome: outcome, at: now.addingTimeInterval(Double(n) + 1)) }
        return id
    }

    private func history(_ store: KnowledgeStore, each: Int = 12) throws {
        for i in 0..<each {
            try answered(store, "Priya Shah", "Can you confirm the Orion term sheet number \(i) by Friday?", .accepted, 2 * i)
            try answered(store, "Deals Daily", "Flash sale \(i): half price this weekend only", .dismissed, 2 * i + 1)
        }
    }

    func testItLearnsFromTheLogAndScoresANewNotificationTheWayItWasTold() throws {
        let store = try store()
        try history(store)
        let model = try store.personalModel()
        XCTAssertTrue(model.isReady)
        func p(_ title: String, _ body: String) throws -> Double { model.probability(try store.personalFeatures(for: NotificationEvent(app: app, title: title, body: body))) }
        XCTAssertGreaterThan(try p("Priya Shah", "Could you confirm the revised term sheet?"), 0.8)
        XCTAssertLessThan(try p("Deals Daily", "Another sale: half price"), 0.2)
        XCTAssertGreaterThan(try p("Someone New", "Can you confirm the term sheet by Friday?"), try p("Someone New", "Flash sale half price this weekend"),
                             "words alone carry over to a sender it has never met")
    }

    func testOnlyOffersThatWereAnsweredAreLearnedFrom() throws {
        let store = try store()
        try answered(store, "A", "yes please", .accepted, 1)
        try answered(store, "B", "no thanks", .dismissed, 2)
        try answered(store, "C", "still waiting", .pending, 3)
        try answered(store, "D", "lapsed", .expired, 4)
        try answered(store, "E", "taken to the assistant by hand", .selfTask, 5)
        try store.recordEpisode(Episode(id: "card:x", origin: "card", app: "offload.cards", outcome: .accepted))                    // no words: not a notification
        _ = try store.recordInstruction("Book a table", surface: "offload.do")
        let m = try store.personalModel()
        XCTAssertEqual([m.accepted, m.dismissed], [1, 1])
    }

    func testNothingButCodesIsUsed() throws {
        let store = try store()
        try history(store)
        let features = try store.personalExamples().flatMap(\.features)
        let everything = features.joined(separator: " ")
        for secret in ["Priya", "Orion", "term", "sheet", "Deals", "sale", "price", "Friday"] { XCTAssertFalse(everything.localizedCaseInsensitiveContains(secret), secret) }
        XCTAssertTrue(features.contains { $0.hasPrefix("S:") } && features.contains { $0.hasPrefix("A:") } && features.contains { $0.hasPrefix("T") || $0.hasPrefix("b") })
    }

    func testTheEvaluationAndTheScoresCanBeChecked() throws {
        let store = try store()
        try history(store, each: 15)
        XCTAssertEqual(try store.personalEvaluation()?.beatsBaseline, true)
        let all = try store.episodes(origin: "notification")
        for e in all { try store.setScore(id: e.id, e.outcome == .accepted ? 0.9 : 0.05) }          // a model that was right every time
        let bands = try store.personalCalibration()
        XCTAssertEqual(bands.count, 5)
        XCTAssertEqual(bands.reduce(0) { $0 + $1.answered }, all.count)
        let top = try XCTUnwrap(bands.last), bottom = try XCTUnwrap(bands.first)
        XCTAssertEqual(Double(top.accepted) / Double(top.answered), 1.0, accuracy: 0.01)
        XCTAssertEqual(bottom.accepted, 0)
    }

    func testTheSwitchIsOffUntilTheUserTurnsItOn() throws {
        let store = try store()
        XCTAssertFalse(try store.notificationLearned())
        try store.setNotificationLearned(true)
        XCTAssertTrue(try store.notificationLearned())
        try store.setNotificationLearned(false)
        XCTAssertFalse(try store.notificationLearned())
    }
}
