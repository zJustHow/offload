import XCTest
@testable import OffloadCore

/// Step titles shown in the notch: short plain text plus a symbol, never tool output or sensitive arguments.
final class AgentActivityTests: XCTestCase {
    private func step(_ tool: String, _ args: JSONObject = [:], thought: String = "") -> AgentActivity? {
        AgentActivity.describe(AgentAction(thought: thought, tool: tool, args: args))
    }

    func testEveryToolHasPlainWordsAndASymbol() {
        let cases: [(String, JSONObject, String)] = [
            ("search_memory", ["query": "landlord"], "Searching your memory for “landlord”"),
            ("get_profile", [:], "Reading your profile"),
            ("read_item", [:], "Looking at the original"),
            ("ui_tree", [:], "Looking at the screen"),
            ("screenshot", [:], "Looking at the screen"),
            ("press", ["id": 4], "Clicking"),
            ("click", ["x": 10, "y": 20], "Clicking"),
            ("scroll", ["dy": 3], "Scrolling"),
            ("open_app", ["name": "Mail"], "Opening Mail"),
            ("open_url", ["url": "https://www.example.com/a?b=c"], "Opening example.com"),
            ("web_fetch", ["url": "https://docs.swift.org/x"], "Reading docs.swift.org"),
            ("web_search", ["query": "flights to Lisbon"], "Searching the web for “flights to Lisbon”"),
            ("ask_user", [:], "Asking you a question"),
            ("ask_user", ["questions": [["question": "Graduation date?"], ["question": "Visa sponsorship?"], ["question": "How did you hear about it?"]]], "Asking you 3 questions"),
            ("exit_plan_mode", [:], "Showing you its plan"),
            ("read_mcp_resource", [:], "Reading from a connected app"),
            ("mcp__linear__create_issue", [:], "Using Linear"),
            ("mcp__google-calendar__list_events", [:], "Using Google Calendar"),
        ]
        for (tool, args, title) in cases {
            let s = step(tool, args)
            XCTAssertEqual(s?.title, title, tool)
            XCTAssertFalse(s?.symbol.isEmpty ?? true, tool)
        }
    }

    func testBookkeepingIsNotAStep() {
        for tool in ["todo_write", "tool_search", "finish"] { XCTAssertNil(step(tool), tool) }
        XCTAssertEqual(AgentActivity.title(AgentAction(thought: "", tool: "todo_write", args: [:])), "Updating its checklist", "logs still have words for it")
    }

    func testTypedTextIsNeverShown() {
        for tool in ["type", "set_value"] {
            XCTAssertEqual(step(tool, ["text": "my secret reply", "id": 3])?.title, "Typing", tool)
        }
    }

    func testKeysAreWrittenTheWayTheMacWritesThem() {
        XCTAssertEqual(step("key", ["combo": "cmd+shift+t"])?.title, "Pressing ⇧⌘T")
        XCTAssertEqual(step("key", ["combo": "return"])?.title, "Pressing ↩")
        XCTAssertEqual(step("key", ["combo": "ctrl+alt+delete"])?.title, "Pressing ⌃⌥⌫")
        XCTAssertEqual(step("key", ["combo": "cmd+a"])?.title, "Pressing ⌘A")
        XCTAssertEqual(step("key", ["combo": "f5"])?.title, "Pressing F5")
        XCTAssertEqual(step("key", [:])?.title, "Pressing a key")
    }

    func testTheModelsWordsAreKeptShortAndSafe() {
        // Truncated to one line with an ellipsis.
        let long = step("search_memory", ["query": .string(String(repeating: "word ", count: 30))])!.title
        XCTAssertLessThanOrEqual(long.count, "Searching your memory for “”".count + AgentActivity.quoteLimit)
        XCTAssertTrue(long.contains("…"))
        XCTAssertEqual(step("web_search", ["query": "first\nsecond"])?.title, "Searching the web for “first second”")
        // Sensitive arguments are dropped, leaving the generic title.
        XCTAssertEqual(step("search_memory", ["query": "card 4111 1111 1111 1111"])?.title, "Searching your memory")
        XCTAssertEqual(step("web_search", ["query": "api_key=abcdef123456"])?.title, "Searching the web")
        XCTAssertEqual(step("web_search", ["query": "sk-proj-abcdefghijklmnop"])?.title, "Searching the web")
        // Bidi override characters are stripped.
        XCTAssertEqual(step("web_search", ["query": "safe\u{202E}txt.exe"])?.title, "Searching the web for “safetxt.exe”")
        XCTAssertEqual(step("search_memory", ["query": "   "])?.title, "Searching your memory")
    }

    func testAnUnknownToolUsesTheModelsReasonOnlyWhenItIsSafe() {
        XCTAssertEqual(step("mystery", thought: "weighing options\nand more")?.title, "weighing options")
        XCTAssertEqual(step("mystery", thought: "")?.title, "Using a tool")
        XCTAssertEqual(step("mystery", thought: "password: hunter2")?.title, "Using a tool")
        XCTAssertEqual(Dashboard.stepDescription(AgentAction(thought: "", tool: "open_app", args: ["name": "Mail"])), "Opening Mail")
    }
}

extension AgentTests {
    func testEveryActionEndsAndSaysWhetherItWorked() async {
        let replies = Replies([
            #"{"thought":"look it up","tool":"search_memory","args":{"query":"landlord"}}"#,
            #"{"thought":"read it","tool":"read_item","args":{"id":"no-such-item"}}"#,
            #"{"thought":"got it","tool":"finish","args":{"status":"DONE","summary":"Mr. Alvarez"}}"#,
        ])
        let events = EventLog()
        let result = await makeAgent(replies, computer: nil).run(task: "Who is my landlord?") { e in
            switch e {
            case .action(let a): events.append("action:\(a.tool)")
            case .actionEnded(let failed): events.append(failed ? "failed" : "ended")
            default: break
            }
        }
        XCTAssertEqual(result.status, .done)
        XCTAssertEqual(events.value, ["action:search_memory", "ended", "action:read_item", "failed", "action:finish"])
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var value: [String] { lock.lock(); defer { lock.unlock() }; return items }
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
}
