import XCTest
@testable import OffloadCore

/// A model on this Mac of its own for suggesting requests about notifications and the screen, and no other.
final class IntentModelSettingsTests: XCTestCase {
    var home: URL!
    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-intent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    func testTheSettingIsOptionalAndRoundTrips() throws {
        let empty = try JSONDecoder().decode(OffloadConfig.self, from: Data("{}".utf8))
        XCTAssertNil(empty.intent, "an older config has none: suggestions come from the selection and earlier requests")
        let older = #"{"episodeEmbedding":{"kind":"hashing"}}"#
        XCTAssertNoThrow(try JSONDecoder().decode(OffloadConfig.self, from: Data(older.utf8)), "the embedder for earlier cases is gone")
        var cfg = OffloadConfig()
        cfg.intent = ModelProfile(provider: .openaiCompatible, baseURL: "http://localhost:11434/v1", model: "qwen3.5:4b", thinking: false)
        XCTAssertEqual(try JSONDecoder().decode(OffloadConfig.self, from: JSONEncoder().encode(cfg)), cfg)
    }

    func testOnlyAModelOnThisMacReadsNotificationsAndTheAssistantNeverDoes() throws {
        var cfg = OffloadConfig()
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        let assistant = MockModel(name: "assistant", isLocal: true) { _ in "" }
        let unset = try Runtime(paths: AppPaths(support: home), config: cfg, assistant: assistant)
        XCTAssertNil(unset.intentModel, "unset: nothing reads them, though the assistant's model is on this Mac too")

        cfg.intent = ModelProfile(provider: .openaiCompatible, baseURL: "http://localhost:11434/v1", model: "qwen3.5:4b", thinking: false)
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg, assistant: MockModel(name: "hosted", isLocal: false) { _ in "" })
        XCTAssertEqual(rt.intentModel?.name, "openai-compat:qwen3.5:4b")
        XCTAssertEqual(rt.intentModel?.capabilities.isLocal, true, "so its history is on by default, and notifications stay on this Mac")
        XCTAssertFalse(rt.assistantModel.capabilities.isLocal)
        XCTAssertNotNil(try Runtime(paths: AppPaths(support: home), config: { var c = cfg; c.intent = .apple; return c }()).intentModel,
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
}
