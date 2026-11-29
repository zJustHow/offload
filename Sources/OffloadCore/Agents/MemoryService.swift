import Foundation

public struct ItemView: Sendable {
    public var id: String
    public var title: String
    public var kind: SourceKind
    public var uri: String
    public var date: Date?
    /// The original text, already redacted by `PIIScan` before it was indexed.
    public var rawText: String
}

/// The single doorway through which assistants read memory: hybrid search over everything read,
/// and the original text behind a result. Raw excerpts are returned to every caller; what
/// protects them is the `PIIScan.redact` pass applied before they were indexed.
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

    /// The only file paths an assistant may ask the OS to open: originals Offload itself indexed.
    public func isKnownSource(uri: String) throws -> Bool {
        try (store.db.scalarInt("SELECT COUNT(*) FROM items WHERE uri = ? AND verdict = 'survivor'", [.text(uri)]) ?? 0) > 0
    }

    /// Search hits rendered for a prompt or tool result, with the provenance an assistant needs to
    /// go and look at the original.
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
