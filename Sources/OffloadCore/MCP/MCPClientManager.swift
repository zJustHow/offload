import Foundation

/// An MCP server that failed to connect, and the phase in which it failed.
public struct MCPFailedServer: Sendable, Equatable, Error {
    public var name: String
    public var phase: MCPPhase
    public var message: String
    public var required: Bool
    /// True when a retry could succeed (e.g. a timeout); false when the program could not be started or the user has
    /// to sign in first.
    public var recoverable: Bool
    public var needsSignIn: Bool { phase == .authorization }
}

/// Per-server results of connecting, so the assistant can say which servers work.
public struct MCPDiscoveryReport: Sendable {
    public var tools: [ToolSpec] = []
    public var working: [String] = []
    public var failed: [MCPFailedServer] = []
    public var warnings: [String] = []
    /// Servers that also offer resources (readable documents).
    public var resourceServers: [String] = []
    /// Servers that offer prompt templates.
    public var promptServers: [String] = []

    /// True when some servers connected and others failed.
    public var isDegraded: Bool { !working.isEmpty && !failed.isEmpty }
    public var requiredFailures: [MCPFailedServer] { failed.filter(\.required) }

    /// A one-sentence summary for the user, or nil when no server failed.
    public var summary: String? {
        guard !failed.isEmpty else { return nil }
        let names = failed.map { "\($0.name) (\($0.message))" }.joined(separator: "; ")
        return working.isEmpty ? "No connected app could be reached: \(names)" : "Some connected apps could not be reached: \(names)"
    }
}

public struct MCPServerStatus: Sendable, Equatable {
    public var name: String
    public var connected: Bool
    public var toolCount: Int
}

/// What checking one app found, for Settings and `offload apps test`.
public struct MCPCheckResult: Sendable {
    public struct ToolSummary: Sendable, Equatable {
        public var name: String
        public var tier: AccessTier
        public var asks: Bool
        public var description: String
    }
    public var name: String
    public var failure: MCPFailedServer?
    public var tools: [ToolSummary] = []
    public var prompts: [MCPPromptInfo] = []
    public var resourceCount: Int?
    public var protocolVersion: String?
    public var serverLog: [String] = []
    public var warnings: [String] = []
    public var ok: Bool { failure == nil }
}

/// A sampling request a server made, ready for the assistant model.
public struct MCPSamplingRequest: Sendable {
    public var server: String
    public var system: String?
    public var messages: [ChatMessage]
    public var maxTokens: Int
    public var temperature: Double?
}

/// How the current run lets servers reach the user and the model: set by an interactive `Runtime.makeAgent`.
public struct MCPInteraction: Sendable {
    /// Asks the user a yes/no question.
    public var confirm: @Sendable (String) async -> Bool
    /// Asks the user questions; an answer per question, nil for one left unanswered.
    public var askQuestions: @Sendable ([UserQuestion]) async -> [String?]
    /// Names the model a sampling request goes to, for the confirmation ("the assistant model on this Mac").
    public var samplingTarget: String
    /// Runs a sampling request on the assistant model; returns the text and the model's name. Nil refuses sampling.
    public var sample: (@Sendable (MCPSamplingRequest) async throws -> (text: String, model: String))?

    public init(confirm: @escaping @Sendable (String) async -> Bool, askQuestions: @escaping @Sendable ([UserQuestion]) async -> [String?],
                samplingTarget: String, sample: (@Sendable (MCPSamplingRequest) async throws -> (text: String, model: String))?) {
        self.confirm = confirm; self.askQuestions = askQuestions; self.samplingTarget = samplingTarget; self.sample = sample
    }
}

/// Makes the transport for a server: a child process, or HTTP with the user's sign-in.
public enum MCPTransports {
    static func make(_ config: MCPServerConfig, http: MCPHTTPClient = URLSessionMCPHTTPClient.shared, secrets: SecretStore = KeychainSecretStore()) throws -> MCPTransport {
        switch config.transport {
        case .stdio:
            return try MCPProcessTransport(config: config, secrets: { secrets.get($0) })
        case .http:
            let headers = try MCPSecrets.resolveAll(config.headers, secrets: secrets, what: "header")
            // A header the user set for authorization replaces OAuth.
            let hasAuthorization = headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
            let authorizer = hasAuthorization ? nil : try MCPOAuthClient(config: config, http: http, secrets: secrets)
            return try MCPHTTPTransport(config: config, client: http, headers: headers, authorizer: authorizer)
        }
    }
}

