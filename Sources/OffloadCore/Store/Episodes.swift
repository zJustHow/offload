import Foundation

/// What became of something the assistant considered, proposed or noticed.
///
/// An outcome is a label for "did the user want the assistant to act here?" and, for the ones that
/// carry an action, for "what did they want done?". They are not equally trustworthy, which is why
/// `PreferenceModel` weights them separately:
///
///  * `selfTask` and `handledManually` are the strongest positives: the user acted unprompted, so
///    there is no anchoring on a suggestion. They also measure what the assistant *missed*.
///  * `accepted` / `edited` only say the proposal was good enough among the ones shown. An edited
///    one is the best source for *how*: proposal and final text are a before/after pair.
///  * `dismissed` is an explicit no (possibly about timing or wording, not the idea).
///  * `expiredUnseen` carries no label at all: something never on screen was not declined.
///  * `superseded` carries none either: one reply answered several notifications from the same
///    conversation, and that is one yes, counted once, on the latest of them.
public enum EpisodeOutcome: String, Sendable, Codable, CaseIterable {
    case pending
    case accepted
    case edited
    case dismissed
    /// Went away after being on screen, untouched.
    case expiredSeen
    /// Went away without ever being on screen: not a label.
    case expiredUnseen
    /// The user asked the assistant for this themself.
    case selfTask
    /// The user did it themself in the source app (a reply they typed, for instance).
    case handledManually
    /// Answered together with a later notification from the same conversation: not a second sample.
    case superseded
    /// A notification arrived and nothing followed.
    case nothing
}

/// One row of the decision log. Message bodies are never stored: the sender and thread are salted
/// hashes, `proposed` and `action` are short and redacted, and `terms` (kept apart, see
/// `KnowledgeStore.recordEpisode`) are salted hashes of words, only good for telling whether a later
/// task is about the same thing.
public struct Episode: Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: Date
    /// Where it came from: "notification", "card".
    public var origin: String
    /// The app (bundle identifier) or the assistant's own surface ("offload.cards").
    public var app: String
    /// Salted hash of the sender (`KnowledgeStore.senderKey`), or "".
    public var sender: String
    public var thread: String
    /// What it was about: a `Card.Kind` raw value, or "" when not known.
    public var kind: String
    /// What the assistant proposed or decided, in a few words.
    public var proposed: String?
    /// Whether it was ever on screen (decides what an expiry means).
    public var shown: Bool
    public var outcome: EpisodeOutcome
    public var outcomeAt: Date?
    /// What the user finally did or sent, redacted and capped.
    public var action: String?
    /// 0 when the proposal went out unchanged ... 1 when it was rewritten.
    public var editRatio: Double?
    /// The model's estimate that the user would want this, at decision time (to check calibration).
    public var score: Double?

    public init(
        id: String, createdAt: Date = Date(), origin: String, app: String, sender: String = "", thread: String = "",
        kind: String = "", proposed: String? = nil, shown: Bool = false, outcome: EpisodeOutcome = .pending,
        outcomeAt: Date? = nil, action: String? = nil, editRatio: Double? = nil, score: Double? = nil
    ) {
        self.id = id; self.createdAt = createdAt; self.origin = origin; self.app = app; self.sender = sender
        self.thread = thread; self.kind = kind; self.proposed = proposed; self.shown = shown; self.outcome = outcome
        self.outcomeAt = outcomeAt; self.action = action; self.editRatio = editRatio; self.score = score
    }
}

