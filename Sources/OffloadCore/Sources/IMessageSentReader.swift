import Foundation

extension DatabaseSnapshot {
    /// Changes whenever the database or its write-ahead log is written, without opening it. nil when the
    /// files cannot be examined, which callers must treat as "go and read it" so a permission problem
    /// shows up with its real error instead of looking like silence.
    static func signature(of url: URL) -> String? {
        let fm = FileManager.default
        let parts = ["", "-wal"].compactMap { suffix -> String? in
            guard let a = try? fm.attributesOfItem(atPath: url.path + suffix) else { return nil }
            return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\((a[.size] as? NSNumber)?.intValue ?? 0)"
        }
        return parts.isEmpty ? nil : parts.joined(separator: ";")
    }
}

/// What the user sent in Messages, from `chat.db`: when, and which conversation. The text is never
/// selected (not even to be thrown away), so nothing here can leak what was written. Messages typed on
/// the user's other devices appear in the same database, so a reply from the phone counts.
///
/// Replies in group chats are tied to the group (its guid, identifier and name), not to its members,
/// so answering the group does not answer a private notification from one of them; a one-to-one chat
/// is also tied to the other person's number or address.
public struct IMessageSentReader: SentMessageSource {
    public let databaseURL: URL
    public var apps: Set<String> { ["com.apple.MobileSMS"] }

    public init(databaseURL: URL = IMessageConnector.defaultDatabase) { self.databaseURL = databaseURL }

    public func signature() -> String? { DatabaseSnapshot.signature(of: databaseURL) }

    /// A message as the database records it, with everything but the text: for finding out why a reply
    /// was or was not seen.
    public struct Trace: Sendable {
        public var date: Date
        public var fromMe: Bool
        /// "SMS", "iMessage", "RCS" …, or "" where this version of the database has no such column.
        public var service: String
        public var itemType: Int64
        public var associatedType: Int64
    }

    /// The newest messages, in either direction, of every conversation whose identity matches `identities`
    /// (as `ConversationIdentity` sees it). Dates, directions and kinds only; the text is never selected.
    public func recentMessages(inConversationsMatching identities: [String], limit: Int = 6) throws -> (conversations: Int, messages: [Trace]) {
        let (db, cleanup) = try DatabaseSnapshot.open(databaseURL)
        defer { cleanup() }
        let handles = try Self.handleColumn(in: db)
        let chats = try db.query("SELECT c.ROWID, c.guid, COALESCE(c.chat_identifier, ''), COALESCE(c.display_name, ''), c.style, \(handles) FROM chat c", []) { r -> (Int64, [String]) in
            var ids = [r.text(1), r.text(2), r.text(3)]
            if r.int(4) != 43 { ids += (r.optText(5) ?? "").split(separator: "\u{1F}").map(String.init) }
            return (r.int(0), ids.filter { !$0.isEmpty })
        }.filter { ConversationIdentity.overlap(identities, $0.1) }.map(\.0)
        guard !chats.isEmpty else { return (0, []) }
        let columns = Set(try db.query("PRAGMA table_info(message)", [], { $0.text(1) }))
        let service = columns.contains("service") ? "COALESCE(m.service, '')" : "''"
        let marks = Array(repeating: "?", count: chats.count).joined(separator: ",")
        let rows = try db.query(
            """
            SELECT m.date, m.is_from_me, \(service), m.item_type, m.associated_message_type
            FROM message m JOIN chat_message_join cm ON cm.message_id = m.ROWID
            WHERE cm.chat_id IN (\(marks)) ORDER BY m.date DESC LIMIT ?
            """, chats.map { SQLValue.int($0) } + [SQLValue.int(limit)]
        ) { Trace(date: IMessageConnector.appleDate($0.double(0)), fromMe: $0.int(1) == 1, service: $0.text(2), itemType: $0.int(3), associatedType: $0.int(4)) }
        return (chats.count, rows)
    }

    public func conversations() throws -> [[String]] {
        let (db, cleanup) = try DatabaseSnapshot.open(databaseURL)
        defer { cleanup() }
        let handles = try Self.handleColumn(in: db)
        return try db.query("SELECT c.guid, COALESCE(c.chat_identifier, ''), COALESCE(c.display_name, ''), c.style, \(handles) FROM chat c", []) { r in
            var identities = [r.text(0), r.text(1), r.text(2)]
            if r.int(3) != 43 { identities += (r.optText(4) ?? "").split(separator: "\u{1F}").map(String.init) }
            return identities.filter { !$0.isEmpty }
        }
    }

    /// The SQL for a chat's participants, or NULL on a database without the table that lists them.
    private static func handleColumn(in db: Database) throws -> String {
        let has = try db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'chat_handle_join'") ?? 0 > 0
        return has ? "(SELECT group_concat(h.id, char(31)) FROM chat_handle_join j JOIN handle h ON h.ROWID = j.handle_id WHERE j.chat_id = c.ROWID)" : "NULL"
    }

    public func sent(since date: Date) throws -> [SentMessage] {
        let (db, cleanup) = try DatabaseSnapshot.open(databaseURL)
        defer { cleanup() }
        let handles = try Self.handleColumn(in: db)
        // Dates are nanoseconds since 2001 on modern macOS and seconds on old versions.
        return try db.query(
            """
            SELECT m.date, c.guid, COALESCE(c.chat_identifier, ''), COALESCE(c.display_name, ''), c.style, \(handles)
            FROM message m
            JOIN chat_message_join cm ON cm.message_id = m.ROWID
            JOIN chat c ON c.ROWID = cm.chat_id
            WHERE m.is_from_me = 1 AND m.item_type = 0
              AND (CASE WHEN m.date > 1000000000000 THEN m.date / 1000000000.0 ELSE m.date END) > ?
            ORDER BY m.date
            """, [.double(date.timeIntervalSinceReferenceDate)]
        ) { r in
            let isGroup = r.int(4) == 43
            var identities = [r.text(1), r.text(2), r.text(3)]
            if !isGroup { identities += (r.optText(5) ?? "").split(separator: "\u{1F}").map(String.init) }
            return SentMessage(date: IMessageConnector.appleDate(r.double(0)), identities: identities.filter { !$0.isEmpty })
        }
    }
}
