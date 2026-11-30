import Foundation

/// A tool call the model made through a provider's native tool calling.
public struct ModelToolCall: Sendable, Equatable {
    public var id: String
    public var name: String
    public var arguments: JSONObject
    public init(id: String, name: String, arguments: JSONObject) { self.id = id; self.name = name; self.arguments = arguments }
}

/// The answer to one `ModelToolCall`, sent back in the next user turn.
public struct ToolResultBlock: Sendable, Equatable {
    public var toolCallID: String
    public var name: String
    public var text: String
    public var images: [Data]
    public var isError: Bool
    public init(toolCallID: String, name: String, text: String, images: [Data] = [], isError: Bool = false) {
        self.toolCallID = toolCallID; self.name = name; self.text = text; self.images = images; self.isError = isError
    }
}

/// One message in a conversation sent to a `LanguageModel`.
public struct ChatMessage: Sendable, Equatable {
    public enum Role: String, Sendable { case system, user, assistant }
    public var role: Role
    public var text: String
    /// Encoded images (JPEG or PNG), sent only to models with `capabilities.vision`.
    public var images: [Data]
    /// Native tool calling: the tool calls made in an assistant message.
    public var toolCalls: [ModelToolCall]
    /// Native tool calling: results for the preceding assistant message's tool calls (user messages only).
    public var toolResults: [ToolResultBlock]
    /// Raw provider content blocks of an assistant message, replayed verbatim: Anthropic's signed `thinking` blocks
    /// must be sent back unchanged, with nothing before them edited. Empty for other providers; cleared on compaction.
    public var providerBlocks: [JSONValue]

    public init(_ role: Role, _ text: String, images: [Data] = [], toolCalls: [ModelToolCall] = [], toolResults: [ToolResultBlock] = [], providerBlocks: [JSONValue] = []) {
        self.role = role; self.text = text; self.images = images; self.toolCalls = toolCalls; self.toolResults = toolResults; self.providerBlocks = providerBlocks
    }
    public static func system(_ t: String) -> ChatMessage { .init(.system, t) }
    public static func user(_ t: String, images: [Data] = []) -> ChatMessage { .init(.user, t, images: images) }
    public static func assistant(_ t: String, toolCalls: [ModelToolCall] = [], providerBlocks: [JSONValue] = []) -> ChatMessage {
        .init(.assistant, t, toolCalls: toolCalls, providerBlocks: providerBlocks)
    }
    public static func toolResults(_ results: [ToolResultBlock]) -> ChatMessage { .init(.user, "", toolResults: results) }
}

extension Array where Element == ChatMessage {
    /// The conversation as one prompt for CLI backends: joined system text, and turns prefixed "User:"/"Assistant:"
    /// (a lone turn is passed bare).
    var flattened: (system: String?, prompt: String) {
        let system = filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
        let turns = filter { $0.role != .system }
        let prompt = turns.count == 1 ? turns[0].text : turns.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.text }.joined(separator: "\n\n")
        return (system.isEmpty ? nil : system, prompt)
    }
}

/// Input to `LanguageModel.complete` and `completeWithTools`.
public struct CompletionRequest: Sendable {
    public var messages: [ChatMessage]
    public var temperature: Double?
    public var maxTokens: Int?
    /// Requests a JSON object where the provider has a native mode; callers still validate the output.
    public var jsonMode: Bool
    /// Lets the model query Offload's index and the user profile while answering, on backends with
    /// `capabilities.canLookUp`; ignored elsewhere. Set only by question answering (`MemoryQA`).
    public var lookups: Bool

    public init(messages: [ChatMessage], temperature: Double? = nil, maxTokens: Int? = nil, jsonMode: Bool = false, lookups: Bool = false) {
        self.messages = messages; self.temperature = temperature; self.maxTokens = maxTokens; self.jsonMode = jsonMode; self.lookups = lookups
    }
}

/// What a backend supports; callers use it to choose prompts, protocols, and redaction.
public struct ModelCapabilities: Sendable {
    public var vision: Bool
    /// Conservative budget for one request's prompt, in characters.
    public var contextChars: Int
    /// True when inference stays on this Mac (on-device, or a server on localhost).
    public var isLocal: Bool
    /// Supports native tool calling (`completeWithTools`); otherwise the agent uses its JSON text protocol.
    public var nativeTools: Bool
    /// Can search Offload's index during a request (a subscription CLI connected to the read-only MCP server).
    public var canLookUp: Bool
    /// Runs whole tasks itself (`runTask`), calling the assistant's tools back through a `ToolHost`.
    public var runsOwnLoop: Bool
    /// Sends tool screenshots to a backend that runs its own loop, independently of `vision`. Opt-in, because
    /// screenshots cannot be scanned for card numbers or passwords.
    public var taskVision: Bool
    public init(vision: Bool = false, contextChars: Int, isLocal: Bool, nativeTools: Bool = false, canLookUp: Bool = false, runsOwnLoop: Bool = false, taskVision: Bool = false) {
        self.vision = vision; self.contextChars = contextChars; self.isLocal = isLocal; self.nativeTools = nativeTools; self.canLookUp = canLookUp; self.runsOwnLoop = runsOwnLoop; self.taskVision = taskVision
    }
}

