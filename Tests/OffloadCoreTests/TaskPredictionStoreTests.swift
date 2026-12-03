import XCTest
@testable import OffloadCore

final class TaskPredictionStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    private func snapshot(_ id: String, offset: TimeInterval = -60) -> TaskContextSnapshot {
        TaskContextSnapshot(id: id, capturedAt: now.addingTimeInterval(offset), appID: "test.mail", title: "Inbox")
    }

    func testOnlySubmittedFeedbackKnownBeforeTheCutoffBecomesAnExample() throws {
        let store = try T.store()
        let older = snapshot("older", offset: -180)
        let newer = snapshot("newer", offset: -120)
        let lateAnswer = snapshot("late-answer")
        let current = snapshot("current", offset: 0)
        let stale = snapshot("stale", offset: -KnowledgeStore.contextRetention - 100)
        for capture in [older, newer, lateAnswer, current, stale] { try store.recordTaskContext(capture) }

        try store.recordTaskPredictionFeedback(snapshotID: older.id, kind: .submitted, request: "Write a reply",
                                               at: now.addingTimeInterval(-20))
        try store.recordTaskPredictionFeedback(snapshotID: newer.id, kind: .submitted, request: "Summarize the thread",
                                               at: now.addingTimeInterval(-30))
        try store.recordTaskPredictionFeedback(snapshotID: lateAnswer.id, kind: .submitted, request: "Find the invoice", at: now)
        try store.recordTaskPredictionFeedback(snapshotID: current.id, kind: .submitted, request: "Check the date", at: now)
        try store.recordTaskPredictionFeedback(snapshotID: stale.id, kind: .submitted, request: "Archive it",
                                               at: now.addingTimeInterval(-40))

        XCTAssertEqual(try store.taskPredictionExamples(before: now).map(\.snapshot.id), [older.id, newer.id])
        XCTAssertEqual(try store.taskPredictionExamples(before: now, limit: 1).map(\.request), ["Write a reply"])
        XCTAssertEqual(try store.taskPredictionExamples(before: now, limit: 0), [])
        XCTAssertEqual(Set(try store.taskPredictionExamples(before: now.addingTimeInterval(1)).map(\.snapshot.id)),
                       Set([older.id, newer.id, lateAnswer.id, current.id]))
    }

    func testCopiedShownSuggestionsAreExcludedAndEditedSuggestionsAreKept() throws {
        let store = try T.store()
        let copied = snapshot("copied")
        let edited = snapshot("edited")
        let authored = snapshot("authored")
        let abandoned = snapshot("abandoned")
        let candidate = TaskPredictionCandidate(id: "draft", task: "Draft a reply", source: .model)
        for capture in [copied, edited, authored, abandoned] { try store.recordTaskContext(capture) }
        for capture in [copied, edited, abandoned] {
            try store.recordTaskPrediction(snapshotID: capture.id, candidates: [candidate], at: now.addingTimeInterval(-30))
        }
        try store.recordTaskPrediction(snapshotID: authored.id, candidates: [], at: now.addingTimeInterval(-30))

        for capture in [edited, abandoned] {
            try store.recordTaskPredictionFeedback(snapshotID: capture.id, kind: .selected, candidateID: candidate.id,
                                                   at: now.addingTimeInterval(-24))
        }
        try store.recordTaskPredictionFeedback(snapshotID: copied.id, kind: .submitted, request: " Draft a reply\n",
                                               at: now.addingTimeInterval(-20))
        try store.recordTaskPredictionFeedback(snapshotID: edited.id, kind: .submitted, request: "Draft a reply in Chinese",
                                               at: now.addingTimeInterval(-10))
        try store.recordTaskPredictionFeedback(snapshotID: authored.id, kind: .submitted, request: "Draft a reply",
                                               at: now.addingTimeInterval(-18))
        try store.recordTaskPredictionFeedback(snapshotID: abandoned.id, kind: .dismissed, at: now.addingTimeInterval(-9))

        let examples = try store.taskPredictionExamples(before: now)
        XCTAssertEqual(examples.map(\.snapshot.id), [edited.id, authored.id])
        XCTAssertEqual(examples.map(\.request), ["Draft a reply in Chinese", "Draft a reply"])
        XCTAssertEqual(examples.map(\.wasEdited), [true, false])
    }

    func testAttributionCannotUseAnotherSnapshotOrAFuturePresentation() throws {
        let store = try T.store()
        let shown = snapshot("shown")
        let other = snapshot("other")
        for capture in [shown, other] { try store.recordTaskContext(capture) }
        let candidate = TaskPredictionCandidate(task: "Summarize this", source: .history)
        let tooEarly = now.addingTimeInterval(-61)
        let presented = now.addingTimeInterval(-20)

        XCTAssertThrowsError(try store.recordTaskPrediction(snapshotID: shown.id, candidates: [candidate], at: tooEarly))
        try store.recordTaskPrediction(snapshotID: shown.id, candidates: [candidate], at: presented)
        XCTAssertThrowsError(try store.recordTaskPredictionFeedback(snapshotID: shown.id, kind: .selected,
                                                                    candidateID: candidate.id, at: now.addingTimeInterval(-21)))
        XCTAssertThrowsError(try store.recordTaskPredictionFeedback(snapshotID: other.id, kind: .selected,
                                                                    candidateID: candidate.id, at: presented))
        XCTAssertThrowsError(try store.recordTaskPredictionFeedback(snapshotID: other.id, kind: .submitted,
                                                                    request: "Summarize this", at: tooEarly))
        XCTAssertEqual(try store.taskPredictionExamples(before: now), [])
    }

    func testExactSubmissionUsesTheMatchingCandidateAfterADifferentSelection() throws {
        let store = try T.store()
        let capture = snapshot("different-selection")
        let first = TaskPredictionCandidate(id: "first", task: "Reply", source: .model)
        let second = TaskPredictionCandidate(id: "second", task: "Summarize", source: .preset)
        try store.recordTaskContext(capture)
        try store.recordTaskPrediction(snapshotID: capture.id, candidates: [first, second], at: now.addingTimeInterval(-30))
        try store.recordTaskPredictionFeedback(snapshotID: capture.id, kind: .selected, candidateID: first.id, at: now.addingTimeInterval(-20))
        try store.recordTaskPredictionFeedback(snapshotID: capture.id, kind: .submitted, candidateID: first.id, request: second.task,
                                               at: now.addingTimeInterval(-10))
        XCTAssertEqual(try store.db.scalarText("SELECT candidate_id FROM task_prediction_feedback WHERE kind = 'submitted'"), second.id)
        XCTAssertEqual(try store.taskPredictionExamples(before: now), [])
    }

    func testSnapshotsPresentationsAndTerminalFeedbackAreIdempotent() throws {
        let store = try T.store()
        let capture = snapshot("capture")
        try store.recordTaskContext(capture)
        try store.recordTaskContext(TaskContextSnapshot(id: capture.id, capturedAt: capture.capturedAt,
                                                       appID: "wrong", title: "Replaced title"))
        let first = TaskPredictionCandidate(id: "first", task: "Reply", source: .model)
        let second = TaskPredictionCandidate(id: "second", task: "Save", source: .preset)
        let shownAt = now.addingTimeInterval(-25)
        try store.recordTaskPrediction(snapshotID: capture.id, candidates: [second, first], modelName: "local-test-model", at: shownAt)
        try store.recordTaskPrediction(snapshotID: capture.id, candidates: [second, first], at: shownAt)
        XCTAssertThrowsError(try store.recordTaskPrediction(
            snapshotID: capture.id, candidates: [TaskPredictionCandidate(id: first.id, task: "Replace", source: .model)], at: shownAt))
        let order = try store.db.query("SELECT candidate_id FROM task_prediction_candidates ORDER BY position") { $0.text(0) }
        XCTAssertEqual(order, [second.id, first.id])
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM task_prediction_presentations"), 1)
        XCTAssertEqual(try store.db.scalarText("SELECT model_name FROM task_prediction_presentations"), "local-test-model")

        try store.recordTaskPredictionFeedback(snapshotID: capture.id, kind: .submitted, request: "Summarize the inbox",
                                               at: now.addingTimeInterval(-10))
        try store.recordTaskPredictionFeedback(snapshotID: capture.id, kind: .submitted, request: "Replace the submission",
                                               at: now.addingTimeInterval(-9))
        try store.recordTaskPredictionFeedback(snapshotID: capture.id, kind: .superseded, at: now.addingTimeInterval(-8))
        try store.recordTaskPrediction(snapshotID: capture.id, candidates: [first], at: now.addingTimeInterval(-7))
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM task_prediction_presentations"), 1)
        let examples = try store.taskPredictionExamples(before: now)
        XCTAssertEqual(examples.map(\.snapshot), [capture])
        XCTAssertEqual(examples.map(\.request), ["Summarize the inbox"])
    }

    func testPersistedTextIsRedactedAndCappedAndPruningCascades() throws {
        let store = try T.store()
        let secret = "password: example-only-123"
        let context = TaskContextSnapshot(id: "redact", capturedAt: now.addingTimeInterval(-60), appID: "test.mail",
                                          title: secret, selectedText: secret, visibleText: "\(secret) \(String(repeating: "a", count: 3_000))")
        let candidate = TaskPredictionCandidate(task: "Follow up on \(secret)", source: .model)
        try store.recordTaskContext(context)
        try store.recordTaskPrediction(snapshotID: context.id, candidates: [candidate], at: now.addingTimeInterval(-30))
        try store.recordTaskPredictionFeedback(snapshotID: context.id, kind: .submitted, request: "Summarize \(secret)",
                                               at: now.addingTimeInterval(-10))

        let example = try XCTUnwrap(store.taskPredictionExamples(before: now).first)
        XCTAssertEqual(example.snapshot.title, "[REDACTED:password]")
        XCTAssertEqual(example.snapshot.selectedText, "[REDACTED:password]")
        XCTAssertTrue(example.snapshot.visibleText.hasPrefix("[REDACTED:password]"))
        XCTAssertLessThanOrEqual(example.snapshot.visibleText.count, KnowledgeStore.contextLimit)
        XCTAssertEqual(example.request, "Summarize [REDACTED:password]")
        XCTAssertEqual(try store.db.scalarText("SELECT task FROM task_prediction_candidates"), "Follow up on [REDACTED:password]")

        try store.pruneTaskPredictionContexts(now: now.addingTimeInterval(KnowledgeStore.contextRetention))
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM task_contexts"), 0)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM task_prediction_presentations"), 0)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM task_prediction_candidates"), 0)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM task_prediction_feedback"), 0)
    }

    func testEachOriginKeepsItsOwnHistory() throws {
        let store = try T.store()
        let screen = snapshot("screen")
        let notification = TaskContextSnapshot(id: "notification", capturedAt: now.addingTimeInterval(-60), origin: .notification,
                                               appID: "test.chat", title: "Priya Shah", visibleText: "Can you send the deck?")
        for capture in [screen, notification] { try store.recordTaskContext(capture) }
        try store.recordTaskPredictionFeedback(snapshotID: screen.id, kind: .submitted, request: "Summarize the thread", at: now.addingTimeInterval(-30))
        try store.recordTaskPredictionFeedback(snapshotID: notification.id, kind: .submitted, request: "send her the deck", at: now.addingTimeInterval(-30))

        XCTAssertEqual(try store.taskPredictionExamples(before: now).map(\.request), ["Summarize the thread"])
        let notifications = try store.taskPredictionExamples(before: now, origin: .notification)
        XCTAssertEqual(notifications.map(\.request), ["send her the deck"])
        XCTAssertEqual(notifications.first?.snapshot.origin, .notification)
        XCTAssertEqual(notifications.first?.snapshot.title, "Priya Shah")
    }

    func testContextsFromBeforeOriginsWereKeptCountAsTheScreens() throws {
        let db = try Database.inMemory()
        let store = try KnowledgeStore(db: db)
        try store.recordTaskContext(snapshot("old"))
        try store.recordTaskPredictionFeedback(snapshotID: "old", kind: .submitted, request: "Write a reply", at: now.addingTimeInterval(-30))
        try db.exec("ALTER TABLE task_contexts DROP COLUMN origin")
        XCTAssertFalse(try KnowledgeStore.hasOrigin(db))
        XCTAssertEqual(try KnowledgeStore.readTaskPredictionExamples(db, before: now, origin: .screen, limit: 10).map(\.request), ["Write a reply"],
                       "a read-only replay of an older database")
        XCTAssertEqual(try KnowledgeStore.readTaskPredictionExamples(db, before: now, origin: .notification, limit: 10), [])
        _ = try KnowledgeStore(db: db)
        XCTAssertTrue(try KnowledgeStore.hasOrigin(db), "opening the store adds the column")
        XCTAssertEqual(try store.taskPredictionExamples(before: now).map(\.request), ["Write a reply"])
    }
}
