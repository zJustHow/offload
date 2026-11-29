import XCTest
@testable import OffloadCore

/// What a notification's verdict, intent and predicted task are kept as, each on its own.
final class EpisodeIntentTests: XCTestCase {
    private func notification(_ store: KnowledgeStore, id: String = "notification:1", verdict: String = "intervene") throws {
        try store.recordEpisode(Episode(id: id, origin: "notification", app: "com.test.chat", proposed: verdict, verdict: verdict))
    }

    func testTheRulesVerdictSurvivesWhatComesAfter() throws {
        let store = try T.store()
        try notification(store)
        try store.setProposed(id: "notification:1", "offer: reply")
        try store.setIntent(id: "notification:1", NotificationIntent(worthHelping: true, kind: .reply, task: "Tell Priya Friday works"))
        let e = try XCTUnwrap(store.episode(id: "notification:1"))
        XCTAssertEqual(e.verdict, "intervene", "what the rules said is kept")
        XCTAssertEqual(e.proposed, "offer: reply", "the running verdict still moves on as before")
        XCTAssertEqual(e.intent, "reply")
        XCTAssertEqual(e.predictedTask, "Tell Priya Friday works")
        XCTAssertNil(e.taskKept)
        try store.setTaskKept(id: "notification:1", false)
        XCTAssertEqual(try store.episode(id: "notification:1")?.taskKept, false)
        XCTAssertEqual(try store.episode(id: "notification:1")?.proposed, "offer: reply", "nothing is added to the verdict any more")
    }

    func testNothingToHelpWithIsRecordedAsNone() throws {
        let store = try T.store()
        try notification(store)
        try store.setIntent(id: "notification:1", NotificationIntent(worthHelping: false, kind: .other))
        let e = try XCTUnwrap(store.episode(id: "notification:1"))
        XCTAssertEqual(e.intent, "none")
        XCTAssertNil(e.predictedTask, "no task was predicted")
    }

    func testThePredictedTaskIsRedactedAndCapped() throws {
        let store = try T.store()
        try notification(store)
        try store.setIntent(id: "notification:1", NotificationIntent(worthHelping: true, kind: .reply, task: "Pay with 4111 1111 1111 1111 " + String(repeating: "x", count: 900)))
        let task = try XCTUnwrap(store.episode(id: "notification:1")?.predictedTask)
        XCTAssertFalse(task.contains("4111 1111"))
        XCTAssertLessThanOrEqual(task.count, 400)
    }

    func testTheHistoryShownToTheRecognizerReadsTheIntentColumn() throws {
        let store = try T.store()
        try store.recordEpisode(Episode(id: "notification:old", origin: "notification", app: "com.test.chat", proposed: "offer: learned",
                                        outcome: .accepted, intent: "followUp"))
        XCTAssertEqual(KnowledgeStore.offeredKind("offer: learned"), nil)
        let e = try XCTUnwrap(store.episode(id: "notification:old"))
        XCTAssertEqual(e.intent.flatMap { NotificationIntent.Kind(rawValue: $0) }, .followUp)
    }

