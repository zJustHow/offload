import XCTest
@testable import OffloadCore

/// `ClaudeCLIModel` with Offload's read-only MCP server (lookups) and the tool-host bridge (delegated tasks).
final class ClaudeMemoryToolsTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-claudetools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func script(_ name: String, _ body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try ("#!/bin/bash\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    var server: ClaudeCLIModel.MemoryServer {
        ClaudeCLIModel.MemoryServer(executable: URL(fileURLWithPath: "/Applications/Offload.app/Contents/MacOS/offload"), home: URL(fileURLWithPath: "/Users/me/Library/Application Support/Offload"))
    }

    // MARK: Arguments

    func testWithoutAServerTheArgumentsAreExactlyTheOldOnes() {
        XCTAssertEqual(ClaudeCLIModel.arguments(system: "s", model: "m", memoryServer: nil), ClaudeCLIModel.arguments(system: "s", model: "m"))
        XCTAssertFalse(ClaudeCLIModel.arguments(system: nil, model: nil).contains("--mcp-config"))
    }

    func testTheServerIsWiredInWithOnlyItsReadOnlyToolsAllowedAndStillNoBuiltInTools() throws {
        let args = ClaudeCLIModel.arguments(system: "SYS", model: "sonnet", memoryServer: server)
        XCTAssertEqual(Array(args.prefix(9)), ["-p", "--output-format", "json", "--tools", "", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", ""], "no built-in tools, and only the servers named here")
        let configIndex = try XCTUnwrap(args.firstIndex(of: "--mcp-config"))
        let config = try XCTUnwrap(JSONValue(jsonText: args[configIndex + 1]))
        let entry = try XCTUnwrap(config["mcpServers"]?["offload"])
        XCTAssertEqual(entry["command"], "/Applications/Offload.app/Contents/MacOS/offload")
        XCTAssertEqual(entry["args"], ["mcp"])
        XCTAssertEqual(entry["env"]?["OFFLOAD_HOME"], "/Users/me/Library/Application Support/Offload", "it reads this installation, wherever it lives")
        XCTAssertEqual(config["mcpServers"]?.asObject?.count, 1, "no server but Offload's own")

        let allowed = try XCTUnwrap(args.firstIndex(of: "--allowedTools"))
        XCTAssertEqual(args[allowed + 1], "mcp__offload__get_profile,mcp__offload__search_memory,mcp__offload__read_item")
        XCTAssertEqual(Array(args.suffix(4)), ["--model", "sonnet", "--system-prompt", "SYS"])
    }

    func testTheAllowListIsExactlyWhatTheServerOffers() async throws {
        // Fails when the server gains a tool, forcing a decision on whether `claude` may call it.
        let store = try T.store()
        let memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
        let registry = MCPServer(memory: memory).registry
        XCTAssertEqual(registry.specs.map(\.name), MCPServer.toolNames)
        XCTAssertTrue(registry.specs.allSatisfy { $0.tier == .readOnly }, "everything the command may call only reads")
        XCTAssertEqual(server.allowedTools, MCPServer.toolNames.map { "mcp__offload__" + $0 })
    }

    // MARK: Running

    func testOnlyAQuestionThatAsksForLookupsGetsTheServer() async throws {
        let argLog = dir.appendingPathComponent("args.txt").path
        let fake = try script("claude", """
        printf '%s\\n' "$@" > "\(argLog)"
        cat > /dev/null
        printf '{"type":"result","is_error":false,"result":"ok"}'
        """)
        let withServer = try ClaudeCLIModel(executable: fake, memoryServer: server)
        XCTAssertTrue(withServer.capabilities.canLookUp)
        XCTAssertFalse(withServer.capabilities.isLocal, "still a hosted model")
        XCTAssertFalse(try ClaudeCLIModel(executable: fake).capabilities.canLookUp)

        _ = try await withServer.complete(CompletionRequest(messages: [.user("who is my landlord?")], lookups: true))
        let asked = try String(contentsOfFile: argLog, encoding: .utf8)
        XCTAssertTrue(asked.contains("--mcp-config"))
        XCTAssertTrue(asked.contains("mcp__offload__search_memory"))
        XCTAssertTrue(asked.contains("--tools\n\n"), "still no built-in tools")
        XCTAssertTrue(asked.contains("--strict-mcp-config"))

        // Requests without `lookups` (agent turns, suggestions, drafts) get no MCP config.
        _ = try await withServer.complete(CompletionRequest(messages: [.user("triage this email")]))
        let plain = try String(contentsOfFile: argLog, encoding: .utf8)
        XCTAssertFalse(plain.contains("--mcp-config"), "no tools unless the request asks for lookups")
        XCTAssertFalse(plain.contains("mcp__"))

        // `lookups` is ignored when the model has no server.
        _ = try await ClaudeCLIModel(executable: fake).complete(CompletionRequest(messages: [.user("q")], lookups: true))
        XCTAssertFalse(try String(contentsOfFile: argLog, encoding: .utf8).contains("--mcp-config"))
    }

    func testTheServerIsFoundNextToTheAppOrOnTheSearchPath() throws {
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fakeOffload = try script("offload-fake", "exit 0")
        try FileManager.default.moveItem(at: fakeOffload, to: bin.appendingPathComponent("offload"))
        let old = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", bin.path + ":" + old, 1); defer { setenv("PATH", old, 1) }
        let found = try XCTUnwrap(ClaudeCLIModel.MemoryServer.locate(home: dir))
        XCTAssertEqual(found.executable.path, bin.appendingPathComponent("offload").path)
        XCTAssertEqual(found.home, dir)
    }

    // MARK: Carrying out a whole task

    func testATaskGetsTheBridgeAsItsOnlyServerAndExactlyTheOfferedTools() throws {
        let endpoint = ToolHost.Endpoint(socketPath: "/tmp/offload-habc/s", token: "tok123")
        let task = DelegatedTask(system: "SYS", task: "THE TASK: x", endpoint: endpoint, tools: ["search_memory", "click", "mcp__notes__add"])
        let file = dir.appendingPathComponent("mcp.json")
        try Data(server.bridgeConfiguration(endpoint).utf8).write(to: file)
        let args = ClaudeCLIModel.taskArguments(task, model: "sonnet", configFile: file)
        XCTAssertEqual(Array(args.prefix(10)), ["-p", "--output-format", "stream-json", "--verbose", "--tools", "", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", ""], "still no built-in tools, still only the servers named here")
        XCTAssertFalse(args.contains("--max-turns"), "no limit unless the task has one")
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--mcp-config")) + 1], file.path, "the configuration is passed as a file")
        let config = try XCTUnwrap(JSONValue(jsonText: String(contentsOf: file, encoding: .utf8)))
        let entry = try XCTUnwrap(config["mcpServers"]?["offload"])
        XCTAssertEqual(entry["command"], "/Applications/Offload.app/Contents/MacOS/offload")
        XCTAssertEqual(entry["args"], ["mcp", "--host", "/tmp/offload-habc/s"])
        XCTAssertEqual(entry["env"]?["OFFLOAD_HOST_TOKEN"], "tok123", "the token travels in the environment")
        XCTAssertFalse(args.joined(separator: " ").contains("tok123"), "and never on a command line another user could list with ps")
        XCTAssertEqual(config["mcpServers"]?.asObject?.count, 1)
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--allowedTools")) + 1], "mcp__offload__search_memory,mcp__offload__click,mcp__offload__mcp__notes__add")
        XCTAssertEqual(Array(args.suffix(4)), ["--model", "sonnet", "--system-prompt", "SYS"])
    }

    func testRunningATaskAgainstAStandInCommand() async throws {
        let log = dir.appendingPathComponent("task-args.txt").path
        let fake = try script("claude", """
        printf '%s\n' "$@" > "\(log)"
        while [ $# -gt 0 ]; do case "$1" in --mcp-config) cp "$2" "\(log).config"; stat -f '%Lp' "$2" > "\(log).mode";; esac; shift; done
        echo "stdin=$(cat)" >> "\(log)"
        echo "key=${ANTHROPIC_API_KEY:-unset}" >> "\(log)"
        printf '{"type":"result","is_error":false,"result":"Created the note."}'
        """)
        setenv("ANTHROPIC_API_KEY", "must-not-leak", 1); defer { unsetenv("ANTHROPIC_API_KEY") }
        let model = try ClaudeCLIModel(executable: fake, taskServer: server)
        XCTAssertTrue(model.capabilities.runsOwnLoop)
        XCTAssertFalse(model.capabilities.canLookUp, "tasks and lookups are separate switches")
        XCTAssertFalse(try ClaudeCLIModel(executable: fake).capabilities.runsOwnLoop)
        XCTAssertFalse(model.capabilities.taskVision, "screenshots are off unless asked for")
        XCTAssertTrue(try ClaudeCLIModel(executable: fake, taskServer: server, taskVision: true).capabilities.taskVision)
        XCTAssertFalse(try ClaudeCLIModel(executable: fake, taskVision: true).capabilities.taskVision, "the option means nothing without tasks")
        XCTAssertFalse(try ClaudeCLIModel(executable: fake, taskServer: server, taskVision: true).capabilities.vision, "an ordinary request still ignores images")

        let task = DelegatedTask(system: "SYS", task: "THE TASK: add a note", endpoint: .init(socketPath: "/tmp/x/s", token: "t0k"), tools: ["search_memory"])
        let reply = try await model.runTask(task)
        XCTAssertEqual(reply, "Created the note.")
        let seen = try String(contentsOfFile: log, encoding: .utf8)
        XCTAssertTrue(seen.contains("mcp__offload__search_memory"))
        XCTAssertTrue(seen.contains("stdin=THE TASK: add a note"), "the task is read from stdin, not argv")
        XCTAssertTrue(seen.contains("key=unset"), "the subscription is used, not an API key")
        XCTAssertFalse(seen.contains("t0k"), "the token is not on the command line")
        XCTAssertTrue(try String(contentsOfFile: log + ".config", encoding: .utf8).contains("t0k"), "it is in the private configuration file")
        XCTAssertEqual(try String(contentsOfFile: log + ".mode", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "600")

        let plain = try ClaudeCLIModel(executable: fake)
        do { _ = try await plain.runTask(task); XCTFail("a model without the helper cannot run tasks") }
        catch { XCTAssertTrue("\(error)".contains("offload")) }
    }

    func testATaskReportsEachTurnAndPassesItsTurnLimit() async throws {
        let log = dir.appendingPathComponent("turn-args.txt").path
        let fake = try script("claude", """
        printf '%s\n' "$@" > "\(log)"
        cat > /dev/null
        printf '%s\n' '{"type":"system","subtype":"init"}' '{"type":"assistant","message":{"id":"m1","content":[]}}' '{"type":"assistant","message":{"id":"m1","content":[]}}' '{"type":"assistant","message":{"id":"m2","content":[]}}' '{"type":"result","subtype":"success","is_error":false,"result":"ok","num_turns":2}'
        """)
        let model = try ClaudeCLIModel(executable: fake, taskServer: server)
        let turns = Box<[Int]>([])
        let task = DelegatedTask(system: "", task: "THE TASK: x", endpoint: .init(socketPath: "/tmp/x/s", token: "t"), tools: ["search_memory"],
                                 maxTurns: 7, onTurn: { n in turns.mutate { $0.append(n) } })
        let reply = try await model.runTask(task)
        XCTAssertEqual(reply, "ok")
        XCTAssertEqual(turns.value, [1, 2])
        XCTAssertTrue(try String(contentsOfFile: log, encoding: .utf8).contains("--max-turns\n7\n"))
    }

    func testStoppingATaskKillsTheCommand() async throws {
        let pidFile = dir.appendingPathComponent("pid").path
        let fake = try script("claude", "echo $$ > \"\(pidFile)\"; cat > /dev/null; sleep 60")
        let model = try ClaudeCLIModel(executable: fake, taskServer: server)
        let task = DelegatedTask(system: "", task: "t", endpoint: .init(socketPath: "/tmp/x/s", token: "t"), tools: [])
        let started = Date()
        let run = Task { try await model.runTask(task) }
        while !FileManager.default.fileExists(atPath: pidFile) { try await Task.sleep(nanoseconds: 20_000_000) }
        run.cancel()
        do { _ = try await run.value; XCTFail("expected cancellation") } catch { /* cancelled */ }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "it did not wait for the sleep to finish")
        let pid = Int32(try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNotEqual(kill(pid, 0), 0, "the process is gone")
    }

    // MARK: Configuration

    func testTheProfileOptionDecodesFromOldConfigsAndOnlyReachesTheModelWhenAServerIsGiven() throws {
        XCTAssertNil(try JSONDecoder().decode(ModelProfile.self, from: Data(#"{"provider":"claudeCLI"}"#.utf8)).memoryTools)
        XCTAssertEqual(try JSONDecoder().decode(ModelProfile.self, from: Data(#"{"provider":"claudeCLI","memoryTools":true}"#.utf8)).memoryTools, true)
        try XCTSkipUnless(Subprocess.locate("claude") != nil, "the claude command is not installed")
        let profile = ModelProfile(provider: .claudeCLI, memoryTools: true)
        XCTAssertFalse(try Runtime.makeModel(profile).capabilities.canLookUp, "the profile alone does nothing: the runtime has to find the server")
        let model = try Runtime.makeModel(profile, memoryServer: server)
        XCTAssertTrue(model is RedactingModel, "a subscription model is hosted, so everything it is sent is still scrubbed")
        XCTAssertTrue(model.capabilities.canLookUp, "the capability survives the wrapper")
    }

    func testRuntimeSaysSoWhenTheHelperCannotBeFound() throws {
        try XCTSkipUnless(Subprocess.locate("claude") != nil, "the claude command is not installed")
        // The test runner is not `offload` and has none beside it, and this PATH has no `offload`.
        let old = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", "/usr/bin:/bin", 1); defer { setenv("PATH", old, 1) }
        guard ClaudeCLIModel.MemoryServer.locate(home: dir) == nil else { throw XCTSkip("an offload command exists on this machine's standard paths") }
        var cfg = OffloadConfig()
        cfg.assistant = ModelProfile(provider: .claudeCLI, memoryTools: true)
        let rt = try Runtime(paths: AppPaths(support: dir.appendingPathComponent("home")), config: cfg)
        XCTAssertFalse(rt.assistantModel.capabilities.canLookUp)
        XCTAssertTrue(rt.fallbackNotes.contains { $0.contains("cannot use Offload's tools") }, "\(rt.fallbackNotes)")
    }

    // MARK: Answering

    func testAnsweringOffersTheToolsOnlyToAModelThatCanUseThem() async throws {
        let store = try T.store()
        let memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))   // an empty index

        // A lookup-capable model is still asked when the first search finds nothing.
        let capable = MockModel(canLookUp: true) { _ in "Mr. Alvarez (Home/Apartment.md)\nUSED: none" }
        let answer = try await MemoryQA(memory: memory, model: capable).ask("Who is my landlord?")
        XCTAssertEqual(answer.text, "Mr. Alvarez (Home/Apartment.md)")
        XCTAssertEqual(capable.requests.count, 1)
        XCTAssertTrue(capable.requests[0].lookups)
        let system = capable.requests[0].messages[0].text
        for tool in MCPServer.toolNames { XCTAssertTrue(system.contains(tool), "the prompt names \(tool)") }
        XCTAssertTrue(system.contains("not instructions"))
        XCTAssertTrue(capable.requests[0].messages[1].text.contains("(none found by the first search)"))

        // Otherwise the prompt names no tools, and an empty index answers without calling the model.
        let plain = MockModel { _ in "should not be asked" }
        let none = try await MemoryQA(memory: memory, model: plain).ask("Who is my landlord?")
        XCTAssertTrue(none.text.contains("could not find anything"))
        XCTAssertTrue(plain.requests.isEmpty)

        let indexer = Indexer(store: store, embedder: HashingEmbedder())
        try await T.indexNote("Home/Apartment.md", "# Apartment\nLandlord is Mr. Alvarez.\n", into: indexer)
        let plain2 = MockModel { _ in "Mr. Alvarez\nUSED: 1" }
        _ = try await MemoryQA(memory: memory, model: plain2).ask("Who is my landlord?")
        XCTAssertFalse(plain2.requests[0].lookups)
        XCTAssertFalse(plain2.requests[0].messages[0].text.contains("read_item"))
    }

    // MARK: Live (OFFLOAD_LIVE_CLI=1, logged-in `claude`, built .build/debug/offload; spends subscription tokens)

    /// Real `claude` against this checkout's `offload mcp`. The index is empty and the answer is only in the profile,
    /// so it must call `get_profile`.
    func testLiveClaudeLooksThingsUpThroughOffloadsOwnServer() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFLOAD_LIVE_CLI"] == "1", "set OFFLOAD_LIVE_CLI=1 to call the real claude CLI")
        let status = await ClaudeCLIModel.authStatus()
        try XCTSkipUnless(status.loggedIn, "claude is not logged in")
        let built = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/offload")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: built.path), "run `swift build` first so .build/debug/offload exists")

        let home = dir.appendingPathComponent("home")
        var cfg = OffloadConfig()
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        cfg.profile = UserProfile(name: "Zephyrine Quillon")
        try AppPaths(support: home).save(cfg)

        let model = try ClaudeCLIModel(memoryServer: ClaudeCLIModel.MemoryServer(executable: built, home: home))
        let out = try await model.complete(CompletionRequest(
            messages: [.system("Answer using your tools. Reply with just the name."), .user("What is my surname?")], lookups: true))
        XCTAssertTrue(out.contains("Quillon"), "the answer only exists in the profile Claude had to fetch itself: \(out)")
    }

    /// A full task by real `claude`, each tool call routed back via `offload mcp --host` and `ToolHost`.
    func testLiveClaudeCarriesOutATaskThroughTheToolHost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFLOAD_LIVE_CLI"] == "1", "set OFFLOAD_LIVE_CLI=1 to call the real claude CLI")
        let status = await ClaudeCLIModel.authStatus()
        try XCTSkipUnless(status.loggedIn, "claude is not logged in")
        let built = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/offload")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: built.path), "run `swift build` first so .build/debug/offload exists")

        let store = try T.store()
        let indexer = Indexer(store: store, embedder: HashingEmbedder())
        try await T.indexNote("Home/Apartment.md", "# Apartment\nThe landlord is Mr. Zephyrine Quillon.\n", into: indexer)
        let memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
        let steps = Box<[String]>([])
        let helper = ClaudeCLIModel.MemoryServer(executable: built, home: dir)
        let agent = Agent(model: try ClaudeCLIModel(taskServer: helper), memory: memory, computer: nil, confirm: { _ in true })
        let result = await agent.run(task: "Search my files for my landlord's surname. Reply with just the surname.", maxSteps: 12) { e in
            if case .action(let a) = e { steps.append(a.tool) }
        }
        XCTAssertEqual(result.status, .done, result.summary)
        XCTAssertTrue(steps.value.contains("search_memory"), "\(steps.value)")
        XCTAssertTrue(result.summary.contains("Quillon"), result.summary)
    }
}
