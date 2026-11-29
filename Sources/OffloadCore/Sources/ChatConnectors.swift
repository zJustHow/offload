import Foundation

/// One chat message, independent of the source app.
public struct ChatLine: Sendable, Equatable {
    public var rowID: Int64
    public var date: Date
    public var sender: String   // "Me" for the user
    public var text: String
    public init(rowID: Int64, date: Date, sender: String, text: String) {
        self.rowID = rowID; self.date = date; self.sender = sender; self.text = text
    }
}

/// A chat the user can opt into, with its message count.
public struct ChatSummary: Sendable, Equatable {
    public var id: String       // opaque ID stored in the config when selected
    public var name: String
    public var isGroup: Bool
    public var messageCount: Int
}

/// Splits a chat into conversation windows, each indexed as one item. A window ends after a silence longer than `gap`
/// seconds or when adding a message would exceed `maxChars`; single messages are truncated to `maxMessageChars`.
public enum ChatWindowing {
    public static func windows(_ lines: [ChatLine], maxChars: Int = 4_000, gap: TimeInterval = 8 * 3_600, maxMessageChars: Int = 600) -> [[ChatLine]] {
        var windows: [[ChatLine]] = []
        var current: [ChatLine] = []
        var size = 0
        for var line in lines.sorted(by: { $0.rowID < $1.rowID }) {
            if line.text.count > maxMessageChars { line.text = String(line.text.prefix(maxMessageChars)) + "…" }
            let cost = line.text.count + line.sender.count + 3
            if let last = current.last, line.date.timeIntervalSince(last.date) > gap || size + cost > maxChars {
                windows.append(current); current = []; size = 0
            }
            current.append(line)
            size += cost
        }
        if !current.isEmpty { windows.append(current) }
        return windows
    }

    /// Formats a window as `Sender: text` lines.
    public static func render(_ window: [ChatLine]) -> [String] { window.map { "\($0.sender): \($0.text)" } }
}

/// Opens a database another app has open by copying it (with its WAL and shared-memory files) to a private temporary
/// directory, so the owning app is never blocked and the original is never written.
enum DatabaseSnapshot {
    private static let counter = NSLock()
    nonisolated(unsafe) private static var opened = 0
    /// Number of copies made in this process. Databases can be gigabytes, so tests assert one copy per run, not per
    /// item.
    static var openCount: Int { counter.lock(); defer { counter.unlock() }; return opened }

    /// User-relevant cause of a failed copy.
    enum CopyFailure: Equatable {
        /// The file does not exist (the owning app is not installed or has never run).
        case missing
        /// Access was refused; for these databases that almost always means missing Full Disk Access.
        case denied
        /// Any other failure (disk full, I/O error), not fixable by granting a permission.
        case other
    }

    /// Classifies by the error chain rather than by checking the path first: a file in a protected folder can look
    /// absent to a process without access, and that must still be reported as a permission problem. On macOS 27 a
    /// refused read is Cocoa 513 over POSIX EPERM; a missing file is Cocoa 260 over POSIX ENOENT.
    static func classify(_ error: Error) -> CopyFailure {
        var chain: [NSError] = []
        var next: NSError? = error as NSError
        while let e = next, chain.count < 4 { chain.append(e); next = e.userInfo[NSUnderlyingErrorKey] as? NSError }
        for e in chain where e.domain == NSPOSIXErrorDomain {
            if e.code == Int(ENOENT) { return .missing }
            if e.code == Int(EPERM) || e.code == Int(EACCES) { return .denied }
        }
        for e in chain where e.domain == NSCocoaErrorDomain {
            switch e.code {
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return .missing
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return .denied
            default: continue
            }
        }
        return .other
    }