    /// Rows from when all of it went through `proposed` are filled in once, from what it still says.
    func testALogFromBeforeTheColumnsIsFilledIn() throws {
        let db = try Database.inMemory()
        try db.exec(
            """
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE episodes(id TEXT PRIMARY KEY, created_at REAL NOT NULL, origin TEXT NOT NULL, app TEXT NOT NULL,
                sender TEXT NOT NULL DEFAULT '', thread TEXT NOT NULL DEFAULT '', proposed TEXT, outcome TEXT NOT NULL DEFAULT 'pending',
                outcome_at REAL, action TEXT, score REAL, terms TEXT NOT NULL DEFAULT '');
            INSERT INTO episodes(id, created_at, origin, app, proposed, outcome) VALUES
                ('a', 1700000000, 'notification', 'com.test.chat', 'offer: reply · task kept', 'accepted'),
                ('b', 1700000000, 'notification', 'com.test.chat', 'offer: followUp · task changed', 'accepted'),
                ('c', 1700000000, 'notification', 'com.test.chat', 'skip: nothing to help with', 'pending'),
                ('d', 1700000000, 'notification', 'com.test.chat', 'digest', 'pending'),
                ('e', 1700000000, 'notification', 'com.test.chat', 'offer: learned', 'dismissed'),
                ('f', 1700000000, 'card', 'offload.cards', 'Reply to Dana', 'accepted');
            """)
        let store = try KnowledgeStore(db: db)
        func row(_ id: String) throws -> Episode { try XCTUnwrap(store.episode(id: id), id) }
        XCTAssertEqual(try row("a").verdict, "intervene"); XCTAssertEqual(try row("a").intent, "reply"); XCTAssertEqual(try row("a").taskKept, true)
        XCTAssertEqual(try row("a").proposed, "offer: reply", "the note about the task moved to its own column")
        XCTAssertEqual(try row("b").intent, "followUp"); XCTAssertEqual(try row("b").taskKept, false)
        XCTAssertEqual(try row("c").intent, "none"); XCTAssertEqual(try row("c").verdict, "intervene")
        XCTAssertEqual(try row("d").verdict, "digest"); XCTAssertNil(try row("d").intent, "the recognizer never looked")
        XCTAssertEqual(try row("e").verdict, "intervene"); XCTAssertNil(try row("e").intent, "the learned model decided, not the recognizer")
        XCTAssertNil(try row("f").verdict, "only notifications have a rules verdict")
        XCTAssertNil(try row("a").predictedTask, "a predicted task from then was never kept")
        // Opening it again changes nothing, and a later answer is not undone by the upgrade.
        try store.setIntent(id: "d", NotificationIntent(worthHelping: true, kind: .booking))
        _ = try KnowledgeStore(db: db)
        XCTAssertEqual(try row("d").intent, "booking")
    }
}

/// The run log: every run of the assistant, how it ended, and its steps, without what it typed or read.
final class AgentRunLogTests: XCTestCase {
    private func clock() -> (@Sendable () -> Date, Ticker) {
        let t = Ticker()
        return ({ t.next() }, t)
    }

    func testARunsStepsAndHowItEndedAreKept() throws {
        let store = try T.store()
        let (now, _) = clock()
        let r = AgentRunRecorder(store: store, surface: "offload.assistant", episodeID: "instruction:1", now: now)
        r.handle(.step(1))
        r.handle(.action(AgentAction(thought: "", tool: "open_app", args: ["name": "Mail"])))
        r.handle(.observation("Opened Mail."))
        r.handle(.actionEnded(failed: false))
        r.handle(.action(AgentAction(thought: "", tool: "press", args: ["id": .int(4)])))
        r.handle(.actionEnded(failed: true))
        r.handle(.action(AgentAction(thought: "", tool: "type", args: ["text": "Friday works, see you then"])))
        r.handle(.actionEnded(failed: false))
        r.handle(.finished(AgentResult(status: .done, summary: "Drafted the reply to Mr. Alvarez", steps: 3)))

        let run = try XCTUnwrap(store.agentRuns().first)
        XCTAssertEqual(run.id, r.runID)
        XCTAssertEqual(run.episodeID, "instruction:1")
        XCTAssertEqual(run.surface, "offload.assistant")
        XCTAssertEqual(run.status, .done)
        XCTAssertNotNil(run.endedAt)
        XCTAssertEqual(run.steps.map(\.title), ["Opening Mail", "Clicking", "Typing"])
        XCTAssertEqual(run.steps.map(\.tool), ["open_app", "press", "type"])
        XCTAssertEqual(run.steps.map(\.state), [.done, .failed, .done])
        XCTAssertEqual(run.steps.map(\.index), [1, 2, 3])
        XCTAssertTrue(run.steps.allSatisfy { ($0.seconds ?? -1) > 0 }, "each step's time is kept")
        XCTAssertEqual(try store.agentRun(id: run.id), run)
        XCTAssertEqual(try store.agentRuns(episodeID: "instruction:1").map(\.id), [run.id])
        // What it typed, what it read and what it answered are not in the log.
        let everything = try store.db.query("SELECT group_concat(tool||title||state, ' ') FROM agent_steps", []) { $0.text(0) }.joined()
            + (try store.db.query("SELECT group_concat(COALESCE(detail,'')||surface, ' ') FROM agent_runs", []) { $0.text(0) }.joined())
        for secret in ["Friday works", "Opened Mail.", "Alvarez"] { XCTAssertFalse(everything.contains(secret), secret) }
    }

