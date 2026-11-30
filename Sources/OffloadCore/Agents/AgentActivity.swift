import Foundation

/// Human-readable label and SF Symbol for one agent step, shown live in the notch.
///
/// Titles are derived from the tool name and arguments, never from tool output. Model-written fragments (queries,
/// names) are cut to one short line and dropped if they look like PII or secrets. Typed text is never shown.
public struct AgentActivity: Equatable, Sendable {
    /// Present-tense description ("Opening Mail").
    public var title: String
    /// SF Symbol name for the step kind.
    public var symbol: String

    public init(title: String, symbol: String) { self.title = title; self.symbol = symbol }

    /// Bookkeeping tools that are not shown as steps (the checklist is rendered separately).
    public static let hiddenTools: Set<String> = ["todo_write", "tool_search", "finish"]

    /// Maximum length, in characters, of a model-written fragment inside a title.
    static let quoteLimit = 40

    /// Returns the step's activity, or nil for `hiddenTools`.
    public static func describe(_ a: AgentAction) -> AgentActivity? {
        guard !hiddenTools.contains(a.tool) else { return nil }
        return label(a)
    }

    /// Returns the step's title, including for `hiddenTools` (used by logs and the run log).
    public static func title(_ a: AgentAction) -> String { label(a).title }

    private static func label(_ a: AgentAction) -> AgentActivity {
        func arg(_ k: String) -> String? { a.args.string(k).flatMap(safeQuote) }
        func host(_ k: String) -> String? { a.args.string(k).flatMap { URL(string: $0)?.host }.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }.flatMap(safeQuote) }

        switch a.tool {
        case "search_memory":
            return .init(title: arg("query").map { "Searching your memory for “\($0)”" } ?? "Searching your memory", symbol: "magnifyingglass")
        case "get_profile":
            return .init(title: "Reading your profile", symbol: "person.text.rectangle")
        case "read_item", "open_source":
            return .init(title: "Looking at the original", symbol: "doc.richtext")
        case "screenshot", "screen_text", "ui_tree":
            return .init(title: "Looking at the screen", symbol: "eye")
        case "click", "press":
            return .init(title: "Clicking", symbol: "cursorarrow.click")
        case "type", "set_value":
            return .init(title: "Typing", symbol: "keyboard")
        case "key":
            let combo = a.args.string("combo").map(keyGlyphs) ?? ""
            return .init(title: combo.isEmpty ? "Pressing a key" : "Pressing \(combo)", symbol: "command")
        case "scroll":
            return .init(title: "Scrolling", symbol: "scroll")
        case "open_app":
            return .init(title: arg("name").map { "Opening \($0)" } ?? "Opening an app", symbol: "macwindow")
        case "open_url":
            return .init(title: host("url").map { "Opening \($0)" } ?? "Opening a web page", symbol: "safari")
        case "ask_user":
            let count = Agent.questions(in: a.args).count
            return .init(title: count > 1 ? "Asking you \(count) questions" : "Asking you a question", symbol: "questionmark.bubble")
        case "web_fetch":
            return .init(title: host("url").map { "Reading \($0)" } ?? "Reading a web page", symbol: "globe")
        case "web_search":
            return .init(title: arg("query").map { "Searching the web for “\($0)”" } ?? "Searching the web", symbol: "magnifyingglass")
        case "todo_write":
            return .init(title: "Updating its checklist", symbol: "checklist")
        case "exit_plan_mode":
            return .init(title: "Showing you its plan", symbol: "list.bullet.rectangle")
        case "tool_search":
            return .init(title: "Looking for a tool", symbol: "magnifyingglass")
        case "finish":
            return .init(title: "Finishing", symbol: "checkmark")
        case "list_mcp_resources", "read_mcp_resource":
            return .init(title: "Reading from a connected app", symbol: "link")
        default:
            if let server = mcpServer(a.tool) { return .init(title: "Using \(server)", symbol: "link") }
            // Unknown tool: use the first line of the model's reason if safe, else a generic title.
            let thought = a.thought.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return .init(title: safeQuote(thought, limit: 60) ?? "Using a tool", symbol: "wrench.and.screwdriver")
        }
    }

    /// Returns `text` as one line truncated to `quoteLimit`, without control or bidi-override characters; nil if empty
    /// or if it contains high-risk PII or a secret.
    static func safeQuote(_ text: String) -> String? { safeQuote(text, limit: quoteLimit) }

    static func safeQuote(_ text: String, limit: Int) -> String? {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .filter { !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value) } }
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !PIIScan.containsHighRiskPII(line), !looksLikeSecret(line) else { return nil }
        guard line.count > limit else { return line }
        return String(line.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static let secret = try! NSRegularExpression(
        pattern: #"(password|passwd|token|secret|api[ _-]?key|bearer|authorization)\s*[:=]|\b(sk|ghp|gho|xox[abp])[-_][A-Za-z0-9_-]{8,}"#, options: [.caseInsensitive])
    private static func looksLikeSecret(_ s: String) -> Bool {
        secret.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Formats a key combo with macOS glyphs in standard modifier order ("cmd+shift+t" → "⇧⌘T").
    static func keyGlyphs(_ combo: String) -> String {
        let parts = combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let key = parts.last else { return "" }
        let modifiers: [(names: Set<String>, glyph: String)] = [
            (["ctrl", "control"], "⌃"), (["alt", "option", "opt"], "⌥"), (["shift"], "⇧"), (["cmd", "command"], "⌘"),
        ]
        let held = Set(parts.dropLast())
        let prefix = modifiers.filter { !$0.names.isDisjoint(with: held) }.map(\.glyph).joined()
        let keys: [String: String] = [
            "return": "↩", "enter": "↩", "tab": "⇥", "space": "Space", "escape": "esc", "esc": "esc", "delete": "⌫", "backspace": "⌫",
            "up": "↑", "down": "↓", "left": "←", "right": "→", "pageup": "Page Up", "pagedown": "Page Down", "home": "Home", "end": "End",
        ]
        let name = keys[key] ?? (key.count == 1 ? key.uppercased() : key.capitalized)
        return prefix + name
    }

    /// Returns the title-cased server name for tools named `mcp__<server>__<tool>`, else nil.
    static func mcpServer(_ tool: String) -> String? {
        guard tool.hasPrefix("mcp__") else { return nil }
        let rest = tool.dropFirst(5)
        guard let end = rest.range(of: "__") else { return nil }
        let server = rest[..<end.lowerBound].replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let words = server.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}
