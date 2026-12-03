import Foundation

/// The context a suggestion is made for: the window when the user opened the task composer, or a notification
/// offered as help (`TaskContextCapture.snapshot(of:at:)`).
public struct TaskContextSnapshot: Sendable, Equatable, Identifiable {
    /// Where the context came from. History is kept and used per origin.
    public enum Origin: String, Sendable, CaseIterable {
        case screen, notification
    }

    public let id: String
    public let capturedAt: Date
    public let origin: Origin
    public let appID: String
    /// The window title, or a notification's sender and subtitle.
    public let title: String
    public let selectedText: String
    /// The window's readable text, or a notification's text.
    public let visibleText: String

    public init(id: String = UUID().uuidString, capturedAt: Date = Date(), origin: Origin = .screen, appID: String,
                title: String = "", selectedText: String = "", visibleText: String = "") {
        self.id = id
        self.capturedAt = capturedAt
        self.origin = origin
        self.appID = appID
        self.title = title
        self.selectedText = selectedText
        self.visibleText = visibleText
    }
}

public struct TaskPredictionCandidate: Sendable, Equatable, Identifiable {
    public enum Source: String, Sendable {
        case model, history, preset
    }

    public let id: String
    public let task: String
    public let source: Source

    public init(id: String = UUID().uuidString, task: String, source: Source) {
        self.id = id
        self.task = task
        self.source = source
    }
}

public enum TaskPredictionFeedbackKind: String, Sendable {
    case selected, submitted, dismissed, superseded
}

public struct TaskPredictionExample: Sendable, Equatable {
    public let snapshot: TaskContextSnapshot
    public let request: String
    public let respondedAt: Date
    public let wasEdited: Bool

    public init(snapshot: TaskContextSnapshot, request: String, respondedAt: Date, wasEdited: Bool = false) {
        self.snapshot = snapshot
        self.request = request
        self.respondedAt = respondedAt
        self.wasEdited = wasEdited
    }
}

enum TaskPredictionStoreError: Error, Equatable {
    case invalidSnapshot, invalidPresentation, invalidFeedback, unknownSnapshot, unknownCandidate
}

extension KnowledgeStore {
    func ensureTaskPredictionTables() throws {
        try db.exec(
            """
            CREATE TABLE IF NOT EXISTS task_contexts(
                id TEXT PRIMARY KEY NOT NULL,
                captured_at REAL NOT NULL,
                app_id TEXT NOT NULL,
                title TEXT NOT NULL,
                selected_text TEXT NOT NULL,
                visible_text TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS task_contexts_captured ON task_contexts(captured_at);
            CREATE TABLE IF NOT EXISTS task_prediction_presentations(
                id INTEGER PRIMARY KEY,
                snapshot_id TEXT NOT NULL REFERENCES task_contexts(id) ON DELETE CASCADE,
                presented_at REAL NOT NULL,
                slate_key TEXT NOT NULL,
                policy_version INTEGER NOT NULL,
                model_name TEXT,
                UNIQUE(snapshot_id, slate_key)
            );
            CREATE TABLE IF NOT EXISTS task_prediction_candidates(
                presentation_id INTEGER NOT NULL REFERENCES task_prediction_presentations(id) ON DELETE CASCADE,
                candidate_id TEXT NOT NULL,
                position INTEGER NOT NULL,
                task TEXT NOT NULL,
                source TEXT NOT NULL,
                task_key TEXT NOT NULL,
                PRIMARY KEY(presentation_id, candidate_id),
                UNIQUE(presentation_id, position)
            );
            CREATE TABLE IF NOT EXISTS task_prediction_feedback(
                id INTEGER PRIMARY KEY,
                snapshot_id TEXT NOT NULL REFERENCES task_contexts(id) ON DELETE CASCADE,
                candidate_id TEXT,
                kind TEXT NOT NULL,
                responded_at REAL NOT NULL,
                request TEXT,
                learning_label TEXT
            );
            CREATE UNIQUE INDEX IF NOT EXISTS task_prediction_terminal_feedback ON task_prediction_feedback(snapshot_id)
                WHERE kind IN ('submitted', 'dismissed', 'superseded');
            CREATE UNIQUE INDEX IF NOT EXISTS task_prediction_selections ON task_prediction_feedback(snapshot_id, candidate_id, responded_at)
                WHERE kind = 'selected';
            CREATE INDEX IF NOT EXISTS task_prediction_responses ON task_prediction_feedback(responded_at)
                WHERE learning_label IN ('authored', 'edited');
            """)
        if !(try Self.hasOrigin(db)) {
            try db.exec("ALTER TABLE task_contexts ADD COLUMN origin TEXT NOT NULL DEFAULT 'screen'")
        }
    }

