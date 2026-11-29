import Foundation
@testable import OffloadCore

enum T {
    static func store() throws -> KnowledgeStore { try KnowledgeStore(db: Database.inMemory()) }

    static func item(
        _ id: String, kind: SourceKind = .file, title: String = "", date: Date? = nil,
        trust: Trust = .saved, verdict: Verdict = .survivor, fingerprint: String = "fp"
    ) -> ItemRecord {
        ItemRecord(
            id: id, bucket: "test", kind: kind, uri: "/tmp/\(id).txt", title: title.isEmpty ? id : title,
            itemDate: date, fingerprint: fingerprint, verdict: verdict, trust: trust)
    }

    /// Stores a Markdown note (as Apple Notes or a notes folder would yield it) as an indexed item whose id is `path`.
    static func indexNote(_ path: String, _ body: String, into indexer: Indexer) async throws {
        try indexer.store.upsertItem(ItemRecord(
            id: path, bucket: "notes", kind: .note, uri: "/notes/" + path, title: path, itemDate: nil,
            fingerprint: "1", verdict: .survivor, trust: .authored))
        try await indexer.indexDocument(itemID: path, text: body)
    }

    /// Stores each (id, text) as a survivor item with indexed chunks.
    @discardableResult
    static func ingest(_ docs: [(String, String)], into store: KnowledgeStore, embedder: Embedder?) async throws -> Indexer {
        let indexer = Indexer(store: store, embedder: embedder)
        for (id, text) in docs {
            try store.upsertItem(item(id))
            try await indexer.indexDocument(itemID: id, text: text)
        }
        return indexer
    }
}
