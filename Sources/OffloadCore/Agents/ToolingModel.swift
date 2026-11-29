import Foundation

/// The one way a request reaches a hosted model: with the assistant's tools.
///
/// Every caller (the intent recognizer, the reply drafter, the proactive planner, question answering) sends its request
/// as before; this wrapper hands it to an `Agent` built for that request (`Agent.complete`), so the model may look things
/// up in memory, read the screen, use the web or a connected app on the way to its answer. The agent is read-only
/// (`AgentOptions.readOnly`): a request returns a result, and anything that would change something (a click, typing,
/// sending) is refused, so nothing is done that the user has not confirmed. Each tool call is written to the audit log.
///
/// A model that stays on this Mac, or one that can take no tools (no native tool calling and no loop of its own), is
/// sent the request as it is. The assistant's own run (`Agent.run`) talks to `inner` directly.
public struct ToolingModel: LanguageModel {
    public let inner: LanguageModel
    /// Builds the agent for one request; nil sends the request without tools.
    let makeAgent: @Sendable () async -> Agent?

    public init(inner: LanguageModel, makeAgent: @escaping @Sendable () async -> Agent?) {
        self.inner = inner; self.makeAgent = makeAgent
    }

    public var name: String { inner.name }
    /// A backend that runs its own loop and may be shown pictures (`taskVision`) gets a request's screenshot with it,
    /// so callers that attach one when the model can see (`vision`) attach it.
    public var capabilities: ModelCapabilities {
        var c = inner.capabilities
        if usesTools, c.runsOwnLoop, c.taskVision { c.vision = true }
        return c
    }

    /// Whether a request to this model goes out with tools.
    public var usesTools: Bool {
        // The inner model's own capabilities: `capabilities` above depends on this.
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