    /// Whether `task_contexts` has its `origin` column; a database the app has not opened since it was added lacks it.
    static func hasOrigin(_ db: Database) throws -> Bool {
        try db.query("PRAGMA table_info(task_contexts)", [], { $0.text(1) }).contains("origin")
    }

    func pruneTaskPredictionContexts(now: Date = Date()) throws {
        try db.run("DELETE FROM task_contexts WHERE captured_at < ?",
                   [.double(Clock.epoch(now.addingTimeInterval(-Self.contextRetention)))])
    }

    /// Capture IDs belong to one composer session. Retrying the insert preserves the original capture.
    public func recordTaskContext(_ snapshot: TaskContextSnapshot) throws {
        guard Self.validTaskPredictionID(snapshot.id), Clock.epoch(snapshot.capturedAt).isFinite else {
            throw TaskPredictionStoreError.invalidSnapshot
        }
        try db.transaction {
            try pruneTaskPredictionContexts()
            try db.run(
                """
                INSERT INTO task_contexts(id, captured_at, origin, app_id, title, selected_text, visible_text)
                VALUES(?,?,?,?,?,?,?) ON CONFLICT(id) DO NOTHING
                """,
                [.text(snapshot.id), .double(Clock.epoch(snapshot.capturedAt)), .text(snapshot.origin.rawValue),
                 .text(String(Self.taskPredictionText(snapshot.appID).prefix(240))),
                 .text(String(Self.taskPredictionText(snapshot.title).prefix(320))),
                 .text(String(Self.taskPredictionText(snapshot.selectedText).prefix(Self.contextLimit))),
                 .text(String(Self.taskPredictionText(snapshot.visibleText).prefix(Self.contextLimit)))])
        }
    }

    /// Records the candidates in their displayed order. An empty slate records a composer shown without suggestions.
    public func recordTaskPrediction(snapshotID: String, candidates: [TaskPredictionCandidate], modelName: String? = nil,
                                     at date: Date = Date()) throws {
        let at = Clock.epoch(date)
        let ids = candidates.map(\.id)
        let tasks = candidates.map { Self.taskPredictionText($0.task) }
        guard at.isFinite, Self.validTaskPredictionID(snapshotID), ids.allSatisfy(Self.validTaskPredictionID), Set(ids).count == ids.count,
              tasks.allSatisfy({ !$0.isEmpty }) else { throw TaskPredictionStoreError.invalidPresentation }
        let slateKey = Hashing.sha256Hex(ids.map { "\($0.utf8.count):\($0)" }.joined())
        try db.transaction {
            guard try taskPredictionIsOpen(snapshotID: snapshotID, at: at, error: .invalidPresentation) else { return }
            for (candidate, task) in zip(candidates, tasks) {
                let earlier = try db.query(
                    """
                    SELECT c.task_key, c.source FROM task_prediction_candidates c
                    JOIN task_prediction_presentations p ON p.id = c.presentation_id
                    WHERE p.snapshot_id = ? AND c.candidate_id = ? LIMIT 1
                    """, [.text(snapshotID), .text(candidate.id)]) { ($0.text(0), $0.text(1)) }.first
                if let (key, source) = earlier,
                   key != Self.taskPredictionKey(task, snapshotID: snapshotID) || source != candidate.source.rawValue {
                    throw TaskPredictionStoreError.invalidPresentation
                }
            }
            let inserted = try db.run(
                """
                INSERT INTO task_prediction_presentations(snapshot_id, presented_at, slate_key, policy_version, model_name)
                VALUES(?,?,?,1,?)
                ON CONFLICT(snapshot_id, slate_key) DO NOTHING
                """, [.text(snapshotID), .double(at), .text(slateKey), .opt(modelName.map { String(Self.taskPredictionText($0).prefix(160)) })])
            guard inserted > 0 else { return }
            let presentationID = db.lastInsertRowID
            for (position, pair) in zip(candidates, tasks).enumerated() {
                let (candidate, task) = pair
                try db.run(
                    """
                    INSERT INTO task_prediction_candidates(presentation_id, candidate_id, position, task, source, task_key)
                    VALUES(?,?,?,?,?,?)
                    """, [.int(presentationID), .text(candidate.id), .int(position), .text(String(task.prefix(Self.actionLimit))),
                           .text(candidate.source.rawValue), .text(Self.taskPredictionKey(task, snapshotID: snapshotID))])
            }
        }
    }

