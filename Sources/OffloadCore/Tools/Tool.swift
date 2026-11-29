import Foundation

/// How much a tool can change; compare only with `covers`. Asking modes live in `PermissionMode`, never ranked against
/// tiers, since that is how a permission ladder ends up auto-allowing everything.
public enum AccessTier: String, Codable, Sendable, CaseIterable {
    /// Changes nothing.
    case readOnly = "read-only"
    /// Changes the user's own data. No built-in tool uses it.
    case write
    /// Operates the Mac or reaches outside it (input events, opening things, network).
    case act

    public var rank: Int {
        switch self { case .readOnly: return 0; case .write: return 1; case .act: return 2 }
    }
    public func covers(_ required: AccessTier) -> Bool { rank >= required.rank }
}

public enum ApprovalPolicy: Sendable, Equatable {
    case byPolicy
    /// Asks every time, even in `allow` mode, unless an `allow` rule names the tool. For third-party MCP tools and
    /// anything that sends data out.
    case always
}

public enum ToolOrigin: Sendable, Equatable {
    case builtin
    case mcp(server: String)
}

/// A tool's declaration, used for prompt listings, native definitions, MCP `tools/list` and permissions.
public struct ToolSpec: Sendable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue
    public var tier: AccessTier
    public var approval: ApprovalPolicy
    /// Listed only after `tool_search` finds it, to keep long tool lists out of a small model's context.
    public var deferred: Bool
    /// Output comes from outside (web, third-party server) and is labelled as data.
    public var untrusted: Bool
    public var origin: ToolOrigin
    /// Overrides the schema-derived argument placeholder in `promptLine`.
    public var promptExample: String?

    public init(
        name: String, description: String, inputSchema: JSONValue = JSONSchema.none, tier: AccessTier = .readOnly,
        approval: ApprovalPolicy = .byPolicy, deferred: Bool = false, untrusted: Bool = false,
        origin: ToolOrigin = .builtin, promptExample: String? = nil
    ) {
        self.name = name; self.description = description; self.inputSchema = inputSchema; self.tier = tier
        self.approval = approval; self.deferred = deferred; self.untrusted = untrusted; self.origin = origin
        self.promptExample = promptExample
    }

    /// Lowercase letters and digits only, so `Search_Memory` and `search-memory` match; models get these wrong.
    public static func canonical(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    var requiredNames: [String] { inputSchema["required"]?.asArray?.compactMap(\.asString) ?? [] }

    /// One line of the text protocol's tool list: `- name {"arg": ...}: description`.
    public var promptLine: String {
        let args = promptExample ?? Self.placeholderObject(for: inputSchema, required: requiredNames)
        return "- \(name) \(args): \(description)"
    }

    private static func placeholderObject(for schema: JSONValue, required: [String]) -> String {
        let properties = schema["properties"]?.asObject ?? [:]
        let names = required + properties.keys.filter { !required.contains($0) }.sorted()
        let parts = names.compactMap { name -> String? in
            guard let p = properties[name] else { return nil }
            let value: String
            switch p["type"]?.asString {
            case "integer", "number": value = "0"
            case "boolean": value = "false"
            case "array": value = "[...]"
            case "object": value = "{...}"
            default:
                if let e = p["enum"]?.asArray?.compactMap(\.asString), !e.isEmpty { value = e.map { "\"\($0)\"" }.joined(separator: " or ") } else { value = "\"...\"" }
            }
            return "\"\(name)\": \(value)"
        }
        return "{" + parts.joined(separator: ", ") + "}"
    }

    /// The native tool-calling definition. `act` tools gain an optional `irreversible` flag, which the dispatcher
    /// strips before execution.
    public func nativeDefinition() -> ToolSpec {
        guard tier == .act, case .object(var schema) = inputSchema else { return self }
        var properties = schema["properties"]?.asObject ?? [:]
        properties[Self.irreversibleFlag] = JSONSchema.boolean("true when this cannot be undone: sending, submitting, paying, deleting, posting, signing")
        schema["properties"] = .object(properties)
        var copy = self
        copy.inputSchema = .object(schema)
        return copy
    }

    public static let irreversibleFlag = "irreversible"
}

/// One request from a model to run a tool.
public struct ToolCall: Sendable, Equatable {
    public var id: String
    public var name: String
    public var arguments: JSONObject
    /// The model's stated reason, shown in confirmations.
    public var thought: String
    /// Set by the model; can only add a confirmation.
    public var declaredIrreversible: Bool

    public init(id: String = UUID().uuidString, name: String, arguments: JSONObject = [:], thought: String = "", declaredIrreversible: Bool = false) {
        self.id = id; self.name = name; self.arguments = arguments; self.thought = thought; self.declaredIrreversible = declaredIrreversible
    }
}

public struct ToolOutput: Sendable, Equatable {
    public var text: String
    public var image: Data?
    public var isError: Bool

    public init(_ text: String, image: Data? = nil, isError: Bool = false) {
        self.text = text; self.image = image; self.isError = isError
    }
    public static func ok(_ text: String, image: Data? = nil) -> ToolOutput { ToolOutput(text, image: image) }
    public static func error(_ text: String) -> ToolOutput { ToolOutput(text, isError: true) }
}

public protocol Tool: Sendable {
    var spec: ToolSpec { get }
    /// The tier this call requires; defaults to `spec.tier`.
    func tier(for arguments: JSONObject) -> AccessTier
    /// Wording for a confirmation or log line.
    func describe(_ arguments: JSONObject) -> String
    /// A reason the call cannot succeed, or nil. Runs before approval so the user is not asked about a doomed call.
    func preflight(_ arguments: JSONObject) async -> String?
    func execute(_ arguments: JSONObject) async throws -> ToolOutput
}

public extension Tool {
    func tier(for arguments: JSONObject) -> AccessTier { spec.tier }
    func describe(_ arguments: JSONObject) -> String { "\(spec.name)(\(arguments.summary()))" }
    func preflight(_ arguments: JSONObject) async -> String? { nil }
}

/// A tool implemented by closures.
public struct FunctionTool: Tool {
    public let spec: ToolSpec
    private let handler: @Sendable (JSONObject) async throws -> ToolOutput
    private let tierResolver: (@Sendable (JSONObject) -> AccessTier)?
    private let describer: (@Sendable (JSONObject) -> String)?
    private let preflighter: (@Sendable (JSONObject) async -> String?)?

    public init(
        _ spec: ToolSpec,
        tier: (@Sendable (JSONObject) -> AccessTier)? = nil,
        describe: (@Sendable (JSONObject) -> String)? = nil,
        preflight: (@Sendable (JSONObject) async -> String?)? = nil,
        handler: @escaping @Sendable (JSONObject) async throws -> ToolOutput
    ) {
        self.spec = spec; self.handler = handler; self.tierResolver = tier; self.describer = describe; self.preflighter = preflight
    }

    public func preflight(_ arguments: JSONObject) async -> String? { await preflighter?(arguments) }

    public func tier(for arguments: JSONObject) -> AccessTier { tierResolver?(arguments) ?? spec.tier }
    public func describe(_ arguments: JSONObject) -> String { describer?(arguments) ?? "\(spec.name)(\(arguments.summary()))" }
    public func execute(_ arguments: JSONObject) async throws -> ToolOutput { try await handler(arguments) }
}
