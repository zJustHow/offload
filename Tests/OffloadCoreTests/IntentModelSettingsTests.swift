import XCTest
@testable import OffloadCore

/// A model on this Mac of its own for reading notifications and the screen (and no other), an embedder of its own for
/// earlier cases, and retrieval that works on this Mac without any model.
final class IntentModelSettingsTests: XCTestCase {
    var home: URL!
    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-intent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    func testBothSettingsAreOptionalAndRoundTrip() throws {
        let empty = try JSONDecoder().decode(OffloadConfig.self, from: Data("{}".utf8))
        XCTAssertNil(empty.intent, "an older config has none: double taps and offers are off until one is set")
        XCTAssertNil(empty.episodeEmbedding)
        var cfg = OffloadConfig()
        cfg.intent = ModelProfile(provider: .openaiCompatible, baseURL: "http://localhost:11434/v1", model: "qwen3.5:4b", thinking: false)
        cfg.episodeEmbedding = EmbeddingProfile(kind: .openaiCompatible, baseURL: "http://localhost:11434/v1", model: "embeddinggemma")
        XCTAssertEqual(try JSONDecoder().decode(OffloadConfig.self, from: JSONEncoder().encode(cfg)), cfg)
    }

    func testOnlyAModelOnThisMacReadsNotificationsAndTheAssistantNeverDoes() throws {
        var cfg = OffloadConfig()
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        let assistant = MockModel(name: "assistant", isLocal: true) { _ in "" }
        let unset = try Runtime(paths: AppPaths(support: home), config: cfg, assistant: assistant)
        XCTAssertNil(unset.intentModel, "unset: nothing reads them, though the assistant's model is on this Mac too")
        XCTAssertNil(NotificationMonitor.recognizer(unset))

        cfg.intent = ModelProfile(provider: .openaiCompatible, baseURL: "http://localhost:11434/v1", model: "qwen3.5:4b", thinking: false)
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg, assistant: MockModel(name: "hosted", isLocal: false) { _ in "" })
        XCTAssertEqual(rt.intentModel?.name, "openai-compat:qwen3.5:4b")
        XCTAssertEqual(rt.intentModel?.capabilities.isLocal, true, "so its history is on by default, and notifications stay on this Mac")
        XCTAssertFalse(rt.assistantModel.capabilities.isLocal)
        XCTAssertEqual(NotificationMonitor.recognizer(rt)?.timeout, IntentRecognizer.defaultTimeout, "a plain model, without the assistant's tools")
        XCTAssertNotNil(NotificationMonitor.recognizer(try Runtime(paths: AppPaths(support: home), config: { var c = cfg; c.intent = .apple; return c }())),
                        "the built-in model is on this Mac too")

        for hosted in [ModelProfile(provider: .openaiCompatible, baseURL: "https://api.openai.com/v1", model: "gpt-5"),
                       ModelProfile(provider: .openaiCompatible, baseURL: "http://192.168.1.20:11434/v1", model: "qwen3.5:4b"),
                       ModelProfile(provider: .anthropic, model: "claude")] {
            XCTAssertFalse(hosted.runsOnThisMac)
            cfg.intent = hosted
            let away = try Runtime(paths: AppPaths(support: home), config: cfg)
            XCTAssertNil(away.intentModel, "\(hosted.baseURL ?? hosted.provider.rawValue) is not on this Mac: not used")
            XCTAssertTrue(away.fallbackNotes.contains { $0.contains("does not run on this Mac") }, "\(away.fallbackNotes)")
        }

