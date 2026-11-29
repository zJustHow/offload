import Foundation

/// What became of something the assistant considered, proposed or noticed.
///
/// An outcome is a label for "did the user want the assistant to act here?" and, for the ones that
/// carry an action, for "what did they want done?". They are not equally trustworthy:
///
///  * `selfTask` is the strongest positive: the user asked for it unprompted, so there is no anchoring on
///    a suggestion. It also measures what the assistant *missed*.
///  * `accepted` says the proposal was good enough, or, for something the user asked the assistant for
///    themself, that they wanted it. If they edited a draft first, `action` holds the edited text and
///    only that: what they finally sent is what shows *how*, and the draft before the edit is not kept.
///  * `dismissed` is an explicit no (possibly about timing or wording, not the idea).
///  * `expired` is a suggestion that left the deck unanswered. It counts as a weak no, not a clear
///    one: whether the user ever saw it is not tracked, so it may simply not have been noticed.
///
/// Nothing is read into silence. A notification the user did not answer, or did nothing about, stays
/// `pending`: not replying does not mean nothing was needed, since the assistant does a good deal more than
/// reply. Only what the log actually observed becomes an outcome.
public enum EpisodeOutcome: String, Sendable, Codable, CaseIterable {
    case pending
    case accepted
    case dismissed
    /// A suggestion that left the deck unanswered.
    case expired
    /// The user asked the assistant for this themself.
    case selfTask
}

/// One row of the decision log. Message bodies are never stored: the sender and thread are salted
/// hashes, `proposed` and `action` are short and redacted, and `terms` (kept apart, see
/// `KnowledgeStore.recordEpisode`) are salted hashes of words, only good for telling whether a later
/// task is about the same thing.
public struct Episode: Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: Date
    /// Where it came from: "notification", "card", or "instruction" (the user asked the assistant for something).
    public var origin: String
    /// The app (bundle identifier) or the assistant's own surface ("offload.cards", "offload.assistant", "offload.do", "offload.ask", "offload.draft").
    public var app: String
    /// Salted hash of the sender (`KnowledgeStore.senderKey`), or "".
    public var sender: String
    public var thread: String
    /// What the assistant proposed or decided, in a few words.
    public var proposed: String?
    public var outcome: EpisodeOutcome
    public var outcomeAt: Date?
    /// What the user finally did or sent, or said when they asked for it themself: redacted and capped.
    public var action: String?
    /// The personal model's estimate that an offer of help would be accepted, at decision time (to check calibration).
    public var score: Double?
    /// For a notification, what the rules said first (`intervene`, `digest`, `ignore`). Never replaced: `proposed`
    /// moves on as later steps decide, and this is what they started from.
    public var verdict: String?
    /// What the intent recognizer made of it: the kind of help (`reply`, `followUp`…), or `none` when it found nothing to
    /// help with. nil when it never looked (the rules or the learned model decided first).
    public var intent: String?
    /// The task the recognizer predicted the user would ask for (redacted and capped), or nil when it did not say.
    public var predictedTask: String?
    /// For an offer the user accepted: whether they sent the predicted task as it was (true) or changed it (false).
    public var taskKept: Bool?

    public init(
        id: String, createdAt: Date = Date(), origin: String, app: String, sender: String = "", thread: String = "",
        proposed: String? = nil, outcome: EpisodeOutcome = .pending,
        outcomeAt: Date? = nil, action: String? = nil, score: Double? = nil,
        verdict: String? = nil, intent: String? = nil, predictedTask: String? = nil, taskKept: Bool? = nil
    ) {
        self.id = id; self.createdAt = createdAt; self.origin = origin; self.app = app; self.sender = sender
        self.thread = thread; self.proposed = proposed; self.outcome = outcome
        self.outcomeAt = outcomeAt; self.action = action; self.score = score
        self.verdict = verdict; self.intent = intent; self.predictedTask = predictedTask; self.taskKept = taskKept
    }
}

/// Words, as salted hashes, so a later task can be matched to a notification without keeping what the
/// notification said. Words from the title (usually the sender or conversation) are marked, because a
/// shared name is better evidence than a shared common word.
enum EpisodeTerms {
    private static let stop: Set<String> = [
        "the", "and", "for", "you", "your", "are", "was", "with", "this", "that", "have", "has", "from", "not", "but",
        "can", "will", "just", "about", "what", "when", "please", "thanks", "thank", "hello", "hey", "reply", "message",
        "send", "email", "mail", "text", "call", "task", "want", "need", "could", "would", "should", "into", "them",
    ]

