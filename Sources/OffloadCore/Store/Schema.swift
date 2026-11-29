import Foundation

/// Schema creation and versioning. Each version is a block that runs once, in order, on a
/// database older than it.
enum Schema {
    static let currentVersion = 2

    static func apply(to db: Database) throws {
        let version = Int(try db.scalarInt("PRAGMA user_version;") ?? 0)
        if version >= currentVersion { return }
        try db.transaction {
            if version < 1 { try db.exec(v1) }
            if version < 2 { try db.exec(v2) }
            try db.exec("PRAGMA user_version = \(currentVersion);")
        }
    }

    /// Version 2 removed the knowledge base and the model that read every item. Its tables go, and
    /// so do the items that model had turned away (as junk or sensitive), so that the next read
    /// indexes them like everything else; items set aside because they were empty stay set aside.
    private static let v2 = """
    DROP TRIGGER IF EXISTS notes_ai;
    DROP TRIGGER IF EXISTS notes_ad;
    DROP TABLE IF EXISTS note_evidence;
    DROP TABLE IF EXISTS note_vec;
    DROP TABLE IF EXISTS note_fts;
    DROP TABLE IF EXISTS notes;
    DROP INDEX IF EXISTS items_pending;
    DELETE FROM items WHERE verdict IN ('junk', 'sensitive') AND (reason IS NULL OR reason != 'empty');
    UPDATE items SET summary = NULL WHERE summary IS NOT NULL;
    """

    private static let v1 = """
    CREATE TABLE IF NOT EXISTS meta(
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
    );

    -- One row per ingested source item (file, chat window, mail, event...). Provenance anchor.
    CREATE TABLE IF NOT EXISTS items(
        id          TEXT PRIMARY KEY,
        bucket      TEXT NOT NULL,
        kind        TEXT NOT NULL,
        uri         TEXT NOT NULL,
        title       TEXT NOT NULL,
        item_date   REAL,
        fingerprint TEXT NOT NULL,
        summary     TEXT,
        verdict     TEXT NOT NULL,
        reason      TEXT,
        trust       TEXT NOT NULL,
        created_at  REAL NOT NULL,
        updated_at  REAL NOT NULL,
        merged_at   REAL,
        merge_attempts INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS items_bucket ON items(bucket);

    -- Raw, privacy-filtered text pieces of survivor items.
    CREATE TABLE IF NOT EXISTS chunks(
        id      INTEGER PRIMARY KEY AUTOINCREMENT,
        item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
        ord     INTEGER NOT NULL,
        text    TEXT NOT NULL,
        seg     TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS chunks_item ON chunks(item_id, ord);

    -- Lexical indexes (external content: the text lives once, in `chunks`).
    CREATE VIRTUAL TABLE IF NOT EXISTS chunk_fts USING fts5(
        seg, content='chunks', content_rowid='id', tokenize='unicode61 remove_diacritics 2'
    );
    CREATE VIRTUAL TABLE IF NOT EXISTS chunk_tri USING fts5(
        text, content='chunks', content_rowid='id', tokenize='trigram'
    );
    CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
        INSERT INTO chunk_fts(rowid, seg) VALUES (new.id, new.seg);
        INSERT INTO chunk_tri(rowid, text) VALUES (new.id, new.text);
    END;
    CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
        INSERT INTO chunk_fts(chunk_fts, rowid, seg) VALUES ('delete', old.id, old.seg);
        INSERT INTO chunk_tri(chunk_tri, rowid, text) VALUES ('delete', old.id, old.text);
    END;

    CREATE TABLE IF NOT EXISTS chunk_vec(
        chunk_id INTEGER PRIMARY KEY REFERENCES chunks(id) ON DELETE CASCADE,
        space    TEXT NOT NULL,
        dim      INTEGER NOT NULL,
        vec      BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS chunk_vec_space ON chunk_vec(space);

    -- Suggestions prepared overnight, and assistant conversation memory.
    CREATE TABLE IF NOT EXISTS cards(
        id         TEXT PRIMARY KEY,
        created_at REAL NOT NULL,
        kind       TEXT NOT NULL,
        title      TEXT NOT NULL,
        payload    TEXT NOT NULL,
        status     TEXT NOT NULL DEFAULT 'ready'
    );
    CREATE TABLE IF NOT EXISTS conversation(
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at REAL NOT NULL,
        role       TEXT NOT NULL,
        content    TEXT NOT NULL
    );
    """
}
