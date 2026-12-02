import Foundation

// MCP client: lets the assistant use tools from MCP servers the user added: programs on this Mac (stdio,
// newline-delimited JSON-RPC 2.0) and remote servers (Streamable HTTP; see `MCPHTTPTransport`). Everything a server
// returns is untrusted text.

/// How Offload reaches an MCP server.
public enum MCPTransportKind: String, Codable, Sendable, CaseIterable {
    /// A program on this Mac, started as a child process.
    case stdio
    /// A web address speaking Streamable HTTP.
    case http
}

/// A user-configured MCP server.
public struct MCPServerConfig: Codable, Equatable, Sendable {
    public var name: String
    public var transport: MCPTransportKind
    /// stdio: the program and its arguments.
    public var command: String
    public var args: [String]
    /// stdio: extra environment variables. A value `keychain:<account>` is read from the Keychain at launch, so
    /// secrets stay out of the config file.
    public var env: [String: String]
    /// http: the server's address.
    public var url: String?
    /// http: extra request headers; `keychain:<account>` may follow a word ("Bearer keychain:my-token"). An
    /// `Authorization` header here replaces OAuth sign-in.
    public var headers: [String: String]
    /// http: a client ID for servers that do not register apps themselves.
    public var oauth: MCPOAuthSettings?
    public var enabled: Bool
    /// When a required server fails, the assistant is offered no MCP tools at all (see `Runtime.assistantExtras`).
    public var required: Bool
    /// The user vouches that every tool is read-only; otherwise only tools with `readOnlyHint` are.
    public var readOnly: Bool
    /// Redacts identifiers from arguments sent to this server. Defaults to true.
    public var redactArguments: Bool
    public var timeoutSeconds: Double
    /// When set, only these tools (by the server's own names) are offered.
    public var allowedTools: [String]?
    /// Folders the server is told it may work in (`roots/list`); none by default.
    public var roots: [String]
    /// Lets the server ask the assistant model for a completion (`sampling/createMessage`); each request asks the
    /// user first. Off by default.
    public var allowSampling: Bool
    /// Lets the server ask the user for information (`elicitation/create`), shown as questions in the notch.
    public var allowElicitation: Bool

    public init(
        name: String, command: String = "", args: [String] = [], env: [String: String] = [:], enabled: Bool = true,
        required: Bool = false, readOnly: Bool = false, redactArguments: Bool = true, timeoutSeconds: Double = 60, allowedTools: [String]? = nil,
        transport: MCPTransportKind = .stdio, url: String? = nil, headers: [String: String] = [:], oauth: MCPOAuthSettings? = nil,
        roots: [String] = [], allowSampling: Bool = false, allowElicitation: Bool = true
    ) {
        self.name = name; self.command = command; self.args = args; self.env = env; self.enabled = enabled
        self.required = required; self.readOnly = readOnly; self.redactArguments = redactArguments
        self.timeoutSeconds = timeoutSeconds; self.allowedTools = allowedTools
        self.transport = transport; self.url = url; self.headers = headers; self.oauth = oauth
        self.roots = roots; self.allowSampling = allowSampling; self.allowElicitation = allowElicitation
    }

