import XCTest
@testable import OffloadCore

final class IngestTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-ingest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ name: String, _ text: String) throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func makePipeline(store: KnowledgeStore) -> IngestPipeline {
        IngestPipeline(store: store, indexer: Indexer(store: store, embedder: HashingEmbedder()))
    }

    func testEverythingWithTextIsRedactedAndIndexedWithoutAModel() async throws {
        try write("notes/lease.md", "# Lease\nDeposit is two months. Pay with card 4111 1111 1111 1111 and SSN 123-45-6789 on file. Landlord Alvarez.")
        try write("promo.txt", "Huge sale this weekend only, fifty percent off everything in the store")
        try write("health.txt", "Lab results and diagnosis details for the patient, confidential")
        try write("blank.txt", "  \n ok \n")
        try write("ignored.bin", "binary-ish content that has an unsupported extension entirely")
        let store = try T.store()
        let report = try await makePipeline(store: store).run(connectors: [FilesConnector(root: dir)])

        XCTAssertEqual(report.listed, 4, "unsupported extensions are not even listed")
        XCTAssertEqual(report.survivors, 3, "nothing judges what is worth keeping: everything with text is indexed")
        XCTAssertEqual(report.junk, 1, "only an item without text is set aside")

        let items = try store.items(bucket: FilesConnector(root: dir).bucket)
        XCTAssertEqual(items.first { $0.uri.hasSuffix("blank.txt") }?.reason, "empty")
        let lease = try XCTUnwrap(items.first { $0.uri.hasSuffix("lease.md") })
        XCTAssertEqual(lease.trust, .authored, ".md is the user's own writing")
        XCTAssertEqual(lease.title, "lease", "the title is the item's own, not one a model made up")

        // Raw text: kept for retrieval, but identifiers are scrubbed before they touch the index.
        let chunks = try store.chunks(itemID: lease.id)
        XCTAssertFalse(chunks.isEmpty)
        let joined = chunks.map(\.text).joined()
        XCTAssertTrue(joined.contains("Alvarez"))
        XCTAssertFalse(joined.contains("4111"))
        XCTAssertFalse(joined.contains("123-45-6789"))
        XCTAssertTrue(joined.contains("[REDACTED:card]"))
        // The empty item leaves no searchable text behind.
        let indexed = try items.filter { $0.verdict == .survivor }.reduce(0) { $0 + (try store.chunks(itemID: $1.id).count) }
        XCTAssertEqual(try store.counts()["chunks"], indexed)
        XCTAssertEqual(try store.counts()["vectors"], indexed)
    }

    func testRerunSkipsUnchangedAndReprocessesEditsAndDeletions() async throws {
        try write("a.md", "Alpha note with enough text to pass the empty check easily.")
        try write("b.md", "Bravo note with enough text to pass the empty check easily.")
        let store = try T.store()
        let pipeline = makePipeline(store: store)
        let loads = Box(0)
        let connector = CountingConnector(inner: FilesConnector(root: dir), loads: loads)

        _ = try await pipeline.run(connectors: [connector])
        XCTAssertEqual(loads.value, 2)

        let second = try await pipeline.run(connectors: [connector])
        XCTAssertEqual(second.skippedUpToDate, 2)
        XCTAssertEqual(loads.value, 2, "unchanged files are not read again")

        // Edit one file (different size => different fingerprint) and delete the other.
        try write("a.md", "Alpha note, now edited and quite a bit longer than before so the size differs.")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("b.md"))
        let third = try await pipeline.run(connectors: [connector])
        XCTAssertEqual(third.deleted, 1)
        XCTAssertEqual(third.survivors, 1)
        XCTAssertEqual(loads.value, 3)
        XCTAssertEqual(try store.items(bucket: connector.bucket).count, 1)
        XCTAssertEqual(try store.counts()["chunks"], 1, "the deleted file's chunks must be gone")
    }

    func testUnreadableSourceDoesNotDeleteWhatWasLearned() async throws {
        try write("a.md", "Alpha note with enough text to pass the empty check easily.")
        let store = try T.store()
        let pipeline = makePipeline(store: store)
        _ = try await pipeline.run(connectors: [FilesConnector(root: dir)])
        // The folder disappears (unmounted drive, revoked permission): that is an error, not "empty".
        let gone = dir.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.md"), to: dir.deletingLastPathComponent().appendingPathComponent("moved-\(UUID().uuidString).md"))
        struct Broken: Connector {
            let bucket: String; let kind = SourceKind.file; let listsAllItems = true
            func list() async throws -> [WorkItemRef] { throw ConnectorError.permissionDenied("Full Disk Access revoked") }
            func load(_ ref: WorkItemRef) async throws -> ItemContent { fatalError() }
        }
        let report = try await pipeline.run(connectors: [Broken(bucket: FilesConnector(root: dir).bucket)])
        XCTAssertNotNil(report.sourceErrors.values.first)
        XCTAssertEqual(report.deleted, 0)
        XCTAssertEqual(try store.items(bucket: FilesConnector(root: dir).bucket).count, 1)
        _ = gone
    }

    func testItemsThatCouldNotBeReadAreRetriedNotRemembered() async throws {
        try write("a.md", "Alpha note with enough text to pass the empty check easily.")
        let store = try T.store()
        let pipeline = makePipeline(store: store)
        let connector = CountingConnector(inner: FilesConnector(root: dir), loads: Box(0), failFirst: 1)

        let first = try await pipeline.run(connectors: [connector])
        XCTAssertEqual(first.failed, 1)
        XCTAssertEqual(first.survivors, 0)
        let second = try await pipeline.run(connectors: [connector])
        XCTAssertEqual(second.survivors, 1, "a failed item must be picked up again on the next run")
    }

    func testPerSourceBudgetStopsAndResumes() async throws {
        for i in 0..<5 { try write("n\(i).md", "Note number \(i) with enough text to pass the empty check easily.") }
        let store = try T.store()
        let pipeline = makePipeline(store: store)
        let connector = FilesConnector(root: dir)
        let partial = try await pipeline.run(connectors: [connector], maxItemsPerSource: 2)
        XCTAssertEqual(partial.survivors, 2)
        let rest = try await pipeline.run(connectors: [connector])
        XCTAssertEqual(rest.survivors, 3)
        XCTAssertEqual(rest.skippedUpToDate, 2)
    }

    func testHTMLAndEncodingHelpers() throws {
        let html = "<html><style>p{}</style><body><p>Hello&nbsp;<b>World</b></p><script>evil()</script></body></html>"
        let text = HTMLText.strip(html)
        XCTAssertTrue(text.contains("Hello"))
        XCTAssertTrue(text.contains("World"))
        XCTAssertFalse(text.contains("evil"))
        XCTAssertFalse(text.contains("<"))
    }
}

/// Wraps a connector, counting loads; the first `failFirst` loads fail.
struct CountingConnector: Connector {
    let inner: FilesConnector
    let loads: Box<Int>
    var failFirst = 0
    var bucket: String { inner.bucket }
    var kind: SourceKind { inner.kind }
    var listsAllItems: Bool { inner.listsAllItems }
    func list() async throws -> [WorkItemRef] { try await inner.list() }
    func load(_ ref: WorkItemRef) async throws -> ItemContent {
        var n = 0
        loads.mutate { $0 += 1; n = $0 }
        if n <= failFirst { throw ConnectorError.unreadable("busy") }
        return try await inner.load(ref)
    }
}
