import Foundation

/// The indexed item a search hit came from.
public struct SourceInfo: Sendable, Equatable {
    public let kind: SourceKind
    public let uri: String
    public let title: String
    public let date: Date?
}

/// The rank (1 = best) at which each retriever surfaced a hit, for debugging and evals.
public struct HitSignals: Sendable, Equatable {
    public var lexicalRank: Int?
    public var exactRank: Int?
    public var vectorRank: Int?
}

/// One chunk of an indexed item returned by a search.
public struct SearchHit: Sendable, Identifiable {
    public var id: String
    public var title: String
    public var snippet: String
    public var text: String
    public var score: Double
    public var itemID: String?
    public var chunkID: Int64?
    public var source: SourceInfo?
    public var signals: HitSignals
}

/// Search parameters for `HybridSearcher.search`.
public struct SearchOptions: Sendable {
    public enum Mode: Sendable { case hybrid, lexicalOnly, exactOnly, vectorOnly }
    public var limit = 8
    public var mode: Mode = .hybrid
    public var sourceKinds: Set<SourceKind>? = nil
    public var since: Date? = nil
    /// Candidates fetched from each retriever before fusion.
    public var candidatePool = 60
    /// Maximum chunks per source item, so one long document cannot fill the results.
    public var perItemCap = 2
    /// Maximum fractional score boost for new items, halving every `recencyHalfLifeDays`; nil disables it.
    public var recencyBoost: Double? = 0.15
    public var recencyHalfLifeDays = 365.0
    public init() {}
}

/// Hybrid retrieval: weighted Reciprocal Rank Fusion of lexical BM25 (word-segmented, handles Chinese), exact FTS5
/// trigram search (identifiers, quoted phrases, emails), and vector cosine similarity (paraphrases). Fusion uses ranks
/// because BM25 and cosine scales are incomparable, and Apple embeddings compress cosine into a narrow band.
public final class HybridSearcher: @unchecked Sendable {
    private let store: KnowledgeStore
    private let embedder: Embedder?
    private let vectors: VectorIndex
    private static let rrfK = 60.0

    public init(store: KnowledgeStore, embedder: Embedder?, vectors: VectorIndex? = nil) {
        self.store = store
        self.embedder = embedder
        self.vectors = vectors ?? VectorIndex(store: store)
    }

    // MARK: - Public

    public func search(_ query: String, options: SearchOptions = SearchOptions()) async throws -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let traits = QueryTraits(q)
        let pool = options.candidatePool
        let useLexical = options.mode == .hybrid || options.mode == .lexicalOnly
        let useExact = options.mode == .hybrid || options.mode == .exactOnly
        let useVector = options.mode == .hybrid || options.mode == .vectorOnly

        var queryVector: EmbeddedVector?
        if useVector, let embedder { queryVector = try await embedder.embed([q]).first ?? nil }

        // Identifier-like queries weight exact and lexical matches higher; other queries favor vectors.
        let wLex = traits.identifierLike ? 1.3 : 1.0
        let wExact = traits.identifierLike ? 1.3 : 0.8
        let wVec = traits.identifierLike ? 0.6 : 1.0

        var chunkHits: [String: Builder] = [:]

        if useLexical, let fts = store.tokenizer.ftsQuery(q) {
            let ids = try store.db.query(
                "SELECT rowid FROM chunk_fts WHERE chunk_fts MATCH ? ORDER BY bm25(chunk_fts) LIMIT ?",
                [.text(fts), .int(pool * 2)]) { $0.int(0) }
            for (i, id) in ids.enumerated() { chunkHits["chunk:\(id)", default: Builder()].add(.lexical, rank: i + 1, weight: wLex) }
        }
        if useExact {
            var best: [Int64: Int] = [:]
            for needle in traits.exactNeedles {
                let ids = try store.db.query(
                    "SELECT rowid FROM chunk_tri WHERE chunk_tri MATCH ? ORDER BY bm25(chunk_tri) LIMIT ?",
                    [.text(Self.quote(needle)), .int(pool)]) { $0.int(0) }
                for (i, id) in ids.enumerated() { best[id] = min(best[id] ?? Int.max, i + 1) }
            }
            for (id, rank) in best { chunkHits["chunk:\(id)", default: Builder()].add(.exact, rank: rank, weight: wExact) }
        }
        if let qv = queryVector {
            for (i, h) in try vectors.searchChunks(qv, k: pool * 2).enumerated() {
                chunkHits["chunk:\(h.id)", default: Builder()].add(.vector, rank: i + 1, weight: wVec)
            }
        }

