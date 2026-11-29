import Foundation

/// A local stdio MCP server (newline-delimited JSON-RPC 2.0) exposing Offload's index to clients such as Claude Code.
/// Its three tools run through `ToolDispatcher` under a read-only policy, with all output redacted, because the client
/// is a model this app does not control.
public final class MCPServer: @unchecked Sendable {
    public static let serverName = "offload"
    public static let serverVersion = "0.2.0"
    /// Kept equal to the registry by a test, because `ClaudeCLIModel` allows exactly these tools.
    public static let toolNames = ["get_profile", "search_memory", "read_item"]

    let registry: ToolRegistry
    private let dispatcher: ToolDispatcher

    public init(memory: MemoryService, profile: UserProfile = UserProfile(), observer: (@Sendable (ToolEvent) -> Void)? = nil) {
        let registry = ToolRegistry([
            MemoryTools.getProfile(profile), MemoryTools.searchMemory(memory), MemoryTools.readItem(memory),
        ])
        self.registry = registry
        // Chunks are already redacted at ingestion; output is scanned again as for any hosted model.
        self.dispatcher = ToolDispatcher(registry: registry, policy: .readOnly, hooks: [OutputRedactionHook()], observer: observer)
    }

    // MARK: - Transport

    /// Serves requests from stdin until EOF. Stdout carries only protocol messages.
    public func runStdio() async {
        while let line = readLine(strippingNewline: true) {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if let response = await handle(line) {
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
            }
        }
    }

    /// Handles one JSON-RPC message and returns the response line, or nil for notifications.
    public func handle(_ line: String) async -> String? {
        guard let data = line.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Self.error(id: NSNull(), code: -32700, message: "Parse error")
        }
        let id = obj["id"]            // Number, string, or absent (notification).
        guard let method = obj["method"] as? String else {
            return id == nil ? nil : Self.error(id: id!, code: -32600, message: "Invalid Request")
        }
        let params = obj["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            guard let id else { return nil }
            let version = params["protocolVersion"] as? String ?? "2025-03-26"
            return Self.result(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": Self.serverName, "version": Self.serverVersion],
                "instructions": "The user's own files, mail, messages, notes and calendar, searchable on their Mac. get_profile says who the user is in their own words; search_memory finds excerpts by meaning or exact term; read_item returns the original text behind a search result.",
            ])
        case "ping":
            return id.map { Self.result(id: $0, [:]) } ?? nil
        case "tools/list":
            return id.map { Self.result(id: $0, ["tools": Self.toolList(registry.specs)]) } ?? nil
        case "tools/call":
            guard let id else { return nil }
            guard let name = params["name"] as? String else { return Self.error(id: id, code: -32602, message: "Missing tool name") }
            let args = JSONValue(any: params["arguments"] as? [String: Any] ?? [:]).asObject ?? [:]
            let result = await dispatcher.dispatch(ToolCall(name: name, arguments: args))
            return Self.result(id: id, ["content": [["type": "text", "text": result.output.text]], "isError": result.output.isError])
        default:
            if method.hasPrefix("notifications/") { return nil }
            return id.map { Self.error(id: $0, code: -32601, message: "Method not found: \(method)") } ?? nil
        }
    }

    // MARK: - Tools

    static func toolList(_ specs: [ToolSpec]) -> [[String: Any]] {
        specs.map { spec in
            [
                "name": spec.name,
                "description": spec.description,
                "inputSchema": spec.inputSchema.anyValue,
                "annotations": ["readOnlyHint": spec.tier == .readOnly, "destructiveHint": false, "openWorldHint": false],
            ]
        }
    }

    // MARK: - JSON-RPC helpers

    static func result(id: Any, _ result: [String: Any]) -> String { encode(["jsonrpc": "2.0", "id": id, "result": result]) }
    static func error(id: Any, code: Int, message: String) -> String {
        encode(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }
    private static func encode(_ obj: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
