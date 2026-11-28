import AppKit
import ImageIO
import XCTest
@testable import OffloadCore

/// Drives the real `MacComputerController` against `offload-target`, a full-screen window that records every real
/// event it receives. It moves the real cursor and types real keys for about twenty seconds, so it is skipped unless
/// asked for, and needs Screen Recording and Accessibility for whatever runs the tests:
///
///     swift build && OFFLOAD_LIVE_SCREEN=1 swift test --filter ComputerControlLiveTests
///
/// Safety: nothing is clicked or typed until the target is proven to be the topmost window covering the display (the
/// window list, and its code read back from a screenshot by OCR), and keystrokes are sent only while it holds keyboard
/// focus. If either check fails the test stops, so a stray Return cannot land in another app.
final class ComputerControlLiveTests: XCTestCase {
    var process: Process?
    var logURL: URL!
    var dir: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFLOAD_LIVE_SCREEN"] == "1", "set OFFLOAD_LIVE_SCREEN=1 to drive the real screen")
        try XCTSkipUnless(ComputerPermissions.screenRecording && ComputerPermissions.accessibility, "Screen Recording and Accessibility are both needed")
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-screen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        logURL = dir.appendingPathComponent("events.jsonl")
    }

    override func tearDown() {
        process?.terminate()
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: Target

    func launchTarget(code: String, extra: [String] = []) throws -> [String: Any] {
        let exe = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/offload-target")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: exe.path), "run `swift build` first so .build/debug/offload-target exists")
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--log", logURL.path, "--code", code, "--timeout", "60"] + extra
        try p.run()
        process = p
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let ready = events().first(where: { $0["event"] as? String == "ready" }) { return ready }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw XCTSkip("the target window did not come up")
    }

    func events() -> [[String: Any]] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    /// The topmost on-screen window belongs to the target and covers the display.
    func targetIsOnTop(pid: Int32) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        // Front to back; skip the menu-bar and cursor layers that always sit above ordinary windows.
        guard let top = list.first(where: { ($0[kCGWindowOwnerName as String] as? String) != "Window Server" }) else { return false }
        guard (top[kCGWindowOwnerPID as String] as? Int32) == pid, let b = top[kCGWindowBounds as String] as? [String: Any] else { return false }
        let w = (b["Width"] as? Double) ?? 0, h = (b["Height"] as? Double) ?? 0
        let screen = NSScreen.main!.frame
        return w >= screen.width - 1 && h >= screen.height - 1
    }

    var hasKeyboardFocus: Bool { (events().last { $0["event"] as? String == "focus" }?["key"] as? Bool) == true }

    func guardTarget(pid: Int32, keys: Bool = false, _ what: String) throws {
        guard targetIsOnTop(pid: pid) else { throw StopTest("the target is not the topmost window before \(what); stopping so nothing lands elsewhere") }
        if keys, !hasKeyboardFocus { throw StopTest("the target does not have keyboard focus before \(what); stopping so no key goes to another app") }
    }
    struct StopTest: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    func clicks() -> [[String: Any]] { events().filter { $0["event"] as? String == "click" } }
    func point(_ e: [String: Any]) -> (x: Double, y: Double) { let p = e["point"] as? [Double] ?? [-1, -1]; return (p[0], p[1]) }

    // MARK: The test

    func testTheRealControllerDrivesARealScreen() async throws {
        let code = String(Int.random(in: 1000...9999))
        let ready = try launchTarget(code: code)
        let pid = Int32(ready["pid"] as? Int ?? 0)
        let screen = ready["screen"] as? [Double] ?? [0, 0]
        let buttons = ready["buttons"] as? [String: [Double]] ?? [:]
        let computer = MacComputerController()

        // 1. Prove the target covers the display, by what the screenshot shows.
        try await Task.sleep(nanoseconds: 700_000_000)
        try guardTarget(pid: pid, "the first screenshot")
        let shot = try await computer.screenshot()
        let keep = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_SCREEN_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        func keepShot(_ data: Data, _ name: String) { if let keep { try? FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true); try? data.write(to: keep.appendingPathComponent(name)) } }
        keepShot(shot, "1-before.jpg")
        let seen = try OCR.recognize(imageData: shot)
        XCTAssertTrue(seen.contains("OFFLOAD TARGET"), "the screenshot shows the target: \(seen.prefix(200))")
        XCTAssertTrue(seen.contains(code), "...with this run's code, so it is not a stale window")
        guard seen.contains("OFFLOAD TARGET"), seen.contains(code) else { throw StopTest("the target is not what the screenshot shows; nothing was clicked") }

        // 2. How screenshot pixels map to screen points (it is 1:1 unless the display is very large).
        guard let imageSource = CGImageSourceCreateWithData(shot as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else { throw StopTest("no image") }
        let pixelsPerPoint = Double(image.width) / screen[0]
        print("screenshot \(image.width)x\(image.height) px for a \(Int(screen[0]))x\(Int(screen[1])) pt screen: \(pixelsPerPoint) px per point; backing scale \(ready["backingScale"] ?? "?")")

        // 3. Clicks land where the screenshot said they would.
        for (name, centre) in buttons.sorted(by: { $0.key < $1.key }) {
            try guardTarget(pid: pid, "clicking \(name)")
            let before = clicks().count
            try await computer.click(x: Int((centre[0] * pixelsPerPoint).rounded()), y: Int((centre[1] * pixelsPerPoint).rounded()), double: false)
            try await Task.sleep(nanoseconds: 250_000_000)
            let now = clicks()
            XCTAssertEqual(now.count, before + 1, "one click on \(name)")
            guard let last = now.last, now.count > before else { continue }
            XCTAssertEqual(last["button"] as? String, name, "the click hit \(name)")
            let p = point(last)
            XCTAssertEqual(p.x, centre[0], accuracy: 3, "\(name): x")
            XCTAssertEqual(p.y, centre[1], accuracy: 3, "\(name): y")
            XCTAssertEqual(last["clickCount"] as? Int, 1)
        }

        // 4. A double click arrives as one.
        try guardTarget(pid: pid, "the double click")
        let beta = buttons["BETA"] ?? [0, 0]
        let beforeDouble = clicks().count
        try await computer.click(x: Int((beta[0] * pixelsPerPoint).rounded()), y: Int((beta[1] * pixelsPerPoint).rounded()), double: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        let double = clicks().dropFirst(beforeDouble)
        XCTAssertEqual(double.map { $0["clickCount"] as? Int }, [1, 2], "a double click is two clicks, the second counted as 2")

        // 5. Typing, including characters that are not on a keyboard.
        try guardTarget(pid: pid, keys: true, "typing")
        let beforeKeys = events().count
        try await computer.type("hello 你好 wörld")
        try await Task.sleep(nanoseconds: 400_000_000)
        let typed = events().dropFirst(beforeKeys).filter { $0["event"] as? String == "key" && ($0["modifiers"] as? [String] ?? []).isEmpty }.compactMap { $0["chars"] as? String }.joined()
        XCTAssertEqual(typed, "hello 你好 wörld", "every character arrived, in order")
        let afterTyping = try await computer.screenshot()
        keepShot(afterTyping, "2-after-typing.jpg")
        let onScreen = try OCR.recognize(imageData: afterTyping)
        // Vision reads this monospaced line as "he1lo", so the check is for the parts it reliably gets.
        XCTAssertTrue(onScreen.contains("TYPED") && onScreen.contains("你好"), "the screen shows what was typed: \(onScreen)")

        // 6. Key combinations.
        func lastKey(after count: Int) -> [String: Any]? { events().dropFirst(count).last { $0["event"] as? String == "key" } }
        for (combo, code, mods, plain) in [("cmd+a", nil, ["command"], "a"), ("shift+tab", 48, ["shift"], nil), ("return", 36, [], nil), ("escape", 53, [], nil), ("ctrl+opt+x", nil, ["control", "option"], "x")] as [(String, Int?, [String], String?)] {
            try guardTarget(pid: pid, keys: true, "pressing \(combo)")
            let before = events().count
            try await computer.key(combo)
            try await Task.sleep(nanoseconds: 250_000_000)
            let k = lastKey(after: before)
            XCTAssertNotNil(k, "\(combo) reached the target")
            XCTAssertEqual(Set(k?["modifiers"] as? [String] ?? []), Set(mods), combo)
            if let code { XCTAssertEqual(k?["keyCode"] as? Int, code, combo) }
            if let plain { XCTAssertEqual((k?["plain"] as? String)?.lowercased(), plain, combo) }
        }

        // 7. Scrolling: it arrives, and the sign is what the tool's description promises ("negative scrolls down").
        try guardTarget(pid: pid, "scrolling")
        let scrollTarget = ready["scrollBox"] as? [Double] ?? [0, 0]
        try await computer.click(x: Int((scrollTarget[0] * pixelsPerPoint).rounded()), y: Int((scrollTarget[1] * pixelsPerPoint).rounded()), double: false)
        let beforeScroll = events().count
        try await computer.scroll(dx: 0, dy: -300)
        try await Task.sleep(nanoseconds: 400_000_000)
        let scrolls = events().dropFirst(beforeScroll).filter { $0["event"] as? String == "scroll" }
        let dy = scrolls.compactMap { $0["dy"] as? Double }.reduce(0, +)
        print("scroll(dy: -300) arrived as \(scrolls.count) event(s), total dy \(dy)")
        XCTAssertFalse(scrolls.isEmpty, "the scroll reached the target")
        XCTAssertNotEqual(dy, 0)

        // 8. Nothing landed where it should not have.
        XCTAssertTrue(clicks().allSatisfy { ["ALPHA", "BETA", "GAMMA", "scrollbox"].contains($0["button"] as? String ?? "") }, "no stray clicks: \(clicks().map { $0["button"] ?? "?" })")
        XCTAssertFalse(events().contains { $0["event"] as? String == "quit" && $0["reason"] as? String == "button" }, "the QUIT button was never pressed")

    }

    /// The whole chain on a real screen: Claude (the real `claude` command) plans, every tool call comes back into this
    /// process through the tool host, and the real controller clicks and types on the target. `claude` cannot see
    /// pictures here, so it reads the screen as text; the target prints where its buttons are for that reason.
    func testClaudeOperatesTheTargetThroughTheToolHost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFLOAD_LIVE_CLI"] == "1", "set OFFLOAD_LIVE_CLI=1 as well, to call the real claude command")
        let status = await ClaudeCLIModel.authStatus()
        try XCTSkipUnless(status.loggedIn, "claude is not logged in")
        let built = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/offload")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: built.path), "run `swift build` first so .build/debug/offload exists")

        let code = String(Int.random(in: 1000...9999))
        let ready = try launchTarget(code: code)
        let pid = Int32(ready["pid"] as? Int ?? 0)
        try await Task.sleep(nanoseconds: 700_000_000)
        try guardTarget(pid: pid, "starting")
        let seen = try OCR.recognize(imageData: try await MacComputerController().screenshot())
        guard seen.contains(code) else { throw StopTest("the target is not what the screenshot shows; Claude was not started") }

        let ws = VaultWorkspace(root: dir.appendingPathComponent("vault"))
        let store = try T.store()
        let memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()), workspace: ws)
        var options = AgentOptions()
        // One step short of acting freely, so every acting call asks first: and this process uses the question to
        // check, each time, that the target is still on top and holds the keyboard before it says yes.
        options.policy = PermissionPolicy(mode: .write)
        let refused = Box<[String]>([])
        let approvals = Box<Int>(0)
        options.approval = { [self] request in
            guard targetIsOnTop(pid: pid), request.spec.name != "type" && request.spec.name != "key" || hasKeyboardFocus else { refused.append(request.spec.name); return false }
            approvals.mutate { $0 += 1 }
            return true
        }
        let agent = Agent(model: try ClaudeCLIModel(taskServer: ClaudeCLIModel.MemoryServer(executable: built, home: dir)), memory: memory,
                          computer: MacComputerController(), confirm: { _ in false }, options: options)
        let tools = Box<[String]>([])
        let result = await agent.run(task: "The screen shows a test page. Read it with screen_text. Click the BETA button (the page prints where each button is), then type the word offload, then reply with the CODE number shown at the top of the page.", maxSteps: 14) { e in
            if case .action(let a) = e { tools.append(a.tool) }
        }
        print("tools used: \(tools.value)\nresult: \(result)")

        XCTAssertTrue(refused.value.isEmpty, "every acting call found the target on top: refused \(refused.value)")
        XCTAssertEqual(result.status, .done, result.summary)
        XCTAssertTrue(result.summary.contains(code), "Claude read the code off the screen: \(result.summary)")
        let betaClicks = clicks().filter { $0["button"] as? String == "BETA" }
        XCTAssertFalse(betaClicks.isEmpty, "the BETA button was clicked: \(clicks().map { $0["button"] ?? "?" })")
        let typed = events().filter { $0["event"] as? String == "key" && ($0["modifiers"] as? [String] ?? []).isEmpty }.compactMap { $0["chars"] as? String }.joined()
        XCTAssertTrue(typed.contains("offload"), "the word was typed: \(typed)")
        XCTAssertGreaterThanOrEqual(approvals.value, 2, "the click and the typing each asked")
        XCTAssertTrue(clicks().allSatisfy { $0["button"] as? String != "background" }, "no stray clicks")
    }

    /// Can Claude *see*? The target hides where its buttons are, so the only way to click "the green button" is to
    /// look at a screenshot, and the colour of GAMMA is not in any text on the screen. Needs the picture to travel
    /// from the tool, through the bridge and `claude`, to the model, and the model's coordinates to be right.
    func testClaudeSeesAScreenshotAndClicksWhatItSees() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFLOAD_LIVE_CLI"] == "1", "set OFFLOAD_LIVE_CLI=1 as well, to call the real claude command")
        let status = await ClaudeCLIModel.authStatus()
        try XCTSkipUnless(status.loggedIn, "claude is not logged in")
        let built = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/offload")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: built.path), "run `swift build` first so .build/debug/offload exists")

        let code = String(Int.random(in: 1000...9999))
        let ready = try launchTarget(code: code, extra: ["--hide-positions"])
        let pid = Int32(ready["pid"] as? Int ?? 0)
        try await Task.sleep(nanoseconds: 700_000_000)
        try guardTarget(pid: pid, "starting")
        let text = try OCR.recognize(imageData: try await MacComputerController().screenshot())
        guard text.contains(code) else { throw StopTest("the target is not what the screenshot shows; Claude was not started") }
        XCTAssertFalse(text.contains("x=330"), "the positions really are hidden from a text reading of the screen")

        let ws = VaultWorkspace(root: dir.appendingPathComponent("vault"))
        let store = try T.store()
        let memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()), workspace: ws)
        var options = AgentOptions()
        options.policy = PermissionPolicy(mode: .write)      // acting calls ask; this process checks the target is on top before saying yes
        let refused = Box<[String]>([])
        options.approval = { [self] request in
            guard targetIsOnTop(pid: pid) else { refused.append(request.spec.name); return false }
            return true
        }
        let agent = Agent(model: try ClaudeCLIModel(taskServer: ClaudeCLIModel.MemoryServer(executable: built, home: dir), taskVision: true), memory: memory,
                          computer: MacComputerController(), confirm: { _ in false }, options: options)
        let tools = Box<[String]>([])
        let result = await agent.run(task: "Take a screenshot with the screenshot tool and look at it. Click the green button. Then reply with the colour of the button labelled GAMMA and the CODE number at the top of the page.", maxSteps: 14) { e in
            if case .action(let a) = e { tools.append(a.tool) }
        }
        print("tools used: \(tools.value)\nresult: \(result)\nclicks: \(clicks().map { ($0["button"] ?? "?", point($0)) })")

        XCTAssertTrue(refused.value.isEmpty, "the target stayed on top: \(refused.value)")
        XCTAssertEqual(result.status, .done, result.summary)
        XCTAssertTrue(tools.value.contains("screenshot"), "it asked to look: \(tools.value)")
        XCTAssertTrue(result.summary.contains(code), "it read the code from the picture: \(result.summary)")
        XCTAssertTrue(result.summary.lowercased().contains("orange"), "it saw that GAMMA is orange, which no text on the screen says: \(result.summary)")
        let hits = clicks().compactMap { $0["button"] as? String }
        XCTAssertTrue(hits.contains("ALPHA"), "it clicked the green button, which it could only find by looking: \(hits)")
        XCTAssertTrue(hits.allSatisfy { $0 == "ALPHA" }, "and nothing else: \(hits)")
    }

    // MARK: Scaling and scrolling

    /// A display bigger than the screenshot limit is captured scaled down, and a click at a pixel of the small picture
    /// has to land where that pixel is on the real screen. This display is smaller than the usual limit, so the limit is
    /// lowered to force the scaled-down path on the real screen with real events.
    func testClicksFromAScaledDownScreenshotLandWhereThePixelsPoint() async throws {
        let ready = try launchTarget(code: String(Int.random(in: 1000...9999)))
        let pid = Int32(ready["pid"] as? Int ?? 0)
        let screen = ready["screen"] as? [Double] ?? [0, 0]
        let buttons = ready["buttons"] as? [String: [Double]] ?? [:]
        try await Task.sleep(nanoseconds: 700_000_000)
        try guardTarget(pid: pid, "the first screenshot")
        let code = ready["code"] as? String ?? ""
        let seen = try OCR.recognize(imageData: try await MacComputerController().screenshot())
        guard seen.contains(code) else { throw StopTest("the target is not what the screenshot shows; nothing was clicked") }

        for longEdge in [CGFloat(1568), 1000, 756, 504] {
            let computer = MacComputerController(maxLongEdge: longEdge)
            let shot = try await computer.screenshot()
            guard let source = CGImageSourceCreateWithData(shot as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw StopTest("no image") }
            let k = min(1, Double(longEdge) / max(screen[0], screen[1]))
            XCTAssertEqual(Double(image.width), (screen[0] * k).rounded(.down), accuracy: 1, "picture width at a \(longEdge)-pixel limit")
            XCTAssertEqual(Double(image.height), (screen[1] * k).rounded(.down), accuracy: 1, "picture height")
            let sx = screen[0] / Double(image.width), sy = screen[1] / Double(image.height)
            print("limit \(Int(longEdge)): picture \(image.width)x\(image.height), \(sx) x \(sy) points per pixel")
            for name in ["ALPHA", "GAMMA"] {
                guard let centre = buttons[name] else { continue }
                try guardTarget(pid: pid, "clicking \(name) at limit \(Int(longEdge))")
                let before = clicks().count
                try await computer.click(x: Int((centre[0] / sx).rounded()), y: Int((centre[1] / sy).rounded()), double: false)
                try await Task.sleep(nanoseconds: 250_000_000)
                let now = clicks()
                XCTAssertEqual(now.count, before + 1, "one click on \(name) at limit \(Int(longEdge))")
                guard let last = now.last, now.count > before else { continue }
                XCTAssertEqual(last["button"] as? String, name, "limit \(Int(longEdge)): hit \(name)")
                let p = point(last)
                // One picture pixel of rounding is the best a click can do.
                XCTAssertEqual(p.x, centre[0], accuracy: sx + 1, "limit \(Int(longEdge)) \(name): x")
                XCTAssertEqual(p.y, centre[1], accuracy: sy + 1, "limit \(Int(longEdge)) \(name): y")
            }
        }
    }

    /// The accessibility path on a real window: the real controls are listed and acted on by id, with no mouse and no
    /// screenshot, and the controls that are only drawn are not listed, which is when the tools fall back to a screenshot.
    func testTheTreeListsRealControlsAndActsOnThem() async throws {
        let code = String(Int.random(in: 1000...9999))
        let ready = try launchTarget(code: code)
        let pid = Int32(ready["pid"] as? Int ?? 0)
        let computer = MacComputerController()
        try await Task.sleep(nanoseconds: 700_000_000)
        try guardTarget(pid: pid, "the first screenshot")
        guard try OCR.recognize(imageData: try await computer.screenshot()).contains(code) else { throw StopTest("the target is not what the screenshot shows; nothing was done") }

        let started = Date()
        var tree = try await computer.uiSnapshot()
        print("read in \(String(format: "%.2f", Date().timeIntervalSince(started))) s:\n\(tree.rendered)")
        guard let delta = tree.elements.first(where: { $0.name == #"button "DELTA""# })?.id,
              let field = tree.elements.first(where: { $0.role == "text field" && $0.label == "NAME" })?.id else {
            throw StopTest("the tree does not list the target's real controls; nothing was done")
        }
        XCTAssertFalse(tree.rendered.contains("ALPHA"), "drawn buttons are invisible to accessibility")
        // Its listed position is where the button really is, in the same pixels a click takes.
        let centre = ready["delta"] as? [Double] ?? [0, 0]
        if let at = tree.element(delta)?.center, let shot = CGImageSourceCreateWithData(try await computer.screenshot() as CFData, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) {
            let k = Double(shot.width) / (ready["screen"] as? [Double] ?? [1])[0]
            XCTAssertEqual(Double(at.x), centre[0] * k, accuracy: 2); XCTAssertEqual(Double(at.y), centre[1] * k, accuracy: 2)
        }

        try guardTarget(pid: pid, "setting the field")
        let set = try await computer.setValue(element: field, to: "offload 你好")
        tree = try await computer.uiSnapshot()
        XCTAssertEqual(tree.elements.first { $0.label == "NAME" || $0.value == "offload 你好" }?.value, "offload 你好", "set_value: \(set)")

        try guardTarget(pid: pid, "pressing DELTA")
        let pressed = try await computer.press(element: tree.elements.first { $0.name == #"button "DELTA""# }!.id!)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(pressed.hasPrefix("pressed"), pressed)
        XCTAssertEqual(events().last { $0["event"] as? String == "delta" }?["field"] as? String, "offload 你好", "the button's action ran, and saw the field's new text")
        XCTAssertTrue(clicks().isEmpty, "no mouse was used")

        try guardTarget(pid: pid, keys: true, "focusing the field")
        let focused = try await computer.press(element: tree.elements.first { $0.value == "offload 你好" }!.id!)
        XCTAssertTrue(focused.hasPrefix("focused"), focused)
        let after = try await computer.uiSnapshot()
        XCTAssertEqual(after.elements.first { $0.role == "text field" }?.focused, true)
    }

    /// The tool says "negative scrolls down". In a real scroll view: which way does the content go for each sign, on each axis?
    func testScrollDirectionInARealScrollView() async throws {
        let ready = try launchTarget(code: String(Int.random(in: 1000...9999)))
        let pid = Int32(ready["pid"] as? Int ?? 0)
        let pane = ready["scrollBox"] as? [Double] ?? [0, 0]
        let computer = MacComputerController()
        try await Task.sleep(nanoseconds: 700_000_000)
        try guardTarget(pid: pid, "the first screenshot")
        let seen = try OCR.recognize(imageData: try await computer.screenshot())
        guard seen.contains(ready["code"] as? String ?? "?") else { throw StopTest("the target is not what the screenshot shows; nothing was done") }

        func offset() -> (x: Double, y: Double) {
            let last = events().last { $0["event"] as? String == "offset" }
            return (last?["x"] as? Double ?? 0, last?["y"] as? Double ?? 0)
        }
        func rows(in text: String) -> [String] { text.split(separator: "\n").map(String.init).filter { $0.range(of: #"^R\d\d C\d"#, options: .regularExpression) != nil } }

        // The pointer has to be over the scroll view: scrolling goes to the window under it.
        try await computer.click(x: Int(pane[0]), y: Int(pane[1]), double: false)
        func scroll(dx: Int = 0, dy: Int = 0) async throws -> (dx: Double, dy: Double) {
            try guardTarget(pid: pid, "scrolling")
            let before = offset(), seenEvents = events().count
            try await computer.scroll(dx: dx, dy: dy)
            try await Task.sleep(nanoseconds: 500_000_000)
            let after = offset()
            let received = events().dropFirst(seenEvents).filter { $0["event"] as? String == "scroll" }
            let flags = received.map { $0["invertedFromDevice"] as? Bool ?? false }
            print("scroll(dx: \(dx), dy: \(dy)): the view received \(received.count) event(s) and moved by (\(after.x - before.x), \(after.y - before.y)); flagged inverted-from-device: \(flags)")
            return (after.x - before.x, after.y - before.y)
        }

        let down = try await scroll(dy: -300)
        let shot = try OCR.recognize(imageData: try await computer.screenshot())
        print("after dy -300 the pane reads: \(rows(in: shot).prefix(4))")
        let up = try await scroll(dy: 300)
        let right = try await scroll(dx: -300)
        let left = try await scroll(dx: 300)
        print("macOS natural-scrolling setting: \(UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["com.apple.swipescrolldirection"] ?? "not set (the default, which is on)")")

        // The tool's documentation, as a claim about the content: dy < 0 reveals what is further down.
        XCTAssertGreaterThan(down.dy, 0, "dy -300 moves the view down the content (its offset grows), as the tool's description says")
        XCTAssertLessThan(up.dy, 0, "dy +300 moves it back up")
        XCTAssertEqual(down.dy, -up.dy, accuracy: 1, "equal and opposite")
        XCTAssertEqual(abs(down.dy), 300, accuracy: 30, "300 units move about 300 points")
        XCTAssertEqual(down.dx, 0, accuracy: 1, "a vertical scroll does not move the view sideways")
        // And the horizontal axis, with whatever sign the controller really has.
        // (Without the controller's one-second gap between scrolls this was ignored: the scroll view took the second scroll,
        // half a second after a vertical one, for the same gesture and kept to the vertical axis.)
        XCTAssertGreaterThan(right.dx, 0, "dx -300 moves the view to the right, as the tool's description says")
        XCTAssertEqual(right.dx, -left.dx, accuracy: 1, "equal and opposite")
        XCTAssertEqual(abs(right.dx), 300, accuracy: 30)
        XCTAssertEqual(right.dy, 0, accuracy: 1)
    }
}
