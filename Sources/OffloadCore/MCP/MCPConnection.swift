import Foundation

struct MCPToolInfo: Sendable {
    var name: String
    var description: String
    var inputSchema: JSONValue
    var readOnlyHint: Bool
}

struct MCPResourceInfo: Sendable {
    var uri: String
    var name: String
    var description: String
}

public struct MCPPromptArgument: Sendable, Equatable {
    public var name: String
    public var description: String
    public var required: Bool
}

/// A prompt template a server offers (`prompts/list`), which the user can run as `/server:prompt`.
public struct MCPPromptInfo: Sendable, Equatable {
    public var name: String
    public var title: String?
    public var description: String
    public var arguments: [MCPPromptArgument]
}

struct MCPCallResult: Sendable {
    var text: String
    var isError: Bool
}

/// A JSON-RPC error to send back for a request the server made.
struct MCPRPCError: Error, Sendable, Equatable {
    var code: Int
    var message: String
}

/// Which list a server said has changed.
enum MCPListKind: String, Sendable { case tools, resources, prompts }

/// Answers the requests a server makes of the client that need the user or a model (sampling, elicitation).
typealias MCPServerRequestHandler = @Sendable (_ method: String, _ params: JSONValue) async -> Result<JSONValue, MCPRPCError>

/// One server connection: handshake and version negotiation, request matching with timeouts (a request that times
/// out is cancelled on the server), restart after the process dies or the session expires, and the requests a server
/// may make of the client: `ping`, `roots/list` (the configured folders), and `sampling/createMessage` and
/// `elicitation/create` (passed to the handler, when the user enabled them).
actor MCPConnection {
    static let clientVersion = "0.3.0"
    /// The version Offload asks for; the server may answer with another one it supports.
    static let protocolVersion = "2025-06-18"
    static let supportedVersions: Set<String> = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let maxOutputCharacters = 40_000
    static let maxLogLines = 20

    let config: MCPServerConfig
    private let makeTransport: @Sendable () throws -> MCPTransport
    private let requestHandler: MCPServerRequestHandler?
    private let onListChanged: (@Sendable (MCPListKind) -> Void)?
    private var transport: MCPTransport?
    private var reader: Task<Void, Never>?
    private struct Pending { var method: String; var continuation: CheckedContinuation<JSONValue, Error>; var timeout: Task<Void, Never> }
    private var pending: [Int: Pending] = [:]
    private var nextID = 1
    private(set) var capabilities: JSONValue = .null
    private(set) var negotiatedVersion: String?
    private(set) var serverName: String?
    private(set) var toolsChanged = false
    /// The server's recent log messages (`notifications/message`), kept in memory only: they may quote the user's data.
    private(set) var serverLog: [String] = []
    /// Requests from the server still being answered, by their ID's JSON, so `notifications/cancelled` can stop them.
    private var serverRequests: [String: Task<Void, Never>] = [:]
    /// Whether the handshake has completed.
    private var ready = false
    /// The in-flight connection attempt, shared by concurrent callers.
    private var connecting: Task<Void, Error>?

    init(config: MCPServerConfig, makeTransport: @escaping @Sendable () throws -> MCPTransport,
         requestHandler: MCPServerRequestHandler? = nil, onListChanged: (@Sendable (MCPListKind) -> Void)? = nil) {
        self.config = config; self.makeTransport = makeTransport
        self.requestHandler = requestHandler; self.onListChanged = onListChanged
    }

    var isConnected: Bool { transport != nil }
    var supportsResources: Bool { capabilities["resources"] != nil }
    var supportsPrompts: Bool { capabilities["prompts"] != nil }

    /// What the client offers the server, from the user's settings for it.
    var clientCapabilities: JSONObject {
        var caps: JSONObject = [:]
        if !config.roots.isEmpty { caps["roots"] = ["listChanged": false] }
        if config.allowSampling, requestHandler != nil { caps["sampling"] = [:] }
        if config.allowElicitation, requestHandler != nil { caps["elicitation"] = [:] }
        return caps
    }

    /// Connects if not connected, or awaits the attempt already in progress.
    func ensureConnected(timeout: TimeInterval) async throws {
        if transport != nil, ready { return }
        if let pendingConnection = connecting { return try await pendingConnection.value }
        let task = Task { try await self.connect(timeout: timeout) }
        connecting = task
        defer { connecting = nil }
        try await task.value
    }

    func connect(timeout: TimeInterval) async throws {
        close()
        let t = try makeTransport()
        transport = t
        reader = Task { [weak self] in
            for await line in t.incoming { await self?.receive(line) }
            await self?.transportClosed(t)
        }
        do {
            let result = try await request("initialize", [
                "protocolVersion": .string(Self.protocolVersion), "capabilities": .object(clientCapabilities),
                "clientInfo": ["name": "offload", "title": "Offload", "version": .string(Self.clientVersion)],
            ], timeout: timeout)
            let version = result["protocolVersion"]?.asString ?? ""
            guard Self.supportedVersions.contains(version) else {
                throw MCPClientError.protocolViolation("the server speaks MCP version '\(version)', which Offload does not")
            }
            negotiatedVersion = version
            capabilities = result["capabilities"] ?? .null
            serverName = result["serverInfo"]?["name"]?.asString
            try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            ready = true
        } catch { close(); throw error }
    }

    func close() {
        ready = false
        reader?.cancel(); reader = nil
        for task in serverRequests.values { task.cancel() }
        serverRequests = [:]
        let t = transport
        transport = nil
        t?.close()
        failAll(MCPClientError.closed(t?.diagnostics ?? ""))
    }

    /// Runs `body` connected; when a remote server forgot the session, starts a new one and runs it once more (the
    /// server answered 404, so it did not act on the first attempt).
    private func connected<T>(timeout: TimeInterval, _ body: () async throws -> T) async throws -> T {
        try await ensureConnected(timeout: timeout)
        do { return try await body() } catch MCPClientError.sessionExpired {
            close()
            try await ensureConnected(timeout: timeout)
            return try await body()
        }
    }

    // MARK: Lists

    func listTools(timeout: TimeInterval) async throws -> [MCPToolInfo] {
        try await connected(timeout: timeout) {
            var tools: [MCPToolInfo] = []
            var cursor: String?
            for _ in 0..<20 {
                let page = try await request("tools/list", cursor.map { ["cursor": .string($0)] } ?? [:], timeout: timeout)
                for t in page["tools"]?.asArray ?? [] {
                    guard let name = t["name"]?.asString, !name.isEmpty else { continue }
                    tools.append(MCPToolInfo(
                        name: name, description: t["description"]?.asString ?? t["title"]?.asString ?? "",
                        inputSchema: t["inputSchema"]?.asObject != nil ? t["inputSchema"]! : JSONSchema.none,
                        readOnlyHint: t["annotations"]?["readOnlyHint"]?.asBool == true))
                }
                cursor = page["nextCursor"]?.asString
                if cursor == nil { break }
            }
            toolsChanged = false
            return tools
        }
    }

    func listResources(timeout: TimeInterval) async throws -> [MCPResourceInfo] {
        try await connected(timeout: timeout) {
            var out: [MCPResourceInfo] = []
            var cursor: String?
            for _ in 0..<10 {
                let page = try await request("resources/list", cursor.map { ["cursor": .string($0)] } ?? [:], timeout: timeout)
                for r in page["resources"]?.asArray ?? [] {
                    guard let uri = r["uri"]?.asString else { continue }
                    out.append(MCPResourceInfo(uri: uri, name: r["name"]?.asString ?? uri, description: r["description"]?.asString ?? ""))
                }
                cursor = page["nextCursor"]?.asString
                if cursor == nil { break }
            }
            return out
        }
    }

    func readResource(uri: String, timeout: TimeInterval) async throws -> String {
        try await connected(timeout: timeout) {
            let r = try await request("resources/read", ["uri": .string(uri)], timeout: timeout)
            let parts = (r["contents"]?.asArray ?? []).map { c -> String in
                if let text = c["text"]?.asString { return text }
                return "[binary content omitted: \(c["mimeType"]?.asString ?? "unknown type")]"
            }
            return Self.capped(parts.joined(separator: "\n"))
        }
    }

    func listPrompts(timeout: TimeInterval) async throws -> [MCPPromptInfo] {
        try await connected(timeout: timeout) {
            var out: [MCPPromptInfo] = []
            var cursor: String?
            for _ in 0..<10 {
                let page = try await request("prompts/list", cursor.map { ["cursor": .string($0)] } ?? [:], timeout: timeout)
                for p in page["prompts"]?.asArray ?? [] {
                    guard let name = p["name"]?.asString, !name.isEmpty else { continue }
                    let arguments = (p["arguments"]?.asArray ?? []).compactMap { a -> MCPPromptArgument? in
                        guard let n = a["name"]?.asString else { return nil }
                        return MCPPromptArgument(name: n, description: a["description"]?.asString ?? "", required: a["required"]?.asBool == true)
                    }
                    out.append(MCPPromptInfo(name: name, title: p["title"]?.asString, description: p["description"]?.asString ?? "", arguments: arguments))
                }
                cursor = page["nextCursor"]?.asString
                if cursor == nil { break }
            }
            return out
        }
    }

    /// The prompt's messages as text: a lone message bare, several as "User:" / "Assistant:" turns.
    func getPrompt(_ name: String, arguments: [String: String], timeout: TimeInterval) async throws -> String {
        try await connected(timeout: timeout) {
            let r = try await request("prompts/get", ["name": .string(name), "arguments": .object(arguments.mapValues { .string($0) })], timeout: timeout)
            let messages = (r["messages"]?.asArray ?? []).map { m -> (role: String, text: String) in
                let blocks = m["content"]?.asArray ?? [m["content"] ?? .null]
                return (m["role"]?.asString ?? "user", blocks.map(Self.render).filter { !$0.isEmpty }.joined(separator: "\n"))
            }
            let text = messages.count == 1 ? messages[0].text
                : messages.map { ($0.role == "assistant" ? "Assistant: " : "User: ") + $0.text }.joined(separator: "\n\n")
            return Self.capped(text)
        }
    }

    // MARK: Calls

    func callTool(_ name: String, arguments: JSONObject) async throws -> MCPCallResult {
        // Restarts the server if it died.
        try await connected(timeout: min(config.timeoutSeconds, 30)) {
            let r = try await request("tools/call", ["name": .string(name), "arguments": .object(arguments)], timeout: config.timeoutSeconds)
            var parts = (r["content"]?.asArray ?? []).map(Self.render).filter { !$0.isEmpty }
            if parts.isEmpty, let structured = r["structuredContent"], !structured.isNull { parts.append(structured.jsonText) }
            return MCPCallResult(text: Self.capped(parts.joined(separator: "\n")), isError: r["isError"]?.asBool == true)
        }
    }

    /// One content block as text; media is named, not passed on.
    static func render(_ block: JSONValue) -> String {
        switch block["type"]?.asString {
        case "text": return block["text"]?.asString ?? ""
        case "image": return "[image omitted]"
        case "audio": return "[audio omitted]"
        case "resource": return block["resource"]?["text"]?.asString ?? "[resource: \(block["resource"]?["uri"]?.asString ?? "?")]"
        case "resource_link": return "[link: \(block["uri"]?.asString ?? "?")]"
        default: return ""
        }
    }

    static func capped(_ text: String) -> String {
        text.count > maxOutputCharacters ? String(text.prefix(maxOutputCharacters)) + "\n[output cut at \(maxOutputCharacters) characters]" : text
    }

    // MARK: JSON-RPC

    private func send(_ message: JSONValue) throws {
        guard let transport else { throw MCPClientError.closed("") }
        try transport.send(message.jsonText)
    }

    private func request(_ method: String, _ params: JSONObject, timeout: TimeInterval) async throws -> JSONValue {
        guard transport != nil else { throw MCPClientError.closed("") }
        let id = nextID
        nextID += 1
        let message: JSONValue = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(params)]
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
            let timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeout) * 1_000_000_000))
                if !Task.isCancelled { await self?.expire(id, method: method, seconds: timeout) }
            }
            pending[id] = Pending(method: method, continuation: continuation, timeout: timer)
            do { try send(message) } catch { resolve(id, .failure(error)) }
        }
    }

    private func resolve(_ id: Int, _ result: Result<JSONValue, Error>) {
        guard let p = pending.removeValue(forKey: id) else { return }
        p.timeout.cancel()
        p.continuation.resume(with: result)
    }

    /// Fails a request that took too long and tells the server to stop working on it (never `initialize`).
    private func expire(_ id: Int, method: String, seconds: Double) {
        guard pending[id] != nil else { return }
        resolve(id, .failure(MCPClientError.timeout(method: method, seconds: seconds)))
        if method != "initialize" {
            try? send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": .int(id), "reason": "timed out"]])
        }
    }

    private func failAll(_ error: Error) {
        for id in Array(pending.keys) { resolve(id, .failure(error)) }
    }

    private func transportClosed(_ t: MCPTransport) {
        guard transport === t else { return }     // Ignore a transport that was already replaced.
        transport = nil
        ready = false
        failAll(MCPClientError.closed(t.diagnostics))
    }

    private func receive(_ line: String) {
        guard let message = JSONValue(jsonText: line), case .object(let o) = message else { return }
        if let method = o["method"]?.asString {
            if let id = o["id"] { serverRequest(id: id, method: method, params: o["params"] ?? .null) }
            else { notification(method, o["params"] ?? .null) }
            return
        }
        guard let id = o["id"]?.asInt else { return }
        if let error = o["error"] {
            let text = error["message"]?.asString ?? "unknown error"
            // Failures the HTTP transport reports for a request carry their kind.
            switch error["data"]?["offloadTransport"]?.asString {
            case "authorization": resolve(id, .failure(MCPClientError.authorizationRequired(text)))
            case "session": resolve(id, .failure(MCPClientError.sessionExpired))
            case "http": resolve(id, .failure(MCPClientError.unreachable(text)))
            default: resolve(id, .failure(MCPClientError.rpc(code: error["code"]?.asInt ?? -1, message: text)))
            }
        } else {
            resolve(id, .success(o["result"] ?? .null))
        }
    }

    // MARK: What the server sends on its own

    private func notification(_ method: String, _ params: JSONValue) {
        switch method {
        case "notifications/tools/list_changed":
            toolsChanged = true
            onListChanged?(.tools)
        case "notifications/resources/list_changed": onListChanged?(.resources)
        case "notifications/prompts/list_changed": onListChanged?(.prompts)
        case "notifications/message":
            let level = params["level"]?.asString ?? "info"
            let text = MCPClientManager.sanitize(params["data"]?.shortDescription(limit: 300) ?? "")
            serverLog.append("[\(level)] \(text)")
            if serverLog.count > Self.maxLogLines { serverLog.removeFirst(serverLog.count - Self.maxLogLines) }
        case "notifications/cancelled":
            if let id = params["requestId"] { serverRequests.removeValue(forKey: id.jsonText)?.cancel() }
        default: break
        }
    }

    private func serverRequest(id: JSONValue, method: String, params: JSONValue) {
        switch method {
        case "ping":
            reply(id, .success([:]))
        case "roots/list" where !config.roots.isEmpty:
            reply(id, .success(["roots": .array(config.roots.map { path in
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                return ["uri": .string(url.absoluteString), "name": .string(url.lastPathComponent)]
            })]))
        case "sampling/createMessage", "elicitation/create":
            let enabled = method == "sampling/createMessage" ? config.allowSampling : config.allowElicitation
            guard enabled, let handler = requestHandler else {
                reply(id, .failure(MCPRPCError(code: -32601, message: "Method not found: \(method)")))
                return
            }
            let key = id.jsonText
            serverRequests[key] = Task { [weak self] in
                let result = await handler(method, params)
                await self?.finishServerRequest(key: key, id: id, result)
            }
        default:
            reply(id, .failure(MCPRPCError(code: -32601, message: "Method not found: \(method)")))
        }
    }

    /// Sends the answer unless the server cancelled the request meanwhile (then none is sent, as the spec says).
    private func finishServerRequest(key: String, id: JSONValue, _ result: Result<JSONValue, MCPRPCError>) {
        guard serverRequests.removeValue(forKey: key) != nil else { return }
        reply(id, result)
    }

    private func reply(_ id: JSONValue, _ result: Result<JSONValue, MCPRPCError>) {
        switch result {
        case .success(let value): try? send(["jsonrpc": "2.0", "id": id, "result": value])
        case .failure(let e): try? send(["jsonrpc": "2.0", "id": id, "error": ["code": .int(e.code), "message": .string(e.message)]])
        }
    }
}
