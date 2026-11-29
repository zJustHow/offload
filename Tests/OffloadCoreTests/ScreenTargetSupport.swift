import AppKit
import XCTest
@testable import OffloadCore

/// Shared by the live tests that drive `offload-target` on the real screen: launching it, reading its event log, and
/// the checks that stop a test before anything could land in another window. Has no tests of its own.
class ScreenTargetTestCase: XCTestCase {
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

    /// Starts the target and returns its `ready` event. `timeout` is how long it stays up before quitting on its own.
    func launchTarget(code: String, extra: [String] = [], timeout: Int = 60) throws -> [String: Any] {
        let exe = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/offload-target")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: exe.path), "run `swift build` first so .build/debug/offload-target exists")
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--log", logURL.path, "--code", code, "--timeout", String(timeout)] + extra
        try p.run()
        process = p
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let ready = events().first(where: { $0["event"] as? String == "ready" }) { return ready }
            if let error = events().first(where: { $0["event"] as? String == "error" }) { throw StopTest("the target failed: \(error["message"] ?? "?")") }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw XCTSkip("the target window did not come up")
    }

    func events() -> [[String: Any]] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    /// Whether the topmost on-screen window belongs to `pid` and covers the display.
    func targetIsOnTop(pid: Int32) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        // Listed front to back; skip the Window Server layers (menu bar, cursor) above ordinary windows.
        guard let top = list.first(where: { ($0[kCGWindowOwnerName as String] as? String) != "Window Server" }) else { return false }
        guard (top[kCGWindowOwnerPID as String] as? Int32) == pid, let b = top[kCGWindowBounds as String] as? [String: Any] else { return false }
        let w = (b["Width"] as? Double) ?? 0, h = (b["Height"] as? Double) ?? 0
        let screen = NSScreen.main!.frame
        return w >= screen.width - 1 && h >= screen.height - 1
    }

    /// The on-screen windows in front of the target's, front to back, leaving out the Window Server's own layers; nil
    /// when the target's window is not on screen covering the display. Bounds are in screen points, top-left origin.
    func windowsInFront(of pid: Int32) -> [(owner: String, layer: Int, bounds: CGRect)]? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let screen = NSScreen.main!.frame
        var above: [(owner: String, layer: Int, bounds: CGRect)] = []
        for w in list {
            let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let rect = CGRect(x: b["X"] as? Double ?? 0, y: b["Y"] as? Double ?? 0, width: b["Width"] as? Double ?? 0, height: b["Height"] as? Double ?? 0)
            if (w[kCGWindowOwnerPID as String] as? Int32) == pid, rect.width >= screen.width - 1, rect.height >= screen.height - 1 { return above }
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            if owner != "Window Server" { above.append((owner, w[kCGWindowLayer as String] as? Int ?? 0, rect)) }
        }
        return nil
    }

    var hasKeyboardFocus: Bool { (events().last { $0["event"] as? String == "focus" }?["key"] as? Bool) == true }

    func guardTarget(pid: Int32, keys: Bool = false, _ what: String) throws {
        guard targetIsOnTop(pid: pid) else {
            let over = windowsInFront(of: pid).map { $0.map { "\($0.owner) (layer \($0.layer)) at \($0.bounds)" }.description } ?? "the target is not on screen"
            throw StopTest("the target is not the topmost window before \(what) (in front of it: \(over)); stopping so nothing lands elsewhere")
        }
        if keys, !hasKeyboardFocus { throw StopTest("the target does not have keyboard focus before \(what); stopping so no key goes to another app") }
    }
    struct StopTest: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    func clicks() -> [[String: Any]] { events().filter { $0["event"] as? String == "click" } }
    func point(_ e: [String: Any]) -> (x: Double, y: Double) { let p = e["point"] as? [Double] ?? [-1, -1]; return (p[0], p[1]) }

    // MARK: Claude

    /// The real `claude` command as a task runner whose tool calls come back through Offload's tool host. Skips
    /// unless OFFLOAD_LIVE_CLI=1, `claude` is logged in, and `offload` is built.
    func claudeModel(taskVision: Bool = false) async throws -> ClaudeCLIModel {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFLOAD_LIVE_CLI"] == "1", "set OFFLOAD_LIVE_CLI=1 as well, to call the real claude command")
        let status = await ClaudeCLIModel.authStatus()
        try XCTSkipUnless(status.loggedIn, "claude is not logged in")
        let built = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/offload")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: built.path), "run `swift build` first so .build/debug/offload exists")
        return try ClaudeCLIModel(taskServer: ClaudeCLIModel.MemoryServer(executable: built, home: dir), taskVision: taskVision)
    }
}

/// Refuses a tool call before permissions are even consulted, with `check`'s reason; used to keep a live run on the
/// target without changing the permission policy under test.
struct GuardHook: ToolHook {
    let check: @Sendable (ToolCall, ToolSpec) -> String?
    func preToolUse(_ call: ToolCall, spec: ToolSpec) async -> PreToolResult {
        guard let problem = check(call, spec) else { return .proceed }
        return PreToolResult(override: .deny, reason: problem)
    }
}
