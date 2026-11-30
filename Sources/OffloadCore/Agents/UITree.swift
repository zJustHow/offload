import CoreGraphics
import Foundation

/// One unfiltered accessibility-tree node, read by `MacComputerController` or built by tests. Frames are in global
/// screen points, origin top-left.
public struct RawUINode: Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var description: String?
    public var value: String?
    public var placeholder: String?
    public var help: String?
    public var enabled = true
    public var focused = false
    public var selected = false
    public var frame: CGRect?
    public var children: [RawUINode] = []
    /// Index of the live element in the controller's table, used to resolve model-facing ids.
    public var ref: Int = -1

    public init(role: String, subrole: String? = nil, title: String? = nil, description: String? = nil, value: String? = nil,
                placeholder: String? = nil, help: String? = nil, enabled: Bool = true, focused: Bool = false, selected: Bool = false,
                frame: CGRect? = nil, children: [RawUINode] = [], ref: Int = -1) {
        self.role = role; self.subrole = subrole; self.title = title; self.description = description; self.value = value
        self.placeholder = placeholder; self.help = help; self.enabled = enabled; self.focused = focused; self.selected = selected
        self.frame = frame; self.children = children; self.ref = ref
    }
}

/// One element as shown to the model: an actionable control (non-nil `id`) or readable text.
public struct UIElementInfo: Sendable, Equatable {
    public var id: Int?
    public var role: String
    public var label: String
    public var value: String?
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    /// Centre in screenshot pixels, usable with `click`; nil if off the captured display.
    public var center: CGPoint?
    public var ref: Int

    /// Display name such as `button "Send"`, used in approvals and logs.
    public var name: String { label.isEmpty ? role : "\(role) \"\(label)\"" }
}

/// The control with keyboard focus in the front app, read when the risk backstop checks a key press.
public struct FocusedControl: Sendable, Equatable {
    /// Accessibility role, such as `AXComboBox`.
    public var role: String
    /// Display name such as `combo box "Graduation year"`.
    public var name: String
    /// Whether its list of choices is open (`AXExpanded`).
    public var expanded: Bool

    public init(role: String, name: String, expanded: Bool = false) { self.role = role; self.name = name; self.expanded = expanded }

    /// Whether Return here picks the highlighted choice of an open list rather than submitting the form. A closed
    /// combo box is left out: Return there reaches the form, as in a text field.
    public var returnPicksChoice: Bool { expanded && ["AXComboBox", "AXPopUpButton", "AXMenuButton"].contains(role) }
}

/// Numbered controls and text of the front window. Ids are valid until the tree is read again.
public struct UISnapshot: Sendable, Equatable {
    public var app: String
    public var window: String
    public var elements: [UIElementInfo]
    /// Number of elements left out because of the size cap or a truncated read.
    public var omitted: Int

    public init(app: String, window: String, elements: [UIElementInfo], omitted: Int = 0) {
        self.app = app; self.window = window; self.elements = elements; self.omitted = omitted
    }

    /// Whether any control is actionable. Apps that draw their own UI (games, canvases, some cross-platform apps)
    /// expose an empty group, so the caller falls back to a screenshot.
    public var isUsable: Bool { elements.contains { $0.id != nil } }

    public func element(_ id: Int) -> UIElementInfo? { elements.first { $0.id == id } }

    public var rendered: String {
        var lines = ["\(app) — \(window.isEmpty ? "front window" : "window \"\(window)\"")"]
        guard isUsable else {
            lines.append("(this app shows no controls to accessibility here; take a screenshot instead)")
            return lines.joined(separator: "\n")
        }
        for e in elements {
            var line = e.id.map { "[\($0)] " } ?? ""
            line += e.role
            if !e.label.isEmpty { line += " \"\(e.label)\"" }
            if let v = e.value { line += " = \"\(v)\"" }
            var states: [String] = []
            if !e.enabled { states.append("disabled") }
            if e.focused { states.append("focused") }
            if e.selected { states.append("selected") }
            if !states.isEmpty { line += " (\(states.joined(separator: ", ")))" }
            if e.id != nil, let c = e.center { line += " @\(Int(c.x)),\(Int(c.y))" }
            lines.append(line)
        }
        if omitted > 0 { lines.append("(\(omitted) more not listed; take a screenshot to see the rest)") }
        return lines.joined(separator: "\n")
    }
}

