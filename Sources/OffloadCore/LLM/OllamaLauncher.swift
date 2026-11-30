import Foundation

/// Starts Ollama when Offload uses it and nothing answers: Ollama.app, hidden (it lives in the menu bar), or else
/// `ollama serve` for a command-line install. It is never stopped: other apps may use it too. Attempts are shared,
/// and after one fails no other is made for `retryAfter`, so a missing install is not tried on every request.
public actor OllamaLauncher {
    /// The app's; it starts nothing in tests.
    public static let shared = OllamaLauncher(isRunning: { await OllamaClient().version(timeout: 0.5) != nil }, start: startForApp)

    @Sendable private static func startForApp() throws {
        guard NSClassFromString("XCTestCase") == nil else { throw LLMError.unavailable("Ollama is not started from tests") }
        try startInstalled()
    }

    private let isRunning: @Sendable () async -> Bool
    private let start: @Sendable () throws -> Void
    private let wait: TimeInterval
    private let poll: TimeInterval
    private let retryAfter: TimeInterval
    private var attempt: Task<Bool, Never>?
    private var failedAt: Date?

    /// `wait`: seconds a start may take before it counts as failed. `poll`: seconds between checks meanwhile.
    public init(isRunning: @escaping @Sendable () async -> Bool, start: @escaping @Sendable () throws -> Void,
                wait: TimeInterval = 20, poll: TimeInterval = 0.5, retryAfter: TimeInterval = 60) {
        self.isRunning = isRunning; self.start = start; self.wait = wait; self.poll = poll; self.retryAfter = retryAfter
    }

    /// Whether Ollama answers, starting it first if it does not.
    public func ensureRunning() async -> Bool {
        if await isRunning() { failedAt = nil; return true }
        if let attempt { return await attempt.value }
        if let failedAt, Date().timeIntervalSince(failedAt) < retryAfter { return false }
        let (isRunning, start, wait, poll) = (self.isRunning, self.start, self.wait, self.poll)
        let task = Task<Bool, Never> {
            do { try start() } catch {
                AppLog.shared.warning("could not start Ollama: \(error)")
                return false
            }
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline {
                if await isRunning() { return true }
                try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
            }
            AppLog.shared.warning("started Ollama, but it did not answer within \(Int(wait))s")
            return false
        }
        attempt = task
        let ok = await task.value
        attempt = nil
        failedAt = ok ? nil : Date()
        if ok { AppLog.shared.info("started Ollama") }
        return ok
    }

    /// Starts Ollama in the background, for a request that just found it not running; that request does not wait.
    public nonisolated func startInBackground() {
        Task { _ = await self.ensureRunning() }
    }

    // MARK: - The install

    static let appPaths = ["/Applications/Ollama.app", NSHomeDirectory() + "/Applications/Ollama.app"]
    static let commandPaths = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"]

    /// Ollama.app, if it is installed.
    public static var installedApp: URL? {
        appPaths.first { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// The `ollama` command, if one is installed (Ollama.app links one into /usr/local/bin).
    static var installedCommand: URL? {
        commandPaths.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    public static var isInstalled: Bool { installedApp != nil || installedCommand != nil }

    /// Opens Ollama.app without bringing it forward (`open -g -j`), or runs `ollama serve` with its output dropped.
    @Sendable static func startInstalled() throws {
        let p = Process()
        if let app = installedApp {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-g", "-j", app.path]
        } else if let command = installedCommand {
            p.executableURL = command
            p.arguments = ["serve"]
        } else {
            throw LLMError.unavailable("Ollama is not installed")
        }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
}

/// A model on Ollama that starts Ollama when it cannot be reached. The request that found it down still fails, for
/// its caller to fall back, so nothing waits on the start; the next request finds it running.
struct OllamaStartingModel: LanguageModel {
    let inner: LanguageModel
    let launcher: OllamaLauncher

    var name: String { inner.name }
    var capabilities: ModelCapabilities { inner.capabilities }

    func complete(_ request: CompletionRequest) async throws -> String {
        try await starting { try await inner.complete(request) }
    }
    func completeWithTools(_ request: CompletionRequest, tools: [ToolSpec]) async throws -> ModelReply {
        try await starting { try await inner.completeWithTools(request, tools: tools) }
    }
    func runTask(_ task: DelegatedTask) async throws -> String {
        try await starting { try await inner.runTask(task) }
    }

    private func starting<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch {
            if LLMError.isUnreachable(error) { launcher.startInBackground() }
            throw error
        }
    }
}

/// An embedder on Ollama that starts Ollama when it cannot be reached, like `OllamaStartingModel`.
struct OllamaStartingEmbedder: Embedder {
    let inner: Embedder
    let launcher: OllamaLauncher

    var name: String { inner.name }

    func embed(_ texts: [String]) async throws -> [EmbeddedVector?] {
        do { return try await inner.embed(texts) } catch {
            if LLMError.isUnreachable(error) { launcher.startInBackground() }
            throw error
        }
    }
}
