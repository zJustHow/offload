import Foundation
import FoundationModels

/// The system's on-device model (Apple Foundation Models). Nothing is downloaded and nothing leaves the Mac. Text-only,
/// with a small context window (about 4k tokens), hence the conservative `capabilities.contextChars`.
public struct AppleOnDeviceModel: LanguageModel {
    public let name = "apple.on-device"
    public let capabilities = ModelCapabilities(vision: false, contextChars: 7_000, isLocal: true)

    public init() {}

    public static var availability: (available: Bool, reason: String) {
        switch SystemLanguageModel.default.availability {
        case .available: return (true, "available")
        case .unavailable(let reason): return (false, "\(reason)")
        }
    }

    public func complete(_ request: CompletionRequest) async throws -> String {
        let state = Self.availability
        guard state.available else { throw LLMError.unavailable("Apple on-device model: \(state.reason)") }

        // System messages become instructions; the other turns are flattened into one prompt.
        let instructions = request.messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
        let turns = request.messages.filter { $0.role != .system }
        let prompt: String
        if turns.count == 1, let only = turns.first { prompt = only.text }
        else {
            prompt = turns.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.text }.joined(separator: "\n\n")
        }

        let session = LanguageModelSession(instructions: instructions.isEmpty ? "You are a helpful assistant." : instructions)
        var options = GenerationOptions()
        if let t = request.temperature { options.temperature = t }
        if let m = request.maxTokens { options.maximumResponseTokens = m }
        do {
            let response = try await session.respond(to: prompt, options: options)
            return response.content
        } catch let error as LanguageModelSession.GenerationError {
            throw LLMError.badResponse("Apple on-device model: \(error)")
        }
    }
}