/// Reduces a raw accessibility tree to the model's list: drops containers, numbers controls, folds label text into its
/// control, and skips elements scrolled out of view.
public enum UITreeBuilder {
    /// Actionable roles and their display names.
    static let controls: [String: String] = [
        "AXButton": "button", "AXCheckBox": "checkbox", "AXRadioButton": "radio button", "AXPopUpButton": "pop-up button",
        "AXMenuButton": "menu button", "AXComboBox": "combo box", "AXTextField": "text field", "AXTextArea": "text area",
        "AXSlider": "slider", "AXLink": "link", "AXMenuItem": "menu item", "AXMenuBarItem": "menu", "AXDisclosureTriangle": "disclosure triangle",
        "AXIncrementor": "stepper", "AXColorWell": "color well", "AXDateField": "date field", "AXRow": "row",
    ]
    static let subroles: [String: String] = [
        "AXSearchField": "search field", "AXSecureTextField": "password field", "AXSwitch": "switch", "AXTabButton": "tab",
        "AXCloseButton": "close button", "AXMinimizeButton": "minimize button", "AXZoomButton": "zoom button", "AXFullScreenButton": "full screen button",
        "AXToggle": "toggle", "AXSortButton": "sort button",
    ]
    /// Roles that clip their content to their frame; children outside it are skipped.
    static let clipping: Set<String> = ["AXScrollArea", "AXList", "AXTable", "AXOutline", "AXBrowser", "AXWebArea"]
    static let textRoles: Set<String> = ["AXStaticText", "AXHeading"]
    /// Controls whose label usually lives in child text (web links, table rows).
    static let labelledByChildren: Set<String> = ["AXLink", "AXRow", "AXButton", "AXMenuItem", "AXRadioButton", "AXPopUpButton", "AXMenuButton"]
    static let textFields: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXDateField"]

    public static let maxElements = 150
    static let maxLabel = 80
    static let maxValue = 120

    /// Builds a snapshot from `window`. `toPixels` maps a global point to screenshot pixels, or nil if off-display.
    public static func build(app: String, window: RawUINode, maxElements: Int = maxElements,
                             toPixels: (CGPoint) -> CGPoint? = { $0 }) -> UISnapshot {
        var out: [UIElementInfo] = []
        var nextID = 1, omitted = 0

        func add(_ info: UIElementInfo) {
            // Text that repeats the words of the entry beside it (a form label next to its field, a choice's caption,
            // a heading's own words) says nothing new, and the model pays for every line.
            if let last = out.last, sameWords(last.label, info.label) {
                if info.role == "text" { return }
                if last.role == "text" { out.removeLast() }
            }
            guard out.count < maxElements else { omitted += 1; return }
            var info = info
            if info.id != nil { info.id = nextID; nextID += 1 }
            out.append(info)
        }

        func visit(_ node: RawUINode, clip: CGRect?) {
            // Skip zero-sized and clipped elements. Frameless elements are kept: some apps omit frames on containers
            // with visible children.
            if let f = node.frame {
                if f.width <= 0 || f.height <= 0 { return }
                if let clip, !clip.intersects(f) { return }
            }
            // Scroll bar parts are unnamed buttons; the scroll tool handles scrolling.
            if node.role == "AXScrollBar" { return }
            let role = node.subrole.flatMap { subroles[$0] } ?? controls[node.role]
            if let role {
                var label = own(label: node)
                var consumed = false
                if label.isEmpty, labelledByChildren.contains(node.role) {
                    label = Self.text(in: node.children, limit: maxLabel)
                    consumed = !label.isEmpty
                }
                let secure = node.subrole == "AXSecureTextField"
                // Toggle values (0/1) are shown as "selected"; password values are never exposed.
                let toggles = ["AXCheckBox", "AXRadioButton"].contains(node.role)
                let value = secure || toggles ? nil : node.value.flatMap { $0.isEmpty ? nil : clean($0, limit: maxValue) }
                let selected = node.selected || (toggles && node.value == "1")
                if textFields.contains(node.role), value == nil, !secure, let p = node.placeholder, !p.isEmpty, label.isEmpty { label = clean(p, limit: maxLabel) }
                add(UIElementInfo(id: 0, role: role, label: label, value: value, enabled: node.enabled, focused: node.focused,
                                  selected: selected, center: center(node.frame, toPixels), ref: node.ref))
                // Text already used as the label is not listed again; nested controls are still visited.
                for c in node.children where !(consumed && isTextOnly(c)) { visit(c, clip: clip) }
                return
            }
            if node.role == "AXHeading" {
                // A web heading's value is its level (1–6), not its words; those are its title or the text inside it,
                // which is then not listed again.
                let isLevel = node.value.map { Int($0.trimmingCharacters(in: .whitespaces)) != nil } ?? false
                var t = isLevel ? "" : clean(node.value ?? "", limit: maxLabel)
                if t.isEmpty { t = own(label: node) }
                var consumed = false
                if t.isEmpty { t = Self.text(in: node.children, limit: maxLabel); consumed = !t.isEmpty }
                if !t.isEmpty { add(UIElementInfo(id: nil, role: "heading", label: t, value: nil, enabled: true, focused: false, selected: false, center: nil, ref: node.ref)) }
                for c in node.children where !(consumed && isTextOnly(c)) { visit(c, clip: clip) }
                return
            }
            if node.role == "AXStaticText" {
                let t = clean(node.value?.isEmpty == false ? node.value! : (node.title ?? node.description ?? ""), limit: maxLabel)
                if !t.isEmpty { add(UIElementInfo(id: nil, role: "text", label: t, value: nil, enabled: true, focused: false, selected: false, center: nil, ref: node.ref)) }
                return
            }
            if node.role == "AXImage", let d = node.description ?? node.title, !d.isEmpty {
                add(UIElementInfo(id: nil, role: "image", label: clean(d, limit: maxLabel), value: nil, enabled: true, focused: false, selected: false, center: nil, ref: node.ref))
            }
            let clipHere = clipping.contains(node.role) ? (node.frame.map { f in clip.map { $0.intersection(f) } ?? f } ?? clip) : clip
            for c in node.children { visit(c, clip: clipHere) }
        }

        visit(window, clip: window.frame)
        return UISnapshot(app: app, window: clean(own(label: window), limit: maxLabel), elements: out, omitted: omitted)
    }