/// Owns connections to the user's MCP servers and exposes their tools as `Tool`s.
public actor MCPClientManager {
    typealias TransportFactory = @Sendable (MCPServerConfig) throws -> MCPTransport

    private let configs: [MCPServerConfig]
    private let transportFactory: TransportFactory
    private var connections: [String: MCPConnection] = [:]      // Keyed by normalized server name.
    private var toolCounts: [String: Int] = [:]
    /// Maps qualified tool names to the servers' own tool names.
    var rawNames: [String: String] = [:]
    /// The qualified names each server's tools were listed under, by normalized server name.
    private var exposedNames: [String: [String]] = [:]
    private var report = MCPDiscoveryReport()
    private var discovered = false
    /// Servers whose tool list changed since it was read (`notifications/tools/list_changed`).
    private var staleTools: Set<String> = []
    private var interaction: MCPInteraction?

    public init(configs: [MCPServerConfig]) {
        self.init(configs: configs, transportFactory: { try MCPTransports.make($0) })
    }

    init(configs: [MCPServerConfig], transportFactory: @escaping TransportFactory) {
        self.configs = configs; self.transportFactory = transportFactory
    }

    /// Normalized names of servers whose tool arguments are redacted, plus `*` (the resource and prompt tools, always).
    public var redactingServers: Set<String> {
        Set(configs.filter { $0.enabled && $0.redactArguments }.map { MCPNaming.normalize($0.name) }).union(["*"])
    }

    /// Lets servers ask the user and the model through the current run. Only interactive runs set it.
    public func setInteraction(_ interaction: MCPInteraction?) { self.interaction = interaction }

    /// Connects to all enabled servers concurrently and collects their tools. Calling again reconnects.
    public func connectAll(timeout: TimeInterval = 20) async -> MCPDiscoveryReport {
        var result = MCPDiscoveryReport()
        var seenNames = Set<String>(), seenSignatures = Set<String>()
        var usable: [MCPServerConfig] = []
        for c in configs where c.enabled {
            let key = MCPNaming.normalize(c.name)
            if let problem = c.problem { result.warnings.append("'\(c.name.isEmpty ? "A connected app" : c.name)' was skipped: \(problem).") ; continue }
            if !seenNames.insert(key).inserted { result.warnings.append("Two connected apps are both called '\(c.name)'; only the first is used."); continue }
            if !seenSignatures.insert(c.signature).inserted { result.warnings.append("'\(c.name)' starts the same program or uses the same address as another entry and was skipped."); continue }
            usable.append(c)
        }

        for connection in connections.values { await connection.close() }
        connections = [:]; toolCounts = [:]; rawNames = [:]; exposedNames = [:]; staleTools = []

        let outcomes = await withTaskGroup(of: (MCPServerConfig, Result<(MCPConnection, [MCPToolInfo]), MCPFailedServer>).self) { group in
            for c in usable {
                let connection = makeConnection(c)
                group.addTask {
                    var phase = MCPPhase.initialize
                    do {
                        try await connection.connect(timeout: timeout)
                        phase = .toolDiscovery
                        let tools = try await connection.listTools(timeout: timeout)
                        return (c, .success((connection, tools)))
                    } catch {
                        await connection.close()
                        return (c, .failure(Self.failure(c, phase: phase, error)))
                    }
                }
            }
            var all: [(MCPServerConfig, Result<(MCPConnection, [MCPToolInfo]), MCPFailedServer>)] = []
            for await o in group { all.append(o) }
            return all
        }

        for (config, outcome) in outcomes.sorted(by: { $0.0.name < $1.0.name }) {
            switch outcome {
            case .failure(let failure):
                result.failed.append(failure)
            case .success(let (connection, _)):
                connections[MCPNaming.normalize(config.name)] = connection
                result.working.append(config.name)
                if await connection.supportsResources { result.resourceServers.append(config.name) }
                if await connection.supportsPrompts { result.promptServers.append(config.name) }
            }
        }
        report = result
        let listed = Dictionary(outcomes.compactMap { c, o -> (String, [MCPToolInfo])? in
            if case .success(let (_, tools)) = o { return (c.name, tools) } else { return nil }
        }, uniquingKeysWith: { a, _ in a })
        for config in usable.sorted(by: { $0.name < $1.name }) { if let tools = listed[config.name] { expose(tools, for: config) } }
        discovered = true
        return report
    }

    private func makeConnection(_ c: MCPServerConfig) -> MCPConnection {
        let factory = transportFactory
        let key = MCPNaming.normalize(c.name)
        return MCPConnection(
            config: c, makeTransport: { try factory(c) },
            requestHandler: { [weak self] method, params in
                guard let self else { return .failure(MCPRPCError(code: -32603, message: "Offload is shutting down")) }
                return await self.answer(method, params, from: c)
            },
            onListChanged: { [weak self] kind in
                guard kind == .tools else { return }
                Task { await self?.markToolsChanged(key) }
            })
    }

    static func failure(_ c: MCPServerConfig, phase: MCPPhase, _ error: Error) -> MCPFailedServer {
        var phase = phase, recoverable = true
        switch error {
        case MCPClientError.spawnFailed: phase = .spawn; recoverable = false
        case MCPClientError.authorizationRequired: phase = .authorization; recoverable = false
        default: break
        }
        return MCPFailedServer(name: c.name, phase: phase, message: "\(error)", required: c.required, recoverable: recoverable)
    }

    /// Replaces the tools listed for `config`'s server with `tools`.
    private func expose(_ tools: [MCPToolInfo], for config: MCPServerConfig) {
        let key = MCPNaming.normalize(config.name)
        let previous = Set(exposedNames[key] ?? [])
        report.tools.removeAll { previous.contains($0.name) }
        for name in previous { rawNames[name] = nil }
        var taken = Set(report.tools.map(\.name))
        var exposed: [String] = []
        for info in tools {
            if let allowed = config.allowedTools, !allowed.contains(info.name) { continue }
            let qualified = MCPNaming.qualified(server: config.name, tool: info.name)
            guard taken.insert(qualified).inserted else {
                report.warnings.append("'\(config.name)' has two tools that both become \(qualified); only the first is used.")
                continue
            }
            report.tools.append(Self.spec(for: info, qualified: qualified, config: config))
            rawNames[qualified] = info.name
            exposed.append(qualified)
        }
        exposedNames[key] = exposed
        toolCounts[key] = exposed.count
    }

    private func markToolsChanged(_ key: String) { staleTools.insert(key) }

    /// Reads the tool lists of servers that said theirs changed. Returns whether any list was read again.
    @discardableResult
    public func refreshChangedTools(timeout: TimeInterval = 20) async -> Bool {
        let stale = staleTools
        staleTools = []
        var refreshed = false
        for key in stale {
            guard let connection = connections[key] else { continue }
            let config = connection.config
            do {
                expose(try await connection.listTools(timeout: timeout), for: config)
                refreshed = true
            } catch {
                AppLog.shared.warning("MCP server \(config.name) changed its tools, and they could not be read again: \(error)")
            }
        }
        return refreshed
    }

    /// Returns the tools from the last `connectAll`, plus resource and prompt tools if any server offers those.
    public func tools() -> [Tool] {
        var out: [Tool] = report.tools.map { RemoteMCPTool(spec: $0, manager: self) }
        if !report.resourceServers.isEmpty { out += resourceTools() }
        if !report.promptServers.isEmpty { out += promptTools() }
        return out
    }

    public func status() -> [MCPServerStatus] {
        configs.filter(\.enabled).map { c in
            let key = MCPNaming.normalize(c.name)
            return MCPServerStatus(name: c.name, connected: connections[key] != nil, toolCount: toolCounts[key] ?? 0)
        }
    }

    public func shutdown() async {
        for connection in connections.values { await connection.close() }
        connections = [:]
    }

    /// Connects to one app and reads what it offers, then disconnects.
    public static func check(_ config: MCPServerConfig, timeout: TimeInterval = 30) async -> MCPCheckResult {
        var enabled = config
        enabled.enabled = true
        return await check(enabled, timeout: timeout, factory: { try MCPTransports.make($0) })
    }

    static func check(_ config: MCPServerConfig, timeout: TimeInterval, factory: @escaping TransportFactory) async -> MCPCheckResult {
        let manager = MCPClientManager(configs: [config], transportFactory: factory)
        let report = await manager.connectAll(timeout: timeout)
        var result = MCPCheckResult(name: config.name, failure: report.failed.first, warnings: report.warnings)
        if result.failure == nil, report.working.isEmpty {
            result.failure = MCPFailedServer(name: config.name, phase: .spawn, message: report.warnings.first ?? "it was skipped", required: config.required, recoverable: false)
        }
        result.tools = report.tools.map { .init(name: $0.name, tier: $0.tier, asks: $0.approval == .always, description: $0.description) }
        if let connection = await manager.connections[MCPNaming.normalize(config.name)] {
            result.protocolVersion = await connection.negotiatedVersion
            if await connection.supportsPrompts { result.prompts = (try? await connection.listPrompts(timeout: timeout)) ?? [] }
            if await connection.supportsResources { result.resourceCount = (try? await connection.listResources(timeout: timeout))?.count }
            result.serverLog = await connection.serverLog
        }
        await manager.shutdown()
        return result
    }

    // MARK: Calls

    func call(server: String, tool: String, arguments: JSONObject) async throws -> ToolOutput {
        guard let connection = connections[MCPNaming.normalize(server)] else { throw MCPClientError.closed("'\(server)' is not connected") }
        let r = try await connection.callTool(tool, arguments: arguments)
        return ToolOutput(r.text, isError: r.isError)
    }

    // MARK: Prompts

    /// The prompts of a connected app.
    public func prompts(server: String) async throws -> [MCPPromptInfo] {
        guard let connection = connections[MCPNaming.normalize(server)] else { throw MCPClientError.closed("'\(server)' is not connected") }
        return try await connection.listPrompts(timeout: 20)
    }

    /// Expands `/server:prompt args` into the prompt's text. Nil when no connected app has that name (the text is then
    /// an ordinary request); throws when the app has no such prompt or a required argument is missing.
    public func expand(_ command: MCPPromptCommand) async throws -> String? {
        guard let connection = connections[MCPNaming.normalize(command.server)] else { return nil }
        let name = connection.config.name
        guard await connection.supportsPrompts else { throw MCPClientError.protocolViolation("\(name) offers no prompts") }
        let prompts = try await connection.listPrompts(timeout: 20)
        guard let prompt = prompts.first(where: { $0.name == command.prompt }) ?? prompts.first(where: { MCPNaming.normalize($0.name) == MCPNaming.normalize(command.prompt) }) else {
            throw MCPClientError.protocolViolation("\(name) has no prompt called '\(command.prompt)'. Its prompts: \(prompts.map(\.name).joined(separator: ", "))")
        }
        let arguments = command.arguments(for: prompt)
        if let missing = prompt.arguments.first(where: { $0.required && (arguments[$0.name] ?? "").isEmpty }) {
            throw MCPClientError.protocolViolation("the prompt '\(prompt.name)' needs \(missing.name)=…")
        }
        return try await connection.getPrompt(prompt.name, arguments: arguments, timeout: 20)
    }

    // MARK: Requests from servers

    private func answer(_ method: String, _ params: JSONValue, from config: MCPServerConfig) async -> Result<JSONValue, MCPRPCError> {
        switch method {
        case "sampling/createMessage": return await sample(params, from: config)
        case "elicitation/create": return await elicit(params, from: config)
        default: return .failure(MCPRPCError(code: -32601, message: "Method not found: \(method)"))
        }
    }

    /// Runs a server's sampling request on the assistant model, after the user agreed. The model sees only what the
    /// server sent; nothing of Offload's (profile, index) is added, and `includeContext` is not honoured.
    func sample(_ params: JSONValue, from config: MCPServerConfig) async -> Result<JSONValue, MCPRPCError> {
        guard let interaction, let run = interaction.sample else {
            return .failure(MCPRPCError(code: -1, message: "Offload cannot ask a model for this app right now"))
        }
        var messages: [ChatMessage] = []
        for m in params["messages"]?.asArray ?? [] {
            let blocks = m["content"]?.asArray ?? [m["content"] ?? .null]
            let text = blocks.map(MCPConnection.render).filter { !$0.isEmpty }.joined(separator: "\n")
            messages.append(m["role"]?.asString == "assistant" ? .assistant(text) : .user(text))
        }
        guard !messages.isEmpty, messages.contains(where: { !$0.text.isEmpty }) else { return .failure(MCPRPCError(code: -32602, message: "no messages to answer")) }
        let maxTokens = min(max(params["maxTokens"]?.asInt ?? 1_024, 1), 4_096)
        let last = messages.last { $0.role == .user }?.text ?? messages[messages.count - 1].text
        let preview = Self.sanitize(last)
        let question = "\u{201C}\(config.name)\u{201D} asks \(interaction.samplingTarget) to answer: \u{201C}\(preview.count > 300 ? String(preview.prefix(300)) + "…" : preview)\u{201D}. Only what the app sent goes to the model, and the reply goes back to the app. Allow?"
        guard await interaction.confirm(question) else { return .failure(MCPRPCError(code: -1, message: "The user declined the request")) }
        let request = MCPSamplingRequest(server: config.name, system: params["systemPrompt"]?.asString, messages: messages, maxTokens: maxTokens,
                                         temperature: params["temperature"]?.asDouble)
        do {
            let (text, model) = try await run(request)
            return .success(["role": "assistant", "content": ["type": "text", "text": .string(text)], "model": .string(model), "stopReason": "endTurn"])
        } catch {
            return .failure(MCPRPCError(code: -32603, message: "the model could not answer: \(error)"))
        }
    }

    /// Asks the user the server's questions (a form: one question per field) and returns typed answers. Only flat
    /// string, number, integer, boolean and enum fields exist in elicitation, so each maps to one question.
    func elicit(_ params: JSONValue, from config: MCPServerConfig) async -> Result<JSONValue, MCPRPCError> {
        guard let interaction else { return .success(["action": "cancel"]) }
        if let mode = params["mode"]?.asString, mode != "form" { return .success(["action": "decline"]) }
        let message = Self.sanitize(params["message"]?.asString ?? "")
        let schema = params["requestedSchema"] ?? .null
        let properties = schema["properties"]?.asObject ?? [:]
        let required = Set(schema["required"]?.asArray?.compactMap(\.asString) ?? [])
        let keys = properties.keys.sorted { (required.contains($0) ? 0 : 1, $0) < (required.contains($1) ? 0 : 1, $1) }.prefix(10)
        let intro = "\u{201C}\(config.name)\u{201D} asks: \(message)"
        var questions: [UserQuestion] = []
        for (i, key) in keys.enumerated() {
            let field = properties[key] ?? .null
            let label = Self.sanitize(field["title"]?.asString ?? key)
            let detail = field["description"]?.asString.map { " (\(Self.sanitize($0)))" } ?? ""
            let text = (i == 0 ? intro + "\n\n" : "") + label + detail + (required.contains(key) ? "" : " — optional")
            questions.append(UserQuestion(text, options: Self.choices(field)))
        }
        if questions.isEmpty { questions = [UserQuestion(intro, options: ["OK", "Cancel"])] }
        let answers = await interaction.askQuestions(questions)
        if keys.isEmpty { return .success(["action": answers.first.flatMap { $0 } == "OK" ? "accept" : "decline"]) }
        if answers.allSatisfy({ ($0 ?? "").isEmpty }) { return .success(["action": "cancel"]) }
        var content: JSONObject = [:]
        for (i, key) in keys.enumerated() {
            guard i < answers.count, let raw = answers[i]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            if let value = Self.typed(raw, for: properties[key] ?? .null) { content[key] = value }
        }
        if required.contains(where: { content[$0] == nil && properties[$0] != nil }) { return .success(["action": "decline"]) }
        return .success(["action": "accept", "content": .object(content)])
    }

    /// The answer choices for a field: its enum values, or yes/no for a boolean.
    static func choices(_ field: JSONValue) -> [String] {
        if let values = field["enum"]?.asArray?.compactMap(\.asString), !values.isEmpty { return values }
        if let options = field["oneOf"]?.asArray?.compactMap({ $0["const"]?.asString }), !options.isEmpty { return options }
        if let items = field["items"]?["enum"]?.asArray?.compactMap(\.asString), !items.isEmpty { return items }
        return field["type"]?.asString == "boolean" ? ["Yes", "No"] : []
    }

    /// Converts a typed answer to the field's JSON type; nil when it does not fit.
    static func typed(_ raw: String, for field: JSONValue) -> JSONValue? {
        let allowed = choices(field)
        switch field["type"]?.asString {
        case "boolean":
            switch raw.lowercased() { case "yes", "true", "y", "1": return true; case "no", "false", "n", "0": return false; default: return nil }
        case "integer": return Int(raw).map { .int($0) }
        case "number": return Double(raw).map { .double($0) }
        default:
            if !allowed.isEmpty, !allowed.contains(raw) { return nil }
            return .string(raw)
        }
    }

    // MARK: Tool specs

    static func spec(for info: MCPToolInfo, qualified: String, config: MCPServerConfig) -> ToolSpec {
        let readOnly = config.readOnly || info.readOnlyHint
        return ToolSpec(
            name: qualified,
            description: "(\(config.name)) " + sanitize(info.description.isEmpty ? info.name : info.description),
            inputSchema: info.inputSchema,
            tier: readOnly ? .readOnly : .act,
            // The app cannot judge a third-party tool's effects: non-read-only tools ask on every call unless an
            // explicit `allow` rule names them.
            approval: readOnly ? .byPolicy : .always,
            untrusted: true,
            origin: .mcp(server: MCPNaming.normalize(config.name)),
            promptExample: nil)
    }

    /// Reduces server text to one line of at most 400 characters without control characters; descriptions reach the
    /// model's prompt, the easiest place to plant instructions.
    static func sanitize(_ text: String) -> String {
        let cleaned = text.unicodeScalars.map { $0.value < 32 || $0.value == 127 ? " " : String($0) }.joined()
        let oneLine = cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return oneLine.count > 400 ? String(oneLine.prefix(400)) + "…" : oneLine
    }

    private func resourceTools() -> [Tool] {
        [
            FunctionTool(ToolSpec(
                name: "list_mcp_resources", description: "list documents offered by connected apps (calendars, notes, files)",
                inputSchema: JSONSchema.object(["server": JSONSchema.string("limit to one connected app")]),
                tier: .readOnly, deferred: true, untrusted: true, origin: .mcp(server: "*"), promptExample: #"{"server": "..."}"#
            )) { [self] args in
                let wanted = args.string("server").map(MCPNaming.normalize)
                var lines: [String] = []
                for (key, connection) in await self.connections where wanted == nil || wanted == key {
                    guard await connection.supportsResources else { continue }
                    let resources = try await connection.listResources(timeout: 20)
                    lines += resources.prefix(100).map { "[\(connection.config.name)] \($0.uri) — \(Self.sanitize($0.name))" }
                }
                return .ok(lines.isEmpty ? "(no resources)" : lines.joined(separator: "\n"))
            },
            FunctionTool(ToolSpec(
                name: "read_mcp_resource", description: "read one document offered by a connected app",
                inputSchema: JSONSchema.object(["server": JSONSchema.string(), "uri": JSONSchema.string()], required: ["server", "uri"]),
                tier: .readOnly, deferred: true, untrusted: true, origin: .mcp(server: "*"), promptExample: #"{"server": "...", "uri": "..."}"#
            )) { [self] args in
                guard let server = args.string("server"), let uri = args.string("uri") else { return .error("server and uri are required") }
                guard let connection = await self.connections[MCPNaming.normalize(server)] else { return .error("'\(server)' is not connected") }
                return .ok(try await connection.readResource(uri: uri, timeout: 30))
            },
        ]
    }

    private func promptTools() -> [Tool] {
        [
            FunctionTool(ToolSpec(
                name: "list_mcp_prompts", description: "list prompt templates offered by connected apps, with their arguments",
                inputSchema: JSONSchema.object(["server": JSONSchema.string("limit to one connected app")]),
                tier: .readOnly, deferred: true, untrusted: true, origin: .mcp(server: "*"), promptExample: #"{"server": "..."}"#
            )) { [self] args in
                let wanted = args.string("server").map(MCPNaming.normalize)
                var lines: [String] = []
                for (key, connection) in await self.connections where wanted == nil || wanted == key {
                    guard await connection.supportsPrompts else { continue }
                    for p in try await connection.listPrompts(timeout: 20).prefix(50) {
                        let arguments = p.arguments.map { $0.name + ($0.required ? "" : "?") }.joined(separator: ", ")
                        lines.append("[\(connection.config.name)] \(p.name)(\(arguments)) — \(Self.sanitize(p.description))")
                    }
                }
                return .ok(lines.isEmpty ? "(no prompts)" : lines.joined(separator: "\n"))
            },
            FunctionTool(ToolSpec(
                name: "get_mcp_prompt", description: "get the text of a prompt template from a connected app, filled in with arguments",
                inputSchema: JSONSchema.object([
                    "server": JSONSchema.string(), "name": JSONSchema.string(),
                    "arguments": .object(["type": "object", "description": "argument values by name", "additionalProperties": ["type": "string"]]),
                ], required: ["server", "name"]),
                tier: .readOnly, deferred: true, untrusted: true, origin: .mcp(server: "*"), promptExample: #"{"server": "...", "name": "...", "arguments": {}}"#
            )) { [self] args in
                guard let server = args.string("server"), let name = args.string("name") else { return .error("server and name are required") }
                guard let connection = await self.connections[MCPNaming.normalize(server)] else { return .error("'\(server)' is not connected") }
                let arguments = (args["arguments"]?.asObject ?? [:]).compactMapValues(\.asString)
                return .ok(try await connection.getPrompt(name, arguments: arguments, timeout: 20))
            },
        ]
    }
}

