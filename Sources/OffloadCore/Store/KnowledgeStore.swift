import Foundation

/// The persistence facade for items, chunks and their indexes; owning all index maintenance keeps them in sync.
public final class KnowledgeStore: @unchecked Sendable {
    public let db: Database
    public let tokenizer: LexicalTokenizer

    /// Bumped on writes that can change vector results; `VectorIndex` uses it to detect stale matrices.
    public var vectorGeneration: Int { genLock.lock(); defer { genLock.unlock() }; return _vectorGeneration }
    private var _vectorGeneration = 0
    private let genLock = NSLock()

    public init(db: Database, tokenizer: LexicalTokenizer? = nil) throws {
        self.db = db
        try Schema.apply(to: db)
        // Indexed text and queries must use the same tokenizer, so the first one is pinned.
        if let stored = try db.scalarText("SELECT value FROM meta WHERE key='tokenizer.bigrams'") {
            self.tokenizer = LexicalTokenizer(includeCJKBigrams: stored == "1")
        } else {
            let t = tokenizer ?? LexicalTokenizer()
            try db.run("INSERT INTO meta(key,value) VALUES('tokenizer.bigrams', ?)", [.text(t.includeCJKBigrams ? "1" : "0")])
            self.tokenizer = t
        }
        // Databases predating read markers: existing buckets count as read, once.
        if try db.scalarText("SELECT value FROM meta WHERE key='migrate.read-markers'") == nil {
            try db.run("INSERT OR IGNORE INTO meta(key,value) SELECT 'read.' || bucket, '1' FROM items GROUP BY bucket")
            try db.run("INSERT INTO meta(key,value) VALUES('migrate.read-markers', '1')")
        }
        try ensureEpisodeTables()
        try ensureIntentColumns()
        try dropRetrievalTables()
        try pruneEpisodeContext()
        try ensureRunTables()
        try ensureTaskPredictionTables()
        try pruneTaskPredictionContexts()
    }

    public convenience init(path: String) throws { try self.init(db: Database(path: path)) }

    private func bumpGeneration() { genLock.lock(); _vectorGeneration += 1; genLock.unlock() }

    // MARK: - Items

    public func item(id: String) throws -> ItemRecord? {
        try db.query(Self.itemSelect + " WHERE id = ?", [.text(id)], Self.readItem).first
    }

    public func items(bucket: String) throws -> [ItemRecord] {
        try db.query(Self.itemSelect + " WHERE bucket = ?", [.text(bucket)], Self.readItem)
    }

