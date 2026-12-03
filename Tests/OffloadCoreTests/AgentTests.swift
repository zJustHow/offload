import XCTest
@testable import OffloadCore

/// Stands in for `ComputerController`: records every call in `log` and touches nothing.
final class FakeComputer: ComputerController, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var log: [String] = []
    func record(_ s: String) { lock.lock(); log.append(s); lock.unlock() }
    func screenshot() async throws -> Data { record("screenshot"); return Data([0xFF, 0xD8, 0xFF]) }
    func click(x: Int, y: Int, double: Bool) async throws { record("click \(x),\(y)\(double ? " x2" : "")") }
    func type(_ text: String) async throws { record("type \(text)") }
    func key(_ combo: String) async throws { record("key \(combo)") }
    func scroll(dx: Int, dy: Int) async throws { record("scroll \(dx),\(dy)") }
    func openApp(_ name: String) async throws { record("openApp \(name)") }
    func openURL(_ url: URL) async throws { record("openURL \(url.absoluteString)") }
    func openFile(path: String) async throws { record("openFile \(path)") }
    /// Front-window tree to return; nil makes `uiSnapshot()` throw, like an app without accessible controls.
    var tree: UISnapshot?
    func uiSnapshot() async throws -> UISnapshot {
        guard let tree else { throw ComputerError.unsupported("no tree") }
        record("ui_tree"); return tree
    }
    func press(element id: Int) async throws -> String { record("press \(id)"); return "pressed \(elementName(id) ?? "?")" }
    func setValue(element id: Int, to text: String) async throws -> String { record("set \(id) \(text)"); return "set \(elementName(id) ?? "?")" }
    func elementName(_ id: Int) -> String? { tree?.element(id)?.name }
    /// What has keyboard focus, as `focusedControl()` reports it.
    var focus: FocusedControl?
    func focusedControl() -> FocusedControl? { focus }
}

/// Replays canned agent replies in order (then a COULD_NOT finish) and records every request.
final class Replies: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [String]
    private(set) var requests: [CompletionRequest] = []
    init(_ replies: [String]) { queue = replies }
    func next(_ r: CompletionRequest) -> String {
        lock.lock(); defer { lock.unlock() }
        requests.append(r)
        return queue.isEmpty ? #"{"thought":"out of script","tool":"finish","args":{"status":"COULD_NOT","summary":"script ended"}}"# : queue.removeFirst()
    }
}

final class AgentTests: XCTestCase {
    var base: URL!
    var memory: MemoryService!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("offload-agent-\(UUID().uuidString)")
        let store = try T.store()
        let notes = ["README.md": "# About\nA founder.", "Home/Apartment.md": "# Apartment\nLandlord is Mr. Alvarez; rent $3,400.\n"]
        let indexer = Indexer(store: store, embedder: HashingEmbedder())
        for (p, b) in notes { try await T.indexNote(p, b, into: indexer) }
        try store.upsertItem(ItemRecord(id: "lease", bucket: "b", kind: .file, uri: "/docs/lease.md", title: "Lease", itemDate: nil, fingerprint: "1", verdict: .survivor, trust: .authored))
        try await indexer.indexChunks(itemID: "lease", texts: ["Deposit reference LD-55821 paid 3 March."])
        memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    func makeAgent(_ replies: Replies, vision: Bool = false, isLocal: Bool = true, computer: ComputerController? = FakeComputer(), confirm: @escaping @Sendable (String) async -> Bool = { _ in true }, ask: @escaping @Sendable (String) async -> String? = { _ in nil }) -> Agent {
        let model = MockModel(vision: vision, contextChars: 40_000, isLocal: isLocal) { replies.next($0) }
        return Agent(model: model, memory: memory, computer: computer, confirm: confirm, ask: ask)
    }

