import Foundation

/// The part of an episode's `context` that is embedded, and the words matched against the salted `terms`, so stored
/// cases and a new notification or screen are read the same way.
enum EpisodeContext {
    /// A notification's message without the `from:`/`subtitle:`/`text:` labels (shared by every notification, they
    /// pull all vectors together) and without the sender, which is matched exactly instead. A screen's newest
    /// `screenChars`, without lines too short to be anything but menus and buttons.
    static func embeddable(_ context: String, origin: String, screenChars: Int = 600) -> String {
        if origin == "screen" {
            let lines = context.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.count >= 4 }
            return String(lines.joined(separator: "\n").suffix(screenChars))
        }
        return message(context, keepSender: false)
    }

    /// A notification context's sender and message without the labels, for `EpisodeTerms.score`.
    static func words(_ context: String) -> String { message(context, keepSender: true) }

    /// Parses the format `KnowledgeStore.notificationContext` writes; text without labels is returned as it is.
    private static func message(_ context: String, keepSender: Bool) -> String {
        var parts: [String] = [], inText = false
        for line in context.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if inText { parts.append(line); continue }
            if line.hasPrefix("from: ") { if keepSender { parts.append(String(line.dropFirst(6))) } }
            else if line.hasPrefix("subtitle: ") { parts.append(String(line.dropFirst(10))) }
            else if line.hasPrefix("text: ") { parts.append(String(line.dropFirst(6))); inText = true }
            else { parts.append(line) }
        }
        return parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What `IntentRetriever` keeps. `episode_vec`: vectors of what notification and screen episodes were decided on
/// (`Episode.context`), one row per episode and embedder (others than the configured one are pruned nightly); a vector
/// is deleted once its context is (text can be partly recovered from a vector), so it never outlives `contextRetention`. `episodes.predictor`: which predictor's
/// task an offer or double tap put in the input, so `task_kept` can be compared between them.
extension KnowledgeStore {
    func ensureRetrievalTables() throws {
        try db.exec(
            """
            CREATE TABLE IF NOT EXISTS episode_vec(
                episode_id TEXT NOT NULL REFERENCES episodes(id) ON DELETE CASCADE,
                embedder   TEXT NOT NULL,
                space      TEXT NOT NULL,
                vec        BLOB NOT NULL,
                PRIMARY KEY(episode_id, embedder)
            );
            """)
        if !(try db.query("PRAGMA table_info(episodes)", [], { $0.text(1) }).contains("predictor")) {
            try db.exec("ALTER TABLE episodes ADD COLUMN predictor TEXT")
        }
    }

    public func setPredictor(id: String, _ predictor: TaskPredictor) throws {
        try db.run("UPDATE episodes SET predictor = ? WHERE id = ?", [.text(predictor.rawValue), .text(id)])
    }

    public func predictor(id: String) throws -> TaskPredictor? {
        try db.scalarText("SELECT predictor FROM episodes WHERE id = ?", [.text(id)]).flatMap(TaskPredictor.init(rawValue:))
    }

    /// For each predictor, the answered offers and double taps whose input held its task, and how many of those the user
    /// sent unchanged.
    public func taskKeptByPredictor() throws -> [(predictor: TaskPredictor, shown: Int, kept: Int)] {
        try db.query(
            "SELECT predictor, COUNT(*), SUM(task_kept) FROM episodes WHERE predictor IS NOT NULL AND task_kept IS NOT NULL GROUP BY predictor ORDER BY predictor",
            []
        ) { r in TaskPredictor(rawValue: r.text(0)).map { ($0, Int(r.int(1)), Int(r.int(2))) } }.compactMap { $0 }
    }

    /// Embeds up to `limit` contexts that have no vector from `embedder`, oldest first, after deleting vectors whose
    /// context is gone. A text the embedder cannot read gets an empty row, so it is not tried again. Returns how many
    /// contexts were embedded.
    @discardableResult
    public func syncEpisodeVectors(embedder: Embedder, limit: Int = 32) async throws -> Int {
        try db.run("DELETE FROM episode_vec WHERE episode_id IN (SELECT id FROM episodes WHERE context IS NULL)")
        let rows = try db.query(
            """
            SELECT e.id, e.origin, e.context FROM episodes e
            LEFT JOIN episode_vec v ON v.episode_id = e.id AND v.embedder = ?
            WHERE e.context IS NOT NULL AND e.origin IN ('notification', 'screen') AND v.episode_id IS NULL
            ORDER BY e.created_at LIMIT ?
            """, [.text(embedder.name), .int(limit)]
        ) { (id: $0.text(0), origin: $0.text(1), context: $0.text(2)) }
        guard !rows.isEmpty else { return 0 }
        let vectors = try await embedder.embed(rows.map { EpisodeContext.embeddable($0.context, origin: $0.origin) })
        try db.transaction {
            for (row, v) in zip(rows, vectors) {
                try db.run(
                    "INSERT OR REPLACE INTO episode_vec(episode_id, embedder, space, vec) VALUES(?,?,?,?)",
                    [.text(row.id), .text(embedder.name), .text(v?.space ?? ""), .blob(v?.values.asData ?? Data())])
            }
        }
        return rows.count
    }

    /// Embeds every context still missing a vector.
    public func syncAllEpisodeVectors(embedder: Embedder) async throws {
        while try await syncEpisodeVectors(embedder: embedder, limit: 256) > 0 {}
    }

    /// Deletes the vectors of every embedder but `embedder`. Returns how many went.
    @discardableResult
    public func pruneEpisodeVectors(keeping embedder: String) throws -> Int {
        try db.run("DELETE FROM episode_vec WHERE embedder != ?", [.text(embedder)])
    }

    public func episodeVectorCount(embedder: String) throws -> Int {
        Int(try db.scalarInt("SELECT COUNT(*) FROM episode_vec WHERE embedder = ? AND space != ''", [.text(embedder)]) ?? 0)
    }
}