    /// Copies `url` and opens the copy. `cleanup` deletes the copy.
    static func open(_ url: URL) throws -> (db: Database, cleanup: () -> Void) {
        counter.lock(); opened += 1; counter.unlock()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-snap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copy = dir.appendingPathComponent(url.lastPathComponent)
        do { try FileManager.default.copyItem(at: url, to: copy) } catch {
            try? FileManager.default.removeItem(at: dir)
            switch classify(error) {
            case .missing:
                throw ConnectorError.unreadable("\(url.lastPathComponent) not found at \(url.path); is the app installed and has it been opened on this Mac?")
            case .denied:
                throw ConnectorError.permissionDenied("cannot read \(url.lastPathComponent) (Full Disk Access needed?): \(error.localizedDescription)")
            case .other:
                throw ConnectorError.unreadable("cannot read \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        for suffix in ["-wal", "-shm"] {
            let side = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: side.path) { try? FileManager.default.copyItem(at: side, to: URL(fileURLWithPath: copy.path + suffix)) }
        }
        let db = try Database(path: copy.path)
        return (db, { try? FileManager.default.removeItem(at: dir) })
    }
}

/// One database copy shared by `list()` and the `load()` calls after it. `list()` takes a fresh copy; `load()` reuses
/// it, which avoids copying a large file per item and guarantees content matches the listed fingerprint. The copy is
/// deleted on deinit.
final class SnapshotBox: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var current: (db: Database, cleanup: () -> Void)?

    init(url: URL) { self.url = url }
    deinit { current?.cleanup() }

    /// Deletes the current copy and makes a new one.
    func refresh() throws -> Database {
        lock.lock(); defer { lock.unlock() }
        current?.cleanup(); current = nil
        current = try DatabaseSnapshot.open(url)
        return current!.db
    }

    /// Returns the current copy, making one if needed.
    func database() throws -> Database {
        lock.lock(); defer { lock.unlock() }
        if let c = current { return c.db }
        current = try DatabaseSnapshot.open(url)
        return current!.db
    }
}

/// Caches each chat's conversation windows, computed once per `list()` and reused by `load()`.
final class ChatCache: @unchecked Sendable {
    typealias Chat = (info: ConversationInfo, windows: [[ChatLine]])
    let snapshot: SnapshotBox
    private let lock = NSLock()
    private var memo: [String: Chat] = [:]

    init(url: URL) { snapshot = SnapshotBox(url: url) }

    /// Clears the cache and takes a fresh database copy.
    func reset() throws -> Database {
        lock.lock(); memo = [:]; lock.unlock()
        return try snapshot.refresh()
    }

    func chat(_ id: String, build: (Database) throws -> Chat) throws -> Chat {
        lock.lock(); let hit = memo[id]; lock.unlock()
        if let hit { return hit }
        let built = try build(try snapshot.database())
        lock.lock(); memo[id] = built; lock.unlock()
        return built
    }
}

// MARK: - iMessage

/// Reads the selected chats from Messages' `chat.db`. Requires Full Disk Access.
public struct IMessageConnector: Connector {
    public let databaseURL: URL
    public let selectedChatIDs: Set<String>
    public let kind: SourceKind = .chat
    public var bucket: String { "imessage" }
    public let listsAllItems = false
    public var maxWindowChars = 4_000
    private let cache: ChatCache

    public static var defaultDatabase: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Messages/chat.db") }

    public init(databaseURL: URL = IMessageConnector.defaultDatabase, selectedChatIDs: Set<String>) {
        self.databaseURL = databaseURL; self.selectedChatIDs = selectedChatIDs; self.cache = ChatCache(url: databaseURL)
    }

    /// Lists chats the user can opt into. Reads names and counts only, never message text.
    public static func listChats(databaseURL: URL = defaultDatabase) throws -> [ChatSummary] {
        let (db, cleanup) = try DatabaseSnapshot.open(databaseURL)
        defer { cleanup() }
        return try db.query(
            """
            SELECT c.guid, COALESCE(NULLIF(c.display_name,''), c.chat_identifier), c.style, COUNT(m.ROWID)
            FROM chat c JOIN chat_message_join j ON j.chat_id = c.ROWID JOIN message m ON m.ROWID = j.message_id
            WHERE m.associated_message_type = 0 AND m.item_type = 0
            GROUP BY c.ROWID ORDER BY COUNT(m.ROWID) DESC
            """, []
        ) { ChatSummary(id: $0.text(0), name: $0.text(1), isGroup: $0.int(2) == 43, messageCount: Int($0.int(3))) }
    }

    public func list() async throws -> [WorkItemRef] {
        _ = try cache.reset()   // one fresh copy per run
        var refs: [WorkItemRef] = []
        for chat in selectedChatIDs.sorted() {
            let (info, windows) = try cache.chat(chat) { try Self.read(chat, in: $0, maxChars: maxWindowChars) }
            for window in windows {
                let digest = Hashing.sha256Hex("\(window.count)|\(window.last?.rowID ?? 0)|\(window.reduce(0) { $0 + $1.text.count })")
                refs.append(WorkItemRef(
                    key: "\(chat)#\(window.first?.rowID ?? 0)", fingerprint: digest, date: window.last?.date,
                    title: "Chat with \(info.name)", uri: "imessage://\(chat)", trust: .correspondence))
            }
        }
        return refs
    }