        cfg.intent = ModelProfile(provider: .openaiCompatible, baseURL: "http://localhost:11434/v1")   // no model: cannot be built
        let broken = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertNil(broken.intentModel, "nothing stands in for it")
        XCTAssertTrue(broken.fallbackNotes.contains { $0.hasPrefix("Intent model unavailable") }, "\(broken.fallbackNotes)")
    }

    func testEarlierCasesCanHaveAnEmbedderOfTheirOwn() throws {
        var cfg = OffloadConfig()
        cfg.episodeEmbedding = EmbeddingProfile(kind: .hashing)
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertEqual(rt.episodeEmbedder.name, "hash.v1")
        XCTAssertEqual(rt.embedder.name, "apple.contextual", "the index keeps its own")

        cfg.episodeEmbedding = EmbeddingProfile(kind: .openaiCompatible)
        let broken = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertEqual(broken.episodeEmbedder.name, broken.embedder.name)
        XCTAssertTrue(broken.fallbackNotes.contains { $0.hasPrefix("Embedding model for earlier cases unavailable") })
    }

    func testRetrievalRunsOnThisMacWithoutAnyModelReadingNotifications() async throws {
        var cfg = OffloadConfig()
        cfg.episodeEmbedding = EmbeddingProfile(kind: .hashing)
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg, assistant: MockModel(name: "hosted", isLocal: false) { _ in "" })
        let now = Date()
        for (i, who) in ["Alice", "Bob"].enumerated() {
            let e = NotificationEvent(date: now.addingTimeInterval(Double(-i - 1) * 86_400), app: "com.test.chat", title: who,
                                      body: "Can you send me the slides from the planning meeting?")
            let id = "notification:" + e.id
            try rt.store.recordEpisode(Episode(id: id, createdAt: e.date, origin: "notification", app: e.app, sender: try rt.store.senderKey(who),
                                               context: KnowledgeStore.notificationContext(e)), titleAndBody: (who, e.body))
            try rt.store.resolveEpisode(id: id, outcome: .accepted, at: e.date.addingTimeInterval(60), action: "send them the slides")
        }
        let event = NotificationEvent(date: now, app: "com.test.chat", title: "Dan", body: "Please send me the slides from the planning meeting")
        let prediction = await NotificationMonitor.predictor(rt)(event)
        XCTAssertEqual(prediction?.best?.task, "send them the slides", "but Offload still suggests from it, on this Mac")
        XCTAssertNil(NotificationMonitor.recognizer(rt), "and no model is shown it: the assistant's never reads notifications")
    }

    func testTheModelCanBeAskedNotToThinkAndItsThinkingIsLeftOut() async throws {
        let reply = #"{"choices":[{"message":{"content":"<think>maybe {\"help\":true}</think>\n{\"help\":false}"},"finish_reason":"stop"}]}"#
        let session = StubURLProtocol.session { _, _ in (200, Data(reply.utf8)) }
        let quiet = OpenAICompatibleModel(baseURL: URL(string: "http://localhost:11434/v1")!, model: "qwen3.5:4b", thinking: false, session: session)
        let text = try await quiet.complete(CompletionRequest(messages: [.user("u")], maxTokens: 100, jsonMode: true))
        XCTAssertEqual(text, #"{"help":false}"#, "the braces in the thinking are not taken for the answer")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: StubURLProtocol.sent[0].body) as? [String: Any])
        XCTAssertEqual(body["reasoning_effort"] as? String, "none", "what Ollama's OpenAI endpoint honours")

        let plainSession = StubURLProtocol.session { _, _ in (200, Data(#"{"choices":[{"message":{"content":"hi"}}]}"#.utf8)) }
        _ = try await OpenAICompatibleModel(baseURL: URL(string: "http://localhost:11434/v1")!, model: "m", session: plainSession).complete(CompletionRequest(messages: [.user("u")]))
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: StubURLProtocol.sent[0].body) as? [String: Any])
        XCTAssertNil(plain["reasoning_effort"], "unset: the server's default")
        XCTAssertEqual(OpenAICompatibleModel.withoutThinking("no tags here"), "no tags here")
    }

    func testTheBundledLogReplaysAndOtherEmbeddersVectorsStayUntilPruned() async throws {
        let store = try IntentPredictionEval.syntheticStore()
        XCTAssertEqual(try store.episodes().count, 28)
        let hashing = HashingEmbedder()
        let report = try await IntentPredictionEval.run(store: store, embedder: hashing, ranking: .handSet)
        XCTAssertEqual(report.cases, 22, "the declined ones are not requests")
        let other = try await IntentPredictionEval.run(store: store, embedder: HashingEmbedder(dimension: 64).renamed("hash.small"), ranking: .handSet)
        XCTAssertEqual(other.cases, 22)
        XCTAssertEqual(try store.episodeVectorCount(embedder: hashing.name), 28, "comparing does not wipe the vectors in use")
        XCTAssertEqual(try store.pruneEpisodeVectors(keeping: hashing.name), 28)
        XCTAssertEqual(try store.episodeVectorCount(embedder: "hash.small"), 0)
    }
}

private struct Renamed: Embedder {
    let name: String
    let inner: Embedder
    func embed(_ texts: [String]) async throws -> [EmbeddedVector?] { try await inner.embed(texts) }
}

private extension Embedder {
    func renamed(_ name: String) -> Embedder { Renamed(name: name, inner: self) }
}
