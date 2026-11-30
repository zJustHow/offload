import XCTest
@testable import OffloadCore

/// Ollama started when Offload uses it, and what happens while it is not running: notifications and the screen go to
/// the assistant's model, and earlier cases are found by their words.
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

        let bad = OllamaStartingEmbedder(inner: Failing(error: LLMError.badResponse("odd")), launcher: launcher)
        _ = try? await bad.embed(["x"])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(starts.value, 1, "a server that answers badly is running: nothing to start")
    }

    func testWhatCountsAsUnreachable() {
        XCTAssertTrue(LLMError.isUnreachable(Self.refused))
        XCTAssertTrue(LLMError.isUnreachable(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)), "as URLSession throws it")
        XCTAssertTrue(LLMError.isUnreachable(LLMError.http(status: 404, body: #"{"error":"model \"qwen3.5:4b\" not found, try pulling it first"}"#)))
        XCTAssertFalse(LLMError.isUnreachable(LLMError.http(status: 500, body: "")))
        XCTAssertFalse(LLMError.isUnreachable(IntentError.unreadable), "an answer, however bad, came")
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
        cfg.episodeEmbedding = EmbeddingProfile(kind: .openaiCompatible, baseURL: Self.ollama, model: "embeddinggemma")
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertTrue(rt.startsOllama)
        XCTAssertTrue(rt.intentModel is OllamaStartingModel)
        XCTAssertTrue(rt.episodeEmbedder is OllamaStartingEmbedder)
        XCTAssertEqual(rt.episodeEmbedder.name, "oai.embeddinggemma", "the same name, so the same vectors")

        cfg.startOllama = false
        let off = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertFalse(off.startsOllama)
        XCTAssertFalse(off.intentModel is OllamaStartingModel)
        XCTAssertFalse(off.episodeEmbedder is OllamaStartingEmbedder)

        XCTAssertTrue(OllamaClient.serves("http://127.0.0.1:11434/v1"))
        XCTAssertFalse(OllamaClient.serves("http://localhost:1234/v1"), "LM Studio's")
        XCTAssertFalse(OllamaClient.serves("https://api.openai.com/v1"))
    }

    // MARK: - Falling back

    func testAnUnreachableIntentModelHandsOverToTheAssistantsWithWhatThatOneMayBeShown() async throws {
        let event = NotificationEvent(app: "com.test.chat", title: "Alice", body: "Are you coming tonight?")
        let local = IntentRecognizer(model: MockModel(name: "qwen") { _ in throw Self.refused })
        local.history = { _ in [IntentPrecedent(relation: .samePerson, outcome: .accepted, offered: .reply, request: "reply that I'm in", date: Date())] }
        let hosted = MockModel(name: "claude", isLocal: false) { _ in #"{"help":true,"kind":"reply","summary":"an invitation","task":"reply that I'm in"}"# }
        local.fallback = IntentRecognizer(model: hosted)          // no history allowed for it

        let intent = try await local.recognize(event)
        XCTAssertEqual(intent.task, "reply that I'm in")
        let sent = try XCTUnwrap(hosted.requests.first?.messages.last?.text)
        XCTAssertFalse(sent.contains("past cases"), "the local model's history is not shown to the hosted one")

        let screen = try await local.recognize(screen: "Alice: are you coming tonight?", app: "Messages", appKey: "com.apple.MobileSMS")
        XCTAssertEqual(screen.task, "reply that I'm in", "the double tap too")
        XCTAssertEqual(hosted.requests.count, 2)
    }

    func testABadAnswerIsNotHandedOver() async {
        let local = IntentRecognizer(model: MockModel { _ in "not json" })
        let hosted = MockModel(isLocal: false) { _ in "{}" }
        local.fallback = IntentRecognizer(model: hosted)
        do { _ = try await local.recognize(NotificationEvent(app: "a", title: "b", body: "c")); XCTFail() } catch {
            XCTAssertEqual(error as? IntentError, .unreadable)
        }
        XCTAssertTrue(hosted.requests.isEmpty, "the local model was there: its answer stands, as before")
    }

    func testTheAppsRecognizerFallsBackOnlyBehindAnIntentModel() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-ollama-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        var cfg = OffloadConfig()
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        let assistant = MockModel(name: "hosted", isLocal: false) { _ in "" }
        XCTAssertNil(NotificationMonitor.recognizer(try Runtime(paths: AppPaths(support: home), config: cfg, assistant: assistant)).fallback)
        cfg.intent = ModelProfile(provider: .openaiCompatible, baseURL: Self.ollama, model: "qwen3.5:4b", thinking: false)
        let r = NotificationMonitor.recognizer(try Runtime(paths: AppPaths(support: home), config: cfg, assistant: assistant))
        XCTAssertNotNil(r.fallback)
        XCTAssertNil(r.fallback?.fallback)
    }

    func testEarlierCasesAreFoundByTheirWordsWhenTheEmbedderIsDown() async throws {
        let store = try T.store(), now = Date(timeIntervalSince1970: 1_790_000_000)
        func logged(_ title: String, _ body: String, daysAgo: Double, asked: String) throws {
            let e = NotificationEvent(date: now.addingTimeInterval(-daysAgo * 86_400), app: "com.test.chat", title: title, body: body)
            let id = "notification:" + e.id
            try store.recordEpisode(Episode(id: id, createdAt: e.date, origin: "notification", app: e.app, sender: try store.senderKey(title),
                                            proposed: "offer: reply", verdict: "intervene", intent: "reply",
                                            context: KnowledgeStore.notificationContext(e)), titleAndBody: (title, body))
            try store.resolveEpisode(id: id, outcome: .accepted, at: e.date.addingTimeInterval(60), action: asked)
        }
        try logged("Alice", "Can you send me the slides from the planning meeting?", daysAgo: 3, asked: "send them the slides")
        try logged("Bob", "Could you send me the slides from the planning meeting today?", daysAgo: 10, asked: "send them the slides")
        try logged("Carol", "Lunch on the terrace tomorrow?", daysAgo: 5, asked: "say yes to lunch")

        let event = NotificationEvent(date: now, app: "com.test.chat", title: "Dan", body: "Please send me the slides from the planning meeting")
        let retriever = IntentRetriever(store: store, embedder: Failing(error: Self.refused))
        let p = try await retriever.predict(try .notification(event, store: store, now: now))
        XCTAssertEqual(p.best?.task, "send them the slides", "\(p.candidates)")
        XCTAssertFalse(p.candidates.contains { $0.task == "say yes to lunch" && $0.similarity >= p.best!.similarity })
    }
}

/// An embedder that always fails with `error`.
private struct Failing: Embedder {
    let error: Error
    var name: String { "oai.down" }
    func embed(_ texts: [String]) async throws -> [EmbeddedVector?] { throw error }
}