/// Token usage reported by the provider. `cacheReadInputTokens` staying zero across a run means the prefix changes.
public struct ModelUsage: Sendable, Equatable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheCreationInputTokens: Int
    public var cacheReadInputTokens: Int
    public init(inputTokens: Int = 0, outputTokens: Int = 0, cacheCreationInputTokens: Int = 0, cacheReadInputTokens: Int = 0) {
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens; self.cacheReadInputTokens = cacheReadInputTokens
    }
}

/// A whole task handed to a backend that runs its own loop (`ModelCapabilities.runsOwnLoop`).
public struct DelegatedTask: Sendable {
    public var system: String
    public var task: String
    /// Where the backend reaches this process's tools; `tools` lists the bridge tool names it may call.
    public var endpoint: ToolHost.Endpoint
    public var tools: [String]
    public var timeout: TimeInterval
    /// Images attached to the task (e.g. a screenshot), for backends with `taskVision`.
    public var images: [Data]
    /// Turns (API round-trips) after which the backend stops by itself and throws `LLMError.turnLimit`. A backstop:
    /// the agent asks the model to stop sooner, through `onTurn` and the tool host. nil for no limit.
    public var maxTurns: Int?
    /// Called with the turn's number (from 1) as each of the backend's turns begins, where it can tell.
    public var onTurn: (@Sendable (Int) -> Void)?
    public init(system: String, task: String, endpoint: ToolHost.Endpoint, tools: [String], timeout: TimeInterval = 900, images: [Data] = [],
                maxTurns: Int? = nil, onTurn: (@Sendable (Int) -> Void)? = nil) {
        self.system = system; self.task = task; self.endpoint = endpoint; self.tools = tools; self.timeout = timeout; self.images = images
        self.maxTurns = maxTurns; self.onTurn = onTurn
    }
}

/// A model's reply to a tool-enabled request: text plus zero or more tool calls.
public struct ModelReply: Sendable, Equatable {
    public var text: String
    public var toolCalls: [ModelToolCall]
    /// Normalized stop reason: `end_turn`, `tool_use`, `max_tokens` (tool calls may be incomplete), `refusal`, or nil.
    public var stopReason: String?
    public var usage: ModelUsage?
    /// See `ChatMessage.providerBlocks`.
    public var providerBlocks: [JSONValue]
    public init(text: String, toolCalls: [ModelToolCall] = [], stopReason: String? = nil, usage: ModelUsage? = nil, providerBlocks: [JSONValue] = []) {
        self.text = text; self.toolCalls = toolCalls; self.stopReason = stopReason; self.usage = usage; self.providerBlocks = providerBlocks
    }
}

/// A chat model backend: an HTTP API, a subscription CLI, or the on-device model.
public protocol LanguageModel: Sendable {
    var name: String { get }
    var capabilities: ModelCapabilities { get }
    func complete(_ request: CompletionRequest) async throws -> String
    /// Runs one turn with native tool calling. Called only when `capabilities.nativeTools` is true.
    func completeWithTools(_ request: CompletionRequest, tools: [ToolSpec]) async throws -> ModelReply
    /// Runs a whole task via `task.endpoint`; returns the final message. Called only if `capabilities.runsOwnLoop`.
    func runTask(_ task: DelegatedTask) async throws -> String
}

public extension LanguageModel {
    func completeWithTools(_ request: CompletionRequest, tools: [ToolSpec]) async throws -> ModelReply {
        throw LLMError.unavailable("\(name) does not support native tool calling")
    }

    func runTask(_ task: DelegatedTask) async throws -> String {
        throw LLMError.unavailable("\(name) cannot carry out a task by itself")
    }

    func complete(system: String, user: String, jsonMode: Bool = false, temperature: Double? = 0.2) async throws -> String {
        try await complete(CompletionRequest(messages: [.system(system), .user(user)], temperature: temperature, jsonMode: jsonMode))
    }
}
