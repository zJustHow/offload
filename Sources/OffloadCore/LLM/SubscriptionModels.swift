import Foundation

/// Uses the user's Claude subscription via the `claude` CLI (no API key). Each call is a one-shot `claude -p` run in an
/// empty directory, with no built-in tools (`--tools ""`) or unlisted MCP servers, so injected instructions have
/// nothing to act with; no saved session; and API-key variables removed so the subscription is billed. Hosted.
///
/// A request with `lookups` and a `MemoryServer` may call exactly the read-only `MCPServer.toolNames`, whose output
/// the server redacts. In the app, `ToolingModel` wraps this model and sends requests as tasks (`runTask`) with
/// read-only assistant tools; `complete` serves callers that want no tools.
public struct ClaudeCLIModel: LanguageModel {
    public let name: String
    public let capabilities: ModelCapabilities
    let executable: URL
    let model: String?
    let timeout: TimeInterval
    let memoryServer: MemoryServer?
    /// Non-nil when the model may run whole tasks through the app's tools (`runTask`).
    let taskServer: MemoryServer?

    /// How to launch `offload mcp` for the CLI: the `offload` executable and the data folder it reads.
    public struct MemoryServer: Sendable, Equatable {
        public var executable: URL
        public var home: URL
        public init(executable: URL, home: URL) { self.executable = executable; self.home = home }

        /// The server's name in the CLI's MCP configuration; the CLI prefixes tool names with it.
        static let serverName = "offload"

        /// The only tools the CLI may call: the server's read-only tools, in the CLI's `mcp__<server>__<tool>` form.
        var allowedTools: [String] { MCPServer.toolNames.map { "mcp__\(Self.serverName)__\($0)" } }

        /// MCP configuration connecting the CLI to a `ToolHost` via `offload mcp --host`; the token goes in the env.
        func bridgeConfiguration(_ endpoint: ToolHost.Endpoint) -> String {
            let server: JSONValue = ["command": .string(executable.path), "args": ["mcp", "--host", .string(endpoint.socketPath)], "env": ["OFFLOAD_HOST_TOKEN": .string(endpoint.token)]]
            return JSONValue.object(["mcpServers": .object([Self.serverName: server])]).jsonText
        }

        /// MCP configuration for the standalone read-only server, as JSON text for `--mcp-config`.
        var configuration: String {
            let server: JSONValue = ["command": .string(executable.path), "args": ["mcp"], "env": ["OFFLOAD_HOME": .string(home.path)]]
            return JSONValue.object(["mcpServers": .object([Self.serverName: server])]).jsonText
        }