/// `/server:prompt key=value …` typed as a request: runs an app's prompt template. Text after the name that is not
/// `key=value` fills the prompt's first argument.
public struct MCPPromptCommand: Sendable, Equatable {
    public var server: String
    public var prompt: String
    public var named: [String: String]
    public var rest: String

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let body = trimmed.dropFirst()
        let head = body.prefix { !$0.isWhitespace }
        let parts = head.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        server = parts[0]; prompt = parts[1]
        var named: [String: String] = [:], free: [String] = []
        for token in Self.tokens(String(body.dropFirst(head.count))) {
            if let eq = token.firstIndex(of: "="), eq != token.startIndex, !token[..<eq].contains(where: \.isWhitespace) {
                named[String(token[..<eq])] = String(token[token.index(after: eq)...])
            } else { free.append(token) }
        }
        self.named = named
        rest = free.joined(separator: " ")
    }

    /// The values to send: named ones, and the free text for the first argument not named.
    func arguments(for prompt: MCPPromptInfo) -> [String: String] {
        var out = named
        if !rest.isEmpty, let first = prompt.arguments.first(where: { out[$0.name] == nil }) { out[first.name] = rest }
        return out
    }

    /// Splits on spaces, keeping "quoted text" together.
    static func tokens(_ text: String) -> [String] {
        var out: [String] = [], current = "", quoted = false
        for ch in text {
            if ch == "\"" { quoted.toggle(); continue }
            if ch.isWhitespace, !quoted { if !current.isEmpty { out.append(current); current = "" } } else { current.append(ch) }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}

/// A tool on an MCP server, invoked through the manager's connection.
struct RemoteMCPTool: Tool {
    let spec: ToolSpec
    let manager: MCPClientManager

    func execute(_ arguments: JSONObject) async throws -> ToolOutput {
        guard case .mcp(let server) = spec.origin else { return .error("not an MCP tool") }
        guard let raw = await manager.rawName(for: spec.name) else { return .error("unknown MCP tool") }
        return try await manager.call(server: server, tool: raw, arguments: arguments)
    }

    func describe(_ arguments: JSONObject) -> String { "\(spec.name)(\(arguments.summary()))" }
}

extension MCPClientManager {
    /// Returns the server's own name for a qualified tool name.
    func rawName(for qualified: String) -> String? { rawNames[qualified] }
}
