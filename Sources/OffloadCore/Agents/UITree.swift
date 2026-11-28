import CoreGraphics
import Foundation

/// One node of an app's accessibility tree as it was read, before anything is dropped. `MacComputerController` reads
/// these from the real app; tests build them by hand. Frames are in global screen points, origin top-left.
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
    /// Where the controller keeps the live element, so an id handed to the model can be turned back into it.
    public var ref: Int = -1

    public init(role: String, subrole: String? = nil, title: String? = nil, description: String? = nil, value: String? = nil,
                placeholder: String? = nil, help: String? = nil, enabled: Bool = true, focused: Bool = false, selected: Bool = false,
                frame: CGRect? = nil, children: [RawUINode] = [], ref: Int = -1) {
        self.role = role; self.subrole = subrole; self.title = title; self.description = description; self.value = value
        self.placeholder = placeholder; self.help = help; self.enabled = enabled; self.focused = focused; self.selected = selected
        self.frame = frame; self.children = children; self.ref = ref
    }
}

/// What the model is shown of one element: a control it can act on (it has an `id`) or text it can read.
public struct UIElementInfo: Sendable, Equatable {
    public var id: Int?
    public var role: String
    public var label: String
    public var value: String?
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    /// The centre in screenshot pixels, so a `click` there hits it. nil when it is not on the captured display.
    public var center: CGPoint?
    public var ref: Int

    /// `button "Send"`, the way an approval or a log line names it.
    public var name: String { label.isEmpty ? role : "\(role) \"\(label)\"" }
}

/// The controls and text of the front window, numbered. The numbers last until the tree is read again.
public struct UISnapshot: Sendable, Equatable {
    public var app: String
    public var window: String
    public var elements: [UIElementInfo]
    /// Elements that were found but left out to keep the list short.
    public var omitted: Int

    public init(app: String, window: String, elements: [UIElementInfo], omitted: Int = 0) {
        self.app = app; self.window = window; self.elements = elements; self.omitted = omitted
    }

    /// Whether this is worth acting on: some control can be pressed. An app that draws its own interface (a game,
    /// a canvas, some cross-platform apps) shows accessibility one empty group, and then a screenshot is the way in.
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

/// Turns a raw accessibility tree into the short list the model reads: containers are dropped, controls are
/// numbered, text that only labels a control is folded into it, and what is scrolled out of view is left out.
public enum UITreeBuilder {
    /// Roles the model can act on, with the name it is shown.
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
    /// Roles whose content is clipped to their frame: what is scrolled out of them is not shown.
    static let clipping: Set<String> = ["AXScrollArea", "AXList", "AXTable", "AXOutline", "AXBrowser", "AXWebArea"]
    static let textRoles: Set<String> = ["AXStaticText", "AXHeading"]
    /// Controls whose own label is usually empty, the words being in a child (a web link, a table row).
    static let labelledByChildren: Set<String> = ["AXLink", "AXRow", "AXButton", "AXMenuItem", "AXRadioButton", "AXPopUpButton", "AXMenuButton"]
    static let textFields: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXDateField"]

    public static let maxElements = 150
    static let maxLabel = 80
    static let maxValue = 120

    /// `toPixels` maps a global point to screenshot pixels, or nil when the point is not on the captured display.
    public static func build(app: String, window: RawUINode, maxElements: Int = maxElements,
                             toPixels: (CGPoint) -> CGPoint? = { $0 }) -> UISnapshot {
        var out: [UIElementInfo] = []
        var nextID = 1, omitted = 0

        func add(_ info: UIElementInfo) {
            guard out.count < maxElements else { omitted += 1; return }
            var info = info
            if info.id != nil { info.id = nextID; nextID += 1 }
            out.append(info)
        }

        func visit(_ node: RawUINode, clip: CGRect?) {
            // Off-screen and zero-sized elements are not there for the user either. An element with no frame is kept:
            // some apps leave it out on containers whose children are perfectly visible.
            if let f = node.frame {
                if f.width <= 0 || f.height <= 0 { return }
                if let clip, !clip.intersects(f) { return }
            }
            // A scroll bar's parts are unnamed buttons; scrolling is the scroll tool's job.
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
                // A checkbox's value is 0 or 1, shown as "selected"; a password is never read out.
                let toggles = ["AXCheckBox", "AXRadioButton"].contains(node.role)
                let value = secure || toggles ? nil : node.value.flatMap { $0.isEmpty ? nil : clean($0, limit: maxValue) }
                let selected = node.selected || (toggles && node.value == "1")
                if textFields.contains(node.role), value == nil, !secure, let p = node.placeholder, !p.isEmpty, label.isEmpty { label = clean(p, limit: maxLabel) }
                add(UIElementInfo(id: 0, role: role, label: label, value: value, enabled: node.enabled, focused: node.focused,
                                  selected: selected, center: center(node.frame, toPixels), ref: node.ref))
                // A row's or link's words are its label; listing them again under it would only cost tokens. A row's other
                // controls (a checkbox in a list) are still visited.
                for c in node.children where !(consumed && isTextOnly(c)) { visit(c, clip: clip) }
                return
            }
            if textRoles.contains(node.role) {
                let t = clean(node.value?.isEmpty == false ? node.value! : (node.title ?? node.description ?? ""), limit: maxLabel)
                if !t.isEmpty { add(UIElementInfo(id: nil, role: node.role == "AXHeading" ? "heading" : "text", label: t, value: nil, enabled: true, focused: false, selected: false, center: nil, ref: node.ref)) }
                if node.role == "AXStaticText" { return }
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

    static func own(label n: RawUINode) -> String {
        for s in [n.title, n.description, n.help] { if let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return clean(s, limit: maxLabel) } }
        return ""
    }

    static func isTextOnly(_ n: RawUINode) -> Bool {
        (textRoles.contains(n.role) || ["AXGroup", "AXCell", "AXImage"].contains(n.role)) && n.children.allSatisfy(isTextOnly)
    }

    /// The words under a node, in reading order.
    static func text(in nodes: [RawUINode], limit: Int) -> String {
        var parts: [String] = []
        func walk(_ n: RawUINode) {
            if controls[n.role] != nil { return }   // another control's words are its own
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