    /// A remote server at `url`.
    public static func remote(name: String, url: String, headers: [String: String] = [:]) -> MCPServerConfig {
        MCPServerConfig(name: name, transport: .http, url: url, headers: headers)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let url = try c.decodeIfPresent(String.self, forKey: .url)
        // Entries from before remote servers have no transport: a URL means Streamable HTTP, otherwise a program.
        // Any kind other than "stdio" ("http", or "sse", a transport no longer supported) is read as Streamable HTTP.
        let kind = try c.decodeIfPresent(String.self, forKey: .transport)
        let transport: MCPTransportKind = kind == "stdio" || (kind == nil && url == nil) ? .stdio : .http
        self.init(
            name: try c.decode(String.self, forKey: .name), command: try c.decodeIfPresent(String.self, forKey: .command) ?? "",
            args: try c.decodeIfPresent([String].self, forKey: .args) ?? [], env: try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:],
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true, required: try c.decodeIfPresent(Bool.self, forKey: .required) ?? false,
            readOnly: try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false, redactArguments: try c.decodeIfPresent(Bool.self, forKey: .redactArguments) ?? true,
            timeoutSeconds: try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? 60, allowedTools: try c.decodeIfPresent([String].self, forKey: .allowedTools),
            transport: transport,
            url: url, headers: try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:],
            oauth: try c.decodeIfPresent(MCPOAuthSettings.self, forKey: .oauth),
            roots: try c.decodeIfPresent([String].self, forKey: .roots) ?? [],
            allowSampling: try c.decodeIfPresent(Bool.self, forKey: .allowSampling) ?? false,
            allowElicitation: try c.decodeIfPresent(Bool.self, forKey: .allowElicitation) ?? true)
    }

    public var isRemote: Bool { transport != .stdio }

    /// What is missing for the entry to be usable, or nil.
    public var problem: String? {
        if MCPNaming.normalize(name).isEmpty { return "it has no name" }
        if isRemote {
            guard let url = URL(string: (url ?? "").trimmingCharacters(in: .whitespaces)), url.host?.isEmpty == false else { return "it has no web address" }
            if !url.isSecureForMCP { return "only https:// addresses can be used, except for servers on this Mac" }
            return nil
        }
        return command.isEmpty ? "it has no command" : nil
    }

    /// The command line or address, for lists.
    public var displayTarget: String {
        isRemote ? (url ?? "") : ([command] + args).map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }

    /// Identifies the launched program or address; entries with the same one are duplicates.
    var signature: String {
        isRemote ? "url\u{1}" + MCPOAuthClient.canonicalResource(URL(string: url ?? "") ?? URL(fileURLWithPath: "/")) : ([command] + args).joined(separator: "\u{1}")
    }
}

/// Names MCP tools `mcp__<server>__<tool>`, so servers cannot collide or impersonate built-in tools.
public enum MCPNaming {
    public static func normalize(_ name: String) -> String {
        String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" })
    }

    /// Returns the qualified name, truncated with a stable hash suffix if longer than the providers' 64-character cap.
    public static func qualified(server: String, tool: String) -> String {
        let full = "mcp__\(normalize(server))__\(normalize(tool))"
        guard full.count > 64 else { return full }
        let hash = String(Hashing.sha256Hex(full).prefix(8))
        return String(full.prefix(55)) + "_" + hash
    }
}

public enum MCPPhase: String, Sendable { case spawn, authorization, initialize, toolDiscovery, resourceDiscovery, ready, invocation, shutdown }

public enum MCPClientError: Error, CustomStringConvertible, Sendable {
    case spawnFailed(String)
    case timeout(method: String, seconds: Double)
    case closed(String)
    case rpc(code: Int, message: String)
    case protocolViolation(String)
    /// A remote server wants the user to sign in (or to grant more access).
    case authorizationRequired(String)
    /// A remote server forgot the session; the connection starts a new one.
    case sessionExpired
    /// A remote server could not be reached, or answered with an HTTP error.
    case unreachable(String)

    public var description: String {
        switch self {
        case .spawnFailed(let m): return "could not start the server: \(m)"
        case .authorizationRequired(let m): return m
        case .sessionExpired: return "the server ended the session"
        case .unreachable(let m): return "could not reach the server: \(m)"
        case .timeout(let method, let s): return "the server did not answer \(method) within \(Int(s)) seconds"
        case .closed(let m): return "the server closed the connection" + (m.isEmpty ? "" : " (\(m))")
        case .rpc(let code, let message): return "the server reported an error (\(code)): \(message)"
        case .protocolViolation(let m): return "unexpected reply from the server: \(m)"
        }
    }
}

// MARK: - Transport

/// A line-based channel to an MCP server: a child process, or an in-process loopback in tests.
protocol MCPTransport: AnyObject, Sendable {
    /// Incoming JSON messages, one per element.
    var incoming: AsyncStream<String> { get }
    func send(_ line: String) throws
    func close()
    /// The tail of the server's stderr, which usually explains a crash.
    var diagnostics: String { get }
}

