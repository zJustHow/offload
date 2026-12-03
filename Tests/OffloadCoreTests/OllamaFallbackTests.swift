import XCTest
@testable import OffloadCore

/// Ollama started when Offload uses it, and what happens while it is not running: no other model reads notifications
/// and the screen, and earlier cases are found by their words.
final class OllamaFallbackTests: XCTestCase {
    static let ollama = "http://localhost:11434/v1"
    static let refused = URLError(.cannotConnectToHost)

    // MARK: - Starting Ollama

    func testItStartsOllamaOnlyWhenNothingAnswersAndWaitsForIt() async {
        let starts = Box(0), up = Box(false)
        let launcher = OllamaLauncher(isRunning: { up.value }, start: { starts.mutate { $0 += 1 }; up.mutate { $0 = true } }, wait: 1, poll: 0.01)
        let first = await launcher.ensureRunning()
        let second = await launcher.ensureRunning()
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertEqual(starts.value, 1, "running already: not started again")
    }

    func testRequestsArrivingTogetherShareOneStart() async {
        let starts = Box(0), checks = Box(0)
        // It answers on the third check after being started, so both callers are waiting at once.
        let launcher = OllamaLauncher(isRunning: {
            guard starts.value > 0 else { return false }
            checks.mutate { $0 += 1 }
            return checks.value >= 3
        }, start: { starts.mutate { $0 += 1 } }, wait: 1, poll: 0.01)
        async let a = launcher.ensureRunning()
        async let b = launcher.ensureRunning()
        let (ra, rb) = await (a, b)
        XCTAssertTrue(ra && rb)
        XCTAssertEqual(starts.value, 1)
    }

    func testAFailedStartIsNotRetriedAtOnce() async {
        let starts = Box(0)
        let missing = OllamaLauncher(isRunning: { false }, start: { starts.mutate { $0 += 1 }; throw LLMError.unavailable("Ollama is not installed") },
                                     wait: 1, poll: 0.01, retryAfter: 60)
        let first = await missing.ensureRunning()
        let second = await missing.ensureRunning()
        XCTAssertFalse(first)
        XCTAssertFalse(second)
        XCTAssertEqual(starts.value, 1, "not tried on every request")

        let silent = OllamaLauncher(isRunning: { false }, start: {}, wait: 0.05, poll: 0.01)
        let answered = await silent.ensureRunning()
        XCTAssertFalse(answered, "started but never answered")
    }

    func testAModelOnOllamaStartsItWhenItCannotBeReachedAndStillFails() async throws {
        let starts = Box(0)
        let launcher = OllamaLauncher(isRunning: { false }, start: { starts.mutate { $0 += 1 } }, wait: 0.05, poll: 0.01)
        let down = OllamaStartingModel(inner: MockModel { _ in throw Self.refused }, launcher: launcher)
        do { _ = try await down.complete(system: "s", user: "u"); XCTFail("the request itself fails, for its caller to fall back") } catch {}
        for _ in 0..<200 where starts.value == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(starts.value, 1, "started in the background")

        let bad = OllamaStartingModel(inner: MockModel { _ in throw LLMError.badResponse("odd") }, launcher: launcher)
        _ = try? await bad.complete(system: "s", user: "u")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(starts.value, 1, "a server that answers badly is running: nothing to start")
    }

