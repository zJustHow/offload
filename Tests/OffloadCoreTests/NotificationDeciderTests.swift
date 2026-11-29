import XCTest
@testable import OffloadCore

final class NotificationDeciderTests: XCTestCase {
    var store: KnowledgeStore!
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let chat = "com.test.chat"

    override func setUp() async throws { store = try T.store() }

    private func event(_ title: String = "Priya Shah", _ body: String = "Can you confirm the Orion term sheet by Friday?", app: String? = nil, minutesAgo: Double = 1) -> NotificationEvent {
        NotificationEvent(date: now.addingTimeInterval(-minutesAgo * 60), app: app ?? chat, title: title, body: body)
    }

    private func decider(rules: NotificationRules = NotificationRules()) -> NotificationDecider { NotificationDecider(store: store, rules: rules) }

    private func history(_ sender: String, app: String? = nil, _ outcomes: [EpisodeOutcome]) throws {
        let key = try store.senderKey(sender)
        for (i, outcome) in outcomes.enumerated() {
            try store.recordEpisode(Episode(
                id: "h\(UUID().uuidString)\(i)", createdAt: now.addingTimeInterval(-86_400), origin: "notification", app: app ?? chat,
                sender: key, proposed: "intervene", outcome: outcome, outcomeAt: outcome == .pending ? nil : now.addingTimeInterval(-3_600)))
        }
    }

    private func repeated(_ outcome: EpisodeOutcome, _ n: Int) -> [EpisodeOutcome] { Array(repeating: outcome, count: n) }

    // MARK: The rules

    func testANotificationNoRuleSkipsIsWorthTheUsersAttention() throws {
        let d = try decider().decide(event(), now: now)
        XCTAssertEqual(d.action, .intervene)
        XCTAssertEqual(d.decidedBy, "default")
        XCTAssertTrue(NotificationAction.intervene.intervenes)
        XCTAssertFalse(NotificationAction.ignore.intervenes)
    }

    func testOneTimeCodesAreSkipped() throws {
        for body in ["Your verification code is 482913", "482913 是你的验证码，请勿泄露", "Use passcode 99120 to log in"] {
            let d = try decider().decide(event("Bank", body), now: now)
            XCTAssertEqual(d.action, .ignore, body)
            XCTAssertEqual(d.decidedBy, "rule", body)
        }
        XCTAssertEqual(try decider().decide(event("Cafe", "Table for 4 at 7:30 confirmed"), now: now).action, .intervene, "numbers alone do not make a code")
    }

    func testIgnoredAppsAndEmptyNotificationsAreSkipped() throws {
        var rules = NotificationRules(); rules.ignoredApps = ["com.test.noise"]
        let a = try decider(rules: rules).decide(event(app: "com.test.noise"), now: now)
        let b = try decider().decide(event("", ""), now: now)
        XCTAssertEqual([a.action, b.action], [.ignore, .ignore])
        XCTAssertEqual(try decider(rules: rules).decide(event(app: chat), now: now).action, .intervene)
    }

    // MARK: A sender whose offers the user turns down

    func testASenderWhoseOffersAreAlwaysTurnedDownIsSkipped() throws {
        try history("Deals Daily", repeated(.dismissed, 3))
        let d = try decider().decide(event("Deals Daily", "Flash sale ends tonight"), now: now)
        XCTAssertEqual(d.action, .ignore)
        XCTAssertEqual(d.decidedBy, "rule")
        XCTAssertTrue(d.why.contains("0 of the 3"), d.why)
    }

    func testTheRuleNeedsThreeOffersThatWereAcceptedOrDismissed() throws {
        try history("Deals Daily", repeated(.dismissed, 2))
        XCTAssertEqual(try decider().decide(event("Deals Daily", "Sale"), now: now).action, .intervene, "two is too few to say")
        try history("Deals Daily", repeated(.pending, 5) + repeated(.expired, 5) + repeated(.selfTask, 5))
        XCTAssertEqual(try decider().decide(event("Deals Daily", "Sale"), now: now).action, .intervene,
                       "offers still waiting, ones that lapsed and notifications taken to the assistant are not answers: they do not count")
        try history("Deals Daily", [.dismissed])
        XCTAssertEqual(try decider().decide(event("Deals Daily", "Sale"), now: now).action, .ignore, "the third dismissal")
    }

