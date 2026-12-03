import Foundation

/// Whether the user wanted help with something the assistant considered, proposed or noticed.
///
///  * `selfTask`: strongest positive; asked unprompted (no anchoring), and marks what the assistant missed.
///  * `accepted`: the proposal was good enough, or a direct request. An edited draft keeps only the final text.
///  * `dismissed`: explicit no (maybe about timing or wording).
///  * `expired`: weak no; whether it was seen is not tracked.
///
/// Silence is not interpreted: an unanswered notification stays `pending`.
public enum EpisodeOutcome: String, Sendable, Codable, CaseIterable {
    case pending
    case accepted
    case dismissed
    case expired
    /// A notification the user then asked about unprompted (see `linkSelfTask`).
    case selfTask
}

/// One row of the decision log. Sender and thread are salted hashes; `proposed`, `action` and `context` are redacted
/// and capped; the `terms` column holds salted word hashes used only to match later tasks. `context` (what the
/// notification or the screen said) is cleared after `KnowledgeStore.contextRetention`.
public struct Episode: Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: Date
    /// "notification", "card", or "instruction".
    public var origin: String
    /// Bundle identifier, or an Offload surface such as "offload.assistant".
    public var app: String
    /// `KnowledgeStore.senderKey` of the sender, or "".
    public var sender: String
    public var thread: String
    public var proposed: String?
    public var outcome: EpisodeOutcome
    public var outcomeAt: Date?
    /// What the user finally sent, or their own request.
    public var action: String?
    /// The personal model's acceptance estimate at decision time, for calibration.
    public var score: Double?
    /// The rules' first verdict on a notification (`intervene`, `digest`, `ignore`); unlike `proposed`, never updated.
    public var verdict: String?
    /// The help kind (`reply`…) or `none` that the intent recognizer, since removed, gave older notifications; nil
    /// otherwise. Suggestions for notifications are now kept with the screen's (`task_contexts`).
    public var intent: String?
    /// The task the removed recognizer predicted for an older notification.
    public var predictedTask: String?
    /// For an older accepted offer: whether the predicted task was sent unchanged.
    public var taskKept: Bool?
    /// What the user was looking at when this was decided: a notification that passed the rules, or the screen text a
    /// double tap read. Redacted; nil for instructions, for skipped notifications, and once older than the retention.
    public var context: String?

    public init(
        id: String, createdAt: Date = Date(), origin: String, app: String, sender: String = "", thread: String = "",
        proposed: String? = nil, outcome: EpisodeOutcome = .pending,
        outcomeAt: Date? = nil, action: String? = nil, score: Double? = nil,
        verdict: String? = nil, intent: String? = nil, predictedTask: String? = nil, taskKept: Bool? = nil,
        context: String? = nil
    ) {
        self.id = id; self.createdAt = createdAt; self.origin = origin; self.app = app; self.sender = sender
        self.thread = thread; self.proposed = proposed; self.outcome = outcome
        self.outcomeAt = outcomeAt; self.action = action; self.score = score
        self.verdict = verdict; self.intent = intent; self.predictedTask = predictedTask; self.taskKept = taskKept
        self.context = context
    }
}

/// Salted word hashes for matching a later task to a notification without storing its text. Title words (usually a
/// name) are marked, since a shared name is stronger evidence.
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

    /// Distinct lowercase words, with character bigrams for CJK; drops stop words, numbers and single characters.
    /// Independent of the search tokenizer on purpose.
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

    /// 2 points per shared title word, 1 per shared body word.
    static func score(task: String, stored: String, salt: String) -> Int {
        score(hashes: hashes(task, salt: salt), stored: stored)
    }

    /// The salted hashes of `task`'s words, computed once to score many stored rows.
    static func hashes(_ task: String, salt: String) -> [String] { words(task).map { hash($0, salt: salt) } }

    static func score(hashes: [String], stored: String) -> Int {
        let have = Set(stored.split(separator: " ").map(String.init))
        return hashes.reduce(0) { $0 + (have.contains("T" + $1) ? 2 : have.contains("b" + $1) ? 1 : 0) }
    }
}

extension KnowledgeStore {
    // MARK: Table

    /// Creates and migrates the episode log idempotently, outside the numbered `Schema` versions.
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
        // Legacy: `shown` and its two expiry outcomes.
        if try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("shown") {
            try db.transaction {
                try db.run("UPDATE episodes SET outcome = 'expired' WHERE outcome IN ('expiredSeen', 'expiredUnseen')")
                try db.exec("ALTER TABLE episodes DROP COLUMN shown")
            }
        }
        // Legacy: `kind`, `edit_ratio` and the `edited` outcome.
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
        // Legacy reply-watcher outcomes: an observed reply stays an answer; `nothing` was a guess.
        try db.run("UPDATE episodes SET outcome = 'accepted' WHERE outcome IN ('handledManually', 'superseded')")
        try db.run("UPDATE episodes SET outcome = 'pending', outcome_at = NULL WHERE outcome = 'nothing'")
        if try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("links") {
            try db.exec("ALTER TABLE episodes DROP COLUMN links")      // legacy notification-to-conversation links
        }
        try db.run("UPDATE episodes SET proposed = 'intervene' WHERE proposed = 'notify_now'")
        // Clears the old preference model's scores once so they are not mixed with the personal model's.
        if try db.scalarText("SELECT value FROM meta WHERE key='episodes.personal-scores'") == nil {
            try db.transaction {
                try db.run("UPDATE episodes SET score = NULL")
                try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('episodes.personal-scores', '1')")
            }
        }
        // One-time backfill of cards answered before the log existed.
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

