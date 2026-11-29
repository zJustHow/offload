import XCTest
@testable import OffloadCore

/// Stop (cancelling the task that waits on a model) stops the model: the recognizer gives up at once, and the
/// program a subscription model runs is ended, not left working for an answer nobody is waiting for.
final class StopTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// A stand-in `claude` that writes its process id and then waits far longer than any test.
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

    /// Whether `condition` holds within `seconds`, checked every 50 ms.
    func eventually(within seconds: Double, _ condition: @escaping () -> Bool) async throws -> Bool {
        for _ in 0..<Int(seconds * 20) {
            if condition() { return true }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    /// A hosted model whose calls never finish in time; `sawCancel` records that a call was cancelled.
    struct Stuck: LanguageModel {
        var sawCancel: Box<Bool>?
        var name: String { "stuck" }
        var capabilities: ModelCapabilities { ModelCapabilities(contextChars: 40_000, isLocal: false) }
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

    func testStoppingTheRecognizerCancelsTheModelCallAtOnce() async throws {
        let sawCancel = Box<Bool>(false)
        let recognizer = IntentRecognizer(model: Stuck(sawCancel: sawCancel))
        let started = Date()
        let call = Task { try await recognizer.recognize(screen: "Jake: who teaches HUMA?") }
        try await Task.sleep(nanoseconds: 200_000_000)
        call.cancel()
        do { _ = try await call.value; XCTFail("a stopped recognition has no answer") } catch {
            XCTAssertTrue(error is CancellationError, "stopped, not timed out: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "it does not wait out the 45 s limit")
        let cancelled = try await eventually(within: 2) { sawCancel.value }
        XCTAssertTrue(cancelled, "the model call itself was cancelled")
    }

    func testTheTimeLimitStillHolds() async throws {
        let recognizer = IntentRecognizer(model: Stuck())
        recognizer.timeout = 0.2
        do { _ = try await recognizer.recognize(screen: "x"); XCTFail("expected the time limit") } catch {
            XCTAssertFalse(error is CancellationError, "a time limit is not a stop: \(error)")
        }
    }
}