    func testLapsedOffersNeverSilenceAnyone() throws {
        try history("Busy Friend", repeated(.expired, 30))
        XCTAssertEqual(try decider().decide(event("Busy Friend", "hi"), now: now).action, .intervene, "away from the desk is not a no")
        try history("Busy Friend", repeated(.accepted, 1) + repeated(.dismissed, 2))
        XCTAssertEqual(try decider().decide(event("Busy Friend", "hi"), now: now).action, .intervene, "1 of 3 is a third")
    }

    func testFivePercentOrMoreIsEnoughToBeHeardAndLessIsNot() throws {
        try history("Almost", repeated(.dismissed, 19) + [.accepted])           // 1 of 20: exactly 5%
        XCTAssertEqual(try decider().decide(event("Almost", "hi"), now: now).action, .intervene)
        try history("Rare", repeated(.dismissed, 20) + [.accepted])             // 1 of 21: under 5%
        XCTAssertEqual(try decider().decide(event("Rare", "hi"), now: now).action, .ignore)
        try history("Often", repeated(.dismissed, 3) + repeated(.accepted, 2))
        XCTAssertEqual(try decider().decide(event("Often", "hi"), now: now).action, .intervene)
    }

    func testTheRatioIsOnlyBetweenAcceptedAndDismissedWhateverElseIsInTheLog() throws {
        // 1 of 21 answered offers accepted; other outcomes do not count.
        try history("Noisy", repeated(.dismissed, 20) + [.accepted] + repeated(.expired, 100) + repeated(.pending, 100) + repeated(.selfTask, 100))
        XCTAssertEqual(try decider().decide(event("Noisy", "hi"), now: now).action, .ignore)
        try history("Quiet", repeated(.dismissed, 19) + [.accepted] + repeated(.selfTask, 100))
        XCTAssertEqual(try decider().decide(event("Quiet", "hi"), now: now).action, .intervene, "1 of 20: selfTask does not dilute it")
    }

    func testASenderIsJudgedPerAppAndNotMixedUpWithOthers() throws {
        try history("Priya Shah", app: "com.test.other", repeated(.dismissed, 10))
        XCTAssertEqual(try decider().decide(event("Priya Shah"), now: now).action, .intervene, "the same name in another app is another sender")
        XCTAssertEqual(try decider().decide(event("Priya Shah", app: "com.test.other"), now: now).action, .ignore)
        XCTAssertEqual(try decider().decide(event("Someone Else", app: "com.test.other"), now: now).action, .intervene)
    }

    func testTheNumbersAreTheRulesToChange() throws {
        try history("Deals Daily", repeated(.dismissed, 3))
        var strict = NotificationRules(); strict.minDecisions = 5
        XCTAssertEqual(try decider(rules: strict).decide(event("Deals Daily", "Sale"), now: now).action, .intervene)
        try history("Half", repeated(.dismissed, 1) + [.accepted])
        var generous = NotificationRules(); generous.maxAcceptedShare = 0.6; generous.minDecisions = 2
        XCTAssertEqual(try decider(rules: generous).decide(event("Half", "hi"), now: now).action, .ignore, "1 of 2 is under 60%")
    }

    func testANotificationWithNoSenderHasNoSenderHistory() throws {
        XCTAssertEqual(try decider().decide(event("", "Your parcel is on its way"), now: now).action, .intervene)
    }

    // MARK: Logging

    func testShadowModeLogsOnceAndShowsNothing() throws {
        let d = decider()
        let first = try d.shadow(event(), now: now)
        XCTAssertEqual(first?.action, .intervene)
        XCTAssertNil(try d.shadow(event(), now: now), "the same notification is not logged twice")
        let logged = try XCTUnwrap(store.episodes(origin: "notification").first)
        XCTAssertEqual(logged.outcome, .pending)
        XCTAssertEqual(logged.proposed, "intervene")
        XCTAssertNil(logged.score, "nothing is estimated: the rules say yes or no")
    }

