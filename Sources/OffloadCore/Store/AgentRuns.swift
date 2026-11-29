import Foundation

/// One run of the assistant on a task, as the run log keeps it: when it ran, how it ended, and its steps.
///
/// The task itself is not repeated here: it is the `action` of the episode the run belongs to (`episodeID`), where the
/// user's request is kept, redacted. A step keeps the tool's name and the words the notch showed for it (see
/// `AgentActivity`), never its arguments, what was typed, or what the tool returned. The answer is not kept either.
public struct AgentRunRecord: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable, CaseIterable {
        /// Still going, or the app quit before it ended.
        case running
        case done
        case couldNot = "could_not"
        case maxSteps = "max_steps"
        case cancelled
        case failed
    }
    public var id: String
    /// The episode of the request it ran for (`instruction:…`, or `notification:…` for an offer the user accepted).
    public var episodeID: String?
    /// Where it was asked for: "offload.assistant" (the notch) or "offload.do" (the command line).
    public var surface: String
    public var startedAt: Date
    public var endedAt: Date?
    public var status: Status
    /// Why it failed, in a few words (redacted and capped), when it did.
    public var detail: String?
    public var steps: [AgentStepRecord]

    public var seconds: Double? { endedAt.map { $0.timeIntervalSince(startedAt) } }
}

public struct AgentStepRecord: Sendable, Equatable {
    public enum State: String, Sendable {
        case running, done
        /// The tool reported an error, or the user did not allow it.
        case failed
        /// The run ended while it was still going.
        case unfinished
    }
    /// 1 for the first step.
    public var index: Int
    public var tool: String
    public var title: String
    public var state: State
    public var startedAt: Date
    public var seconds: Double?
}

extension KnowledgeStore {
    /// How many runs are kept: the oldest go as new ones start.
    public static let maxAgentRuns = 500

    func ensureRunTables() throws {
        try db.exec(
            """
            CREATE TABLE IF NOT EXISTS agent_runs(
                id         TEXT PRIMARY KEY,
                episode_id TEXT,
                surface    TEXT NOT NULL,
                started_at REAL NOT NULL,
                ended_at   REAL,
                status     TEXT NOT NULL DEFAULT 'running',
                detail     TEXT
            );
            CREATE INDEX IF NOT EXISTS agent_runs_started ON agent_runs(started_at);
            CREATE INDEX IF NOT EXISTS agent_runs_episode ON agent_runs(episode_id);
            CREATE TABLE IF NOT EXISTS agent_steps(
                run_id     TEXT NOT NULL,
                idx        INTEGER NOT NULL,
                tool       TEXT NOT NULL,
                title      TEXT NOT NULL,
                state      TEXT NOT NULL DEFAULT 'running',
                started_at REAL NOT NULL,
                seconds    REAL,
                PRIMARY KEY(run_id, idx)
            );
            """)
    }

    // MARK: Write

    /// Starts a run, and lets the oldest go beyond `maxAgentRuns`. Returns its id.
    @discardableResult
    public func beginAgentRun(surface: String, episodeID: String?, at date: Date = Date()) throws -> String {
        let id = "run:" + UUID().uuidString
        try db.transaction {
            try db.run("INSERT INTO agent_runs(id, episode_id, surface, started_at) VALUES(?,?,?,?)",
                       [.text(id), .opt(episodeID), .text(surface), .double(Clock.epoch(date))])
            let old = "SELECT id FROM agent_runs ORDER BY started_at DESC, rowid DESC LIMIT -1 OFFSET ?"
            try db.run("DELETE FROM agent_steps WHERE run_id IN (\(old))", [.int(Self.maxAgentRuns)])
            try db.run("DELETE FROM agent_runs WHERE id IN (\(old))", [.int(Self.maxAgentRuns)])
        }
        return id
    }

    /// A step began. Whatever was still running in this run is over (the assistant does one thing at a time).
    public func beginAgentStep(run: String, index: Int, tool: String, title: String, at date: Date = Date()) throws {
        try db.transaction {
            try db.run("UPDATE agent_steps SET state = 'done', seconds = ? - started_at WHERE run_id = ? AND state = 'running'",
                       [.double(Clock.epoch(date)), .text(run)])
            try db.run("INSERT OR REPLACE INTO agent_steps(run_id, idx, tool, title, state, started_at) VALUES(?,?,?,?,'running',?)",
                       [.text(run), .int(index), .text(String(tool.prefix(80))), .text(String(title.prefix(120))), .double(Clock.epoch(date))])
        }
    }

    public func endAgentStep(run: String, index: Int, failed: Bool, at date: Date = Date()) throws {
        try db.run("UPDATE agent_steps SET state = ?, seconds = ? - started_at WHERE run_id = ? AND idx = ? AND state = 'running'",
                   [.text(failed ? "failed" : "done"), .double(Clock.epoch(date)), .text(run), .int(index)])
    }

    /// Ends a run. A step still running then is the one that ended it (`finish`) when the run came to an end of its own
    /// accord, and did not finish when it was stopped, failed or ran out of steps.
    public func finishAgentRun(_ run: String, status: AgentRunRecord.Status, detail: String? = nil, at date: Date = Date()) throws {
        let why = detail.map { String(PIIScan.redact($0).text.prefix(200)) }
        let open = status == .done || status == .couldNot ? "done" : "unfinished"
        try db.transaction {
            try db.run("UPDATE agent_steps SET state = ?, seconds = ? - started_at WHERE run_id = ? AND state = 'running'",
                       [.text(open), .double(Clock.epoch(date)), .text(run)])
            try db.run("UPDATE agent_runs SET status = ?, detail = ?, ended_at = ? WHERE id = ?",
                       [.text(status.rawValue), .opt(why), .double(Clock.epoch(date)), .text(run)])
        }
    }

    // MARK: Read

    /// The latest runs, newest first, each with its steps in order; only the runs for `episodeID` when given.
    public func agentRuns(limit: Int = 20, episodeID: String? = nil) throws -> [AgentRunRecord] {
        if let episodeID { return try readRuns(where: "episode_id = ?", [.text(episodeID)], limit: limit) }
        return try readRuns(where: "1", [], limit: limit)
    }

    public func agentRun(id: String) throws -> AgentRunRecord? {
        try readRuns(where: "id = ?", [.text(id)], limit: 1).first
    }

    private func readRuns(where condition: String, _ params: [SQLValue], limit: Int) throws -> [AgentRunRecord] {
        let runs = try db.query(
            "SELECT id, episode_id, surface, started_at, ended_at, status, detail FROM agent_runs WHERE \(condition) ORDER BY started_at DESC, rowid DESC LIMIT ?",
            params + [.int(limit)]
        ) { r in
            AgentRunRecord(
                id: r.text(0), episodeID: r.optText(1), surface: r.text(2), startedAt: Clock.date(r.double(3)),
                endedAt: r.optDouble(4).map(Clock.date), status: AgentRunRecord.Status(rawValue: r.text(5)) ?? .running,
                detail: r.optText(6), steps: [])
        }
        return try runs.map { run in
            var run = run
            run.steps = try db.query(
                "SELECT idx, tool, title, state, started_at, seconds FROM agent_steps WHERE run_id = ? ORDER BY idx", [.text(run.id)]
            ) { r in
                AgentStepRecord(index: Int(r.int(0)), tool: r.text(1), title: r.text(2), state: AgentStepRecord.State(rawValue: r.text(3)) ?? .done,
                                startedAt: Clock.date(r.double(4)), seconds: r.optDouble(5))
            }
            return run
        }
    }
}
