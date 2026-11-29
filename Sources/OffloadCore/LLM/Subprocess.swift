import Foundation

/// Exit status and captured output of a finished subprocess.
public struct ProcessResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool
    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// Stops a process started by `Subprocess.run`. A cancel issued before the process is attached applies on attach.
public final class ProcessCanceller: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    public init() {}

    func attach(_ p: Process) {
        lock.lock(); process = p; let already = cancelled; lock.unlock()
        if already { cancel() }
    }

    /// Sends SIGTERM, then SIGKILL if the process is still running two seconds later.
    public func cancel() {
        lock.lock(); cancelled = true; let p = process; lock.unlock()
        guard let p else { return }
        p.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }
}

/// Runs an executable without a shell, so prompt or path text is never interpreted as a command. Drains stdout and
/// stderr concurrently so the child cannot deadlock on a full pipe.
public enum Subprocess {
    public static func run(
        executable: URL, arguments: [String], stdin: Data? = nil, workingDirectory: URL? = nil,
        environment: [String: String]? = nil, timeout: TimeInterval = 300, canceller: ProcessCanceller? = nil
    ) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = executable
                p.arguments = arguments
                if let workingDirectory { p.currentDirectoryURL = workingDirectory }
                if let environment { p.environment = environment }
                let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
                p.standardOutput = outPipe; p.standardError = errPipe; p.standardInput = inPipe
                do { try p.run() } catch { cont.resume(throwing: error); return }
                canceller?.attach(p)

                var out = Data(), err = Data()
                let group = DispatchGroup()
                group.enter(); DispatchQueue.global().async { out = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                group.enter(); DispatchQueue.global().async { err = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                DispatchQueue.global().async {
                    if let stdin { try? inPipe.fileHandleForWriting.write(contentsOf: stdin) }
                    try? inPipe.fileHandleForWriting.close()
                }

                let timedOut = Flag()
                let killer = DispatchWorkItem {
                    timedOut.set()
                    p.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                p.waitUntilExit()
                killer.cancel()
                group.wait()
                cont.resume(returning: ProcessResult(status: p.terminationStatus, stdout: out, stderr: err, timedOut: timedOut.isSet))
            }
        }
    }

    /// Like `run`, but terminates the process if the awaiting task is cancelled, so a model CLI does not keep spending
    /// the user's subscription on an abandoned request. Throws `LLMError.cancelled` in that case.
    public static func runUntilCancelled(
        executable: URL, arguments: [String], stdin: Data? = nil, workingDirectory: URL? = nil,
        environment: [String: String]? = nil, timeout: TimeInterval = 300
    ) async throws -> ProcessResult {
        let canceller = ProcessCanceller()
        let result = try await withTaskCancellationHandler {
            try await run(executable: executable, arguments: arguments, stdin: stdin, workingDirectory: workingDirectory,
                          environment: environment, timeout: timeout, canceller: canceller)
        } onCancel: { canceller.cancel() }
        if Task.isCancelled { throw LLMError.cancelled }
        return result
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        func set() { lock.lock(); v = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
    }

    /// Finds an executable in `PATH`, then common install locations, then `extraDirectories`.
    public static func locate(_ name: String, extraDirectories: [String] = []) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.npm-global/bin", "\(home)/.claude/local", "\(home)/.bun/bin"] + extraDirectories
        for d in dirs {
            let path = d + "/" + name
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// Creates a private (0700), empty working directory for one call, so the tool starts with nothing to read.
    static func makeScratchDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("offload-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }
}
