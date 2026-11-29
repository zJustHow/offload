import Foundation

/// One assistant run in the run log. The task text lives only in the episode's redacted `action`; steps keep the tool
/// name and notch label, never arguments, typed text, output or the answer.
public struct AgentRunRecord: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable, CaseIterable {
        /// In progress, or the app quit mid-run.
        case running
        case done
        case couldNot = "could_not"
        case maxSteps = "max_steps"
        case cancelled
        case failed
    }
    public var id: String
    /// `instruction:…`, or `notification:…` for an accepted offer.
    public var episodeID: String?
    /// "offload.assistant" (notch) or "offload.do" (command line).
    public var surface: String
    public var startedAt: Date
    public var endedAt: Date?
    public var status: Status
    /// Failure reason, redacted and capped.
    public var detail: String?
    public var steps: [AgentStepRecord]

    public var seconds: Double? { endedAt.map { $0.timeIntervalSince(startedAt) } }
}

public struct AgentStepRecord: Sendable, Equatable {
    public enum State: String, Sendable {
        case running, done
        /// Errored, or the user declined.
        case failed
        /// The run ended mid-step.
        case unfinished
    }
    /// 1-based.
    public var index: Int
    public var tool: String
    public var title: String
    public var state: State
    public var startedAt: Date
    public var seconds: Double?
}

extension KnowledgeStore {
    /// Runs retained; older ones are pruned as new ones start.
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

    // MARK: Writing

    /// Starts a run, prunes beyond `maxAgentRuns`, and returns its id.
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

    /// Starts a step and closes any running one as done (the assistant does one thing at a time).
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

    /// Ends a run. A step still running is marked done if the run ended by itself (`done`, `couldNot`: the step was
    /// `finish`), otherwise `unfinished`.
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

    // MARK: Reading

    /// Latest runs, newest first, with their steps; only those for `episodeID` when given.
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