    func testWhatCountsAsUnreachable() {
        XCTAssertTrue(LLMError.isUnreachable(Self.refused))
        XCTAssertTrue(LLMError.isUnreachable(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)), "as URLSession throws it")
        XCTAssertTrue(LLMError.isUnreachable(LLMError.http(status: 404, body: #"{"error":"model \"qwen3.5:4b\" not found, try pulling it first"}"#)))
        XCTAssertFalse(LLMError.isUnreachable(LLMError.http(status: 500, body: "")))
        XCTAssertFalse(LLMError.isUnreachable(LLMError.badResponse("odd")), "an answer, however bad, came")
        XCTAssertFalse(LLMError.isUnreachable(URLError(.cancelled)))
    }

    // MARK: - Settings

    func testModelsOnOllamaStartItUnlessTheUserTurnsThatOff() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-ollama-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertTrue(try JSONDecoder().decode(OffloadConfig.self, from: Data("{}".utf8)).startOllama, "on unless turned off")

        var cfg = OffloadConfig()
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        XCTAssertFalse(try Runtime(paths: AppPaths(support: home), config: cfg).startsOllama, "nothing set on Ollama")

        cfg.intent = ModelProfile(provider: .openaiCompatible, baseURL: Self.ollama, model: "qwen3.5:4b", thinking: false)
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertTrue(rt.startsOllama)
        XCTAssertTrue(rt.intentModel is OllamaStartingModel)

        cfg.startOllama = false
        let off = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertFalse(off.startsOllama)
        XCTAssertFalse(off.intentModel is OllamaStartingModel)

        XCTAssertTrue(OllamaClient.serves("http://127.0.0.1:11434/v1"))
        XCTAssertFalse(OllamaClient.serves("http://localhost:1234/v1"), "LM Studio's")
        XCTAssertFalse(OllamaClient.serves("https://api.openai.com/v1"))
    }

    // MARK: - Not falling back

    func testAnUnreachableIntentModelIsNotHandedToAnother() async throws {
        let asked = Box(0)
        let engine = TaskPredictionEngine(store: try T.store(), model: MockModel(name: "qwen") { _ in asked.mutate { $0 += 1 }; throw Self.refused })
        let snapshot = TaskContextCapture.snapshot(of: NotificationEvent(app: "com.test.chat", title: "Alice", body: "Are you coming tonight?"))
        let suggested = try await engine.suggest(for: snapshot, useHistory: false)
        XCTAssertEqual(asked.value, 1)
        XCTAssertEqual(suggested, [], "nothing stands in for the model: the offer opens with the notification alone")
    }

    func testEarlierRequestsAreFoundByTheirWordsWhenTheEmbedderIsDown() async throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func earlier(_ title: String, _ body: String, daysAgo: Double, asked: String) -> TaskPredictionExample {
            let at = now.addingTimeInterval(-daysAgo * 86_400)
            let snapshot = TaskContextCapture.snapshot(of: NotificationEvent(date: at, app: "com.test.chat", title: title, body: body), at: at)
            return TaskPredictionExample(snapshot: snapshot, request: asked, respondedAt: at.addingTimeInterval(60))
        }
        let examples = [
            earlier("Alice", "Can you send me the slides from the planning meeting?", daysAgo: 3, asked: "send them the slides"),
            earlier("Carol", "Lunch on the terrace tomorrow?", daysAgo: 5, asked: "say yes to lunch"),
        ]
        let seen = Box<[CompletionRequest]>([])
        let model = MockModel(name: "qwen") { request in seen.mutate { $0.append(request) }; return #"{"tasks":["send Dan the slides"]}"# }
        let engine = TaskPredictionEngine(store: try T.store(), model: model, embedder: Failing(error: Self.refused))
        let event = NotificationEvent(date: now, app: "com.test.chat", title: "Dan", body: "Please send me the slides from the planning meeting")
        let suggested = try await engine.suggest(for: TaskContextCapture.snapshot(of: event, at: now), examples: examples, strategy: .related)
        XCTAssertEqual(suggested.map(\.task), ["send Dan the slides"])
        let prompt = try XCTUnwrap(seen.value.first?.messages.last?.text)
        XCTAssertTrue(prompt.contains("send them the slides"), prompt)
        XCTAssertFalse(prompt.contains("say yes to lunch"), "an unrelated case is not shown")
    }
}

/// An embedder that always fails with `error`.
private struct Failing: Embedder {
    let error: Error
    var name: String { "oai.down" }
    func embed(_ texts: [String]) async throws -> [EmbeddedVector?] { throw error }
}
