import Foundation

/// An indexed item with its full text, as returned by `MemoryService.item(id:)`.
public struct ItemView: Sendable {
    public var id: String
    public var title: String
    public var kind: SourceKind
    public var uri: String
    public var date: Date?
    /// Original text, redacted by `PIIScan` at ingestion.
    public var rawText: String
}

/// Sole read interface to memory for assistants: hybrid search and the original text behind a result. Raw excerpts
/// go to every caller; their protection is the `PIIScan.redact` pass applied at ingestion.
public final class MemoryService: @unchecked Sendable {
    public let store: KnowledgeStore
    public let searcher: HybridSearcher

    public init(store: KnowledgeStore, searcher: HybridSearcher) {
        self.store = store; self.searcher = searcher
    }

    public func search(_ query: String, options: SearchOptions = SearchOptions()) async throws -> [SearchHit] {
        try await searcher.search(query, options: options)
    }

    public func item(id: String) throws -> ItemView? {
        guard let it = try store.item(id: id), it.verdict == .survivor else { return nil }
        let raw = try store.chunks(itemID: id).map(\.text).joined(separator: "\n\n")
        return ItemView(id: it.id, title: it.title, kind: it.kind, uri: it.uri, date: it.itemDate, rawText: raw)
    }

    /// Returns whether `uri` is an indexed original; assistants may open only these paths.
    public func isKnownSource(uri: String) throws -> Bool {
        try (store.db.scalarInt("SELECT COUNT(*) FROM items WHERE uri = ? AND verdict = 'survivor'", [.text(uri)]) ?? 0) > 0
    }

    /// Renders hits for a prompt or tool result, numbered and with item ids for follow-up reads, up to `maxChars`.
    public static func render(_ hits: [SearchHit], maxChars: Int = 6_000) -> String {
        var out = ""
        for (i, h) in hits.enumerated() {
            let src = h.source.map { "\($0.kind.rawValue) · \($0.title)" + ($0.date.map { " · " + Self.day($0) } ?? "") } ?? ""
            let entry = "[\(i + 1)] SOURCE item=\(h.itemID ?? "?") \(src)\n\(h.snippet)\n"
            if out.count + entry.count > maxChars { break }
            out += entry + "\n"
        }
        return out.isEmpty ? "(no results)" : out
    }

    private static func day(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: d)
    }
}