    func testASkippedNotificationsTextIsNeverKept() throws {
        try decider().shadow(event("Bank", "Your verification code is 482913. Wire 12345678 to Priya"), now: now)
        let dump = try store.db.query("SELECT group_concat(id||COALESCE(proposed,'')||sender||thread||COALESCE(action,'')||terms||COALESCE(context,''), ' ') FROM episodes") { $0.text(0) }.joined()
        for secret in ["482913", "12345678", "Priya", "Wire", "Bank"] { XCTAssertFalse(dump.localizedCaseInsensitiveContains(secret), secret) }
    }

    func testANotificationThatPassedTheRulesKeepsItsTextRedacted() throws {
        let e = event("Priya Shah", "Can you confirm the Orion term sheet? Card 4111 1111 1111 1111")
        XCTAssertEqual(try decider().shadow(e, now: now)?.action, .intervene)
        let context = try XCTUnwrap(try store.episode(id: "notification:" + e.id)?.context)
        XCTAssertTrue(context.contains("from: Priya Shah"), context)
        XCTAssertTrue(context.contains("Orion term sheet"), context)
        XCTAssertFalse(context.contains("4111"), "redacted like everything else kept here")
    }

    func testASkippedSenderCanComeBackBecauseSkippedNotificationsAreStillLogged() throws {
        let d = decider()
        try history("Mom", repeated(.dismissed, 3))
        let skipped = event("Mom", "Dinner Sunday?")
        XCTAssertEqual(try d.shadow(skipped, now: now)?.action, .ignore)
        // The skipped notification is later resolved as accepted.
        try store.resolveEpisode(id: "notification:" + skipped.id, outcome: .accepted, at: now)
        XCTAssertEqual(try d.decide(event("Mom", "Are you coming?", minutesAgo: 0), now: now).action, .intervene, "1 of 4 is 25%")
    }

    func testSilenceIsNotReadAsNoAndNothingIsClosedBehindTheUsersBack() throws {
        let d = decider()
        for i in 0..<5 { try d.shadow(event("Mom", "Dinner Sunday? \(i)", minutesAgo: 600 + Double(i)), now: now) }
        let later = now.addingTimeInterval(48 * 3_600)
        try d.shadow(event("Priya Shah", "Hello", minutesAgo: -48 * 60), now: later)     // two days on, a new one arrives
        XCTAssertTrue(try store.episodes(origin: "notification").allSatisfy { $0.outcome == .pending }, "nothing was observed, so nothing is concluded")
        XCTAssertEqual(try d.decide(event("Mom", "Still there?", minutesAgo: -48 * 60), now: later).action, .intervene, "five unanswered messages do not silence her")
    }

    func testTheWholeLoopLearnsFromWhatTheUserDoes() throws {
        let d = decider()
        // The user asks the assistant for exactly what Priya's notification needed.
        try d.shadow(event(), now: now)
        XCTAssertEqual(try store.linkSelfTask("Draft a reply to Priya about the Orion term sheet", at: now), "notification:" + event().id)
        XCTAssertEqual(try store.episode(id: "notification:" + event().id)?.outcome, .selfTask)
        // Three offers for a promo sender, each dismissed.
        for (i, minutes) in [30.0, 20, 10].enumerated() {
            let promo = event("Deals Daily", "Flash sale ends tonight \(i)", minutesAgo: minutes)
            try d.shadow(promo, now: now)
            try store.resolveEpisode(id: "notification:" + promo.id, outcome: .dismissed, at: now)
        }
        XCTAssertEqual(try d.decide(event("Deals Daily", "Flash sale again"), now: now).action, .ignore)
        XCTAssertEqual(try d.decide(event("Priya Shah", "One more thing"), now: now).action, .intervene)
    }
}