        // Load chunk metadata, apply source and date filters, and apply the recency boost.
        var hits: [SearchHit] = []
        let chunkIDs = chunkHits.keys.compactMap { Int64($0.dropFirst(6)) }
        let meta = try chunkMetadata(chunkIDs)
        for (key, b) in chunkHits {
            guard let id = Int64(key.dropFirst(6)), let m = meta[id] else { continue }
            if let kinds = options.sourceKinds, !kinds.contains(m.source.kind) { continue }
            if let since = options.since, let d = m.source.date, d < since { continue }
            var score = b.score
            if let boost = options.recencyBoost, let d = m.source.date {
                let ageDays = max(0, Date().timeIntervalSince(d) / 86_400)
                score *= 1 + boost * pow(0.5, ageDays / options.recencyHalfLifeDays)
            }
            hits.append(SearchHit(
                id: key, title: m.source.title, snippet: Self.snippet(m.text, tokens: traits.snippetTokens),
                text: m.text, score: score, itemID: m.itemID, chunkID: id, source: m.source, signals: b.signals))
        }
        hits.sort { $0.score > $1.score }
        return Self.capPerItem(hits, cap: options.perItemCap, limit: options.limit)
    }

    // MARK: - Query analysis

    struct QueryTraits {
        let identifierLike: Bool
        let exactNeedles: [String]
        let snippetTokens: [String]

        init(_ q: String) {
            var needles: [String] = []
            // Quoted phrases of 3+ characters (straight and curly quotes, CJK corner brackets).
            let quotePairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("「", "」"), ("『", "』")]
            for (open, close) in quotePairs {
                var rest = Substring(q)
                while let a = rest.firstIndex(of: open) {
                    let after = rest.index(after: a)
                    guard let b = rest[after...].firstIndex(of: close) else { break }
                    let phrase = String(rest[after..<b]).trimmingCharacters(in: .whitespaces)
                    if phrase.count >= 3 { needles.append(phrase) }
                    rest = rest[rest.index(after: b)...]
                }
            }
            // Identifier-shaped words: 4+ non-CJK characters including a digit, or emails (5+ characters with `@`).
            let trim = CharacterSet.alphanumerics.inverted
            for raw in q.split(whereSeparator: { $0.isWhitespace }) {
                let w = String(raw).trimmingCharacters(in: trim.subtracting(CharacterSet(charactersIn: "@.-_#/")))
                    .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)(]["))
                let hasDigit = w.contains(where: { $0.isNumber })
                let hasLetter = w.contains(where: { $0.isLetter })
                if w.count >= 4, hasDigit, !w.contains(where: { LexicalTokenizer.isCJK($0.unicodeScalars.first!) }) {
                    needles.append(w.trimmingCharacters(in: CharacterSet(charactersIn: "#")))
                    _ = hasLetter
                } else if w.contains("@"), w.count >= 5 {
                    needles.append(w)
                }
            }
            var seen = Set<String>()
            let unique = needles.filter { seen.insert($0.lowercased()).inserted }
            self.exactNeedles = unique
            self.identifierLike = !unique.isEmpty
            var snip = unique
            snip.append(contentsOf: LexicalTokenizer().queryTokens(q))
            self.snippetTokens = snip
        }
    }

    // MARK: - Fusion

    enum Signal { case lexical, exact, vector }

    struct Builder {
        var score = 0.0
        var signals = HitSignals()
        mutating func add(_ s: Signal, rank: Int, weight: Double) {
            score += weight / (HybridSearcher.rrfK + Double(rank))
            switch s {
            case .lexical: signals.lexicalRank = min(signals.lexicalRank ?? .max, rank)
            case .exact: signals.exactRank = min(signals.exactRank ?? .max, rank)
            case .vector: signals.vectorRank = min(signals.vectorRank ?? .max, rank)
            }
        }
    }

    private static func capPerItem(_ hits: [SearchHit], cap: Int, limit: Int) -> [SearchHit] {
        var counts: [String: Int] = [:]
        var out: [SearchHit] = []
        for h in hits {
            if let item = h.itemID {
                if counts[item, default: 0] >= cap { continue }
                counts[item, default: 0] += 1
            }
            out.append(h)
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: - Lookups

    private struct ChunkMeta { let itemID: String; let text: String; let source: SourceInfo }

    private func chunkMetadata(_ ids: [Int64]) throws -> [Int64: ChunkMeta] {
        guard !ids.isEmpty else { return [:] }
        var out: [Int64: ChunkMeta] = [:]
        for batch in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
            let ph = batch.map { _ in "?" }.joined(separator: ",")
            let rows = try store.db.query(
                """
                SELECT c.id, c.item_id, c.text, i.kind, i.uri, i.title, i.item_date
                FROM chunks c JOIN items i ON i.id = c.item_id
                WHERE c.id IN (\(ph)) AND i.verdict = 'survivor'
                """, batch.map { .int($0) }
            ) { r -> (Int64, ChunkMeta) in
                (r.int(0), ChunkMeta(
                    itemID: r.text(1), text: r.text(2),
                    source: SourceInfo(kind: SourceKind(rawValue: r.text(3)) ?? .file, uri: r.text(4), title: r.text(5), date: r.optDouble(6).map(Clock.date))))
            }
            for (id, m) in rows { out[id] = m }
        }
        return out
    }

    // MARK: - Text helpers

    private static func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    static func snippet(_ text: String, tokens: [String], radius: Int = 160) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        for t in tokens where t.count >= 2 {
            if let r = flat.range(of: t, options: [.caseInsensitive, .diacriticInsensitive]) {
                let lo = flat.index(r.lowerBound, offsetBy: -radius, limitedBy: flat.startIndex) ?? flat.startIndex
                let hi = flat.index(r.upperBound, offsetBy: radius, limitedBy: flat.endIndex) ?? flat.endIndex
                return (lo > flat.startIndex ? "…" : "") + flat[lo..<hi].trimmingCharacters(in: .whitespaces) + (hi < flat.endIndex ? "…" : "")
            }
        }
        return String(flat.prefix(radius * 2)) + (flat.count > radius * 2 ? "…" : "")
    }
}