    func testMemoryThenFinish() async {
        let replies = Replies([
            #"{"thought":"look it up","tool":"search_memory","args":{"query":"who is my landlord"}}"#,
            #"{"thought":"got it","tool":"finish","args":{"status":"DONE","summary":"Landlord is Mr. Alvarez"}}"#,
        ])
        let result = await makeAgent(replies, computer: nil).run(task: "Who is my landlord?")
        XCTAssertEqual(result.status, .done)
        XCTAssertEqual(result.summary, "Landlord is Mr. Alvarez")
        XCTAssertEqual(result.steps, 2)
        let obs = replies.requests[1].messages.last!.text
        XCTAssertTrue(obs.contains("Apartment.md"), "the search result is fed back as an observation")
        XCTAssertFalse(replies.requests[0].messages[0].text.contains("click {"), "no computer tools are advertised without a controller")
    }

    func testCapturedWindowContextIsOnlyIncludedForLocalExecution() async {
        let reply = #"{"thought":"done","tool":"finish","args":{"status":"DONE","summary":"Done"}}"#
        let context = TaskContextSnapshot(appID: "test.editor", title: "Current draft", selectedText: "Northwind workshop notes")
        let local = Replies([reply])
        let hosted = Replies([reply])
        _ = await makeAgent(local, computer: nil).run(task: "Summarize the selection", observedContext: context)
        _ = await makeAgent(hosted, isLocal: false, computer: nil).run(task: "Summarize the selection", observedContext: context)
        XCTAssertTrue(local.requests.first?.messages.last?.text.contains("Northwind workshop notes") == true)
        XCTAssertEqual(hosted.requests.first?.messages.last?.text, "THE TASK: Summarize the selection")
    }

    func testIrreversibleActionsNeedConfirmationAndDeclinesAreRespected() async {
        let computer = FakeComputer()
        let replies = Replies([
            #"{"thought":"press Send to send the email","tool":"click","args":{"x":400,"y":300},"risk":"none"}"#,   // model under-reports risk
            #"{"thought":"try again","tool":"click","args":{"x":400,"y":300},"risk":"irreversible"}"#,
        ])
        let asked = Box<[String]>([])
        let result = await makeAgent(replies, computer: computer, confirm: { desc in asked.append(desc); return false }).run(task: "Email my landlord")
        XCTAssertEqual(asked.value.count, 2, "keyword backstop caught the unflagged Send, the flag caught the second")
        XCTAssertEqual(result.status, .couldNot)
        XCTAssertFalse(computer.log.contains { $0.hasPrefix("click") }, "a declined action must never execute")
        XCTAssertTrue(replies.requests[1].messages.last!.text.contains("DECLINED"))
    }

    func testConfirmedActionExecutesAndRoutineActionsDoNotAskForConfirmation() async {
        let computer = FakeComputer()
        let replies = Replies([
            #"{"thought":"open the mail app","tool":"open_app","args":{"name":"Mail"}}"#,
            #"{"thought":"click the search field","tool":"click","args":{"x":10,"y":20}}"#,
            #"{"thought":"click Send","tool":"click","args":{"x":400,"y":300},"risk":"irreversible"}"#,
            #"{"thought":"done","tool":"finish","args":{"status":"DONE","summary":"sent"}}"#,
        ])
        let asked = Box<[String]>([])
        let result = await makeAgent(replies, computer: computer, confirm: { asked.append($0); return true }).run(task: "t")
        XCTAssertEqual(result.status, .done)
        XCTAssertEqual(asked.value.count, 1, "only the Send click is gated")
        XCTAssertTrue(computer.log.contains("click 400,300"))
        XCTAssertTrue(computer.log.contains("openApp Mail"))
    }