    func testARunThatStopsMidStepSaysSo() throws {
        let store = try T.store()
        let r = AgentRunRecorder(store: store, surface: "offload.do", episodeID: nil)
        r.handle(.action(AgentAction(thought: "", tool: "screenshot")))
        r.handle(.finished(AgentResult(status: .cancelled, summary: "Stopped.", steps: 1)))
        r.handle(.action(AgentAction(thought: "", tool: "click")))        // anything after the end is ignored
        let run = try XCTUnwrap(store.agentRuns().first)
        XCTAssertEqual(run.status, .cancelled)
        XCTAssertEqual(run.steps.map(\.state), [.unfinished])
    }

    func testAFailedRunKeepsWhyRedacted() throws {
        let store = try T.store()
        let r = AgentRunRecorder(store: store, surface: "offload.do", episodeID: nil)
        r.handle(.finished(AgentResult(status: .failed("card 4111 1111 1111 1111 rejected " + String(repeating: "x", count: 500)), summary: "", steps: 0)))
        let run = try XCTUnwrap(store.agentRuns().first)
        XCTAssertEqual(run.status, .failed)
        let why = try XCTUnwrap(run.detail)
        XCTAssertFalse(why.contains("4111 1111"))
        XCTAssertLessThanOrEqual(why.count, 200)
    }

    func testARunTheAppDidNotSeeEndStillShowsHowFarItGot() throws {
        let store = try T.store()
        let r = AgentRunRecorder(store: store, surface: "offload.assistant", episodeID: nil)
        r.handle(.action(AgentAction(thought: "", tool: "search_memory", args: ["query": "lease"])))
        r.handle(.actionEnded(failed: false))
        r.handle(.action(AgentAction(thought: "", tool: "open_app", args: ["name": "Mail"])))
        let run = try XCTUnwrap(store.agentRuns().first)
        XCTAssertEqual(run.status, .running)
        XCTAssertNil(run.endedAt)
        XCTAssertEqual(run.steps.map(\.state), [.done, .running], "written as it happens, not at the end")
    }

    func testOnlyTheLatestRunsAreKept() throws {
        let store = try T.store()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var ids: [String] = []
        for i in 0..<(KnowledgeStore.maxAgentRuns + 5) {
            let id = try store.beginAgentRun(surface: "offload.do", episodeID: nil, at: start.addingTimeInterval(Double(i)))
            try store.beginAgentStep(run: id, index: 1, tool: "screenshot", title: "Looking at the screen", at: start.addingTimeInterval(Double(i)))
            ids.append(id)
        }
        XCTAssertEqual(try store.db.query("SELECT COUNT(*) FROM agent_runs", []) { $0.int(0) }.first, Int64(KnowledgeStore.maxAgentRuns))
        XCTAssertNil(try store.agentRun(id: ids[0]), "the oldest went")
        XCTAssertNotNil(try store.agentRun(id: ids.last!))
        XCTAssertEqual(try store.db.query("SELECT COUNT(*) FROM agent_steps", []) { $0.int(0) }.first, Int64(KnowledgeStore.maxAgentRuns), "and their steps with them")
    }
}

final class Ticker: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_700_000_000)
    func next() -> Date { lock.lock(); defer { lock.unlock() }; t = t.addingTimeInterval(1.5); return t }
}

extension AgentTests {
    /// A real run, recorded as the app records it.
    func testARealRunIsLoggedStepByStep() async throws {
        let replies = Replies([
            #"{"thought":"look it up","tool":"search_memory","args":{"query":"landlord"}}"#,
            #"{"thought":"read it","tool":"read_item","args":{"id":"no-such-item"}}"#,
            #"{"thought":"got it","tool":"finish","args":{"status":"DONE","summary":"Mr. Alvarez"}}"#,
        ])
        let store = memory.store
        let episode = try XCTUnwrap(try store.recordInstruction("Who is my landlord?", surface: "offload.do"))
        let recorder = AgentRunRecorder(store: store, surface: "offload.do", episodeID: episode)
        let result = await makeAgent(replies, computer: nil).run(task: "Who is my landlord?") { recorder.handle($0) }
        XCTAssertEqual(result.status, .done)
        let run = try XCTUnwrap(store.agentRuns(episodeID: episode).first)
        XCTAssertEqual(run.status, .done)
        XCTAssertEqual(run.steps.map(\.tool), ["search_memory", "read_item", "finish"])
        XCTAssertEqual(run.steps.map(\.state), [.done, .failed, .done], "finish ends the run, and counts as done")
        XCTAssertEqual(try store.episode(id: episode)?.action, "Who is my landlord?", "the task is the episode's, not repeated in the run")
    }
}