    /// An explicit selection is separate from the terminal event. Only submitted text can become a learning example.
    public func recordTaskPredictionFeedback(snapshotID: String, kind: TaskPredictionFeedbackKind,
                                             candidateID: String? = nil, request: String? = nil, at date: Date = Date()) throws {
        let at = Clock.epoch(date)
        let text = request.map(Self.taskPredictionText)
        guard at.isFinite, Self.validTaskPredictionID(snapshotID), candidateID.map(Self.validTaskPredictionID) ?? true else {
            throw TaskPredictionStoreError.invalidFeedback
        }
        switch kind {
        case .selected:
            guard candidateID != nil, text == nil else { throw TaskPredictionStoreError.invalidFeedback }
        case .submitted:
            guard let text, !text.isEmpty else { throw TaskPredictionStoreError.invalidFeedback }
        case .dismissed, .superseded:
            guard candidateID == nil, text == nil else { throw TaskPredictionStoreError.invalidFeedback }
        }
        try db.transaction {
            guard try taskPredictionIsOpen(snapshotID: snapshotID, at: at, error: .invalidFeedback) else { return }
            let shown = try db.query(
                """
                SELECT c.candidate_id, c.task_key FROM task_prediction_candidates c
                JOIN task_prediction_presentations p ON p.id = c.presentation_id
                WHERE p.snapshot_id = ? AND p.presented_at <= ?
                """, [.text(snapshotID), .double(at)]) { (id: $0.text(0), taskKey: $0.text(1)) }
            if let candidateID, !shown.contains(where: { $0.id == candidateID }) { throw TaskPredictionStoreError.unknownCandidate }
            var attributedID = candidateID
            var label: String?
            if let text {
                let selection = try db.scalarText(
                    """
                    SELECT candidate_id FROM task_prediction_feedback
                    WHERE snapshot_id = ? AND kind = 'selected' AND responded_at <= ?
                    ORDER BY responded_at DESC, id DESC LIMIT 1
                    """, [.text(snapshotID), .double(at)])
                attributedID = candidateID ?? selection
                let taskKey = Self.taskPredictionKey(text, snapshotID: snapshotID)
                let matchingIDs = Set(shown.filter { $0.taskKey == taskKey }.map(\.id))
                if !matchingIDs.isEmpty {
                    label = "copied"
                    if matchingIDs.count == 1 {
                        attributedID = matchingIDs.first
                    } else if let chosen = attributedID, !matchingIDs.contains(chosen) {
                        attributedID = nil
                    }
                } else {
                    label = attributedID == nil ? "authored" : "edited"
                }
            }
            try db.run(
                """
                INSERT INTO task_prediction_feedback(snapshot_id, candidate_id, kind, responded_at, request, learning_label)
                VALUES(?,?,?,?,?,?) ON CONFLICT DO NOTHING
                """, [.text(snapshotID), .opt(attributedID), .text(kind.rawValue), .double(at),
                       .opt(text.map { String($0.prefix(Self.actionLimit)) }), .opt(label)])
        }
    }