    func testRiskClassifierCoversEnglishChineseAndEnterKey() {
        func a(_ tool: String, _ thought: String, _ args: JSONObject = [:], flagged: Bool = false) -> AgentAction {
            AgentAction(thought: thought, tool: tool, args: args, declaredIrreversible: flagged)
        }
        XCTAssertTrue(RiskClassifier.isIrreversible(a("click", "click the Submit button")))
        XCTAssertTrue(RiskClassifier.isIrreversible(a("click", "点击发送按钮")))
        XCTAssertFalse(RiskClassifier.isIrreversible(a("type", "type the reply, then send it", ["text": "please delete my account"])), "typing a draft sends nothing")
        XCTAssertTrue(RiskClassifier.isIrreversible(a("type", "type the reply", ["text": "Friday works\n"])), "a line break submits most chat fields")
        XCTAssertFalse(RiskClassifier.isIrreversible(a("set_value", "fill in the reply to send", ["id": 3, "text": "I confirm Friday"])))
        XCTAssertTrue(RiskClassifier.isIrreversible(a("key", "confirm field", ["combo": "Return"])))
        XCTAssertTrue(RiskClassifier.isIrreversible(a("click", "ok", flagged: true)))
        XCTAssertFalse(RiskClassifier.isIrreversible(a("click", "click the search field")))
        XCTAssertFalse(RiskClassifier.isIrreversible(a("search_memory", "send me the files", ["query": "submit"])), "memory lookups are never gated")
        XCTAssertFalse(RiskClassifier.isIrreversible(a("click", "open the postal map")), "word boundaries: 'post' is not 'postal'")
    }

    func testBadRepliesAreRetriedThenFail() async {
        let replies = Replies(["I think I should look at the screen.", "still prose", "no json here either"])
        let result = await makeAgent(replies).run(task: "t")
        XCTAssertEqual(result.status, .failed("unparseable replies"))
        XCTAssertTrue(replies.requests[1].messages.last!.text.contains("ONLY a JSON object"))
    }

