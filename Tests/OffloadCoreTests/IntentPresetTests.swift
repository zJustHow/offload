import XCTest
@testable import OffloadCore

/// Common requests offered before the user's log can suggest anything: matched by sample contexts, words and app,
/// worded in the user's language, and kept apart from the user's own cases.
final class IntentPresetTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    override func setUp() async throws { store = try T.store() }

    let invitation = """
        Inbox\nInvitation: Design review\nOrganizer: Lina Park\nWhen: Thursday, December 4, 3:00 PM – 4:00 PM\nJoin Zoom Meeting\nMeeting ID: 938 22 4410\nAccept  Tentative  Decline
        """
    let form = "报名表\n姓名 *\n手机号 *\n邮箱\n请选择所在城市\n提交"

    func predict(_ text: String, app: String = "com.google.Chrome", embedder: Embedder = HashingEmbedder()) async throws -> IntentRetriever.Prediction {
        try await IntentRetriever(store: store, embedder: embedder).predict(.screen(text, appKey: app, now: now))
    }

    func testANewUserIsOfferedTheCommonRequestAScreenCallsFor() async throws {
        let p = try await predict(invitation)
        XCTAssertTrue(p.candidates.isEmpty, "nothing of the user's yet")
        XCTAssertEqual(p.presets.first?.preset, "add-calendar", "\(p.presets)")
        XCTAssertEqual(p.presets.first?.task, "Add this to my calendar")
        XCTAssertEqual(p.presets.first?.kind, .booking)
        XCTAssertFalse(p.confident, "a preset never answers without the model")
        XCTAssertEqual(p.fallback?.preset, "add-calendar", "but it opens the input at once, and stands in when the model fails")
        XCTAssertEqual(p.fallback?.predictor, .preset)
        XCTAssertEqual(p.offerable.first?.task, "Add this to my calendar")

        let precedents = await IntentRetriever(store: store, embedder: HashingEmbedder()).precedents(for: .screen(invitation, appKey: "com.google.Chrome", now: now))
        XCTAssertTrue(precedents.isEmpty, "never shown to a model as the user's history")
    }

    func testAScreenNoPresetIsForGetsNone() async throws {
        let p = try await predict("Home\nSearch\nYour Library\nNow playing\nBlinding Lights\n2:13 / 3:20\nShuffle  Repeat", app: "com.spotify.client")
        XCTAssertTrue(p.presets.isEmpty, "\(p.presets)")
        XCTAssertNil(p.fallback)
    }

    func testItIsWordedInTheUsersLanguage() async throws {
        let fresh = try await predict(form)
        XCTAssertEqual(fresh.presets.first?.task, "帮我填写这个表单", "no requests yet: the screen's language")
        for (i, request) in ["回复他说可以", "帮我总结一下", "加到日历里"].enumerated() {
            try store.recordEpisode(Episode(id: "screen:\(i)", createdAt: now.addingTimeInterval(-Double(i + 1) * 86_400), origin: "screen",
                                            app: "com.apple.Safari", proposed: "double-tap", context: "Weather\nSan Francisco\n61°"))
            try store.resolveEpisode(id: "screen:\(i)", outcome: .accepted, at: now.addingTimeInterval(-Double(i + 1) * 86_400 + 60), action: request)
        }
        let english = try await predict(invitation)
        XCTAssertEqual(english.presets.first?.task, "加入日程", "an English screen, worded as this user asks")
        XCTAssertEqual(IntentPreset.language(context: "Inbox", requests: ["reply yes", "summarize this", "add it", "回复"]), .en)
    }

    func testTheUsersOwnRequestComesFirstAndIsNotRepeated() async throws {
        for (i, day) in [2.0, 5].enumerated() {
            let id = "screen:own\(i)", at = now.addingTimeInterval(-day * 86_400)
            try store.recordEpisode(Episode(id: id, createdAt: at, origin: "screen", app: "com.google.Chrome", proposed: "double-tap", intent: "booking",
                                            context: invitation))
            try store.resolveEpisode(id: id, outcome: .accepted, at: at.addingTimeInterval(60), action: "add this to my calendar")
        }
        let p = try await predict(invitation)
        XCTAssertEqual(p.best?.task, "add this to my calendar")
        XCTAssertFalse(p.presets.contains { $0.preset == "add-calendar" }, "the same request, worded as the user does, is theirs")
        XCTAssertEqual(p.fallback?.preset, nil)
    }

    func testCasesLikeThisMostlyDeclinedGetNoPresetInTheModelsPlace() async throws {
        for i in 0..<3 {
            let id = "screen:no\(i)", at = now.addingTimeInterval(-Double(i + 1) * 86_400)
            try store.recordEpisode(Episode(id: id, createdAt: at, origin: "screen", app: "com.google.Chrome", proposed: "double-tap", context: invitation))
            try store.resolveEpisode(id: id, outcome: .dismissed, at: at.addingTimeInterval(60))
        }
        let p = try await predict(invitation)
        XCTAssertGreaterThan(p.declineShare, 0.5)
        XCTAssertFalse(p.presets.isEmpty, "still offered under the input")
        XCTAssertNil(p.fallback, "but not put in it")
    }

    func testAModelThatFailsHandsOverToThePreset() async throws {
        let p = try await predict(invitation)
        let choice = await IntentRetriever.choose(p) { throw IntentError.unreadable }
        XCTAssertEqual(choice.intent?.task, "Add this to my calendar")
        XCTAssertEqual(choice.predictor, .preset)
        let answered = await IntentRetriever.choose(p) { NotificationIntent(worthHelping: true, kind: .booking, task: "accept the design review") }
        XCTAssertEqual(answered.predictor, .model, "the model's own task wins")
    }

    func testWordsAndTheAppStillMatchWhenTheEmbedderIsDown() async throws {
        let p = try await predict(form, embedder: Down())
        XCTAssertEqual(p.presets.first?.preset, "fill-form")
    }

    func testAOneThatCountsNothingDoesNotTieARequestToItsCase() {
        for generic in ["看一下", "回复一下", "总结一下", "一起吃饭", "帮我写一个回复", "查一下这个"] {
            XCTAssertTrue(IntentRetriever.isGeneric(generic), generic)
        }
        for tied in ["三点开会", "订两个位子", "改到五号", "一号前交", "回复说 3 点可以", "回复他说周一可以"] {
            XCTAssertFalse(IntentRetriever.isGeneric(tied), tied)
        }
    }

    func testLatinKeywordsMatchWholeWordsAndChineseOnesAnywhere() {
        XCTAssertEqual(IntentPreset.keywordHits(["reply", "due"], in: "click reply to answer"), 1)
        XCTAssertEqual(IntentPreset.keywordHits(["due"], in: "the procedure is done"), 0, "not inside another word")
        XCTAssertEqual(IntentPreset.keywordHits(["reply all"], in: "reply  forward\nreply all"), 1)
        XCTAssertEqual(IntentPreset.keywordHits(["提交", "必填"], in: "姓名（必填）请提交"), 2)
    }

    func testTheBundledCasesStayMatched() async throws {
        // Words and app alone (the hashing embedder has no sense of meaning): what any embedder starts from.
        let r = try await IntentPresetEval.run(embedder: HashingEmbedder())
        XCTAssertEqual(r.wrong, 0, IntentPresetEval.format(r))
        XCTAssertEqual(r.falseOffers, 0, IntentPresetEval.format(r))
        XCTAssertGreaterThanOrEqual(r.right, 18, IntentPresetEval.format(r))

        let down = try await IntentPresetEval.run(embedder: Down())
        XCTAssertEqual(down.falseOffers, 0, "no embedder at all: " + IntentPresetEval.format(down))
        XCTAssertGreaterThanOrEqual(down.right, 17, IntentPresetEval.format(down))
    }

    func testEveryPresetIsComplete() {
        XCTAssertEqual(Set(IntentPreset.all.map(\.id)).count, IntentPreset.all.count)
        for p in IntentPreset.all {
            XCTAssertFalse(p.task(in: .en).isEmpty, p.id)
            XCTAssertFalse(p.task(in: .zh).isEmpty, p.id)
            XCTAssertTrue(IntentRetriever.isGeneric(p.task(in: .en)) && IntentRetriever.isGeneric(p.task(in: .zh)), "offered as they are: \(p.id)")
            XCTAssertGreaterThanOrEqual(p.examples.count, 4, p.id)
            XCTAssertTrue(p.keywords.allSatisfy { $0 == $0.lowercased() }, p.id)
        }
        let evaluated = Set(IntentPresetEval.cases.compactMap(\.expected))
        XCTAssertEqual(evaluated, Set(IntentPreset.all.map(\.id)), "each is measured")
        let samples = Set(IntentPreset.all.flatMap(\.examples))
        XCTAssertTrue(IntentPresetEval.cases.allSatisfy { !samples.contains($0.text) }, "measured on texts it was not written from")
    }
}

private struct Down: Embedder {
    var name: String { "oai.down" }
    func embed(_ texts: [String]) async throws -> [EmbeddedVector?] { throw URLError(.cannotConnectToHost) }
}