    /// Adds the `verdict`, `intent`, `predicted` and `task_kept` columns and backfills them once from `proposed`, which
    /// used to hold all of them. An `offer:`/`skip:` row had passed the rules, so its verdict is `intervene`.
    func ensureIntentColumns() throws {
        let have = Set(try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }))
        for (column, type) in [("verdict", "TEXT"), ("intent", "TEXT"), ("predicted", "TEXT"), ("task_kept", "INTEGER"), ("context", "TEXT")] where !have.contains(column) {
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
                if head == "skip: nothing to help with" { intent = "none" } else { intent = Self.offeredKind(head) }
                try db.run(
                    "UPDATE episodes SET verdict = COALESCE(verdict, ?), intent = COALESCE(intent, ?), task_kept = COALESCE(task_kept, ?), proposed = ? WHERE id = ?",
                    [.opt(verdict), .opt(intent), .opt(kept.map { $0 ? 1 : 0 }), .text(head), .text(id)])
            }
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('episodes.intent-columns', '1')")
        }
    }

    /// The help kind in an older verdict like `offer: reply`, as the intent recognizer (since removed) wrote it.
    static func offeredKind(_ verdict: String) -> String? {
        guard verdict.hasPrefix("offer: ") else { return nil }
        let word = verdict.dropFirst("offer: ".count).prefix { $0.isLetter }.lowercased()
        return ["reply", "followUp", "reminder", "booking", "research"].first { $0.lowercased() == word }
    }

    // MARK: Keys

    func episodeSalt() throws -> String {
        if let salt = try db.scalarText("SELECT value FROM meta WHERE key='episodes.salt'") { return salt }
        var generator = SystemRandomNumberGenerator()
        let salt = (0..<4).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
        try db.run("INSERT OR IGNORE INTO meta(key,value) VALUES('episodes.salt', ?)", [.text(salt)])
        return try db.scalarText("SELECT value FROM meta WHERE key='episodes.salt'") ?? salt
    }

    /// A notification's salted word hashes, as `recordEpisode` stores them.
    func notificationTerms(title: String, body: String) throws -> String {
        EpisodeTerms.encode(title: title, body: body, salt: try episodeSalt())
    }

    /// A stable salted hash of a sender or thread name, so the log tells people apart without storing names. The salt
    /// is per database and never leaves it.
    public func senderKey(_ raw: String) throws -> String {
        let normalized = raw.lowercased().filter { !$0.isWhitespace }
        guard !normalized.isEmpty else { return "" }
        return Hashing.stableID("sender", try episodeSalt(), normalized)
    }

    // MARK: Write

    /// Cap for a stored `action`; enough for a whole reply.
    static let actionLimit = 2_000
    /// Cap for a stored `context`: the screen text older double-tap episodes kept.
    static let contextLimit = 2_500
    /// How long `context` is kept; the rest of the row stays. Matches the window `intentHistory` searches.
    public static let contextRetention: TimeInterval = 180 * 86_400

    private static func clean(_ text: String?, limit: Int = 400) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return String(PIIScan.redact(text).text.prefix(limit))
    }

    /// Inserts the episode (redacted and capped); an existing one is untouched so re-recording cannot undo an answer.
    /// `titleAndBody` is kept only as salted word hashes.
    public func recordEpisode(_ e: Episode, titleAndBody: (title: String, body: String)? = nil) throws {
        let terms = try titleAndBody.map { EpisodeTerms.encode(title: $0.title, body: $0.body, salt: try episodeSalt()) } ?? ""
        try db.run(
            """
            INSERT INTO episodes(id,created_at,origin,app,sender,thread,proposed,outcome,outcome_at,action,score,terms,verdict,intent,predicted,task_kept,context)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO NOTHING
            """,
            [.text(e.id), .double(Clock.epoch(e.createdAt)), .text(e.origin), .text(e.app), .text(e.sender), .text(e.thread),
             .opt(Self.clean(e.proposed, limit: 200)), .text(e.outcome.rawValue),
             .opt(e.outcomeAt.map(Clock.epoch)), .opt(Self.clean(e.action, limit: Self.actionLimit)), .opt(e.score), .text(terms),
             .opt(Self.clean(e.verdict, limit: 40)), .opt(Self.clean(e.intent, limit: 40)), .opt(Self.clean(e.predictedTask)),
             .opt(e.taskKept.map { $0 ? 1 : 0 }), .opt(Self.clean(e.context, limit: Self.contextLimit))])
    }

    /// The context kept for a notification: who wrote and what they said, as the recognizer's prompt shows it.
    public static func notificationContext(_ e: NotificationEvent, maxBodyChars: Int = 600) -> String {
        var text = "from: \(e.title.prefix(120))\n"
        if !e.subtitle.isEmpty { text += "subtitle: \(e.subtitle.prefix(120))\n" }
        return text + "text: \(e.body.prefix(maxBodyChars))"
    }

    /// Clears `context` on rows older than `contextRetention`. Returns how many were cleared.
    @discardableResult
    public func pruneEpisodeContext(now: Date = Date()) throws -> Int {
        try db.run("UPDATE episodes SET context = NULL WHERE context IS NOT NULL AND created_at < ?",
                   [.double(Clock.epoch(now.addingTimeInterval(-Self.contextRetention)))])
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

    /// The vectors (`episode_vec`) and learned weights that matched earlier notifications are no longer used.
    func dropRetrievalTables() throws {
        try db.exec("DROP TABLE IF EXISTS episode_vec")
        try db.run("DELETE FROM meta WHERE key = 'retrieval.ranker'")
    }

    /// Replaces `proposed`, e.g. when a later step finds nothing to help with.
    public func setProposed(id: String, _ text: String) throws {
        try db.run("UPDATE episodes SET proposed = ? WHERE id = ?", [.opt(Self.clean(text, limit: 200)), .text(id)])
    }

    /// Records a direct request as an `accepted` episode whose action is the request. `surface` is "offload.assistant"
    /// (notch) or a command-line surface. Returns nil for an empty instruction.
    @discardableResult
    public func recordInstruction(_ text: String, surface: String, at date: Date = Date()) throws -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let id = "instruction:" + UUID().uuidString
        try recordEpisode(Episode(id: id, createdAt: date, origin: "instruction", app: surface, outcome: .accepted, outcomeAt: date, action: trimmed))
        return id
    }

    /// Marks the best-matching pending notification from the last `window` (≥2 points) as `selfTask`, a case the
    /// assistant missed, with `task` as its action. Returns the linked episode id.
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

    private static let episodeColumns = "id,created_at,origin,app,sender,thread,proposed,outcome,outcome_at,action,score,verdict,intent,predicted,task_kept,context"

    private static func readEpisode(_ r: Row) -> Episode {
        Episode(
            id: r.text(0), createdAt: Clock.date(r.double(1)), origin: r.text(2), app: r.text(3), sender: r.text(4), thread: r.text(5),
            proposed: r.optText(6), outcome: outcome(r.text(7)),
            outcomeAt: r.optDouble(8).map(Clock.date), action: r.optText(9), score: r.optDouble(10),
            verdict: r.optText(11), intent: r.optText(12), predictedTask: r.optText(13), taskKept: r.optInt(14).map { $0 != 0 },
            context: r.optText(15))
    }

    /// Maps legacy outcome values too, so an unmigrated row is not read as unanswered.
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

    /// Episodes holding a request the user sent (`instruction`, and `notification` or `screen` rows with an `action`),
    /// newest first.
    func requestEpisodes(since: Date, limit: Int) throws -> [Episode] {
        try db.query(
            """
            SELECT \(Self.episodeColumns) FROM episodes
            WHERE created_at >= ? AND origin IN ('instruction', 'notification', 'screen') AND COALESCE(action, '') != ''
            ORDER BY created_at DESC LIMIT ?
            """, [.double(Clock.epoch(since)), .int(limit)], Self.readEpisode)
    }

    /// Accepted and dismissed offers for this sender in this app; other outcomes say nothing about offers.
    func senderRecord(app: String, sender: String) throws -> (accepted: Int, dismissed: Int) {
        try db.query(
            """
            SELECT COALESCE(SUM(CASE WHEN outcome = 'accepted' THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN outcome = 'dismissed' THEN 1 ELSE 0 END), 0)
            FROM episodes WHERE origin = 'notification' AND app = ? AND sender = ?
            """, [.text(app), .text(sender)]
        ) { (accepted: Int($0.int(0)), dismissed: Int($0.int(1))) }.first ?? (0, 0)
    }

    /// Answered episodes from `app` (only those from `origin`, when given), same sender first, then newest.
    public func precedents(app: String, sender: String, origin: String? = nil, limit: Int = 4) throws -> [Episode] {
        let rows = try db.query(
            """
            SELECT \(Self.episodeColumns) FROM episodes
            WHERE app = ? AND outcome != 'pending' AND (? IS NULL OR origin = ?)
            ORDER BY (sender = ?) DESC, created_at DESC LIMIT ?
            """, [.text(app), .opt(origin), .opt(origin), .text(sender), .int(limit)], Self.readEpisode)
        return rows
    }
}