    private static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x3040...0x30FF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v)
    }

    /// Distinctive lowercase words: letters and digits split on anything else, and for Chinese,
    /// Japanese and Korean (which have no spaces) every pair of neighbouring characters. Filler words,
    /// bare numbers and one-letter pieces are dropped. Self-contained on purpose: nothing here depends
    /// on the search index.
    static func words(_ text: String) -> [String] {
        var seen = Set<String>(), out: [String] = []
        func add(_ w: String) {
            guard w.count >= 2, !stop.contains(w), w.contains(where: { !$0.isNumber }), seen.insert(w).inserted else { return }
            out.append(w)
        }
        var word = "", run: [Character] = []
        func flushWord() { add(word); word = "" }
        func flushRun() {
            if run.count >= 2 { for i in 0..<(run.count - 1) { add(String(run[i...i + 1])) } }
            run = []
        }
        for c in text.lowercased() {
            if isCJK(c) { flushWord(); run.append(c) }
            else if c.isLetter || c.isNumber { flushRun(); word.append(c) }
            else { flushWord(); flushRun() }
        }
        flushWord(); flushRun()
        return out
    }

    private static func hash(_ word: String, salt: String) -> String { String(Hashing.stableID("term", salt, word).prefix(8)) }

    static func encode(title: String, body: String, salt: String, limit: Int = 32) -> String {
        let titleWords = words(title)
        let titleSet = Set(titleWords)
        let bodyWords = words(body).filter { !titleSet.contains($0) }
        let entries = titleWords.prefix(8).map { "T" + hash($0, salt: salt) } + bodyWords.map { "b" + hash($0, salt: salt) }
        return entries.prefix(limit).joined(separator: " ")
    }

    /// 2 points for a shared title word, 1 for a shared body word.
    static func score(task: String, stored: String, salt: String) -> Int {
        let have = Set(stored.split(separator: " ").map(String.init))
        var points = 0
        for word in words(task) {
            let h = hash(word, salt: salt)
            if have.contains("T" + h) { points += 2 } else if have.contains("b" + h) { points += 1 }
        }
        return points
    }
}

extension KnowledgeStore {
    // MARK: Table