    /// Names one node as the tree would (`combo box "Graduation year"`), from its own attributes only.
    static func name(of n: RawUINode) -> String {
        let role = n.subrole.flatMap { subroles[$0] } ?? controls[n.role] ?? n.role
        var label = own(label: n)
        if label.isEmpty, textFields.contains(n.role), let p = n.placeholder { label = clean(p, limit: maxLabel) }
        return label.isEmpty ? role : "\(role) \"\(label)\""
    }

    /// Whether two labels say the same, ignoring case and a trailing colon (`To:` beside the field `To`).
    static func sameWords(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> String {
            var t = s.trimmingCharacters(in: .whitespaces)
            if t.hasSuffix(":") || t.hasSuffix("：") { t.removeLast() }
            return t.trimmingCharacters(in: .whitespaces).lowercased()
        }
        let ka = key(a)
        return !ka.isEmpty && ka == key(b)
    }

    static func own(label n: RawUINode) -> String {
        for s in [n.title, n.description, n.help] { if let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return clean(s, limit: maxLabel) } }
        return ""
    }

    static func isTextOnly(_ n: RawUINode) -> Bool {
        (textRoles.contains(n.role) || ["AXGroup", "AXCell", "AXImage"].contains(n.role)) && n.children.allSatisfy(isTextOnly)
    }

    /// Returns the text under `nodes` in reading order, excluding text inside other controls.
    static func text(in nodes: [RawUINode], limit: Int) -> String {
        var parts: [String] = []
        func walk(_ n: RawUINode) {
            if controls[n.role] != nil { return }   // belongs to that control
            if textRoles.contains(n.role) {
                let t = n.value?.isEmpty == false ? n.value! : (n.title ?? "")
                if !t.isEmpty { parts.append(t) }
            }
            n.children.forEach(walk)
        }
        nodes.forEach(walk)
        return clean(parts.joined(separator: " "), limit: limit)
    }

    static func clean(_ s: String, limit: Int) -> String {
        let one = s.split(whereSeparator: \.isNewline).joined(separator: " ").replacingOccurrences(of: "\"", with: "'")
            .trimmingCharacters(in: .whitespaces)
        return one.count > limit ? String(one.prefix(limit - 1)) + "…" : one
    }

    static func center(_ f: CGRect?, _ toPixels: (CGPoint) -> CGPoint?) -> CGPoint? {
        guard let f else { return nil }
        return toPixels(CGPoint(x: f.midX, y: f.midY)).map { CGPoint(x: $0.x.rounded(), y: $0.y.rounded()) }
    }
}
