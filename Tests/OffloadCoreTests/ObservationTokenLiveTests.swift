import AppKit
import XCTest
@testable import OffloadCore

/// Measures, per look at the screen, how many tokens the accessibility tree (`ui_tree`) costs against a screenshot
/// (`screenshot`) and OCR text (`screen_text`), on real windows read by the real tools: `offload-target`'s mock web
/// pages, its drawn window (two real controls beside buttons it draws itself, which the tree cannot list), and any
/// apps named in OFFLOAD_TOKEN_APPS. Nothing is clicked or typed; the only action is pressing the form page's own
/// "Got it", to read the form behind its welcome dialog. Opt-in:
///
///     swift build && OFFLOAD_LIVE_SCREEN=1 swift test --filter ObservationTokenLiveTests
///
/// Counts are always estimated offline (`ObservationTokens`). Exact counts need a real model:
/// - OFFLOAD_LIVE_CLI=1: Claude through the `claude` command (your subscription), model from OFFLOAD_TOKEN_MODEL or the CLI's.
/// - OFFLOAD_LIVE_OLLAMA=qwen3.5:4b: a vision model served by Ollama on this Mac.
///
/// OFFLOAD_TOKEN_APPS="Calculator,Font Book" also opens those apps (quitting the ones it started) and reads their front
/// window. What leaves the Mac: never a screenshot (a blank stand-in of the same size is counted; the test checks that
/// the price does not depend on what is in it), the mock pages' text, and for apps only their redacted control list.
/// OFFLOAD_TOKEN_REPORT=<file> also writes the tables there.
final class ObservationTokenLiveTests: ScreenTargetTestCase {
    let computer = MacComputerController()
    var memory: MemoryService!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let store = try T.store()
        memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
    }

    func testTreeAgainstScreenshotPerLook() async throws {
        var samples: [WindowSample] = []
        for page in ["form", "compose", "article", nil] { samples += try await captureTarget(page: page) }
        process?.terminate(); process = nil
        let apps = (ProcessInfo.processInfo.environment["OFFLOAD_TOKEN_APPS"] ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for app in apps { if let s = try await captureApp(app) { samples.append(s) } }

        var counters: [TokenCounter] = [EstimateCounter()]
        if let claude = try await ClaudeTokenCounter.make(scratch: dir) { counters.append(claude) }
        if let ollama = try await OllamaTokenCounter.make() { counters.append(ollama) }

        var notes: [String] = []
        let size = try XCTUnwrap(samples.first?.screenshot.imageSize, "the screenshot has a size")
        notes.append("Screenshot: \(Int(size.width))×\(Int(size.height)) px JPEG, \(samples[0].screenshot.image!.count / 1024) KB; \(ObservationTokens.claudeImageTokens(size)) Claude tokens by 28-px patches.")
        var results: [(name: String, values: [TokenCounts])] = []
        for counter in counters {
            if counter.name != "estimate" {
                // A picture's price must depend on its size alone, or a stand-in would not cost what the screenshot does.
                let gray = try await counter.count(Observation(text: "x", image: ObservationTokens.standIn(size)))
                let noise = try await counter.count(Observation(text: "x", image: ObservationTokens.standIn(size, noise: true)))
                let spread = (counter as? ClaudeTokenCounter)?.noise ?? 0
                XCTAssertLessThanOrEqual(abs(gray - noise), spread + 2, "\(counter.name) prices a picture by its size, not its contents")
                notes.append("\(counter.name): a \(Int(size.width))×\(Int(size.height)) picture costs \(gray) tokens flat gray, \(noise) as noise"
                             + (spread > 0 ? "; counts are good to about \(spread) tokens (the CLI's preamble varies)." : "."))
            }
            let values = try await TokenReport.measure(samples, with: counter, parallel: counter is ClaudeTokenCounter ? 4 : 1)
            results.append((counter.name, values))
        }
        // How far the offline estimate is from each exact count, on the text of the trees.
        let usable = samples.indices.filter { samples[$0].treeUsable }
        let chars = usable.map { samples[$0].tree.text.count }.reduce(0, +)
        for (name, values) in results where name != "estimate" {
            let exact = usable.map { values[$0].tree }.reduce(0, +)
            let estimated = usable.map { results[0].values[$0].tree }.reduce(0, +)
            notes.append(String(format: "%@: tree text is %.2f characters per token; the estimate says %d tokens for %d.", name, Double(chars) / Double(max(exact, 1)), estimated, exact))
        }

        let report = notes.map { "- " + $0 }.joined(separator: "\n") + "\n\n" + TokenReport.render(samples, results)
        print("\n" + report)
        // Printed here only; apps' trees leave the Mac redacted, and only when a hosted counter is on.
        for s in samples { print("--- ui_tree on \(s.window):\n\(s.tree.text)\n") }
        if let path = ProcessInfo.processInfo.environment["OFFLOAD_TOKEN_REPORT"] {
            try report.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
        }

        let enough = samples.indices.filter { samples[$0].treeUsable && samples[$0].treeIsEnough }
        for (name, values) in results {
            let tree = enough.map { values[$0].tree }.reduce(0, +), shot = enough.map { values[$0].screenshot }.reduce(0, +)
            XCTAssertLessThan(tree, shot, "\(name): over the windows whose tree is enough, the tree costs less than screenshots")
            for i in samples.indices where !samples[i].treeUsable || !samples[i].treeIsEnough {
                XCTAssertGreaterThanOrEqual(TokenReport.treePath(samples[i], values[i]), values[i].screenshot,
                                            "\(name): where the tree is not enough, starting with it costs at least a screenshot")
            }
        }
    }

    // MARK: Capturing

    /// Reads `window` with the real tools, as an agent with vision would.
    func capture(_ window: String, personal: Bool, treeIsEnough: Bool = true) async throws -> WindowSample {
        let tools = ComputerTools.make(computer: computer, memory: memory, vision: true)
        func run(_ name: String) async throws -> Observation { Observation(try await tools.first { $0.spec.name == name }!.execute([:])) }
        let snapshot = try? await computer.uiSnapshot()
        let tree = try await run("ui_tree")
        return WindowSample(window: window, tree: tree, controls: snapshot?.elements.filter { $0.id != nil }.count ?? 0,
                            treeUsable: tree.image == nil, treeIsEnough: treeIsEnough, screenshot: try await run("screenshot"),
                            ocr: try await run("screen_text"), personal: personal)
    }

    /// Shows a mock page (or, for nil, the drawn window) and reads it once it is in front and the screen shows it. The
    /// form page is read twice: under its welcome dialog, and after its "Got it" is pressed.
    func captureTarget(page: String?) async throws -> [WindowSample] {
        process?.terminate(); process?.waitUntilExit(); process = nil
        logURL = dir.appendingPathComponent("events-\(page ?? "drawn").jsonl")
        let code = String(Int.random(in: 1000...9999))
        let ready = try launchTarget(code: code, extra: page.map { ["--page", $0] } ?? [], timeout: 120)
        let pid = Int32(ready["pid"] as? Int ?? 0)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        func ensureTarget(_ what: String) async throws {
            try guardTarget(pid: pid, what)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw StopTest("the target is not the front app before \(what)") }
        }
        try await ensureTarget("reading it")
        guard try OCR.recognize(imageData: try await computer.screenshot()).contains(code) else { throw StopTest("the screen does not show the target") }

        guard let page else {
            return [try await capture("drawn window (2 real controls, drawn buttons)", personal: false, treeIsEnough: false)]
        }
        let name = page == "form" ? "mock page: form, welcome dialog" : "mock page: \(page)"
        var sample = try await capture(name, personal: false)
        if !sample.treeUsable {
            // WebKit fills its accessibility tree in after the page loads.
            try await Task.sleep(nanoseconds: 1_500_000_000)
            sample = try await capture(name, personal: false)
        }
        guard page == "form" else { return [sample] }
        let tree = try await computer.uiSnapshot()
        let gotIt = try XCTUnwrap(tree.elements.first { $0.id != nil && $0.role == "button" && $0.label.localizedCaseInsensitiveContains("got it") }?.id,
                                  "the welcome dialog has its Got it button")
        try await ensureTarget("pressing Got it")
        _ = try await computer.press(element: gotIt)
        try await Task.sleep(nanoseconds: 800_000_000)
        try await ensureTarget("reading the form")
        return [sample, try await capture("mock page: form", personal: false)]
    }

    /// Opens `app`, reads its front window, and quits it if this test started it. Nil when it did not come to the front.
    func captureApp(_ app: String) async throws -> WindowSample? {
        let wasRunning = NSWorkspace.shared.runningApplications.contains { $0.localizedName == app }
        try await computer.openApp(app)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        guard let front = NSWorkspace.shared.frontmostApplication, front.localizedName == app else {
            print("skipped \(app): it did not come to the front"); return nil
        }
        let sample = try await capture("app: \(app)", personal: true)
        if !wasRunning { front.terminate() }
        return sample
    }
}
