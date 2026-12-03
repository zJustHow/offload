import XCTest
@testable import OffloadCore

/// Cancelling a model call stops it: the recognizer returns at once and a subscription model's process is killed.
final class StopTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// A stand-in `claude` that writes its pid, then sleeps 60 s.
    func stuckCLI() throws -> (url: URL, pidFile: URL) {
        let pidFile = dir.appendingPathComponent("pid")
        let url = dir.appendingPathComponent("claude")
        try "#!/bin/bash\necho $$ > '\(pidFile.path)'\nexec sleep 60\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (url, pidFile)
    }

    func waitForPID(_ file: URL) async throws -> pid_t {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: file, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw XCTSkip("the stand-in program did not start")
    }

    func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    func eventually(within seconds: Double, _ condition: @escaping () -> Bool) async throws -> Bool {
        for _ in 0..<Int(seconds * 20) {
            if condition() { return true }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    /// A model (hosted unless `local`) whose calls never finish in time; `sawCancel` records that a call was cancelled.
    struct Stuck: LanguageModel {
        var sawCancel: Box<Bool>?
        var local = false
        var name: String { "stuck" }
        var capabilities: ModelCapabilities { ModelCapabilities(contextChars: 40_000, isLocal: local) }
        func complete(_ request: CompletionRequest) async throws -> String {
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { sawCancel?.mutate { $0 = true }; throw error }
            return #"{"help":false}"#
        }
    }

    func testCancellingAClaudeRequestEndsTheProgram() async throws {
        let (url, pidFile) = try stuckCLI()
        let model = try ClaudeCLIModel(executable: url, timeout: 60)
        let started = Date()
        let call = Task { try await model.complete(system: "s", user: "u") }
        let pid = try await waitForPID(pidFile)
        XCTAssertTrue(isRunning(pid))
        call.cancel()
        do { _ = try await call.value; XCTFail("a stopped request has no answer") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "it does not wait for the program to finish")
        let gone = try await eventually(within: 3) { !self.isRunning(pid) }
        XCTAssertTrue(gone, "the program was ended")
    }

    func testStoppingASuggestionCancelsTheModelCallAtOnce() async throws {
        let sawCancel = Box<Bool>(false)
        let engine = TaskPredictionEngine(store: try KnowledgeStore(db: .inMemory()), model: Stuck(sawCancel: sawCancel, local: true))
        let snapshot = TaskContextCapture.snapshot(of: NotificationEvent(app: "com.test.chat", title: "Jake", body: "who teaches HUMA?"))
        let started = Date()
        let call = Task { try await engine.suggest(for: snapshot, useHistory: false) }
        try await Task.sleep(nanoseconds: 200_000_000)
        call.cancel()
        do { _ = try await call.value; XCTFail("a stopped suggestion has no answer") } catch {
            XCTAssertTrue(error is CancellationError, "stopped, not timed out: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "it does not wait out the model's time limit")
        let cancelled = try await eventually(within: 2) { sawCancel.value }
        XCTAssertTrue(cancelled, "the model call itself was cancelled")
    }
}