    /// Returns the latest independent or edited submissions of `origin` known strictly before the prediction's
    /// capture time.
    public func taskPredictionExamples(before: Date, origin: TaskContextSnapshot.Origin = .screen,
                                       limit: Int = 200) throws -> [TaskPredictionExample] {
        try Self.readTaskPredictionExamples(db, before: before, origin: origin, limit: limit)
    }

    /// A database without the `origin` column holds only screen contexts.
    static func readTaskPredictionExamples(_ db: Database, before: Date, origin: TaskContextSnapshot.Origin,
                                           limit: Int) throws -> [TaskPredictionExample] {
        guard limit > 0 else { return [] }
        let hasOrigin = try hasOrigin(db)
        guard hasOrigin || origin == .screen else { return [] }
        let cutoff = Clock.epoch(before)
        let since = Clock.epoch(before.addingTimeInterval(-Self.contextRetention))
        let originColumn = hasOrigin ? "c.origin" : "'screen'"
        return try db.query(
            """
            SELECT c.id, c.captured_at, c.app_id, c.title, c.selected_text, c.visible_text,
                   f.request, f.responded_at, f.learning_label
            FROM task_prediction_feedback f JOIN task_contexts c ON c.id = f.snapshot_id
            WHERE f.learning_label IN ('authored', 'edited') AND f.responded_at < ?
              AND c.captured_at >= ? AND c.captured_at < ? AND \(originColumn) = ?
            ORDER BY f.responded_at DESC, f.id DESC LIMIT ?
            """, [.double(cutoff), .double(since), .double(cutoff), .text(origin.rawValue), .int(limit)]) { r in
            let snapshot = TaskContextSnapshot(id: r.text(0), capturedAt: Clock.date(r.double(1)), origin: origin, appID: r.text(2),
                                               title: r.text(3), selectedText: r.text(4), visibleText: r.text(5))
            return TaskPredictionExample(snapshot: snapshot, request: r.text(6), respondedAt: Clock.date(r.double(7)),
                                         wasEdited: r.text(8) == "edited")
        }
    }

    // MARK: History consent

    /// Whether suggestions for notifications record their context and use earlier notification requests. Only a model
    /// on this Mac reads them (`TaskPredictionEngine`), so it is on unless the user turned it off.
    public func notificationHistoryEnabled() -> Bool { ((try? metaString("notifications.history")) ?? nil) != "0" }
    public func setNotificationHistory(_ on: Bool) throws { try setMetaString("notifications.history", on ? "1" : "0") }

    private func taskPredictionIsOpen(snapshotID: String, at: Double, error: TaskPredictionStoreError) throws -> Bool {
        let state = try db.query(
            """
            SELECT c.captured_at, EXISTS(
                SELECT 1 FROM task_prediction_feedback f
                WHERE f.snapshot_id = c.id AND f.kind IN ('submitted', 'dismissed', 'superseded')
            ) FROM task_contexts c WHERE c.id = ?
            """, [.text(snapshotID)]) { ($0.double(0), $0.int(1) == 0) }.first
        guard let (captured, open) = state else { throw TaskPredictionStoreError.unknownSnapshot }
        guard at >= captured else { throw error }
        return open
    }

    private static func validTaskPredictionID(_ id: String) -> Bool { !id.isEmpty && !id.contains("\0") }

    private static func taskPredictionText(_ text: String) -> String {
        PIIScan.redact(text.replacingOccurrences(of: "\0", with: "")).text
            .trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    private static func taskPredictionKey(_ text: String, snapshotID: String) -> String {
        // Compare all redacted text so a long request need not match a suggestion solely because their stored prefixes do.
        Hashing.stableID("task-prediction-copy", snapshotID, text)
    }
}
