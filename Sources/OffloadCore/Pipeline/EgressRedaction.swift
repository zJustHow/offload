import Foundation

/// Wraps a hosted model so everything it is sent passes through `PIIScan.redact` first.
///
/// Covers text that bypasses the index (profile, on-screen text, queries, chunks indexed before a pattern existed).
/// Same regexes and blind spots as ingestion (names, addresses, medical detail); images are not scanned.
public struct RedactingModel: LanguageModel {
    let inner: LanguageModel

    public init(_ inner: LanguageModel) { self.inner = inner }

    // Forwarded unchanged: callers compare model names and read capabilities.
    public var name: String { inner.name }
    public var capabilities: ModelCapabilities { inner.capabilities }

    public func complete(_ request: CompletionRequest) async throws -> String {
        try await inner.complete(redact(request))
    }

    /// Also redacts tool results and earlier tool-call arguments, which the model sees as well.
    public func completeWithTools(_ request: CompletionRequest, tools: [ToolSpec]) async throws -> ModelReply {
        try await inner.completeWithTools(redact(request), tools: tools)
    }

    /// Redacts the instructions and task text; tool output is redacted by the tool host's hooks.
    public func runTask(_ task: DelegatedTask) async throws -> String {
        var redacted = task
        redacted.system = PIIScan.redact(task.system).text
        redacted.task = PIIScan.redact(task.task).text
        return try await inner.runTask(redacted)
    }

    private func redact(_ request: CompletionRequest) -> CompletionRequest {
        var redacted = request
        redacted.messages = request.messages.map { message in
            var m = message
            m.text = PIIScan.redact(message.text).text
            m.toolResults = message.toolResults.map { r in var r = r; r.text = PIIScan.redact(r.text).text; return r }
            // Redact text and tool-use arguments in provider blocks; signed thinking blocks must stay unchanged.
            m.providerBlocks = message.providerBlocks.map { block in
                var changed = false
                switch block["type"]?.asString {
                case "text":
                    let original = block["text"]?.asString ?? ""
                    let cleaned = PIIScan.redact(original).text
                    return cleaned == original ? block : block.replacing("text", with: .string(cleaned))
                case "tool_use":
                    guard let input = block["input"] else { return block }
                    let cleaned = ArgumentRedactionHook.redact(input, changed: &changed)
                    return changed ? block.replacing("input", with: cleaned) : block
                default: return block
                }
            }
            m.toolCalls = message.toolCalls.map { c in
                var c = c
                var changed = false
                c.arguments = c.arguments.mapValues { ArgumentRedactionHook.redact($0, changed: &changed) }
                return c
            }
            return m
        }
        return redacted
    }
}

/// Wraps a remote embedder so every text is redacted before it is sent.
public struct RedactingEmbedder: Embedder {
    let inner: Embedder

    public init(_ inner: Embedder) { self.inner = inner }

    public var name: String { inner.name }

    public func embed(_ texts: [String]) async throws -> [EmbeddedVector?] {
        try await inner.embed(texts.map { PIIScan.redact($0).text })
    }
}

public extension LanguageModel {
    /// Returns `self` when inference is local or already wrapped, otherwise a `RedactingModel`.
    func redactingIfHosted() -> LanguageModel {
        capabilities.isLocal || self is RedactingModel ? self : RedactingModel(self)
    }
}

public extension URL {
    /// True for loopback hosts, the only endpoints treated as local.
    var isLoopbackHost: Bool { ["localhost", "127.0.0.1", "::1"].contains(host ?? "") }
}
