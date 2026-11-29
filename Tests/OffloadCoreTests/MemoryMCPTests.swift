import XCTest
@testable import OffloadCore

final class MemoryMCPTests: XCTestCase {
    var store: KnowledgeStore!
    var memory: MemoryService!

    override func setUp() async throws {
        store = try T.store()
        let embedder = HashingEmbedder()
        let notes = [
            "Home/Apartment.md": "# Apartment\nRents on Mission Street for $3,400 a month. Landlord is Mr. Alvarez.\n",
            "Work/Acme.md": "# Acme\nRaising a Series A led by Orion Capital.\n",
        ]
        let indexer = Indexer(store: store, embedder: embedder)
        for (p, b) in notes { try await T.indexNote(p, b, into: indexer) }
        let lease = ItemRecord(id: "lease", bucket: "b", kind: .file, uri: "/docs/lease.md", title: "Lease", itemDate: Date(), fingerprint: "1", verdict: .survivor, trust: .authored)
        let ids = try store.commitItem(lease, chunkTexts: ["Security deposit of 6800 dollars wired on 3 March, reference LD-55821, landlord Alvarez."])
        try await indexer.embed(ids: ids, texts: ["Security deposit of 6800 dollars wired on 3 March, reference LD-55821, landlord Alvarez."])
        try await indexer.embedPending()
        memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: embedder))
    }

    func testSearchReturnsRawSnippetsToEveryCaller() async throws {
        var opts = SearchOptions(); opts.limit = 10
        let hits = try await memory.search("LD-55821 deposit", options: opts)
        let first = try XCTUnwrap(hits.first, "raw snippets are always returned")
        XCTAssertEqual(first.itemID, "lease")
        XCTAssertTrue(first.text.contains("LD-55821"))
        XCTAssertEqual(first.source?.uri, "/docs/lease.md", "a hit says where the original lives")
    }

    func testItemViewAlwaysIncludesRawText() throws {
        XCTAssertTrue(try XCTUnwrap(memory.item(id: "lease")?.rawText).contains("LD-55821"))
        XCTAssertNil(try memory.item(id: "nope"))
        XCTAssertTrue(try memory.isKnownSource(uri: "/docs/lease.md"))
        XCTAssertFalse(try memory.isKnownSource(uri: "/etc/passwd"))
    }

    // MARK: MCP

    func call(_ server: MCPServer, _ json: String) async throws -> [String: Any] {
        let maybe = await server.handle(json)
        let line = try XCTUnwrap(maybe)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
    func text(_ r: [String: Any]) -> String {
        ((r["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    }

    func testProtocolBasics() async throws {
        let s = MCPServer(memory: memory)
        let r = try await call(s, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{}}}"#)
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2024-11-05", "echoes the client's version")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        let initialized = await s.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(initialized, "notifications get no response")

        let list = try await call(s, #"{"jsonrpc":"2.0","id":"abc","method":"tools/list"}"#)
        XCTAssertEqual(list["id"] as? String, "abc", "string ids round-trip")
        let tools = ((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(tools ?? []), ["get_profile", "search_memory", "read_item"])

        let unknown = try await call(s, #"{"jsonrpc":"2.0","id":2,"method":"nope"}"#)
        XCTAssertEqual((unknown["error"] as? [String: Any])?["code"] as? Int, -32601)
        let bad = try await call(s, "{not json")
        XCTAssertEqual((bad["error"] as? [String: Any])?["code"] as? Int, -32700)
        let ping = try await call(s, #"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
        XCTAssertNotNil(ping["result"])
    }

    func testSearchAndReadItem() async throws {
        let s = MCPServer(memory: memory)
        let found = text(try await call(s, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"search_memory","arguments":{"query":"who is my landlord","limit":3}}}"#))
        XCTAssertTrue(found.contains("Mr. Alvarez") || found.contains("landlord Alvarez"), found)

        let withRaw = text(try await call(s, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"search_memory","arguments":{"query":"LD-55821"}}}"#))
        XCTAssertTrue(withRaw.contains("SOURCE item=lease"))

        let item = text(try await call(s, #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"read_item","arguments":{"id":"Work/Acme.md"}}}"#))
        XCTAssertTrue(item.contains("Orion Capital"))
        XCTAssertFalse(item.contains("Summary:"), "items have no summary: nothing wrote one")

        let bad = try await call(s, #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"delete_everything","arguments":{}}}"#)
        XCTAssertEqual((bad["result"] as? [String: Any])?["isError"] as? Bool, true)
        let empty = try await call(s, #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"search_memory","arguments":{"query":"  "}}}"#)
        XCTAssertEqual((empty["result"] as? [String: Any])?["isError"] as? Bool, true)
    }

    func testToolResultsAreRedactedBeforeTheyReachTheClient() async throws {
        // Text that reached the index without the ingestion scan (an older database, a pattern added since): the MCP
        // client is a hosted model, so the server scans what it returns as well.
        try store.commitItem(ItemRecord(id: "card", bucket: "b", kind: .note, uri: "/notes/Card.md", title: "Card", itemDate: nil, fingerprint: "1", verdict: .survivor, trust: .authored),
                             chunkTexts: ["The user pays with card 4111 1111 1111 1111, reference LD-55821."])
        let s = MCPServer(memory: memory)
        let item = text(try await call(s, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"read_item","arguments":{"id":"card"}}}"#))
        XCTAssertTrue(item.contains("Card"))
        XCTAssertFalse(item.contains("4111"), item)
        XCTAssertTrue(item.contains("[REDACTED:card]"))
        XCTAssertTrue(item.contains("LD-55821"), "ordinary references are not over-redacted")
    }
}