    func testStepLimitAndToolErrorsStopRunaways() async {
        let loop = Replies(Array(repeating: #"{"thought":"again","tool":"search_memory","args":{"query":"landlord"}}"#, count: 10))
        let r1 = await makeAgent(loop, computer: nil).run(task: "t", maxSteps: 4)
        XCTAssertEqual(r1.status, .maxSteps)
        XCTAssertEqual(r1.steps, 4)
        XCTAssertEqual(loop.requests.count, 5, "one more request asks where it got to")
        XCTAssertTrue(loop.requests[4].messages.last!.text.contains("TURN LIMIT REACHED"), "told in the last observation")
        XCTAssertEqual(r1.summary, "Stopped after 4 turns without finishing.", "it answered with another search, so it said nothing")
        XCTAssertNotNil(r1.continuation)

        let errors = Replies(Array(repeating: #"{"thought":"x","tool":"teleport","args":{}}"#, count: 10))
        let r2 = await makeAgent(errors, computer: nil).run(task: "t")
        XCTAssertEqual(r2.status, .failed("repeated tool errors"))
    }

    func testOpenToolsAreRestricted() async {
        let computer = FakeComputer()
        let replies = Replies([
            #"{"thought":"x","tool":"open_url","args":{"url":"file:///etc/passwd"}}"#,
            #"{"thought":"x","tool":"open_url","args":{"url":"javascript:alert(1)"}}"#,
            #"{"thought":"x","tool":"open_source","args":{"uri":"/etc/passwd"}}"#,
            #"{"thought":"x","tool":"open_source","args":{"uri":"/docs/lease.md"}}"#,
            #"{"thought":"x","tool":"open_url","args":{"url":"https://example.com/page"}}"#,
            #"{"thought":"x","tool":"finish","args":{"status":"DONE","summary":"ok"}}"#,
        ])
        _ = await makeAgent(replies, computer: computer, confirm: { _ in true }).run(task: "t")
        XCTAssertEqual(computer.log.filter { $0.hasPrefix("openURL") }, ["openURL https://example.com/page"])
        XCTAssertEqual(computer.log.filter { $0.hasPrefix("openFile") }, ["openFile /docs/lease.md"], "only files Offload indexed can be opened")
    }

    func testReadItemReturnsRawTextToAnyModel() async {
        let replies = Replies([
            #"{"thought":"x","tool":"read_item","args":{"id":"lease"}}"#,
            #"{"thought":"x","tool":"finish","args":{"status":"DONE","summary":"ok"}}"#,
        ])
        _ = await makeAgent(replies, isLocal: false, computer: nil).run(task: "t")
        let obs = replies.requests[1].messages.last!.text
        XCTAssertFalse(obs.contains("Summary:"), "items have no summary: nothing wrote one")
        XCTAssertTrue(obs.contains("LD-55821"))
    }

    func testAskUserAndVisionScreenshots() async {
        let replies = Replies([
            #"{"thought":"need info","tool":"ask_user","args":{"question":"Which email?"}}"#,
            #"{"thought":"look","tool":"screenshot","args":{}}"#,
            #"{"thought":"done","tool":"finish","args":{"status":"DONE","summary":"ok"}}"#,
        ])
        let result = await makeAgent(replies, vision: true, ask: { _ in "work email" }).run(task: "t")
        XCTAssertEqual(result.status, .done)
        XCTAssertTrue(replies.requests[1].messages.last!.text.contains("work email"))
        XCTAssertEqual(replies.requests[2].messages.last!.images.count, 1, "vision models receive the screenshot")
    }

    func testPromptsCarryTheInjectionGuard() {
        let prompt = makeAgent(Replies([])).systemPrompt()
        XCTAssertTrue(prompt.contains("ONLY task"))
        XCTAssertTrue(prompt.contains("DATA"))
        XCTAssertTrue(prompt.contains("irreversible"))
    }

    func testHistoryCompactionKeepsTaskAndRecentTurnsAndDigestsTheRest() {
        var msgs: [ChatMessage] = [.system("sys"), .user("THE TASK: find the lease")]
        for i in 0..<20 {
            msgs.append(.assistant(#"{"thought":"t","tool":"search_memory","args":{"query":"q\#(i)"}}"# + String(repeating: " ", count: 500)))
            msgs.append(.user("Observation: result \(i) " + String(repeating: "y", count: 500)))
        }
        let compacted = HistoryCompactor.compact(msgs, budget: 4_000)
        XCTAssertEqual(compacted[0].text, "sys")
        XCTAssertTrue(compacted[1].text.hasPrefix("THE TASK: find the lease"), "the task stays first")
        XCTAssertTrue(compacted[1].text.contains(HistoryCompactor.marker), "older steps are summarized into the task message")
        XCTAssertTrue(compacted[1].text.contains("search_memory(query=q"), "the digest says what was done")
        XCTAssertTrue(compacted[1].text.contains("result"), "...and what came back")
        XCTAssertEqual(compacted.last?.text, msgs.last?.text, "recent steps are kept verbatim")
        XCTAssertEqual(compacted.count, 2 + 4, "system, task, and the last two steps")
        XCTAssertEqual(compacted[2].role, .assistant, "a step is never split from its observation")
        XCTAssertLessThan(HistoryCompactor.size(of: compacted), HistoryCompactor.size(of: msgs))
        XCTAssertLessThan(compacted[1].text.count, 2_400, "the digest is capped")
    }

    func testCompactionIsStableWhenRepeatedAndOmitsTheOldestFirst() {
        var msgs: [ChatMessage] = [.system("sys"), .user("THE TASK: t")]
        for i in 0..<60 {
            msgs.append(.assistant(#"{"thought":"t","tool":"read_note","args":{"path":"Folder/Note\#(i).md"}}"#))
            msgs.append(.user("Observation: body \(i) " + String(repeating: "z", count: 300)))
            msgs = HistoryCompactor.compact(msgs, budget: 3_000)
        }
        XCTAssertLessThanOrEqual(HistoryCompactor.size(of: msgs), 3_400)
        XCTAssertTrue(msgs[1].text.contains("earlier steps not listed"), msgs[1].text)
        XCTAssertTrue(msgs[1].text.contains("Note5"), "the newest digest lines survive: \(msgs[1].text)")
        XCTAssertFalse(msgs[1].text.contains("Note0.md"), "the oldest were dropped first")
        XCTAssertEqual(msgs.filter { $0.role == .user }.count, msgs.filter { $0.role == .assistant }.count + 1, "pairs stay whole: the task is the one extra user message")
    }

    func testNothingIsChangedWhileTheConversationFits() {
        let msgs: [ChatMessage] = [.system("sys"), .user("task"), .assistant("{}"), .user("Observation: ok")]
        XCTAssertEqual(HistoryCompactor.compact(msgs, budget: 10_000), msgs)
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return _value }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&_value); lock.unlock() }
}
extension Box where T == [String] { func append(_ s: String) { mutate { $0.append(s) } } }

/// The accessibility tree is read first; a screenshot is used only when the tree has no controls.
extension AgentTests {
    func mailTree() -> UISnapshot {
        UITreeBuilder.build(app: "Mail", window: RawUINode(role: "AXWindow", title: "New Message", frame: CGRect(x: 0, y: 0, width: 800, height: 600), children: [
            RawUINode(role: "AXTextField", title: "To", frame: CGRect(x: 10, y: 10, width: 300, height: 20)),
            RawUINode(role: "AXButton", title: "Cancel", frame: CGRect(x: 10, y: 50, width: 60, height: 20)),
            RawUINode(role: "AXButton", title: "Send", frame: CGRect(x: 100, y: 50, width: 60, height: 20)),
        ]))
    }

    func testTheTreeIsReadAndActedOnByIdWithoutAScreenshot() async {
        let computer = FakeComputer(); computer.tree = mailTree()
        let replies = Replies([
            #"{"thought":"look","tool":"ui_tree","args":{}}"#,
            #"{"thought":"fill in the address","tool":"set_value","args":{"id":1,"text":"alvarez@example.com"}}"#,
            #"{"thought":"close it","tool":"press","args":{"id":2}}"#,
            #"{"thought":"done","tool":"finish","args":{"status":"DONE","summary":"ok"}}"#,
        ])
        let result = await makeAgent(replies, vision: true, computer: computer, confirm: { _ in XCTFail("nothing here needs asking"); return false }).run(task: "t")
        XCTAssertEqual(result.status, .done)
        let looked = replies.requests[1].messages.last!
        XCTAssertTrue(looked.text.contains(#"[3] button "Send""#), "the model reads the controls: \(looked.text)")
        XCTAssertTrue(looked.images.isEmpty, "no picture is sent when the tree has controls")
        XCTAssertTrue(replies.requests[3].messages.last!.text.contains("pressed button \"Cancel\". Front window now:"), "after acting it sees the window again")
        XCTAssertEqual(computer.log, ["ui_tree", "set 1 alvarez@example.com", "ui_tree", "press 2", "ui_tree"])
        XCTAssertTrue(replies.requests[0].messages[0].text.contains("Look with ui_tree first"))
    }

    func testAnAppWithoutControlsFallsBackToAScreenshotInTheSameCall() async {
        let computer = FakeComputer()   // no tree, like an app that draws its own UI
        let replies = Replies([
            #"{"thought":"look","tool":"ui_tree","args":{}}"#,
            #"{"thought":"done","tool":"finish","args":{"status":"DONE","summary":"ok"}}"#,
        ])
        _ = await makeAgent(replies, vision: true, computer: computer).run(task: "t")
        let looked = replies.requests[1].messages.last!
        XCTAssertEqual(looked.images.count, 1, "the screenshot comes back from the same call")
        XCTAssertTrue(looked.text.contains("screenshot instead"), looked.text)
        XCTAssertEqual(computer.log, ["screenshot"])
    }

    func testPressingSendIsCaughtByTheControlsNameEvenWhenTheThoughtSaysNothing() async {
        let computer = FakeComputer(); computer.tree = mailTree()
        let replies = Replies([
            #"{"thought":"look","tool":"ui_tree","args":{}}"#,
            #"{"thought":"next step","tool":"press","args":{"id":3},"risk":"none"}"#,
        ])
        let asked = Box<[String]>([])
        let result = await makeAgent(replies, computer: computer, confirm: { asked.append($0); return false }).run(task: "Email my landlord")
        XCTAssertEqual(asked.value.count, 1)
        XCTAssertTrue(asked.value.first?.contains(#"press [3] button "Send""#) == true, "the user is told what will be pressed: \(asked.value)")
        XCTAssertFalse(computer.log.contains("press 3"), "a declined press never happens")
        XCTAssertEqual(result.status, .couldNot)
    }

    func testAReplyIsDraftedFreelyAndTheSendApprovalShowsIt() async {
        let computer = FakeComputer(); computer.tree = mailTree()
        let replies = Replies([
            #"{"thought":"look","tool":"ui_tree","args":{}}"#,
            #"{"thought":"draft the reply; I will send it after","tool":"set_value","args":{"id":1,"text":"Hi Mr. Alvarez, I confirm Friday at 3pm."}}"#,
            #"{"thought":"next step","tool":"press","args":{"id":3}}"#,
            #"{"thought":"done","tool":"finish","args":{"status":"DONE","summary":"Replied."}}"#,
        ])
        let asked = Box<[String]>([])
        let result = await makeAgent(replies, computer: computer, confirm: { asked.append($0); return true }).run(task: "reply to Alvarez")
        XCTAssertEqual(result.status, .done)
        XCTAssertEqual(asked.value.count, 1, "writing the draft is not asked about; sending is: \(asked.value)")
        XCTAssertTrue(asked.value[0].contains(#"button "Send""#))
        XCTAssertTrue(asked.value[0].contains("Message: \u{201C}Hi Mr. Alvarez, I confirm Friday at 3pm.\u{201D}"), asked.value[0])
        XCTAssertEqual(computer.log.filter { $0 != "ui_tree" }, ["set 1 Hi Mr. Alvarez, I confirm Friday at 3pm.", "press 3"])
    }

    func testReturnInAnOpenListOfChoicesPicksOneAndIsNotAsked() {
        func key(_ combo: String, _ thought: String = "press return to confirm the selection", flagged: Bool = false) -> AgentAction {
            AgentAction(thought: thought, tool: "key", args: ["combo": .string(combo)], declaredIrreversible: flagged)
        }
        let open = FocusedControl(role: "AXComboBox", name: #"combo box "Expected graduation""#, expanded: true)
        XCTAssertFalse(RiskClassifier.isIrreversible(key("return"), focus: open), "Return picks the highlighted option")
        XCTAssertFalse(RiskClassifier.isIrreversible(key("Enter"), focus: FocusedControl(role: "AXPopUpButton", name: "pop-up button", expanded: true)))
        XCTAssertTrue(RiskClassifier.isIrreversible(key("return"), focus: FocusedControl(role: "AXComboBox", name: "combo box", expanded: false)),
                      "a closed combo box passes Return to the form")
        XCTAssertTrue(RiskClassifier.isIrreversible(key("return"), focus: FocusedControl(role: "AXTextField", name: #"text field "Message""#)))
        XCTAssertTrue(RiskClassifier.isIrreversible(key("return")), "focus unknown: asks")
        XCTAssertTrue(RiskClassifier.isIrreversible(key("cmd+return"), focus: open), "Cmd-Return sends even from a list")
        XCTAssertTrue(RiskClassifier.isIrreversible(key("return", flagged: true), focus: open), "the model's own flag still counts")
    }

    func testPickingAnOptionWithReturnRunsWithoutApproval() async {
        let computer = FakeComputer()
        computer.focus = FocusedControl(role: "AXComboBox", name: #"combo box "Expected graduation""#, expanded: true)
        let replies = Replies([
            #"{"thought":"filter the list","tool":"type","args":{"text":"2029"}}"#,
            #"{"thought":"choose it","tool":"key","args":{"combo":"return"}}"#,
            #"{"thought":"done","tool":"finish","args":{"status":"DONE","summary":"Chose 2029."}}"#,
        ])
        let asked = Box<[String]>([])
        let result = await makeAgent(replies, computer: computer, confirm: { asked.append($0); return true }).run(task: "fill in the graduation year")
        XCTAssertEqual(result.status, .done)
        XCTAssertEqual(asked.value, [])
        XCTAssertEqual(computer.log.filter { $0 != "screenshot" }, ["type 2029", "key return"])
    }

    func testAReturnApprovalSaysWhichControlItReaches() async {
        let computer = FakeComputer()
        computer.focus = FocusedControl(role: "AXTextField", name: #"text field "Message""#)
        let replies = Replies([#"{"thought":"next","tool":"key","args":{"combo":"return"}}"#])
        let asked = Box<[String]>([])
        _ = await makeAgent(replies, computer: computer, confirm: { asked.append($0); return false }).run(task: "t")
        XCTAssertEqual(asked.value.count, 1)
        XCTAssertTrue(asked.value[0].hasPrefix(#"press return in text field "Message""#), asked.value[0])
        XCTAssertFalse(computer.log.contains("key return"), "a declined key press never happens")
    }

    func testSensitiveInputIsRecognisedFromTheTextTheFieldOrTheReason() {
        func a(_ tool: String, _ thought: String, _ text: String) -> AgentAction { AgentAction(thought: thought, tool: tool, args: ["text": .string(text)]) }
        XCTAssertTrue(RiskClassifier.isSensitiveInput(a("type", "fill in payment", "4111 1111 1111 1111")), "a card number, whatever the field")
        XCTAssertTrue(RiskClassifier.isSensitiveInput(a("set_value", "next field", "hunter22"), target: #"set password field "Password" to "hunter22""#))
        XCTAssertTrue(RiskClassifier.isSensitiveInput(a("type", "enter the verification code", "482913")))
        XCTAssertTrue(RiskClassifier.isSensitiveInput(a("type", "输入验证码", "482913")))
        XCTAssertFalse(RiskClassifier.isSensitiveInput(a("type", "write the reply", "Friday at 3pm works for me")))
        XCTAssertFalse(RiskClassifier.isSensitiveInput(a("press", "enter the password", "")), "only filling a field counts")
    }

    func testFillingAPasswordFieldIsAskedAboutAndADeclineKeepsItEmpty() async {
        let computer = FakeComputer()
        computer.tree = UITreeBuilder.build(app: "Safari", window: RawUINode(role: "AXWindow", title: "Sign in", frame: CGRect(x: 0, y: 0, width: 800, height: 600), children: [
            RawUINode(role: "AXTextField", subrole: "AXSecureTextField", title: "Password", frame: CGRect(x: 10, y: 10, width: 300, height: 20)),
        ]))
        let replies = Replies([
            #"{"thought":"look","tool":"ui_tree","args":{}}"#,
            #"{"thought":"next field","tool":"set_value","args":{"id":1,"text":"hunter22"}}"#,
        ])
        let asked = Box<[String]>([])
        _ = await makeAgent(replies, computer: computer, confirm: { asked.append($0); return false }).run(task: "sign in")
        XCTAssertEqual(asked.value.count, 1)
        XCTAssertTrue(asked.value[0].contains(RiskClassifier.sensitiveReason), asked.value[0])
        XCTAssertFalse(computer.log.contains { $0.hasPrefix("set 1") }, "a declined fill never happens")
    }

    func testRiskClassifierReadsWhatAPressTouches() {
        let press = AgentAction(thought: "continue", tool: "press", args: ["id": 7])
        XCTAssertTrue(RiskClassifier.isIrreversible(press, target: #"press [7] button "Submit order""#))
        XCTAssertTrue(RiskClassifier.isIrreversible(press, target: #"press [7] button "发送""#))
        XCTAssertFalse(RiskClassifier.isIrreversible(press, target: #"press [7] button "Cancel""#))
    }
}
