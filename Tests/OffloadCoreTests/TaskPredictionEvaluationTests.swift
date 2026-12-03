import XCTest
@testable import OffloadCore

final class TaskPredictionEvaluationTests: XCTestCase {
    func testEarlierExamplesExcludeTheirOwnAndLateFeedback() {
        let now = Date()
        let current = TaskContextSnapshot(id: "self", capturedAt: now, appID: "test")
        func example(_ id: String, captured: TimeInterval, answered: TimeInterval) -> TaskPredictionExample {
            .init(snapshot: .init(id: id, capturedAt: now.addingTimeInterval(captured), appID: "test"),
                  request: id, respondedAt: now.addingTimeInterval(answered))
        }
        let history = [example("late", captured: -5, answered: 1), example("old", captured: -7, answered: -6),
                       example("equal", captured: -4, answered: 0), example("self", captured: -3, answered: -2),
                       example("recent", captured: -4, answered: -3),
                       example("expired", captured: -KnowledgeStore.contextRetention - 1, answered: -2)]
        XCTAssertEqual(TaskPredictionEvaluation.earlierExamples(history, for: current).map(\.request), ["recent", "old"])
    }

    func testAllStrategiesRunOnIdenticalBundledCases() async throws {
        let report = try await TaskPredictionEvaluation.synthetic(limit: 3)
        XCTAssertEqual(report.map(\.strategy), [.contextOnly, .recent, .related])
        XCTAssertEqual(report.map(\.cases), [3, 3, 3])
        for result in report {
            XCTAssertEqual(result.covered, 3)
            XCTAssertEqual(result.top3, 3)
            XCTAssertEqual(result.ungraded, 0)
            XCTAssertNotNil(result.firstSuggestionP95)
        }
    }

    func testPersonalReplayUsesAuthoredReferencesAndScoresWrongTargetAndParameters() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.sqlite")
        let store = try KnowledgeStore(path: url.path)
        let date = Date().addingTimeInterval(-60)
        let current = TaskContextSnapshot(capturedAt: date, appID: "test.mail", title: "Scheduling with Lee")
        try store.recordTaskContext(current)
        try store.recordTaskPredictionFeedback(snapshotID: current.id, kind: .submitted, request: "Tell Lee that Thursday works", at: date)

        let edited = TaskContextSnapshot(capturedAt: date.addingTimeInterval(1), appID: "test.mail", title: "Edited selection")
        try store.recordTaskContext(edited)
        let candidate = TaskPredictionCandidate(task: "Draft a response", source: .preset)
        try store.recordTaskPrediction(snapshotID: edited.id, candidates: [candidate], at: edited.capturedAt)
        try store.recordTaskPredictionFeedback(snapshotID: edited.id, kind: .submitted, candidateID: candidate.id,
                                               request: "Draft a polite response", at: edited.capturedAt)
        let model = MockModel { request in
            let instruction = request.messages.first?.text ?? ""
            let data = request.messages.last?.text ?? ""
            if instruction.hasPrefix("Grade") {
                XCTAssertTrue(data.contains("Tell Lee that Thursday works"))
                return data.contains("Friday") ? #"{"action":true,"target":false,"parameters":false}"#
                    : #"{"action":true,"target":true,"parameters":true}"#
            }
            XCTAssertFalse(data.contains("Edited selection"))
            return #"{"tasks":["Tell Sam that Friday works","Tell Lee that Thursday works"]}"#
        }
        let report = try await TaskPredictionEvaluation.personal(database: url, model: model, limit: 1)
        for result in report {
            XCTAssertEqual(result.cases, 1)
            XCTAssertEqual(result.covered, 1)
            XCTAssertEqual(result.top1, 0)
            XCTAssertEqual(result.top3, 1)
            XCTAssertEqual(result.wrongTarget, 1)
            XCTAssertEqual(result.wrongParameters, 1)
        }
        XCTAssertEqual(model.requests.count, 5, "three predictions, with two unique candidates graded once")
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM task_prediction_feedback"), 2)
        let readOnly = try Database(path: url.path, readOnly: true)
        XCTAssertThrowsError(try readOnly.run("DELETE FROM task_contexts"))
    }
}