        /// Finds `offload`: this process if it is the CLI, the copy beside the app's executable, or one on `PATH`.
        public static func locate(home: URL) -> MemoryServer? {
            var candidates: [URL] = []
            if let exe = Bundle.main.executableURL {
                if exe.lastPathComponent == "offload" { candidates.append(exe) }
                candidates.append(exe.deletingLastPathComponent().appendingPathComponent("offload"))
            }
            if let found = Subprocess.locate("offload") { candidates.append(found) }
            return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }.map { MemoryServer(executable: $0, home: home) }
        }
    }

    public init(executable: URL? = nil, model: String? = nil, timeout: TimeInterval = 300, contextChars: Int = 500_000, memoryServer: MemoryServer? = nil, taskServer: MemoryServer? = nil, taskVision: Bool = false) throws {
        guard let exe = executable ?? Subprocess.locate("claude"), FileManager.default.isExecutableFile(atPath: exe.path) else {
            throw LLMError.unavailable("the `claude` command was not found. Install Claude Code and run `claude auth login`.")
        }
        self.executable = exe; self.model = model; self.timeout = timeout; self.memoryServer = memoryServer; self.taskServer = taskServer
        self.name = "claude-cli" + (model.map { ":\($0)" } ?? "")
        self.capabilities = ModelCapabilities(vision: false, contextChars: contextChars, isLocal: false, canLookUp: memoryServer != nil, runsOwnLoop: taskServer != nil, taskVision: taskServer != nil && taskVision)
    }

    static func arguments(system: String?, model: String?, memoryServer: MemoryServer? = nil) -> [String] {
        var args = ["-p", "--output-format", "json", "--tools", "", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", ""]
        if let memoryServer { args += ["--mcp-config", memoryServer.configuration, "--allowedTools", memoryServer.allowedTools.joined(separator: ",")] }
        if let model, !model.isEmpty { args += ["--model", model] }
        if let system, !system.isEmpty { args += ["--system-prompt", system] }
        return args
    }

    /// Arguments for a delegated task: the same containment, with the bridge as the only MCP server and only
    /// `task.tools` allowed. `configFile` (0600, in a 0700 folder) holds the token, since `ps` exposes command lines.
    /// Output is stream-json, one event per line, so each turn is seen as it starts (`TurnTracker`). `withImages`
    /// makes the input stream-json too, the only way `claude -p` accepts images. `--max-turns` (not in `claude
    /// --help`, but accepted: "Maximum number of agentic turns (API round-trips)") is the backstop for `task.maxTurns`.
    static func taskArguments(_ task: DelegatedTask, model: String?, configFile: URL, withImages: Bool = false) -> [String] {
        var args = ["-p"] + (withImages ? ["--input-format", "stream-json"] : []) + ["--output-format", "stream-json", "--verbose"]
        args += ["--tools", "", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", ""]
        args += ["--mcp-config", configFile.path, "--allowedTools", task.tools.map { "mcp__\(MemoryServer.serverName)__\($0)" }.joined(separator: ",")]
        if let turns = task.maxTurns { args += ["--max-turns", String(max(1, turns))] }
        if let model, !model.isEmpty { args += ["--model", model] }
        if !task.system.isEmpty { args += ["--system-prompt", task.system] }
        return args
    }

    static func environment(from base: [String: String]) -> [String: String] {
        var env = base
        for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX"] { env.removeValue(forKey: key) }
        return env
    }

    public func complete(_ request: CompletionRequest) async throws -> String {
        let (system, prompt) = request.messages.flattened
        let scratch = try Subprocess.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let result = try await Subprocess.runUntilCancelled(
            executable: executable, arguments: Self.arguments(system: system, model: model, memoryServer: request.lookups ? memoryServer : nil), stdin: Data(prompt.utf8),
            workingDirectory: scratch, environment: Self.environment(from: ProcessInfo.processInfo.environment), timeout: timeout)
        return try Self.parse(result)
    }

    public func runTask(_ task: DelegatedTask) async throws -> String {
        guard let helper = taskServer else { throw LLMError.unavailable("this Claude model was not set up to carry out tasks (the `offload` program was not found)") }
        let scratch = try Subprocess.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let configFile = scratch.appendingPathComponent("mcp.json")
        try Data(helper.bridgeConfiguration(task.endpoint).utf8).write(to: configFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFile.path)
        let sendsImages = capabilities.taskVision && !task.images.isEmpty
        let turns = task.onTurn.map(TurnTracker.init)
        let result = try await Subprocess.runUntilCancelled(
            executable: executable, arguments: Self.taskArguments(task, model: model, configFile: configFile, withImages: sendsImages),
            stdin: sendsImages ? Self.streamInput(task) : Data(task.task.utf8), workingDirectory: scratch,
            environment: Self.environment(from: ProcessInfo.processInfo.environment), timeout: task.timeout,
            onStdoutLine: turns.map { t in { t.see($0) } })
        return try Self.parse(result)
    }

    /// Counts a stream-json run's turns as they start: each assistant message (one API response, which the CLI may
    /// split over several lines, one per content block) has its own `message.id`.
    final class TurnTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = Set<String>()
        private let onTurn: @Sendable (Int) -> Void
        init(_ onTurn: @escaping @Sendable (Int) -> Void) { self.onTurn = onTurn }

        func see(_ line: String) {
            // Cheap test first: tool results can be long lines. Inside a JSON string the quotes would be escaped.
            guard line.contains(#""type":"assistant""#), let obj = JSONExtract.firstObject(in: line), obj["type"] as? String == "assistant",
                  let id = (obj["message"] as? [String: Any])?["id"] as? String else { return }
            lock.lock(); let isNew = seen.insert(id).inserted; let n = seen.count; lock.unlock()
            if isNew { onTurn(n) }
        }
    }

    /// Encodes the task and its images as one newline-terminated stream-json user message.
    static func streamInput(_ task: DelegatedTask) -> Data {
        var content = task.images.map(AnthropicModel.imageBlock)
        content.append(["type": "text", "text": task.task])
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        var line = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        line.append(0x0A)
        return line
    }

    static func parse(_ r: ProcessResult) throws -> String {
        if r.timedOut { throw LLMError.unavailable("claude timed out") }
        // Failures also arrive as a JSON result; prefer it over stderr. `stream-json` emits one object per line. A run
        // stopped by `--max-turns` ends with a result that has no `result` text, only its subtype and `errors`.
        let hasResult: ([String: Any]?) -> Bool = { $0?["result"] is String || $0?["type"] as? String == "result" }
        let whole = JSONExtract.firstObject(in: r.stdoutText)
        let found = hasResult(whole) ? whole
            : r.stdoutText.split(separator: "\n").reversed().lazy.map { JSONExtract.firstObject(in: String($0)) }.first(where: hasResult) ?? nil
        if let obj = found {
            if obj["subtype"] as? String == "error_max_turns" { throw LLMError.turnLimit }
            if let text = obj["result"] as? String {
                if (obj["is_error"] as? Bool) == true { throw LLMError.badResponse(describeFailure(text)) }
                return text
            }
            if (obj["is_error"] as? Bool) == true {
                let errors = (obj["errors"] as? [String] ?? []).joined(separator: "; ")
                throw LLMError.badResponse(describeFailure(errors.isEmpty ? "claude failed (\(obj["subtype"] as? String ?? "no detail"))" : errors))
            }
        }
        let detail = r.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.status != 0 { throw LLMError.unavailable("claude exited with status \(r.status)" + (detail.isEmpty ? "" : ": \(detail.prefix(300))")) }
        throw LLMError.badResponse("claude returned no result")
    }

    static func describeFailure(_ text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("usage limit") || lower.contains("rate limit") { return "Claude usage limit reached: \(text)" }
        if lower.contains("not logged in") || lower.contains("login") { return "Claude is not logged in. Run `claude auth login`. (\(text))" }
        return text
    }

    /// Returns the CLI's login state via `claude auth status`, without spending a request.
    public static func authStatus(executable: URL? = nil) async -> (loggedIn: Bool, method: String?, detail: String) {
        guard let exe = executable ?? Subprocess.locate("claude") else { return (false, nil, "`claude` is not installed") }
        guard let r = try? await Subprocess.run(executable: exe, arguments: ["auth", "status"], timeout: 20),
            let obj = JSONExtract.firstObject(in: r.stdoutText)
        else { return (false, nil, "could not read `claude auth status`") }
        let ok = obj["loggedIn"] as? Bool ?? false
        return (ok, obj["authMethod"] as? String, ok ? "logged in" : "not logged in; run `claude auth login`")
    }
}

/// Uses the user's ChatGPT subscription through the `codex` CLI (`codex login`).
///
/// Unverified against the real tool (flags follow the documented `exec` interface; tests use a stand-in). Codex cannot
/// disable its shell, so containment is a read-only sandbox in an empty directory; prefer Claude for untrusted text.
public struct CodexCLIModel: LanguageModel {
    public let name: String
    public let capabilities: ModelCapabilities
    let executable: URL
    let model: String?
    let timeout: TimeInterval

    public init(executable: URL? = nil, model: String? = nil, timeout: TimeInterval = 300, contextChars: Int = 200_000) throws {
        guard let exe = executable ?? Subprocess.locate("codex"), FileManager.default.isExecutableFile(atPath: exe.path) else {
            throw LLMError.unavailable("the `codex` command was not found. Install the Codex CLI and run `codex login`.")
        }
        self.executable = exe; self.model = model; self.timeout = timeout
        self.name = "codex-cli" + (model.map { ":\($0)" } ?? "")
        // Codex accepts images via `-i`.
        self.capabilities = ModelCapabilities(vision: true, contextChars: contextChars, isLocal: false)
    }

    static func arguments(model: String?, outputFile: URL, images: [URL]) -> [String] {
        var args = ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "-o", outputFile.path]
        if let model, !model.isEmpty { args += ["-m", model] }
        for i in images { args += ["-i", i.path] }
        args.append("-")   // Read the prompt from stdin.
        return args
    }

    static func environment(from base: [String: String]) -> [String: String] {
        var env = base
        env.removeValue(forKey: "OPENAI_API_KEY")   // Use the ChatGPT login, not a metered key.
        return env
    }

    public func complete(_ request: CompletionRequest) async throws -> String {
        let (system, prompt) = request.messages.flattened
        let full = (system.map { "[Instructions]\n\($0)\n\n[Request]\n" } ?? "") + prompt
        let scratch = try Subprocess.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        var imageURLs: [URL] = []
        if capabilities.vision {
            for (i, data) in request.messages.flatMap(\.images).enumerated() {
                let url = scratch.appendingPathComponent("image\(i).\(data.starts(with: [0x89, 0x50]) ? "png" : "jpg")")
                try data.write(to: url); imageURLs.append(url)
            }
        }
        let out = scratch.appendingPathComponent("last-message.txt")
        let r = try await Subprocess.runUntilCancelled(
            executable: executable, arguments: Self.arguments(model: model, outputFile: out, images: imageURLs), stdin: Data(full.utf8),
            workingDirectory: scratch, environment: Self.environment(from: ProcessInfo.processInfo.environment), timeout: timeout)
        if r.timedOut { throw LLMError.unavailable("codex timed out") }
        if let text = try? String(contentsOf: out, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let detail = (r.stderrText.isEmpty ? r.stdoutText : r.stderrText).trimmingCharacters(in: .whitespacesAndNewlines)
        if r.status != 0 {
            let lower = detail.lowercased()
            if lower.contains("login") || lower.contains("not authenticated") || lower.contains("sign in") { throw LLMError.unavailable("Codex is not logged in. Run `codex login`.") }
            throw LLMError.unavailable("codex exited with status \(r.status): \(detail.prefix(300))")
        }
        throw LLMError.badResponse("codex produced no final message")
    }

    public static func loginStatus(executable: URL? = nil) async -> (loggedIn: Bool, detail: String) {
        guard let exe = executable ?? Subprocess.locate("codex") else { return (false, "`codex` is not installed") }
        guard let r = try? await Subprocess.run(executable: exe, arguments: ["login", "status"], timeout: 20) else { return (false, "could not run `codex login status`") }
        let text = (r.stdoutText + r.stderrText).trimmingCharacters(in: .whitespacesAndNewlines)
        return (r.status == 0, text.isEmpty ? (r.status == 0 ? "logged in" : "not logged in") : String(text.prefix(120)))
    }
}
