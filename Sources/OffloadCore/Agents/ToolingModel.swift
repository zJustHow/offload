import Foundation

/// Wraps the assistant model so each plain request (intent recognizer, reply drafter, proactive planner, `MemoryQA`)
/// is answered by a per-request `Agent` (`Agent.complete`) that may use the assistant's tools: memory, screen, web,
/// connected apps.
///
/// The agent is `readOnly`: acting tools (click, type, send) are refused, so a request never does anything the user
/// has not approved. Tool calls go to the audit log. Local models and models with neither native tools nor their own
/// loop get the request unchanged. `Agent.run` uses `inner` directly.
public struct ToolingModel: LanguageModel {
    public let inner: LanguageModel
    /// Builds the agent for one request; returning nil sends the request without tools.
    let makeAgent: @Sendable () async -> Agent?

    public init(inner: LanguageModel, makeAgent: @escaping @Sendable () async -> Agent?) {
        self.inner = inner; self.makeAgent = makeAgent
    }

    public var name: String { inner.name }
    /// Reports `vision` for a delegated backend with `taskVision`, so callers attach their screenshot to the request.
    public var capabilities: ModelCapabilities {
        var c = inner.capabilities
        if usesTools, c.runsOwnLoop, c.taskVision { c.vision = true }
        return c
    }

    /// Whether requests are sent with tools: hosted models with native tools or their own loop.
    public var usesTools: Bool {
        // Uses `inner.capabilities`, since `capabilities` depends on this property.
        let c = inner.capabilities
        return !c.isLocal && (c.runsOwnLoop || c.nativeTools)
    }

    public func complete(_ request: CompletionRequest) async throws -> String {
        guard usesTools, let agent = await makeAgent() else { return try await inner.complete(request) }
        return try await agent.complete(request)
    }

    public func completeWithTools(_ request: CompletionRequest, tools: [ToolSpec]) async throws -> ModelReply {
        try await inner.completeWithTools(request, tools: tools)
    }

    public func runTask(_ task: DelegatedTask) async throws -> String {
        try await inner.runTask(task)
    }
}