    /// Items whose `uri` is `path` or lies beneath it.
    public func items(bucket: String, under path: String) throws -> [ItemRecord] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return try db.query(
            Self.itemSelect + " WHERE bucket = ? AND (uri = ? OR substr(uri, 1, ?) = ?)",
            [.text(bucket), .text(path), .int(prefix.unicodeScalars.count), .text(prefix)], Self.readItem)
    }

    /// Upserts the row; chunks of a replaced item are kept until `replaceChunks`.
    public func upsertItem(_ it: ItemRecord) throws {
        try db.run(
            """
            INSERT INTO items(id,bucket,kind,uri,title,item_date,fingerprint,verdict,reason,trust,created_at,updated_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              bucket=excluded.bucket, kind=excluded.kind, uri=excluded.uri, title=excluded.title,
              item_date=excluded.item_date, fingerprint=excluded.fingerprint,
              verdict=excluded.verdict, reason=excluded.reason, trust=excluded.trust,
              updated_at=CASE WHEN excluded.fingerprint = items.fingerprint AND excluded.verdict = items.verdict
                              THEN items.updated_at ELSE excluded.updated_at END
            """,
            [
                .text(it.id), .text(it.bucket), .text(it.kind.rawValue), .text(it.uri), .text(it.title),
                .opt(it.itemDate.map(Clock.epoch)), .text(it.fingerprint),
                .text(it.verdict.rawValue), .opt(it.reason), .text(it.trust.rawValue),
                .double(Clock.epoch(it.createdAt)), .double(Clock.epoch(it.updatedAt)),
            ])
    }

    public func deleteItem(id: String) throws {
        try db.run("DELETE FROM items WHERE id = ?", [.text(id)])
        bumpGeneration()
    }

    /// Records a completed full read; live sync follows only such sources.
    public func markRead(bucket: String) throws {
        try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?, '1')", [.text("read." + bucket)])
    }

    /// Whether a full read completed; stopped, timed-out or capped reads do not count.
    public func hasBeenRead(bucket: String) throws -> Bool {
        try db.scalarText("SELECT value FROM meta WHERE key = ?", [.text("read." + bucket)]) != nil
    }

    /// Whether this exact content was already processed (any verdict but `failed`).
    public func isUpToDate(id: String, fingerprint: String) throws -> Bool {
        let rows = try db.query("SELECT fingerprint, verdict FROM items WHERE id = ?", [.text(id)]) { ($0.text(0), $0.text(1)) }
        guard let r = rows.first else { return false }
        return r.0 == fingerprint && r.1 != Verdict.failed.rawValue
    }

    /// Survivor counts per bucket, for the dashboard.
    public func survivorCountsByBucket() throws -> [String: Int] {
        Dictionary(uniqueKeysWithValues: try db.query("SELECT bucket, COUNT(*) FROM items WHERE verdict = 'survivor' GROUP BY bucket", []) { ($0.text(0), Int($0.int(1))) })
    }

    public func counts() throws -> [String: Int] {
        var out: [String: Int] = [:]
        for (k, n) in try db.query("SELECT verdict, COUNT(*) FROM items GROUP BY verdict", [], { ($0.text(0), Int($0.int(1))) }) { out[k] = n }
        out["chunks"] = Int(try db.scalarInt("SELECT COUNT(*) FROM chunks") ?? 0)
        out["vectors"] = Int(try db.scalarInt("SELECT COUNT(*) FROM chunk_vec") ?? 0)
        return out
    }

    private static let itemSelect =
        "SELECT id,bucket,kind,uri,title,item_date,fingerprint,verdict,reason,trust,created_at,updated_at FROM items"

    private static let readItem: (Row) throws -> ItemRecord = { r in
        ItemRecord(
            id: r.text(0), bucket: r.text(1), kind: SourceKind(rawValue: r.text(2)) ?? .file, uri: r.text(3),
            title: r.text(4), itemDate: r.optDouble(5).map(Clock.date), fingerprint: r.text(6),
            verdict: Verdict(rawValue: r.text(7)) ?? .failed, reason: r.optText(8),
            trust: Trust(rawValue: r.text(9)) ?? .saved, createdAt: Clock.date(r.double(10)),
            updatedAt: Clock.date(r.double(11)))
    }

    /// Saves the item and its chunks atomically, so an item is never marked processed without its chunks.
    @discardableResult
    public func commitItem(_ item: ItemRecord, chunkTexts: [String]) throws -> [Int64] {
        try db.transaction {
            try upsertItem(item)
            return try replaceChunks(itemID: item.id, texts: chunkTexts)
        }
    }

    // MARK: - Chunks

    /// Replaces the item's chunks and returns the new ids in order. Triggers and cascades update the indexes.
    @discardableResult
    public func replaceChunks(itemID: String, texts: [String]) throws -> [Int64] {
        let ids: [Int64] = try db.transaction {
            try db.run("DELETE FROM chunks WHERE item_id = ?", [.text(itemID)])
            var ids: [Int64] = []
            for (i, t) in texts.enumerated() {
                try db.run(
                    "INSERT INTO chunks(item_id,ord,text,seg) VALUES(?,?,?,?)",
                    [.text(itemID), .int(i), .text(t), .text(tokenizer.indexText(t))])
                ids.append(db.lastInsertRowID)
            }
            return ids
        }
        bumpGeneration()
        return ids
    }

    public func chunk(id: Int64) throws -> ChunkRecord? {
        try db.query("SELECT id,item_id,ord,text FROM chunks WHERE id = ?", [.int(id)]) {
            ChunkRecord(id: $0.int(0), itemID: $0.text(1), ord: Int($0.int(2)), text: $0.text(3))
        }.first
    }

    public func chunks(itemID: String) throws -> [ChunkRecord] {
        try db.query("SELECT id,item_id,ord,text FROM chunks WHERE item_id = ? ORDER BY ord", [.text(itemID)]) {
            ChunkRecord(id: $0.int(0), itemID: $0.text(1), ord: Int($0.int(2)), text: $0.text(3))
        }
    }

    // MARK: - Vectors

    public func saveChunkVectors(_ pairs: [(chunkID: Int64, vector: EmbeddedVector)]) throws {
        try db.transaction {
            for p in pairs {
                try db.run(
                    "INSERT OR REPLACE INTO chunk_vec(chunk_id,space,dim,vec) VALUES(?,?,?,?)",
                    [.int(p.chunkID), .text(p.vector.space), .int(p.vector.values.count), .blob(p.vector.values.asData)])
            }
        }
        bumpGeneration()
    }

    /// Chunks without a vector, oldest first.
    public func chunksNeedingVectors(limit: Int) throws -> [ChunkRecord] {
        try db.query(
            """
            SELECT c.id,c.item_id,c.ord,c.text FROM chunks c
            LEFT JOIN chunk_vec v ON v.chunk_id = c.id
            WHERE v.chunk_id IS NULL ORDER BY c.id LIMIT ?
            """, [.int(limit)]
        ) { ChunkRecord(id: $0.int(0), itemID: $0.text(1), ord: Int($0.int(2)), text: $0.text(3)) }
    }

    public func allChunkVectors(space: String) throws -> [(id: Int64, values: [Float])] {
        try db.query("SELECT chunk_id, vec FROM chunk_vec WHERE space = ?", [.text(space)]) { ($0.int(0), $0.blob(1).asFloats) }
    }

    public func chunkVectorSpaces() throws -> [String] {
        try db.query("SELECT DISTINCT space FROM chunk_vec", []) { $0.text(0) }
    }
}
