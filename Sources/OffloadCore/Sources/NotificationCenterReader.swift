import Foundation

extension DatabaseSnapshot {
    /// Returns a string (modification time and size of the database and its WAL) that changes on every write, without
    /// opening the database. Returns nil when the files cannot be examined; callers must then read the database anyway,
    /// so a permission problem surfaces as its real error rather than as silence.
    static func signature(of url: URL) -> String? {
        let fm = FileManager.default
        let parts = ["", "-wal"].compactMap { suffix -> String? in
            guard let a = try? fm.attributesOfItem(atPath: url.path + suffix) else { return nil }
            return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\((a[.size] as? NSNumber)?.intValue ?? 0)"
        }
        return parts.isEmpty ? nil : parts.joined(separator: ";")
    }
}

/// A notification as the system's notification database holds it.
public struct StoredNotification: Sendable, Equatable {
    public var rowID: Int64
    /// The notification's uuid rather than its row ID: the system deletes rows of cleared notifications and reuses the
    /// lowest free ID, so a row ID can later refer to a different notification.
    public var key: String
    public var event: NotificationEvent
}

/// Reads delivered notifications from the macOS notification database as `NotificationEvent`s for
/// `NotificationWatcher`.
///
/// Expected layout: `record(rec_id, app_id, uuid, data, delivered_date, …)`, where `data` is a binary property list
/// with `app`, `date` and a `req` dictionary of `titl`/`subt`/`body`/`thre`; plus `app(app_id, identifier)`. Verified
/// with `probe()` on one Mac running macOS 27.2 (all rows decoded). Because it is verified on only one setup, nothing
/// fails silently: an unexpected schema throws an error naming the tables found, undecodable rows are reported, and
/// `probe()` prints the layout (names and types only, never text) for checking other Macs or versions. Tests use a
/// fixture with this layout.
///
/// The database is another process's live SQLite file, so it is read from a copy (with its WAL): the notification
/// service is never blocked and the original is never written.
public struct NotificationCenterReader: Sendable {
    public let databaseURL: URL