    /// Created idempotently and kept out of the numbered schema on purpose: it does not depend on (or
    /// use up) a schema version, so it can sit beside whichever schema the database is on.
    func ensureEpisodeTables() throws {
        try db.exec(
            """
            CREATE TABLE IF NOT EXISTS episodes(
                id         TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                origin     TEXT NOT NULL,
                app        TEXT NOT NULL,
                sender     TEXT NOT NULL DEFAULT '',
                thread     TEXT NOT NULL DEFAULT '',
                proposed   TEXT,
                outcome    TEXT NOT NULL DEFAULT 'pending',
                outcome_at REAL,
                action     TEXT,
                score      REAL,
                terms      TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS episodes_created ON episodes(created_at);
            """)
        // An earlier version also recorded whether a suggestion was ever on screen, and told its two kinds of
        // expiry apart by it. Nothing tracks that any more: both are `expired`, and the column goes.
        if try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("shown") {
            try db.transaction {
                try db.run("UPDATE episodes SET outcome = 'expired' WHERE outcome IN ('expiredSeen', 'expiredUnseen')")
                try db.exec("ALTER TABLE episodes DROP COLUMN shown")
            }
        }
        // Earlier versions also kept what a suggestion was about (`kind`) and how far an edit moved a draft
        // (`edit_ratio`), and had a separate outcome for an edited draft. Now an edited draft is `accepted`
        // with the edited text, so the outcome, the two columns and the index that used `kind` all go.
        let columns = Set(try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }))
        if columns.contains("kind") || columns.contains("edit_ratio") {
            try db.transaction {
                try db.run("UPDATE episodes SET outcome = 'accepted' WHERE outcome = 'edited'")
                try db.exec("DROP INDEX IF EXISTS episodes_key")
                if columns.contains("kind") { try db.exec("ALTER TABLE episodes DROP COLUMN kind") }
                if columns.contains("edit_ratio") { try db.exec("ALTER TABLE episodes DROP COLUMN edit_ratio") }
            }
        }
        try db.exec("CREATE INDEX IF NOT EXISTS episodes_key ON episodes(app, sender)")
        // An earlier version watched for the user's own replies, closed what they answered as `handledManually` (or
        // `superseded`, for the earlier ones in a burst) and what nobody answered as `nothing`. It no longer looks:
        // an answer that was seen is still an answer, but "nothing" was a guess, so it goes back to waiting.
        try db.run("UPDATE episodes SET outcome = 'accepted' WHERE outcome IN ('handledManually', 'superseded')")
        try db.run("UPDATE episodes SET outcome = 'pending', outcome_at = NULL WHERE outcome = 'nothing'")
        if try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("links") {
            try db.exec("ALTER TABLE episodes DROP COLUMN links")      // what tied a notification to a conversation, for that
        }
        // The rules' verdict "worth stepping in" used to be written `notify_now`, which said more than it meant.
        try db.run("UPDATE episodes SET proposed = 'intervene' WHERE proposed = 'notify_now'")
        // `score` used to hold the old preference model's estimate. It now holds the personal model's, so what was there
        // is cleared once, or the two would be read as one when the scores are checked against what the user did.
        if try db.scalarText("SELECT value FROM meta WHERE key='episodes.personal-scores'") == nil {
            try db.transaction {
                try db.run("UPDATE episodes SET score = NULL")
                try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('episodes.personal-scores', '1')")
            }
        }
        // Suggestions answered before this log existed still say something about the user.
        if try db.scalarText("SELECT value FROM meta WHERE key='episodes.backfill-cards'") == nil {
            try db.transaction {
                try db.run(
                    """
                    INSERT OR IGNORE INTO episodes(id, created_at, origin, app, proposed, outcome, outcome_at)
                    SELECT 'card:' || id, created_at, 'card', 'offload.cards', title,
                           CASE status WHEN 'done' THEN 'accepted' ELSE 'dismissed' END, created_at
                    FROM cards WHERE status IN ('done', 'dismissed')
                    """)
                try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('episodes.backfill-cards', '1')")
            }
        }
    }

    /// The verdict, the recognized intent and the predicted task each have a column of their own. Before, all three went
    /// through `proposed`, each replacing the one before, and "task kept / changed" was written after it. Rows from then
    /// are filled in once from what `proposed` still says: a row the recognizer or the learned model looked at had been let
    /// through by the rules, so its verdict was `intervene`. A predicted task from then was never kept, and stays unknown.
    func ensureIntentColumns() throws {
        let have = Set(try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }))
        for (column, type) in [("verdict", "TEXT"), ("intent", "TEXT"), ("predicted", "TEXT"), ("task_kept", "INTEGER")] where !have.contains(column) {
            try db.exec("ALTER TABLE episodes ADD COLUMN \(column) \(type)")
        }
        guard try db.scalarText("SELECT value FROM meta WHERE key='episodes.intent-columns'") == nil else { return }
        let rows = try db.query("SELECT id, COALESCE(proposed, '') FROM episodes WHERE origin = 'notification'", []) { ($0.text(0), $0.text(1)) }
        try db.transaction {
            for (id, proposed) in rows {
                var verdict: String?, intent: String?, kept: Bool?
                var head = proposed
                if let r = head.range(of: " · task kept") { kept = true; head = String(head[..<r.lowerBound]) }
                else if let r = head.range(of: " · task changed") { kept = false; head = String(head[..<r.lowerBound]) }
                if ["intervene", "digest", "ignore"].contains(head) { verdict = head }
                else if head.hasPrefix("offer: ") || head.hasPrefix("skip: ") { verdict = "intervene" }
                if head == "skip: nothing to help with" { intent = "none" } else { intent = Self.offeredKind(head)?.rawValue }
                try db.run(
                    "UPDATE episodes SET verdict = COALESCE(verdict, ?), intent = COALESCE(intent, ?), task_kept = COALESCE(task_kept, ?), proposed = ? WHERE id = ?",
                    [.opt(verdict), .opt(intent), .opt(kept.map { $0 ? 1 : 0 }), .text(head), .text(id)])
            }
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('episodes.intent-columns', '1')")
        }
    }

    // MARK: Keys

    func episodeSalt() throws -> String {
        if let salt = try db.scalarText("SELECT value FROM meta WHERE key='episodes.salt'") { return salt }
        var generator = SystemRandomNumberGenerator()
        let salt = (0..<4).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
        try db.run("INSERT OR IGNORE INTO meta(key,value) VALUES('episodes.salt', ?)", [.text(salt)])
        return try db.scalarText("SELECT value FROM meta WHERE key='episodes.salt'") ?? salt
    }

    /// The salted word codes of a notification, as `recordEpisode` keeps them, for comparing a new one with the log.
    func notificationTerms(title: String, body: String) throws -> String {
        EpisodeTerms.encode(title: title, body: body, salt: try episodeSalt())
    }

    /// A stable, salted hash of a sender or thread name, so the log can tell people apart without
    /// holding their names or numbers. The salt is per database and never leaves it.
    public func senderKey(_ raw: String) throws -> String {
        let normalized = raw.lowercased().filter { !$0.isWhitespace }
        guard !normalized.isEmpty else { return "" }
        return Hashing.stableID("sender", try episodeSalt(), normalized)
    }

    // MARK: Write

    /// How much of what the user sent or asked for is kept: enough for a whole reply.
    static let actionLimit = 2_000

    private static func clean(_ text: String?, limit: Int = 400) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return String(PIIScan.redact(text).text.prefix(limit))
    }

    /// Records the episode; one that already exists keeps its outcome (recording the same thing twice
    /// must not undo an answer). `titleAndBody`, when given, is reduced to hashed words for matching a
    /// later task to this episode; the text itself is not kept.
    public func recordEpisode(_ e: Episode, titleAndBody: (title: String, body: String)? = nil) throws {
        let terms = try titleAndBody.map { EpisodeTerms.encode(title: $0.title, body: $0.body, salt: try episodeSalt()) } ?? ""
        try db.run(
            """
            INSERT INTO episodes(id,created_at,origin,app,sender,thread,proposed,outcome,outcome_at,action,score,terms,verdict,intent,predicted,task_kept)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO NOTHING
            """,
            [.text(e.id), .double(Clock.epoch(e.createdAt)), .text(e.origin), .text(e.app), .text(e.sender), .text(e.thread),
             .opt(Self.clean(e.proposed, limit: 200)), .text(e.outcome.rawValue),
             .opt(e.outcomeAt.map(Clock.epoch)), .opt(Self.clean(e.action, limit: Self.actionLimit)), .opt(e.score), .text(terms),
             .opt(Self.clean(e.verdict, limit: 40)), .opt(Self.clean(e.intent, limit: 40)), .opt(Self.clean(e.predictedTask)),
             .opt(e.taskKept.map { $0 ? 1 : 0 })])
    }

    /// Sets the outcome. `onlyIfPending` is for expiries and sweeps, which must never undo an answer.
    @discardableResult
    public func resolveEpisode(
        id: String, outcome: EpisodeOutcome, at date: Date = Date(), action: String? = nil, onlyIfPending: Bool = false
    ) throws -> Bool {
        try db.run(
            "UPDATE episodes SET outcome = ?, outcome_at = ?, action = COALESCE(?, action) WHERE id = ?"
                + (onlyIfPending ? " AND outcome = 'pending'" : ""),
            [.text(outcome.rawValue), .double(Clock.epoch(date)), .opt(Self.clean(action, limit: Self.actionLimit)), .text(id)]) > 0
    }

    /// Replaces what was proposed or decided about an episode (redacted and capped like everything kept here): used
    /// once a closer look has changed the verdict, for instance that there turned out to be nothing to help with.
    public func setProposed(id: String, _ text: String) throws {
        try db.run("UPDATE episodes SET proposed = ? WHERE id = ?", [.opt(Self.clean(text, limit: 200)), .text(id)])
    }

    /// What the intent recognizer made of a notification: the kind of help, or `none`, and the task it predicted the user
    /// would ask for (redacted and capped). `proposed` is left to its caller.
    public func setIntent(id: String, _ intent: NotificationIntent) throws {
        let task = intent.task.trimmingCharacters(in: .whitespacesAndNewlines)
        try db.run(
            "UPDATE episodes SET intent = ?, predicted = ? WHERE id = ?",
            [.text(intent.worthHelping ? intent.kind.rawValue : "none"), .opt(Self.clean(task.isEmpty ? nil : task)), .text(id)])
    }

    /// Whether the user sent an accepted offer's predicted task as it was, or changed it first.
    public func setTaskKept(id: String, _ kept: Bool) throws {
        try db.run("UPDATE episodes SET task_kept = ? WHERE id = ?", [.int(kept ? 1 : 0), .text(id)])
    }

    /// The user asked the assistant for something (`surface`: "offload.assistant" for the notch, or the command line's "offload.do", "offload.ask", "offload.draft"). That is
    /// a case where they wanted help, in their own words, so it is recorded as `accepted`: nobody proposed it, they did.
    /// Redacted and capped like everything kept here. Returns nil for an empty instruction.
    @discardableResult
    public func recordInstruction(_ text: String, surface: String, at date: Date = Date()) throws -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let id = "instruction:" + UUID().uuidString
        try recordEpisode(Episode(id: id, createdAt: date, origin: "instruction", app: surface, outcome: .accepted, outcomeAt: date, action: trimmed))
        return id
    }

    /// The user just asked the assistant for `task`. If a notification that arrived shortly before is
    /// about the same thing (a shared name counts double, a shared word once, and it takes two points),
    /// that notification is a case the assistant should have noticed: it becomes `selfTask`, with the
    /// task as the action. Returns the episode it linked, if any.
    @discardableResult
    public func linkSelfTask(_ task: String, at date: Date = Date(), window: TimeInterval = 30 * 60) throws -> String? {
        let salt = try episodeSalt()
        let candidates = try db.query(
            "SELECT id, terms FROM episodes WHERE origin = 'notification' AND outcome = 'pending' AND created_at BETWEEN ? AND ? AND terms != ''",
            [.double(Clock.epoch(date) - window), .double(Clock.epoch(date))]
        ) { ($0.text(0), $0.text(1)) }
        let best = candidates
            .map { (id: $0.0, points: EpisodeTerms.score(task: task, stored: $0.1, salt: salt)) }
            .filter { $0.points >= 2 }
            .max { $0.points < $1.points }
        guard let best else { return nil }
        try resolveEpisode(id: best.id, outcome: .selfTask, at: date, action: task)
        return best.id
    }

    // MARK: Read

    private static let episodeColumns = "id,created_at,origin,app,sender,thread,proposed,outcome,outcome_at,action,score,verdict,intent,predicted,task_kept"

    private static func readEpisode(_ r: Row) -> Episode {
        Episode(
            id: r.text(0), createdAt: Clock.date(r.double(1)), origin: r.text(2), app: r.text(3), sender: r.text(4), thread: r.text(5),
            proposed: r.optText(6), outcome: outcome(r.text(7)),
            outcomeAt: r.optDouble(8).map(Clock.date), action: r.optText(9), score: r.optDouble(10),
            verdict: r.optText(11), intent: r.optText(12), predictedTask: r.optText(13), taskKept: r.optInt(14).map { $0 != 0 })
    }

    /// The outcome a stored word stands for. The words earlier versions wrote (two kinds of expiry, `edited`, the two that
    /// came from watching for replies) still read as what they became, so a row the upgrade has not reached is not
    /// mistaken for an unanswered one.
    private static func outcome(_ raw: String) -> EpisodeOutcome {
        if let known = EpisodeOutcome(rawValue: raw) { return known }
        switch raw {
        case "edited", "handledManually", "superseded": return .accepted
        default: return raw.hasPrefix("expired") ? .expired : .pending
        }
    }

    public func episode(id: String) throws -> Episode? {
        try db.query("SELECT \(Self.episodeColumns) FROM episodes WHERE id = ?", [.text(id)], Self.readEpisode).first
    }

    public func episodes(since: Date? = nil, origin: String? = nil, limit: Int = 20_000) throws -> [Episode] {
        var sql = "SELECT \(Self.episodeColumns) FROM episodes WHERE created_at >= ?"
        var params: [SQLValue] = [.double(since.map(Clock.epoch) ?? 0)]
        if let origin { sql += " AND origin = ?"; params.append(.text(origin)) }
        sql += " ORDER BY created_at DESC LIMIT ?"; params.append(.int(limit))
        return try db.query(sql, params, Self.readEpisode)
    }

    /// How often the user took up an offer of help with a notification from this sender in this app (`accepted`), and how
    /// often they turned one down (`dismissed`). Nothing else is counted: an offer still `pending`, one that lapsed
    /// (`expired`), or a notification the user took to the assistant themself (`selfTask`) says nothing about whether
    /// they wanted this offer.
    func senderRecord(app: String, sender: String) throws -> (accepted: Int, dismissed: Int) {
        try db.query(
            """
            SELECT COALESCE(SUM(CASE WHEN outcome = 'accepted' THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN outcome = 'dismissed' THEN 1 ELSE 0 END), 0)
            FROM episodes WHERE origin = 'notification' AND app = ? AND sender = ?
            """, [.text(app), .text(sender)]
        ) { (accepted: Int($0.int(0)), dismissed: Int($0.int(1))) }.first ?? (0, 0)
    }

    /// Past episodes that are closest to this one (same app, then same sender) and
    /// have an answer, newest first. These are the few-shot examples for a decision.
    public func precedents(app: String, sender: String, limit: Int = 4) throws -> [Episode] {
        let rows = try db.query(
            """
            SELECT \(Self.episodeColumns) FROM episodes
            WHERE app = ? AND outcome != 'pending'
            ORDER BY (sender = ?) DESC, created_at DESC LIMIT ?
            """, [.text(app), .text(sender), .int(limit)], Self.readEpisode)
        return rows
    }
}
