import XCTest
@testable import OffloadCore

/// The Profile page: what the user writes about themselves is kept in the configuration and handed to the
/// assistant's prompts (the agent, reply drafts and answers), and an empty profile changes nothing.
final class ProfileTests: XCTestCase {
    private let sample = UserProfile(
        name: "Lin Zhou", preferredName: "Lin", email: "lin@example.com", phone: "+1 312 555 0100",
        address: "5801 S Ellis Ave\nChicago, IL 60637", occupation: "PhD student", languages: "Chinese, English")

    private func memory() throws -> MemoryService {
        let store = try T.store()
        return MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
    }

    // MARK: Configuration

    func testAConfigWrittenBeforeProfilesExistedStillLoads() throws {
        let cfg = try JSONDecoder().decode(OffloadConfig.self, from: Data(#"{"scheduleHour": 4}"#.utf8))
        XCTAssertEqual(cfg.profile, UserProfile())
        XCTAssertEqual(cfg.scheduleHour, 4)
        let partial = try JSONDecoder().decode(OffloadConfig.self, from: Data(#"{"profile": {"name": "Lin"}}"#.utf8))
        XCTAssertEqual(partial.profile.name, "Lin")
        XCTAssertEqual(partial.profile.address, "")
    }

    func testTheProfileIsSavedWithTheSettings() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = AppPaths(support: home)
        var cfg = OffloadConfig()
        cfg.profile = sample
        try paths.save(cfg)
        XCTAssertEqual(try paths.loadConfig().profile, sample)
    }

    // MARK: The prompt section

    func testAnEmptyProfileAddsNothing() {
        XCTAssertNil(UserProfile().promptSection)
        XCTAssertNil(UserProfile(name: "  ", notes: "\n").promptSection, "whitespace is not a filled-in field")
        XCTAssertTrue(UserProfile(name: " \n").isEmpty)
    }

    func testOnlyFilledInFieldsAreListed() throws {
        let section = try XCTUnwrap(UserProfile(name: " Lin Zhou ", address: "5801 S Ellis Ave\nChicago").promptSection)
        XCTAssertTrue(section.contains("- Name: Lin Zhou\n"), section)
        XCTAssertTrue(section.contains("- Address: 5801 S Ellis Ave\n  Chicago"), "a second line stays inside its entry: \(section)")
        XCTAssertFalse(section.contains("Email"))
        XCTAssertFalse(section.contains("Phone"))
    }

    func testLongTextIsCapped() throws {
        let section = try XCTUnwrap(UserProfile(name: String(repeating: "a", count: 1_000), notes: String(repeating: "b", count: 5_000)).promptSection)
        XCTAssertFalse(section.contains(String(repeating: "a", count: 301)))
        XCTAssertTrue(section.contains(String(repeating: "b", count: 1_500)))
        XCTAssertFalse(section.contains(String(repeating: "b", count: 1_501)))
    }

    // MARK: Where it goes

    func testTheAgentIsToldWhoTheUserIs() throws {
        var options = AgentOptions()
        options.profile = sample
        let agent = Agent(model: MockModel { _ in "" }, memory: try memory(), computer: nil, confirm: { _ in false }, options: options)
        let prompt = agent.systemPrompt()
        XCTAssertTrue(prompt.contains("- Name: Lin Zhou"))
        XCTAssertTrue(prompt.contains("Chicago, IL 60637"))
        XCTAssertTrue(prompt.contains("Check the user's profile"))
        XCTAssertLessThan(prompt.range(of: "Lin Zhou")!.lowerBound, prompt.range(of: "Rules:")!.lowerBound, "the profile comes before the rules")

        let plain = Agent(model: MockModel { _ in "" }, memory: try memory(), computer: nil, confirm: { _ in false }).systemPrompt()
        XCTAssertFalse(plain.contains("The user's profile ("), "no profile, no section")
    }

    func testADelegatedTaskCarriesTheProfileToo() async throws {
        let model = DelegatingMockModel(isLocal: true) { _, _ in "done" }
        var options = AgentOptions()
        options.profile = sample
        _ = await Agent(model: model, memory: try memory(), computer: nil, confirm: { _ in false }, options: options).run(task: "fill in the form")
        XCTAssertTrue(model.tasks[0].system.contains("- Email: lin@example.com"))
    }

    func testTheRuntimeGivesItsAgentTheConfiguredProfile() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        var cfg = OffloadConfig()
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        cfg.profile = sample
        let assistant = DelegatingMockModel(isLocal: true) { _, _ in "done" }
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg, assistant: assistant)
        let (agent, _) = await rt.makeAgent(computer: nil, confirm: { _ in false }, overrides: { var o = AssistantOverrides(); o.useMCP = false; return o }())
        _ = await agent.run(task: "what is my address?")
        XCTAssertTrue(assistant.tasks[0].system.contains("5801 S Ellis Ave"))
    }

    func testRepliesAreDraftedKnowingTheUser() async throws {
        let model = MockModel { _ in "Best, Lin" }
        _ = try await ReplyDrafter(memory: try memory(), model: model, profile: sample).draft(visibleText: "Sam: who should I address the parcel to?")
        let prompt = model.requests[0].messages.last!.text
        XCTAssertTrue(prompt.contains("## The user's profile"))
        XCTAssertTrue(prompt.contains("- Preferred name: Lin"))
    }

    func testAQuestionTheProfileAnswersIsAskedEvenWithNothingInMemory() async throws {
        let model = MockModel { _ in "Your phone number is +1 312 555 0100 (profile).\nUSED: none" }
        let answer = try await MemoryQA(memory: try memory(), model: model, profile: sample).ask("what is my phone number?")
        XCTAssertEqual(model.requests.count, 1, "an empty index does not stop the question")
        XCTAssertTrue(model.requests[0].messages[0].text.contains("- Phone: +1 312 555 0100"))
        XCTAssertTrue(answer.text.contains("555 0100"))
        XCTAssertEqual(answer.sources, [])

        let unanswered = try await MemoryQA(memory: try memory(), model: MockModel { _ in "x" }).ask("what is my phone number?")
        XCTAssertTrue(unanswered.text.contains("could not find"), "without a profile the old behaviour holds")
    }

    /// The profile replaces the knowledge base as the answer to "who is the user": MCP clients (Claude Desktop, Claude
    /// Code, and Claude when it looks things up for Offload) read it with `get_profile`.
    func testMCPClientsReadTheProfileWithGetProfile() async throws {
        let server = MCPServer(memory: try memory(), profile: sample)
        XCTAssertTrue(server.registry.specs.map(\.name).contains("get_profile"))
        let raw = await server.handle(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_profile","arguments":{}}}"#)
        let reply = try XCTUnwrap(raw)
        XCTAssertTrue(reply.contains("Lin Zhou"), reply)
        XCTAssertTrue(reply.contains("PhD student"), reply)

        let emptyServer = MCPServer(memory: try memory())
        let rawEmpty = await emptyServer.handle(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_profile","arguments":{}}}"#)
        let empty = try XCTUnwrap(rawEmpty)
        XCTAssertTrue(empty.contains("has not filled in a profile"), empty)
    }

    // MARK: Personal summary

    func testThePersonalSummaryReachesThePromptWithMoreRoom() throws {
        let pasted = "- Lives in Chicago\n- Studies economics\n" + String(repeating: "c", count: 7_000)
        let section = try XCTUnwrap(UserProfile(summary: pasted).promptSection)
        XCTAssertTrue(section.contains("- Personal summary: - Lives in Chicago\n  - Studies economics"), section)
        XCTAssertTrue(section.contains(String(repeating: "c", count: 5_000)), "a summary gets far more room than a field")
        XCTAssertFalse(section.contains(String(repeating: "c", count: UserProfile.summaryLimit)), "but not without limit")
        XCTAssertFalse(UserProfile(summary: "x").isEmpty)
        let old = try JSONDecoder().decode(UserProfile.self, from: Data(#"{"name": "Lin"}"#.utf8))
        XCTAssertEqual(old.summary, "", "a profile saved before the summary existed still loads")
    }

    func testTheMemoryQuestionOpensWithTheQuestionFilledIn() throws {
        for (id, host) in [("chatgpt", "chatgpt.com"), ("claude", "claude.ai")] {
            let url = try XCTUnwrap(UserProfile.memoryQuestionURL(for: id))
            XCTAssertEqual(url.host, host)
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
            XCTAssertEqual(q, UserProfile.memoryQuestion, "the whole question survives the encoding")
        }
        XCTAssertNil(UserProfile.memoryQuestionURL(for: "other"))
        XCTAssertTrue(UserProfile.memoryQuestion.contains("Leave out passwords"))
    }
}
