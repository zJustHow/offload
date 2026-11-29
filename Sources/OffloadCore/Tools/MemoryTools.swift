import Foundation

/// The tools that read what Offload indexed and what the user wrote about themselves. The agent
/// and the MCP server use the same ones, so a fix or a limit applies to both.
public enum MemoryTools {
    public static func searchMemory(_ memory: MemoryService) -> Tool {
        FunctionTool(ToolSpec(
            name: "search_memory",
            description: "Search excerpts of the user's files, mail, messages, notes and calendar by meaning and by exact terms (names, ids, amounts).",
            inputSchema: JSONSchema.object(["query": JSONSchema.string("what to look for"), "limit": JSONSchema.integer("how many results, 1 to 10", minimum: 1, maximum: 10)], required: ["query"]),
            promptExample: #"{"query": "...", "limit": 5}"#
        ), describe: { "search_memory(query=\($0.string("query") ?? ""))" }) { args in
            guard let q = args.string("query"), !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .error("query is required") }
            var opts = SearchOptions()
            opts.limit = min(10, max(1, args.int("limit") ?? 5))
            return .ok(MemoryService.render(try await memory.search(q, options: opts)))
        }
    }

    public static func readItem(_ memory: MemoryService) -> Tool {
        FunctionTool(ToolSpec(
            name: "read_item",
            description: "The original text behind a search result (its id is shown as item=...), and where it came from.",
            inputSchema: JSONSchema.object(["id": JSONSchema.string("the item id from a search result")], required: ["id"]),
            promptExample: #"{"id": "..."}"#
        )) { args in
            guard let id = args.string("id"), let item = try memory.item(id: id) else { return .error("item not found") }
            return .ok("\(item.title) (\(item.kind.rawValue)) \(item.uri)\nOriginal text:\n\(item.rawText)")
        }
    }

    /// What the user wrote about themselves on the Profile page.
    public static func getProfile(_ profile: UserProfile) -> Tool {
        FunctionTool(ToolSpec(
            name: "get_profile",
            description: "Who the user is, in their own words: name, contact details, occupation, languages and anything else they chose to write down. Call it when personal context would help.",
            inputSchema: JSONSchema.none
        )) { _ in .ok(profile.promptSection ?? "(the user has not filled in a profile)") }
    }
}