/// How far two texts are apart, 0 (equal) to 1 (nothing in common), by edit distance.
enum TextDistance {
    static func ratio(_ a: String, _ b: String, cap: Int = 1_500) -> Double {
        let x = Array(a.prefix(cap)), y = Array(b.prefix(cap))
        if x.isEmpty && y.isEmpty { return 0 }
        if x.isEmpty || y.isEmpty { return 1 }
        var previous = Array(0...y.count)
        var current = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            current[0] = i
            for j in 1...y.count {
                let substitution = previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1)
                current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
            }
            swap(&previous, &current)
        }
        return Double(previous[y.count]) / Double(max(x.count, y.count))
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
                kind       TEXT NOT NULL DEFAULT '',
                proposed   TEXT,
                shown      INTEGER NOT NULL DEFAULT 0,
                outcome    TEXT NOT NULL DEFAULT 'pending',
                outcome_at REAL,
                action     TEXT,
                edit_ratio REAL,
                score      REAL,
                terms      TEXT NOT NULL DEFAULT '',
                links      TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS episodes_created ON episodes(created_at);
            CREATE INDEX IF NOT EXISTS episodes_key ON episodes(app, sender, kind);
            """)
        // Added later: salted hashes of everything that could tie a notification to a conversation, so a
        // reply the user types themself can be matched to it (`resolveHandledManually`).
        if try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("links") == false {
            try db.exec("ALTER TABLE episodes ADD COLUMN links TEXT NOT NULL DEFAULT ''")
        }
        // Suggestions answered before this log existed still say something about the user.
        if try db.scalarText("SELECT value FROM meta WHERE key='episodes.backfill-cards'") == nil {
            try db.transaction {
                try db.run(
                    """
                    INSERT OR IGNORE INTO episodes(id, created_at, origin, app, kind, proposed, shown, outcome, outcome_at)
                    SELECT 'card:' || id, created_at, 'card', 'offload.cards', kind, title, 1,
                           CASE status WHEN 'done' THEN 'accepted' ELSE 'dismissed' END, created_at
                    FROM cards WHERE status IN ('done', 'dismissed')
                    """)
                try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('episodes.backfill-cards', '1')")
            }
        }
    }

    // MARK: Keys

    private func episodeSalt() throws -> String {
        if let salt = try db.scalarText("SELECT value FROM meta WHERE key='episodes.salt'") { return salt }
        var generator = SystemRandomNumberGenerator()
        let salt = (0..<4).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
        try db.run("INSERT OR IGNORE INTO meta(key,value) VALUES('episodes.salt', ?)", [.text(salt)])
        return try db.scalarText("SELECT value FROM meta WHERE key='episodes.salt'") ?? salt
    }

    /// A stable, salted hash of a sender or thread name, so the log can tell people apart without
    /// holding their names or numbers. The salt is per database and never leaves it.
    public func senderKey(_ raw: String) throws -> String {
        let normalized = raw.lowercased().filter { !$0.isWhitespace }
        guard !normalized.isEmpty else { return "" }
        return Hashing.stableID("sender", try episodeSalt(), normalized)
    }

    // MARK: Write

    private static func clean(_ text: String?, limit: Int = 400) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return String(PIIScan.redact(text).text.prefix(limit))
    }

    /// Records the episode; one that already exists keeps its outcome (recording the same thing twice
    /// must not undo an answer). `titleAndBody`, when given, is reduced to hashed words for matching a
    /// later task to this episode; the text itself is not kept. `links` are the strings that could name
    /// the conversation (thread id, people, title); only salted hashes of them are kept.
    public func recordEpisode(_ e: Episode, titleAndBody: (title: String, body: String)? = nil, links: [String] = []) throws {
        let terms = try titleAndBody.map { EpisodeTerms.encode(title: $0.title, body: $0.body, salt: try episodeSalt()) } ?? ""
        let linked = try linkKeys(links).joined(separator: " ")
        try db.run(
            """
            INSERT INTO episodes(id,created_at,origin,app,sender,thread,kind,proposed,shown,outcome,outcome_at,action,edit_ratio,score,terms,links)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO NOTHING
            """,
            [.text(e.id), .double(Clock.epoch(e.createdAt)), .text(e.origin), .text(e.app), .text(e.sender), .text(e.thread),
             .text(e.kind), .opt(Self.clean(e.proposed, limit: 200)), .bool(e.shown), .text(e.outcome.rawValue),
             .opt(e.outcomeAt.map(Clock.epoch)), .opt(Self.clean(e.action)), .opt(e.editRatio), .opt(e.score), .text(terms), .text(linked)])
    }

    /// Sets the outcome. `onlyIfPending` is for expiries and sweeps, which must never undo an answer.
    @discardableResult
    public func resolveEpisode(
        id: String, outcome: EpisodeOutcome, at date: Date = Date(), action: String? = nil, editRatio: Double? = nil,
        onlyIfPending: Bool = false
    ) throws -> Bool {
        try db.run(
            "UPDATE episodes SET outcome = ?, outcome_at = ?, action = COALESCE(?, action), edit_ratio = COALESCE(?, edit_ratio) WHERE id = ?"
                + (onlyIfPending ? " AND outcome = 'pending'" : ""),
            [.text(outcome.rawValue), .double(Clock.epoch(date)), .opt(Self.clean(action)), .opt(editRatio), .text(id)]) > 0
    }

    /// The user took a proposal and sent `finalText`: unchanged is `accepted`, anything else `edited`
    /// with how far it moved (the before/after pair is what teaches "how").
    @discardableResult
    public func resolveEpisode(id: String, proposedText: String, finalText: String, at date: Date = Date()) throws -> Bool {
        let ratio = TextDistance.ratio(proposedText, finalText)
        return try resolveEpisode(id: id, outcome: ratio < 0.02 ? .accepted : .edited, at: date, action: finalText, editRatio: ratio)
    }

    public func markEpisodesShown(ids: [String]) throws {
        try db.transaction { for id in ids { try db.run("UPDATE episodes SET shown = 1 WHERE id = ?", [.text(id)]) } }
    }

    /// Closes pending episodes of an origin that are older than `date`, as `outcome` (a notification
    /// nobody did anything about becomes `nothing`). Returns how many.
    @discardableResult
    public func closeStaleEpisodes(origin: String, olderThan date: Date, as outcome: EpisodeOutcome = .nothing, at now: Date = Date()) throws -> Int {
        try db.run(
            "UPDATE episodes SET outcome = ?, outcome_at = ? WHERE origin = ? AND outcome = 'pending' AND created_at < ?",
            [.text(outcome.rawValue), .double(Clock.epoch(now)), .text(origin), .double(Clock.epoch(date))])
    }

    /// The user just asked the assistant for `task`. If a notification that arrived shortly before is
    /// about the same thing (a shared name counts double, a shared word once, and it takes two points),
    /// that notification is a case the assistant should have noticed: it becomes `selfTask`, with the
    /// task as the action. Returns the episode it linked, if any.
    @discardableResult
    public func linkSelfTask(_ task: String, at date: Date = Date(), window: TimeInterval = 30 * 60) throws -> String? {
        let salt = try episodeSalt()
        let candidates = try db.query(
            "SELECT id, terms FROM episodes WHERE origin = 'notification' AND outcome IN ('pending', 'nothing') AND created_at BETWEEN ? AND ? AND terms != ''",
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

    private static let episodeColumns = "id,created_at,origin,app,sender,thread,kind,proposed,shown,outcome,outcome_at,action,edit_ratio,score"

    private static func readEpisode(_ r: Row) -> Episode {
        Episode(
            id: r.text(0), createdAt: Clock.date(r.double(1)), origin: r.text(2), app: r.text(3), sender: r.text(4), thread: r.text(5),
            kind: r.text(6), proposed: r.optText(7), shown: r.int(8) != 0, outcome: EpisodeOutcome(rawValue: r.text(9)) ?? .pending,
            outcomeAt: r.optDouble(10).map(Clock.date), action: r.optText(11), editRatio: r.optDouble(12), score: r.optDouble(13))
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

    /// Past episodes that are closest to this one (same app, then same sender, then same kind) and
    /// have an answer, newest first. These are the few-shot examples for a decision.
    public func precedents(app: String, sender: String, kind: String, limit: Int = 4) throws -> [Episode] {
        let rows = try db.query(
            """
            SELECT \(Self.episodeColumns) FROM episodes
            WHERE app = ? AND outcome NOT IN ('pending', 'expiredUnseen', 'superseded')
            ORDER BY (sender = ?) + (kind = ? AND kind != '') DESC, created_at DESC LIMIT ?
            """, [.text(app), .text(sender), .text(kind), .int(limit)], Self.readEpisode)
        return rows
    }
}