/// Runs a server as a child process in an empty directory, without a shell, and with only an allow-listed environment
/// plus configured values, so the app's secrets do not leak to third-party code.
final class MCPProcessTransport: MCPTransport, @unchecked Sendable {
    let incoming: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let process = Process()
    private let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var errorTail = Data()
    private var closed = false
    private let scratch: URL?

    init(config: MCPServerConfig, secrets: @Sendable (String) -> String? = { Keychain.get(account: $0) }) throws {
        var cont: AsyncStream<String>.Continuation!
        incoming = AsyncStream { cont = $0 }
        continuation = cont

        guard let executable = Self.resolve(config.command) else { throw MCPClientError.spawnFailed("'\(config.command)' was not found") }
        var env = Self.baseEnvironment()
        for (key, value) in config.env {
            if value.hasPrefix("keychain:") {
                let account = String(value.dropFirst("keychain:".count))
                guard let secret = secrets(account) else { throw MCPClientError.spawnFailed("no Keychain item '\(account)' for \(key)") }
                env[key] = secret
            } else { env[key] = value }
        }
        scratch = try? Subprocess.makeScratchDirectory()

        process.executableURL = executable
        process.arguments = config.args
        process.environment = env
        if let scratch { process.currentDirectoryURL = scratch }
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
        signal(SIGPIPE, SIG_IGN)   // Writing to an exited server must fail, not kill the app.

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty { handle.readabilityHandler = nil; self.finish(); return }
            self.feed(data)
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.appendError(data)
        }
        process.terminationHandler = { [weak self] _ in
            // The stdout handler normally sees EOF first; this covers a child whose pipe stays open (e.g. inherited).
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self?.finish() }
        }
        do { try process.run() } catch { throw MCPClientError.spawnFailed("\(error.localizedDescription)") }
    }

    private func feed(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if let text = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { lines.append(text) }
        }
        lock.unlock()
        lines.forEach { continuation.yield($0) }
    }

    private func appendError(_ data: Data) {
        lock.lock(); errorTail.append(data); if errorTail.count > 4_096 { errorTail = errorTail.suffix(4_096) }; lock.unlock()
    }

    private func finish() { continuation.finish() }

    var diagnostics: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: errorTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func send(_ line: String) throws {
        guard process.isRunning else { throw MCPClientError.closed(diagnostics) }
        try stdin.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    func close() {
        lock.lock(); let already = closed; closed = true; lock.unlock()
        guard !already else { return }
        try? stdin.fileHandleForWriting.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if p.isRunning { p.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        }
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        continuation.finish()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    static func resolve(_ command: String) -> URL? {
        if command.contains("/") {
            let path = (command as NSString).expandingTildeInPath
            return FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        return Subprocess.locate(command)
    }

    /// Minimal environment for node, python, etc.; deliberately does not inherit the app's environment.
    static func baseEnvironment() -> [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        var path = inherited
        for extra in ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin"] where !path.contains(extra) { path.append(extra) }
        return [
            "PATH": path.joined(separator: ":"), "HOME": home, "USER": NSUserName(), "LOGNAME": NSUserName(),
            "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory(),
        ]
    }
}

/// An in-process transport that passes each line to a handler, e.g. `MCPServer.handle`. Used in tests.
final class MCPLoopbackTransport: MCPTransport, @unchecked Sendable {
    let incoming: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let handler: @Sendable (String) async -> String?
    private let lock = NSLock()
    private var isClosed = false
    var diagnostics: String { "" }

    init(handler: @escaping @Sendable (String) async -> String?) {
        var cont: AsyncStream<String>.Continuation!
        incoming = AsyncStream { cont = $0 }
        continuation = cont
        self.handler = handler
    }

    func send(_ line: String) throws {
        lock.lock(); let closed = isClosed; lock.unlock()
        if closed { throw MCPClientError.closed("") }
        Task { if let reply = await handler(line) { continuation.yield(reply) } }
    }

    func close() { lock.lock(); isClosed = true; lock.unlock(); continuation.finish() }
    /// Simulates a server crash.
    func crash() { close() }
}
