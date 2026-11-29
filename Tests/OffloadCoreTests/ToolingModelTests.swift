import XCTest
@testable import OffloadCore

/// `ToolingModel`/`Agent.complete`: requests to hosted tool-capable models get the assistant's tools, read-only
/// (lookups and screen reading; changes are refused). Other models get the request unchanged.
final class ToolingModelTests: XCTestCase {
    var memory: MemoryService!

    override func setUp() async throws {
        let store = try T.store()
        let indexer = Indexer(store: store, embedder: HashingEmbedder())
        try await T.indexNote("Home/Apartment.md", "# Apartment\nLandlord is Mr. Alvarez; rent $3,400.\n", into: indexer)
        memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
    }

    func requestAgent(_ model: LanguageModel, computer: ComputerController? = FakeComputer(), observer: (@Sendable (ToolEvent) -> Void)? = nil) -> Agent {
        var options = AgentOptions()
        options.readOnly = true
        options.observer = observer
        return Agent(model: model, memory: memory, computer: computer, confirm: { _ in XCTFail("a request has nobody to ask"); return false }, options: options)
    }

    func request() -> CompletionRequest {
        CompletionRequest(messages: [.system("Say who the landlord is, as JSON."), .user("the screen says: rent is due")], maxTokens: 800, jsonMode: true)
    }

    // MARK: Native tool calling

    /// A recognition that may call tools gets more time than a plain request, so a few lookups do not time it out.
    func testTheRecognizerAllowsMoreTimeWhenTheRequestHasTools() {
        let hosted = NativeMockModel([], isLocal: false)
        XCTAssertEqual(IntentRecognizer(model: ToolingModel(inner: hosted) { nil }).timeout, IntentRecognizer.toolTimeout)
        XCTAssertEqual(IntentRecognizer(model: hosted).timeout, IntentRecognizer.plainTimeout)
        let local = NativeMockModel([], isLocal: true)
        XCTAssertEqual(IntentRecognizer(model: ToolingModel(inner: local) { nil }).timeout, IntentRecognizer.plainTimeout)
    }

