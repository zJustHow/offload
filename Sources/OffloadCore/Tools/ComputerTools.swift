import Foundation

/// Tools that observe and operate the Mac through a `ComputerController`.
public enum ComputerTools {
    /// `vision`: whether the model accepts images. Without it, screenshots are not attached and OCR text is used.
    public static func make(computer: ComputerController, memory: MemoryService, vision: Bool) -> [Tool] {
        /// Result of a position-based action: a fresh screenshot when the model has vision, else just `what`.
        @Sendable func acted(_ what: String) async throws -> ToolOutput {
            try await Task.sleep(nanoseconds: 400_000_000)
            let shot = try await computer.screenshot()
            return vision ? .ok(what + "; new screenshot attached", image: shot) : .ok(what)
        }

        /// The front window's numbered accessibility controls, or a screenshot (image or OCR text) when there are none.
        @Sendable func look(_ what: String) async throws -> ToolOutput {
            let lead = what.isEmpty ? "" : what + ". "
            var why = ""
            do {
                let tree = try await computer.uiSnapshot()
                if tree.isUsable { return .ok(lead + "Front window now:\n" + tree.rendered + "\n(take a screenshot if what you need is not listed)") }
                why = "\(tree.app) shows no controls to accessibility here, so this is a screenshot instead"
            } catch { why = "the controls could not be read (\(error)), so this is a screenshot instead" }
            let shot = try await computer.screenshot()
            if vision { return .ok(lead + why + "; click by position in it.", image: shot) }
            guard let text = try? OCR.recognize(imageData: shot) else { return .ok(lead + why + ", which could not be read") }
            return .ok(lead + why + ". Text on screen:\n" + text)
        }

        /// Names a control for approvals by its label in the last tree, not by its number.
        @Sendable func named(_ args: JSONObject) -> String {
            guard let id = args.int("id") else { return "an unknown control" }
            return "[\(id)] " + (computer.elementName(id) ?? "a control from an earlier ui_tree")
        }

        return [
            FunctionTool(ToolSpec(
                name: "open_source", description: "open an original file listed in a search result",
                inputSchema: JSONSchema.object(["uri": JSONSchema.string("the file path shown in a search result")], required: ["uri"]), tier: .act,
                promptExample: #"{"uri": "..."}"#
            )) { args in
                guard let uri = args.string("uri"), try memory.isKnownSource(uri: uri) else {
                    return .error("that is not a known source; only items returned by search_memory can be opened")
                }
                guard uri.hasPrefix("/") else { return .error("this source (\(uri)) cannot be opened directly; use open_app") }
                try await computer.openFile(path: uri)
                return .ok("opened \(uri)", image: try await computer.screenshot())
            },
            FunctionTool(ToolSpec(
                name: "ui_tree", description: "list the front window's controls and text, each control with an id for press and set_value; look with this first (falls back to a screenshot when the app shows no controls)",
                promptExample: "{}"
            )) { _ in try await look("") },
            FunctionTool(ToolSpec(
                name: "press", description: "press a control from the last ui_tree by its id: a button, link, checkbox, tab or menu item; a text field is focused so you can type into it",
                inputSchema: JSONSchema.object(["id": JSONSchema.integer("the number in [ ] from ui_tree")], required: ["id"]), tier: .act,
                promptExample: #"{"id": 3}"#
            ), describe: { "press \(named($0))" }) { args in
                guard let id = args.int("id") else { return .error("id is required") }
                let did = try await computer.press(element: id)
                try await Task.sleep(nanoseconds: 400_000_000)
                return try await look(did)
            },
            FunctionTool(ToolSpec(
                name: "set_value", description: "replace the text of a field from the last ui_tree by its id (if the app ignores it, press the field and use type)",
                inputSchema: JSONSchema.object(["id": JSONSchema.integer("the number in [ ] from ui_tree"), "text": JSONSchema.string()], required: ["id", "text"]), tier: .act,
                promptExample: #"{"id": 3, "text": "..."}"#
            ), describe: { "set \(named($0)) to \"\(($0.string("text") ?? "").prefix(200))\"" }) { args in
                guard let id = args.int("id"), let text = args.string("text") else { return .error("id and text are required") }
                let did = try await computer.setValue(element: id, to: text)
                try await Task.sleep(nanoseconds: 300_000_000)
                return try await look(did)
            },
            FunctionTool(ToolSpec(
                name: "screenshot", description: "look at the screen as a picture (click coordinates are pixels in it); use it when ui_tree does not show what you need", promptExample: "{}"
            )) { _ in
                let shot = try await computer.screenshot()
                return vision ? .ok("screenshot attached", image: shot) : .ok("this model cannot see images; use ui_tree or screen_text")
            },
            FunctionTool(ToolSpec(name: "screen_text", description: "read the text on screen from a screenshot, when ui_tree does not show it", promptExample: "{}")) { _ in
                .ok(try OCR.recognize(imageData: try await computer.screenshot()))
            },
            FunctionTool(ToolSpec(
                name: "click", description: "click at a pixel position of the last screenshot",
                inputSchema: JSONSchema.object(["x": JSONSchema.integer(), "y": JSONSchema.integer(), "double": JSONSchema.boolean("double-click")], required: ["x", "y"]), tier: .act,
                promptExample: #"{"x": 0, "y": 0, "double": false}"#
            )) { args in
                guard let x = args.int("x"), let y = args.int("y") else { return .error("x and y are required") }
                try await computer.click(x: x, y: y, double: args.bool("double") ?? false)
                return try await acted("clicked (\(x), \(y))")
            },
            FunctionTool(ToolSpec(
                name: "type", description: "type text into the focused field",
                inputSchema: JSONSchema.object(["text": JSONSchema.string()], required: ["text"]), tier: .act, promptExample: #"{"text": "..."}"#
            )) { args in
                guard let t = args.string("text") else { return .error("text is required") }
                try await computer.type(t)
                return try await acted("typed \(t.count) characters")
            },
            FunctionTool(ToolSpec(
                name: "key", description: "press a key combination",
                inputSchema: JSONSchema.object(["combo": JSONSchema.string("for example cmd+l, return, escape")], required: ["combo"]), tier: .act,
                promptExample: #"{"combo": "cmd+l"}"#
            ), describe: { args in
                // Approvals say where the key lands (`press return in text field "Message"`).
                let combo = args.string("combo") ?? ""
                return computer.focusedControl().map { "press \(combo) in \($0.name)" } ?? "key(combo=\(combo))"
            }) { args in
                guard let c = args.string("combo") else { return .error("combo is required") }
                try await computer.key(c)
                return try await acted("pressed \(c)")
            },
            FunctionTool(ToolSpec(
                name: "scroll", description: "scroll the window under the pointer (move the pointer over it first, for example by clicking it)",
                inputSchema: JSONSchema.object(["dx": JSONSchema.integer("negative scrolls right"), "dy": JSONSchema.integer("negative scrolls down, by that many pixels")]), tier: .act,
                promptExample: #"{"dx": 0, "dy": -300}"#
            )) { args in
                try await computer.scroll(dx: args.int("dx") ?? 0, dy: args.int("dy") ?? 0)
                return try await acted("scrolled")
            },
            FunctionTool(ToolSpec(
                name: "open_app", description: "open or switch to an application",
                inputSchema: JSONSchema.object(["name": JSONSchema.string()], required: ["name"]), tier: .act, promptExample: #"{"name": "Safari"}"#
            )) { args in
                guard let n = args.string("name") else { return .error("name is required") }
                try await computer.openApp(n)
                try await Task.sleep(nanoseconds: 600_000_000)
                return try await look("opened \(n)")
            },
            FunctionTool(ToolSpec(
                name: "open_url", description: "open a web or mail link in the default app",
                inputSchema: JSONSchema.object(["url": JSONSchema.string("an http, https or mailto URL")], required: ["url"]), tier: .act, promptExample: #"{"url": "https://..."}"#
            )) { args in
                // Blocks file:, javascript: and custom schemes that launch apps.
                guard let s = args.string("url"), let url = URL(string: s), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else {
                    return .error("only http(s) and mailto URLs may be opened")
                }
                try await computer.openURL(url)
                return try await acted("opened \(s)")
            },
        ]
    }
}
