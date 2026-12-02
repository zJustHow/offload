import Foundation

/// Holds the user's MCP server connections and their discovery report for one `Runtime`.
final class AssistantToolState: @unchecked Sendable {
    private let lock = NSLock()
    private var manager: MCPClientManager?
    private(set) var report: MCPDiscoveryReport?

    func manager(for configs: [MCPServerConfig]) -> MCPClientManager {
        lock.lock(); defer { lock.unlock() }
        if let manager { return manager }
        let m = MCPClientManager(configs: configs)
        manager = m
        return m
    }

    func store(_ report: MCPDiscoveryReport) { lock.lock(); self.report = report; lock.unlock() }
    func take() -> MCPClientManager? { lock.lock(); defer { lock.unlock() }; let m = manager; manager = nil; report = nil; return m }
}

/// Per-run overrides of the configured assistant settings (used by the notch and the CLI).
public struct AssistantOverrides: Sendable {
    public var policy: PermissionPolicy?
    public var planFirst: Bool?
    /// When false, the configured MCP servers are not used for this run.
    public var useMCP = true
    /// Allows only tools that change nothing (see `AgentOptions.readOnly`).
    public var readOnly = false
    public init() {}
}

public extension Runtime {
    /// Returns the optional tools enabled in settings (web, MCP servers), their hooks, and a notice describing any
    /// server that failed to connect. MCP servers connect on first call; the discovery report is cached, and tool
    /// lists a server said changed are read again. `interaction`, from an interactive run, lets servers ask the user
    /// and the model (sampling, elicitation) during it.
    func assistantExtras(useMCP: Bool = true, interaction: MCPInteraction? = nil) async -> (tools: [Tool], hooks: [ToolHook], notice: String?) {
        let settings = config.agent
        var tools: [Tool] = []
        var hooks: [ToolHook] = []
        if settings.webTools {
            tools += WebTools.make(policy: WebPolicy(allowedDomains: settings.webAllowedDomains, blockedDomains: settings.webBlockedDomains))
        }

        var notice: String?
        if useMCP, !config.mcpServers.filter(\.enabled).isEmpty {
            let manager = assistantTools.manager(for: config.mcpServers)
            let report: MCPDiscoveryReport
            if let known = assistantTools.report { report = known } else { report = await manager.connectAll(); assistantTools.store(report) }
            if let interaction { await manager.setInteraction(interaction) }
            await manager.refreshChangedTools()
            for line in report.warnings { AppLog.shared.warning("MCP: \(line)") }
            for failure in report.failed { AppLog.shared.warning("MCP server \(failure.name) is unavailable in phase \(failure.phase.rawValue): \(failure.message)") }
            if let missing = Self.requiredAppsNotice(report) {
                // A required app is down: offer no connected apps rather than a partial set the user did not set up.
                notice = missing
            } else {
                tools += await manager.tools()
                let redacting = await manager.redactingServers
                hooks.append(ArgumentRedactionHook(appliesTo: { spec in
                    if case .mcp(let server) = spec.origin { return redacting.contains(server) }
                    return false
                }))
                notice = report.summary
            }
        }
        return (tools, hooks, notice)
    }

    /// The notice when a server marked `required` failed, or nil when every required server is up.
    static func requiredAppsNotice(_ report: MCPDiscoveryReport) -> String? {
        let failed = report.requiredFailures
        guard !failed.isEmpty else { return nil }
        let names = failed.map { "\($0.name) (\($0.message))" }.joined(separator: "; ")
        return "No connected apps are available, because a required app could not be reached: \(names)"
    }

    /// Builds the assistant from the user's settings (permissions, MCP servers, web access), adjusted by `overrides`.
    /// `notice` describes anything that could not be set up, or is nil.
    func makeAgent(
        computer: ComputerController?, confirm: @escaping @Sendable (String) async -> Bool,
        ask: @escaping @Sendable (String) async -> String? = { _ in nil }, overrides: AssistantOverrides = AssistantOverrides(),
        approval: (@Sendable (ApprovalRequest) async -> Bool)? = nil, askQuestions: (@Sendable ([UserQuestion]) async -> [String?])? = nil
    ) async -> (agent: Agent, notice: String?) {
        let settings = config.agent
        var options = AgentOptions()
        options.policy = overrides.policy ?? settings.permissions
        options.planFirst = overrides.planFirst ?? settings.planFirst
        options.readOnly = overrides.readOnly
        options.observer = ToolAudit.logger()
        options.approval = approval
        options.askQuestions = askQuestions
        options.profile = config.profile
        let extras = await assistantExtras(useMCP: overrides.useMCP, interaction: overrides.readOnly ? nil : mcpInteraction(confirm: confirm, ask: ask, askQuestions: askQuestions))
        options.extraTools = extras.tools
        options.hooks = extras.hooks
        return (Agent(model: baseAssistantModel, memory: memory, computer: computer, confirm: confirm, ask: ask, options: options), extras.notice)
    }

    /// Builds the read-only agent `ToolingModel` uses for a single request. There is no one to ask, so anything that
    /// needs approval is refused.
    func makeRequestAgent() async -> Agent {
        var overrides = AssistantOverrides()
        overrides.planFirst = false
        overrides.readOnly = true
        return await makeAgent(computer: requestComputer?(), confirm: { _ in false }, overrides: overrides).agent
    }

    /// How servers reach the user during an interactive run: questions go through `askQuestions` (or `ask`, one at a
    /// time), and sampling requests to the assistant model after `confirm`, redacted as for any hosted request.
    func mcpInteraction(confirm: @escaping @Sendable (String) async -> Bool, ask: @escaping @Sendable (String) async -> String?,
                        askQuestions: (@Sendable ([UserQuestion]) async -> [String?])?) -> MCPInteraction {
        let model = baseAssistantModel
        let questions: @Sendable ([UserQuestion]) async -> [String?] = askQuestions ?? { list in
            var answers: [String?] = []
            for q in list { answers.append(await ask(q.question + (q.options.isEmpty ? "" : " (\(q.options.joined(separator: " / ")))"))) }
            return answers
        }
        return MCPInteraction(
            confirm: confirm, askQuestions: questions,
            samplingTarget: model.capabilities.isLocal ? "the assistant model on this Mac" : "your assistant model (\(model.name))",
            sample: { request in
                let target = model.redactingIfHosted()
                let messages = (request.system.map { [ChatMessage.system($0)] } ?? []) + request.messages
                let text = try await target.complete(CompletionRequest(messages: messages, temperature: request.temperature, maxTokens: request.maxTokens))
                return (text, target.name)
            })
    }

    /// Expands a request written as `/app:prompt arguments` into that app's prompt. Nil when the text is not such a
    /// command or names no connected app; throws when the app has no such prompt.
    func expandAppPrompt(_ text: String) async throws -> String? {
        guard let command = MCPPromptCommand(text), !config.mcpServers.filter(\.enabled).isEmpty else { return nil }
        let manager = assistantTools.manager(for: config.mcpServers)
        if assistantTools.report == nil { assistantTools.store(await manager.connectAll()) }
        return try await manager.expand(command)
    }

    /// Drops the MCP connections and stops their processes. The next `makeAgent` reconnects.
    func shutdownAssistantTools() async {
        await assistantTools.take()?.shutdown()
    }
}