    func testANativeModelLooksSomethingUpAndItsFinalTextIsTheAnswer() async throws {
        let model = NativeMockModel([
            ModelReply(text: "", toolCalls: [nativeCall("1", "search_memory", ["query": "landlord"])]),
            ModelReply(text: #"{"landlord":"Mr. Alvarez"}"#),
        ], isLocal: false)
        let tooling = ToolingModel(inner: model) { self.requestAgent(model) }
        XCTAssertTrue(tooling.usesTools)

        let answer = try await tooling.complete(request())
        XCTAssertEqual(answer, #"{"landlord":"Mr. Alvarez"}"#)

        XCTAssertEqual(model.requests.count, 2)
        let offered = Set(model.requests[0].tools.map(\.name))
        for expected in ["search_memory", "read_item", "ui_tree", "screenshot", "screen_text"] { XCTAssertTrue(offered.contains(expected), "\(expected) offered; got \(offered.sorted())") }
        for absent in Agent.conversationToolNames { XCTAssertFalse(offered.contains(absent), "\(absent) is for a run the user follows") }
        let system = try XCTUnwrap(model.requests[0].request.messages.first)
        XCTAssertTrue(system.text.hasPrefix("Say who the landlord is, as JSON."), "the caller's instructions come first")
        XCTAssertTrue(system.text.contains("DATA"), "the injection rule is added")
        XCTAssertTrue(model.requests[0].request.jsonMode, "the caller's settings are kept")
        XCTAssertEqual(model.requests[0].request.maxTokens, 800)
        let results = try XCTUnwrap(model.requests[1].request.messages.last?.toolResults.first)
        XCTAssertTrue(results.text.contains("Alvarez"), results.text)
        XCTAssertFalse(results.isError)
    }

    func testAnythingThatWouldChangeSomethingIsRefusedAndNeverRuns() async throws {
        let model = NativeMockModel([
            ModelReply(text: "", toolCalls: [nativeCall("1", "type", ["text": "hello"]), nativeCall("2", "click", ["x": 1, "y": 2])]),
            ModelReply(text: "answered anyway"),
        ], isLocal: false)
        let computer = FakeComputer()
        let events = Box<[String]>([])
        let agent = requestAgent(model, computer: computer, observer: { events.append("\($0.tool):\($0.result.rawValue)") })
        let answer = try await ToolingModel(inner: model) { agent }.complete(request())
        XCTAssertEqual(answer, "answered anyway")
        XCTAssertTrue(computer.log.isEmpty, "nothing was typed or clicked: \(computer.log)")
        let results = try XCTUnwrap(model.requests[1].request.messages.last?.toolResults)
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy(\.isError))
        XCTAssertEqual(events.value, ["type:denied", "click:denied"], "each refusal is in the audit log")
    }

    func testLookingAtTheScreenIsAllowed() async throws {
        let model = NativeMockModel([
            ModelReply(text: "", toolCalls: [nativeCall("1", "screen_text")]),
            ModelReply(text: "ok"),
        ], isLocal: false)
        let computer = FakeComputer()
        _ = try await ToolingModel(inner: model) { self.requestAgent(model, computer: computer) }.complete(request())
        XCTAssertEqual(computer.log, ["screenshot"])
    }

    func testAModelThatKeepsCallingToolsIsStopped() async throws {
        let calls = (0..<20).map { ModelReply(text: "", toolCalls: [nativeCall("\($0)", "search_memory", ["query": "x"])]) }
        let model = NativeMockModel(calls, isLocal: false)
        let agent = requestAgent(model)
        do {
            _ = try await agent.complete(request(), maxSteps: 3)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(model.requests.count, 3)
        }
    }

    // MARK: A backend that runs its own loop (Claude's command-line tool)

    func testClaudeIsHandedTheRequestWithTheToolHost() async throws {
        let model = DelegatingMockModel { _, client in
            let found = try client.call("search_memory", arguments: ["query": "landlord"])
            XCTAssertTrue(found.text.contains("Alvarez"), found.text)
            let typed = try client.call("type", arguments: ["text": "hello"])
            XCTAssertTrue(typed.isError, "acting is refused: \(typed.text)")
            XCTAssertTrue(typed.text.contains("may only look"), typed.text)
            return #"{"landlord":"Mr. Alvarez"}"#
        }
        let computer = FakeComputer()
        let answer = try await ToolingModel(inner: model) { self.requestAgent(model, computer: computer) }.complete(request())
        XCTAssertEqual(answer, #"{"landlord":"Mr. Alvarez"}"#)
        XCTAssertTrue(computer.log.isEmpty)

        let task = try XCTUnwrap(model.tasks.first)
        XCTAssertTrue(task.system.hasPrefix("Say who the landlord is, as JSON."))
        XCTAssertTrue(task.system.contains("Only looking is allowed"))
        XCTAssertEqual(task.task, "the screen says: rent is due", "the request itself, not a task for the assistant")
        let offered = Set(task.tools)
        XCTAssertTrue(offered.contains("search_memory"))
        for absent in Agent.conversationToolNames { XCTAssertFalse(offered.contains(absent)) }
    }

    func testAScreenshotTheCallerAttachedGoesWithTheTaskWhenClaudeMaySeePictures() async throws {
        let shot = Data([0xFF, 0xD8, 0xFF, 0x01])
        let model = DelegatingMockModel(taskVision: true) { _, _ in "ok" }
        let tooling = ToolingModel(inner: model) { self.requestAgent(model) }
        XCTAssertTrue(tooling.capabilities.vision, "so callers attach their screenshot")
        var r = request(); r.messages[1] = .user("look", images: [shot])
        _ = try await tooling.complete(r)
        XCTAssertEqual(model.tasks.first?.images, [shot])

        let blind = DelegatingMockModel(taskVision: false) { _, _ in "ok" }
        let plain = ToolingModel(inner: blind) { self.requestAgent(blind) }
        XCTAssertFalse(plain.capabilities.vision)
        _ = try await plain.complete(r)
        XCTAssertEqual(blind.tasks.first?.images, [], "pictures only go where the user allowed them")
    }

    func testClaudeTakesPicturesAsAStreamJSONMessage() throws {
        let endpoint = ToolHost.Endpoint(socketPath: "/tmp/s", token: "t")
        let task = DelegatedTask(system: "s", task: "what is this?", endpoint: endpoint, tools: ["search_memory"], images: [Data([0xFF, 0xD8, 0x01])])
        let config = URL(fileURLWithPath: "/tmp/mcp.json")
        let args = ClaudeCLIModel.taskArguments(task, model: nil, configFile: config, withImages: true)
        XCTAssertEqual(Array(args.prefix(6)), ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"])
        XCTAssertTrue(args.contains("--strict-mcp-config"))
        XCTAssertEqual(args[args.firstIndex(of: "--tools")! + 1], "", "still no built-in tools")
        XCTAssertEqual(Array(ClaudeCLIModel.taskArguments(task, model: nil, configFile: config).prefix(3)), ["-p", "--output-format", "json"])

        let line = ClaudeCLIModel.streamInput(task)
        XCTAssertEqual(line.last, 0x0A)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        let content = try XCTUnwrap((obj["message"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        let source = try XCTUnwrap(content[0]["source"] as? [String: Any])
        XCTAssertEqual(source["media_type"] as? String, "image/jpeg")
        XCTAssertEqual(source["data"] as? String, Data([0xFF, 0xD8, 0x01]).base64EncodedString())
        XCTAssertEqual(content[1]["text"] as? String, "what is this?")

        let stream = #"{"type":"system","subtype":"init"}"# + "\n" + #"{"type":"assistant","message":{}}"# + "\n" + #"{"type":"result","is_error":false,"result":"a receipt"}"# + "\n"
        XCTAssertEqual(try ClaudeCLIModel.parse(ProcessResult(status: 0, stdout: Data(stream.utf8), stderr: Data(), timedOut: false)), "a receipt")
    }

    // MARK: Following the steps

    static func describe(_ e: AgentEvent) -> String? {
        switch e {
        case .action(let a): return "action:\(a.tool)"
        case .actionEnded(let failed): return failed ? "failed" : "ended"
        default: return nil
        }
    }

    /// Step events an `Agent.requestEvents` observer sees during one request to `model`.
    func watchedEvents(_ model: LanguageModel) async throws -> [String] {
        let seen = Box<[String]>([])
        let agent = requestAgent(model)
        _ = try await Agent.$requestEvents.withValue({ e in if let d = Self.describe(e) { seen.append(d) } }) {
            try await ToolingModel(inner: model) { agent }.complete(self.request())
        }
        return seen.value
    }

    func testAWatchedRequestReportsEachToolCall() async throws {
        let model = NativeMockModel([
            ModelReply(text: "", toolCalls: [nativeCall("1", "search_memory", ["query": "landlord"]), nativeCall("2", "type", ["text": "x"])]),
            ModelReply(text: "ok"),
        ], isLocal: false)
        let seen = try await watchedEvents(model)
        XCTAssertEqual(seen, ["action:search_memory", "ended", "action:type", "failed"], "a refused call is shown as one that did not work")
    }

    func testAWatchedRequestToClaudeReportsTheCallsThatCameBack() async throws {
        let model = DelegatingMockModel { _, client in
            _ = try client.call("search_memory", arguments: ["query": "landlord"])
            return "ok"
        }
        let seen = try await watchedEvents(model)
        XCTAssertEqual(seen, ["action:search_memory", "ended"])
    }

    func testARequestNobodyIsWatchingReportsNothing() async throws {
        let seen = Box<[String]>([])
        let watcher: @Sendable (AgentEvent) -> Void = { e in if let d = Self.describe(e) { seen.append(d) } }
        // The observer is bound only inside this empty scope; the request below runs outside it, like a background one.
        await Agent.$requestEvents.withValue(watcher) { }
        let model = NativeMockModel([ModelReply(text: "", toolCalls: [nativeCall("1", "search_memory", ["query": "x"])]), ModelReply(text: "ok")], isLocal: false)
        let agent = requestAgent(model)
        _ = try await ToolingModel(inner: model) { agent }.complete(request())
        XCTAssertTrue(seen.value.isEmpty)
    }

    // MARK: Without tools

    func testALocalModelIsSentTheRequestAsItIs() async throws {
        let model = MockModel(isLocal: true) { _ in "plain" }
        let tooling = ToolingModel(inner: model) { XCTFail("no agent for a local model"); return nil }
        XCTAssertFalse(tooling.usesTools)
        let answer = try await tooling.complete(request())
        XCTAssertEqual(answer, "plain")
        XCTAssertEqual(model.requests.count, 1)
    }

    func testAHostedModelWithoutToolCallingIsSentTheRequestAsItIs() async throws {
        let model = MockModel(isLocal: false) { _ in "plain" }
        let answer = try await ToolingModel(inner: model) { XCTFail("no agent for a model that cannot take tools"); return nil }.complete(request())
        XCTAssertEqual(answer, "plain")
    }

    // MARK: Runtime

    func testTheRuntimeSendsRequestsWithToolsAndTheAssistantRunToTheModelItself() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-tooling-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let model = NativeMockModel([], isLocal: false)
        let rt = try Runtime(paths: AppPaths(support: home), config: OffloadConfig(), assistant: model)
        let tooling = try XCTUnwrap(rt.assistantModel as? ToolingModel)
        XCTAssertTrue(tooling.usesTools)
        XCTAssertFalse(rt.baseAssistantModel is ToolingModel, "the assistant's own run must not go through a second agent")
    }
}