    public func load(_ ref: WorkItemRef) async throws -> ItemContent {
        // Key format: "<chat guid>#<first rowid>".
        let parts = ref.key.components(separatedBy: "#")
        guard parts.count == 2, let first = Int64(parts[1]) else { throw ConnectorError.unreadable("bad key") }
        let (info, windows) = try cache.chat(parts[0]) { try Self.read(parts[0], in: $0, maxChars: maxWindowChars) }
        guard let window = windows.first(where: { $0.first?.rowID == first }) else { throw ConnectorError.unreadable("window no longer exists") }
        return .conversation(lines: ChatWindowing.render(window), info: info)
    }

    static func read(_ chatID: String, in db: Database, maxChars: Int) throws -> ChatCache.Chat {
        guard let row = try db.query("SELECT COALESCE(NULLIF(display_name,''), chat_identifier), style FROM chat WHERE guid = ?", [.text(chatID)], { ($0.text(0), $0.int(1)) }).first
        else { throw ConnectorError.unreadable("chat not found") }
        let lines = try db.query(
            """
            SELECT m.ROWID, m.date, m.is_from_me, COALESCE(h.id, ''), m.text, m.attributedBody
            FROM message m
            JOIN chat_message_join j ON j.message_id = m.ROWID
            JOIN chat c ON c.ROWID = j.chat_id
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE c.guid = ? AND m.associated_message_type = 0 AND m.item_type = 0
            ORDER BY m.ROWID
            """, [.text(chatID)]
        ) { r -> ChatLine? in
            // Newer macOS versions leave `text` empty and store the body in the `attributedBody` typedstream.
            var text = r.optText(4) ?? ""
            if text.isEmpty { text = TypedStream.extractText(from: r.blob(5)) ?? "" }
            text = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return ChatLine(rowID: r.int(0), date: Self.appleDate(r.double(1)), sender: r.int(2) == 1 ? "Me" : (r.text(3).isEmpty ? "Them" : r.text(3)), text: text)
        }.compactMap { $0 }
        return (ConversationInfo(name: row.0, isGroup: row.1 == 43), ChatWindowing.windows(lines, maxChars: maxChars))
    }

    /// Converts an iMessage date: nanoseconds since 2001-01-01 on modern macOS, seconds on older versions.
    static func appleDate(_ raw: Double) -> Date {
        let seconds = raw > 1_000_000_000_000 ? raw / 1_000_000_000 : raw
        return Date(timeIntervalSinceReferenceDate: seconds)
    }
}

/// Minimal reader for the `attributedBody` typedstream blob that extracts the `NSString` payload. After the class name
/// come `0x01 0x94 0x84 0x01 0x2B`, a length (one byte; or `0x81` + little-endian UInt16; or `0x82` + UInt32), then
/// that many UTF-8 bytes.
enum TypedStream {
    static func extractText(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let bytes = [UInt8](data)
        let marker = Array("NSString".utf8)
        guard let at = find(marker, in: bytes) else { return nil }
        var i = at + marker.count
        // Skip class-hierarchy bytes up to the "+" (0x2B) string tag, giving up after 24 bytes.
        while i < bytes.count, bytes[i] != 0x2B { i += 1; if i - at > 24 { return nil } }
        i += 1
        guard i < bytes.count else { return nil }
        var length = Int(bytes[i]); i += 1
        if length == 0x81, i + 2 <= bytes.count { length = Int(bytes[i]) | Int(bytes[i + 1]) << 8; i += 2 }
        else if length == 0x82, i + 4 <= bytes.count { length = (0..<4).reduce(0) { $0 | Int(bytes[i + $1]) << (8 * $1) }; i += 4 }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(data: Data(bytes[i..<(i + length)]), encoding: .utf8)
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
        return nil
    }
}

// MARK: - WhatsApp (macOS app database)

