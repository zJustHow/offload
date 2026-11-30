import XCTest
@testable import OffloadCore

/// Setting up local models through Ollama's own API, against a stub server.
final class OllamaClientTests: XCTestCase {
    private func client(_ handler: @escaping @Sendable (URLRequest, Data) -> (Int, Data)) -> OllamaClient {
        OllamaClient(session: StubURLProtocol.session(handler))
    }

    func testItTellsWhetherOllamaRuns() async {
        let running = client { req, _ in (req.url?.path == "/api/version" ? 200 : 404, Data(#"{"version":"0.40.19"}"#.utf8)) }
        let version = await running.version()
        XCTAssertEqual(version, "0.40.19")
        let none = await client { _, _ in (500, Data()) }.version()
        XCTAssertNil(none)
    }

    func testItListsTheModelsAndTellsEmbeddingModelsApart() async throws {
        let tags = #"{"models":[{"name":"qwen3.5:4b","size":3400000000},{"name":"embeddinggemma:latest","size":622000000},{"name":"bge-m3:latest","size":1200000000}]}"#
        let models = try await client { _, _ in (200, Data(tags.utf8)) }.models()
        XCTAssertEqual(models.map(\.name), ["qwen3.5:4b", "embeddinggemma", "bge-m3"], "without :latest, one spelling per model")
        XCTAssertEqual(models.map(\.isEmbedding), [false, true, true])
        XCTAssertEqual(models[0].size, 3_400_000_000)
        XCTAssertTrue(OllamaClient.includes(models, "embeddinggemma"), "with or without :latest")
        XCTAssertTrue(OllamaClient.includes(models, "embeddinggemma:latest"))
        XCTAssertTrue(OllamaClient.includes(models, "qwen3.5:4b"))
        XCTAssertFalse(OllamaClient.includes(models, "qwen3.5:9b"))
    }

    func testAModelIsSpelledOneWay() {
        XCTAssertEqual(OllamaClient.canonicalName("embeddinggemma:latest"), "embeddinggemma")
        XCTAssertEqual(OllamaClient.canonicalName("embeddinggemma"), "embeddinggemma")
        XCTAssertEqual(OllamaClient.canonicalName("qwen3.5:4b"), "qwen3.5:4b", "other tags are other models")
    }

    func testADownloadReportsItsProgressUntilItSucceeds() async throws {
        let stream = [
            #"{"status":"pulling manifest"}"#,
            #"{"status":"pulling 492e37dc6907","digest":"sha256:492e","total":1000}"#,
            #"{"status":"pulling 492e37dc6907","digest":"sha256:492e","total":1000,"completed":400}"#,
            #"{"status":"pulling 492e37dc6907","digest":"sha256:492e","total":1000,"completed":1000}"#,
            #"{"status":"verifying sha256 digest"}"#, #"{"status":"writing manifest"}"#, #"{"status":"success"}"#,
        ].joined(separator: "\n")
        let ollama = client { _, _ in (200, Data(stream.utf8)) }
        let seen = Box<[OllamaClient.PullProgress]>([])
        try await ollama.pull("qwen3.5:4b") { step in seen.mutate { $0.append(step) } }
        XCTAssertEqual(seen.value.map(\.status).last, "success")
        XCTAssertEqual(seen.value.compactMap(\.fraction), [0.4, 1.0], "a part's progress, once anything of it has come")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: StubURLProtocol.sent[0].body) as? [String: Any])
        XCTAssertEqual(sent["model"] as? String, "qwen3.5:4b")
        XCTAssertEqual(StubURLProtocol.sent[0].request.url?.path, "/api/pull")
    }

    func testAFailureInsideTheStreamOrAStreamCutShortIsAnError() async {
        let failing = client { _, _ in (200, Data((#"{"status":"pulling manifest"}"# + "\n" + #"{"error":"pull model manifest: file does not exist"}"#).utf8)) }
        do { try await failing.pull("qwen9:1t") { _ in }; XCTFail("an error in the stream is a failure, though the response was 200") }
        catch { XCTAssertTrue("\(error)".contains("file does not exist"), "\(error)") }

        let cut = client { _, _ in (200, Data(#"{"status":"pulling 492e","total":1000,"completed":10}"#.utf8)) }
        do { try await cut.pull("qwen3.5:4b") { _ in }; XCTFail("a download that never said success did not finish") }
        catch { XCTAssertTrue("\(error)".contains("stopped before it finished"), "\(error)") }

        let refused = client { _, _ in (404, Data(#"{"error":"not found"}"#.utf8)) }
        do { try await refused.pull("x") { _ in }; XCTFail() } catch { XCTAssertTrue("\(error)".contains("404"), "\(error)") }
    }

    func testTheSuggestionsCoverBothJobs() {
        XCTAssertEqual(Set(RecommendedLocalModel.all.map(\.role)), [.intent, .episodeEmbedding])
        for s in RecommendedLocalModel.all where s.role == .episodeEmbedding { XCTAssertTrue(OllamaClient.isEmbeddingModel(s.id), s.id) }
        for s in RecommendedLocalModel.all where s.role == .intent { XCTAssertFalse(OllamaClient.isEmbeddingModel(s.id), s.id) }
    }
}