    public static var defaultDatabase: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/db2/db")
    }

    public init(databaseURL: URL = NotificationCenterReader.defaultDatabase) { self.databaseURL = databaseURL }

    /// Result of one `read` call.
    public struct Batch: Sendable {
        /// Decoded notifications not in the `excluding` set, oldest first, up to the limit.
        public var items: [StoredNotification] = []
        /// Keys of new rows that could not be decoded.
        public var unreadable: [String] = []
        /// Number of new rows left for a later call because of the limit.
        public var waiting = 0
        /// Keys of every row currently in the database.
        public var present: Set<String> = []
        public var total: Int { present.count }
    }

    // MARK: - Reading

    /// Returns rows whose key is not in `seen`, oldest first, up to `limit` (capped at 500). `limit: 0` only fills
    /// `present` and `waiting`.
    public func read(excluding seen: Set<String> = [], limit: Int = 100) throws -> Batch {
        try withDatabase { db, layout in
            var batch = Batch()
            let all = try db.query("SELECT rec_id, \(layout.uuidHex) FROM record ORDER BY rec_id", []) {
                (id: $0.int(0), key: Self.key(rowID: $0.int(0), uuidHex: $0.optText(1)))
            }
            batch.present = Set(all.map(\.key))
            let new = all.filter { !seen.contains($0.key) }
            let take = Array(new.prefix(min(max(limit, 0), 500)))
            batch.waiting = new.count - take.count
            guard !take.isEmpty else { return batch }

            let apps = try layout.hasAppTable ? Self.appNames(in: db) : [:]
            let marks = Array(repeating: "?", count: take.count).joined(separator: ",")
            let rows = try db.query(
                "SELECT rec_id, \(layout.appID), data, \(layout.delivered), \(layout.requested) FROM record WHERE rec_id IN (\(marks)) ORDER BY rec_id",
                take.map { .int($0.id) }
            ) { (id: $0.int(0), app: $0.isNull(1) ? nil : $0.int(1), data: $0.blob(2), delivered: $0.optDouble(3), requested: $0.optDouble(4)) }
            let keys = Dictionary(take.map { ($0.id, $0.key) }, uniquingKeysWith: { a, _ in a })
            for row in rows {
                let key = keys[row.id] ?? "r\(row.id)"
                guard let decoded = Self.decode(row.data) else { batch.unreadable.append(key); continue }
                let app = decoded.app ?? row.app.flatMap { apps[$0] } ?? ""
                let date = decoded.date ?? Self.systemDate(row.delivered ?? row.requested) ?? Date()
                batch.items.append(StoredNotification(
                    rowID: row.id, key: key,
                    event: NotificationEvent(
                        date: date, app: app, title: decoded.title, subtitle: decoded.subtitle, body: decoded.body, thread: decoded.thread)))
            }
            return batch
        }
    }

    /// Returns the uuid when available, otherwise the row ID (for layouts without uuids).
    static func key(rowID: Int64, uuidHex: String?) -> String {
        guard let uuidHex, !uuidHex.isEmpty else { return "r\(rowID)" }
        return uuidHex
    }

    /// See `DatabaseSnapshot.signature(of:)`.
    public func signature() -> String? { DatabaseSnapshot.signature(of: databaseURL) }

    // MARK: - Decoding

    struct Decoded: Equatable {
        var app: String?
        var date: Date?
        var title = "", subtitle = "", body = "", thread = ""
    }

    /// Decodes a `data` payload, or returns nil when it is not a property list dictionary. A notification without text
    /// (such as a badge update) decodes to empty strings; the caller decides what to do with it.
    static func decode(_ data: Data) -> Decoded? {
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else { return nil }
        // Text is normally under `req`; fall back to the top level in case a version flattens it.
        let req = plist["req"] as? [String: Any] ?? plist
        func text(_ keys: String...) -> String {
            for k in keys { if let s = req[k] as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) } }
            return ""
        }
        var out = Decoded()
        out.app = (plist["app"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        out.date = anyDate(plist["date"]) ?? anyDate(req["date"])
        out.title = text("titl", "title")
        out.subtitle = text("subt", "subtitle")
        out.body = text("body")
        out.thread = text("thre", "threadIdentifier")
        return out
    }

    /// Converts a Core Data timestamp (seconds since 2001-01-01); values above 1.5e9 are treated as Unix timestamps.
    static func systemDate(_ raw: Double?) -> Date? {
        guard let raw, raw > 0 else { return nil }
        return raw > 1_500_000_000 ? Date(timeIntervalSince1970: raw) : Date(timeIntervalSinceReferenceDate: raw)
    }

    private static func anyDate(_ value: Any?) -> Date? {
        if let d = value as? Date { return d }
        if let n = value as? NSNumber { return systemDate(n.doubleValue) }
        return nil
    }

    // MARK: - Layout

    struct Layout {
        var hasAppTable: Bool
        /// SQL expressions for optional columns: the column name, or `NULL` when absent.
        var appID: String, delivered: String, requested: String
        var uuidHex: String
    }

    private func withDatabase<T>(_ body: (Database, Layout) throws -> T) throws -> T {
        let (db, cleanup) = try DatabaseSnapshot.open(databaseURL)
        defer { cleanup() }
        return try body(db, try Self.layout(of: db))
    }

    static func tables(in db: Database) throws -> [String: [String]] {
        var out: [String: [String]] = [:]
        for name in try db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'", [], { $0.text(0) }) {
            out[name] = try db.query("PRAGMA table_info(\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\")", [], { $0.text(1) })
        }
        return out
    }

    static func layout(of db: Database) throws -> Layout {
        let tables = try tables(in: db)
        let record = Set(tables["record"] ?? [])
        guard record.contains("rec_id"), record.contains("data") else {
            let found = tables.keys.sorted().map { "\($0)(\(tables[$0]!.joined(separator: ",")))" }.joined(separator: " ")
            throw ConnectorError.unreadable(
                "the notification database does not have the layout this version of Offload expects "
                + "(a `record` table with `rec_id` and `data`). Found: \(found.isEmpty ? "no tables" : found). "
                + "Run `offload notifications probe` to see the layout.")
        }
        func column(_ name: String) -> String { record.contains(name) ? name : "NULL" }
        let app = Set(tables["app"] ?? [])
        return Layout(
            hasAppTable: app.contains("app_id") && app.contains("identifier") && record.contains("app_id"),
            appID: column("app_id"), delivered: column("delivered_date"), requested: column("request_date"),
            uuidHex: record.contains("uuid") ? "hex(uuid)" : "NULL")
    }

    private static func appNames(in db: Database) throws -> [Int64: String] {
        Dictionary(try db.query("SELECT app_id, identifier FROM app", [], { ($0.int(0), $0.text(1)) }), uniquingKeysWith: { a, _ in a })
    }

    // MARK: - Probe

    /// Structural description of the notification database, without any notification text.
    public struct Probe: Sendable {
        public struct AppCount: Sendable { public var app: String; public var count: Int }
        /// Table name → column names.
        public var tables: [String: [String]]
        public var rows: Int
        /// Number of newest rows sampled, and how many of them decoded.
        public var sampled: Int
        public var decoded: Int
        /// Distinct payload structures among sampled rows (key names and value types only; at most 6).
        public var shapes: [String]
        public var apps: [AppCount]
        /// Lowest and highest row ID, nil when empty. Far fewer rows than the span means cleared rows are deleted.
        public var firstRow: Int64?, lastRow: Int64?
        /// Delivery date of the newest row from its payload and from its column, converted as in `read`, so a wrong
        /// unit or epoch shows up as an obviously wrong date.
        public var newestPayloadDate: Date?, newestColumnDate: Date?
    }

    /// Describes the database for verifying this reader against a real one. Samples the newest `sample` rows and
    /// reports only key names, value types and per-app counts, never text.
    public func probe(sample: Int = 100) throws -> Probe {
        try withDatabase { db, layout in
            let apps = try layout.hasAppTable ? Self.appNames(in: db) : [:]
            let rows = try db.query(
                "SELECT \(layout.appID), data, \(layout.delivered) FROM record ORDER BY rec_id DESC LIMIT ?", [.int(sample)]
            ) { (app: $0.isNull(0) ? nil : $0.int(0), data: $0.blob(1), delivered: $0.optDouble(2)) }
            var shapes: [String] = [], decoded = 0
            var counts: [String: Int] = [:]
            for row in rows {
                let plist = try? PropertyListSerialization.propertyList(from: row.data, options: [], format: nil)
                if let plist { let s = Self.shape(plist); if !shapes.contains(s), shapes.count < 6 { shapes.append(s) } }
                if let d = Self.decode(row.data) {
                    decoded += 1
                    counts[d.app ?? row.app.flatMap { apps[$0] } ?? "?", default: 0] += 1
                }
            }
            let span = try db.query("SELECT MIN(rec_id), MAX(rec_id) FROM record", [], { ($0.optText(0).flatMap { Int64($0) }, $0.optText(1).flatMap { Int64($0) }) }).first
            return Probe(
                tables: try Self.tables(in: db), rows: Int(try db.scalarInt("SELECT COUNT(*) FROM record") ?? 0), sampled: rows.count, decoded: decoded,
                shapes: shapes, apps: counts.map { Probe.AppCount(app: $0.key, count: $0.value) }.sorted { $0.count > $1.count },
                firstRow: span?.0, lastRow: span?.1,
                newestPayloadDate: rows.first.flatMap { Self.decode($0.data)?.date }, newestColumnDate: rows.first.flatMap { Self.systemDate($0.delivered) })
        }
    }

    /// Returns the structure of a property list value, e.g. `{app: String, req: {body: String, titl: String}}`.
    static func shape(_ value: Any, depth: Int = 0) -> String {
        switch value {
        case let d as [String: Any]:
            if depth >= 4 { return "{…}" }
            return "{" + d.keys.sorted().map { "\($0): \(shape(d[$0]!, depth: depth + 1))" }.joined(separator: ", ") + "}"
        case let a as [Any]:
            return "[" + (a.first.map { shape($0, depth: depth + 1) } ?? "") + "]"
        case is String: return "String"
        case is Date: return "Date"
        case is Data: return "Data"
        case let n as NSNumber: return CFGetTypeID(n) == CFBooleanGetTypeID() ? "Bool" : "Number"
        default: return "Other"
        }
    }
}