/// Reads the selected chats from the WhatsApp desktop app's database. The table and column names follow the commonly
/// documented Core Data schema and have not been verified against a real database; tests use a fixture with that
/// schema, so a schema change surfaces as a read error rather than wrong data.
public struct WhatsAppConnector: Connector {
    public let databaseURL: URL
    public let selectedChatIDs: Set<String>
    public let kind: SourceKind = .chat
    public var bucket: String { "whatsapp" }
    public let listsAllItems = false
    public var maxWindowChars = 4_000
    private let cache: ChatCache

    public static var defaultDatabase: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite")
    }

    public init(databaseURL: URL = WhatsAppConnector.defaultDatabase, selectedChatIDs: Set<String>) {
        self.databaseURL = databaseURL; self.selectedChatIDs = selectedChatIDs; self.cache = ChatCache(url: databaseURL)
    }

    /// Lists chats the user can opt into. Reads names and counts only, never message text.
    public static func listChats(databaseURL: URL = defaultDatabase) throws -> [ChatSummary] {
        let (db, cleanup) = try DatabaseSnapshot.open(databaseURL)
        defer { cleanup() }
        return try db.query(
            """
            SELECT s.ZCONTACTJID, COALESCE(NULLIF(s.ZPARTNERNAME,''), s.ZCONTACTJID), s.ZSESSIONTYPE, COUNT(m.Z_PK)
            FROM ZWACHATSESSION s JOIN ZWAMESSAGE m ON m.ZCHATSESSION = s.Z_PK
            WHERE m.ZTEXT IS NOT NULL AND m.ZTEXT != ''
            GROUP BY s.Z_PK ORDER BY COUNT(m.Z_PK) DESC
            """, []
        ) { ChatSummary(id: $0.text(0), name: $0.text(1), isGroup: $0.int(2) == 1, messageCount: Int($0.int(3))) }
    }

    public func list() async throws -> [WorkItemRef] {
        _ = try cache.reset()
        var refs: [WorkItemRef] = []
        for chat in selectedChatIDs.sorted() {
            let (info, windows) = try cache.chat(chat) { try Self.read(chat, in: $0, maxChars: maxWindowChars) }
            for window in windows {
                let digest = Hashing.sha256Hex("\(window.count)|\(window.last?.rowID ?? 0)|\(window.reduce(0) { $0 + $1.text.count })")
                refs.append(WorkItemRef(
                    key: "\(chat)#\(window.first?.rowID ?? 0)", fingerprint: digest, date: window.last?.date,
                    title: "WhatsApp: \(info.name)", uri: "whatsapp://\(chat)", trust: .correspondence))
            }
        }
        return refs
    }

    public func load(_ ref: WorkItemRef) async throws -> ItemContent {
        let parts = ref.key.components(separatedBy: "#")
        guard parts.count == 2, let first = Int64(parts[1]) else { throw ConnectorError.unreadable("bad key") }
        let (info, windows) = try cache.chat(parts[0]) { try Self.read(parts[0], in: $0, maxChars: maxWindowChars) }
        guard let window = windows.first(where: { $0.first?.rowID == first }) else { throw ConnectorError.unreadable("window no longer exists") }
        return .conversation(lines: ChatWindowing.render(window), info: info)
    }

    static func read(_ chatID: String, in db: Database, maxChars: Int) throws -> ChatCache.Chat {
        guard let session = try db.query(
            "SELECT Z_PK, COALESCE(NULLIF(ZPARTNERNAME,''), ZCONTACTJID), ZSESSIONTYPE FROM ZWACHATSESSION WHERE ZCONTACTJID = ?", [.text(chatID)],
            { ($0.int(0), $0.text(1), $0.int(2)) }).first
        else { throw ConnectorError.unreadable("chat not found") }
        let lines = try db.query(
            """
            SELECT m.Z_PK, m.ZMESSAGEDATE, m.ZISFROMME, COALESCE(gm.ZMEMBERJID, ''), m.ZTEXT
            FROM ZWAMESSAGE m LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
            WHERE m.ZCHATSESSION = ? AND m.ZTEXT IS NOT NULL AND m.ZTEXT != '' ORDER BY m.Z_PK
            """, [.int(session.0)]
        ) { r in
            ChatLine(rowID: r.int(0), date: Date(timeIntervalSinceReferenceDate: r.double(1)),
                     sender: r.int(2) == 1 ? "Me" : (r.text(3).isEmpty ? session.1 : r.text(3)), text: r.text(4))
        }
        return (ConversationInfo(name: session.1, isGroup: session.2 == 1), ChatWindowing.windows(lines, maxChars: maxChars))
    }
}
