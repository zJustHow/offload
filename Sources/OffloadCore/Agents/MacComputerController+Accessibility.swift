import AppKit
import ApplicationServices

/// Live accessibility elements behind one `UISnapshot`, with the owning app and window.
struct AccessibilityTable {
    var snapshot: UISnapshot
    var elements: [AXUIElement]
    var pid: pid_t
    var window: AXUIElement

    func element(_ id: Int) -> (AXUIElement, UIElementInfo)? {
        guard let info = snapshot.element(id), elements.indices.contains(info.ref) else { return nil }
        return (elements[info.ref], info)
    }
}

/// Reads the front window's accessibility tree and acts on its elements. Each element costs a cross-process call, so
/// reading is capped by element count, depth, and time.
extension MacComputerController {
    static let maxVisited = 4_000
    static let maxDepth = 60
    static let readBudget: TimeInterval = 3

    public func uiSnapshot() async throws -> UISnapshot {
        guard ComputerPermissions.accessibility else { throw ComputerError.permission("Accessibility") }
        guard let app = Self.frontApp() else { throw ComputerError.accessibility("no app is in front") }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1.5)
        // Chrome and Electron build their tree only when an assistive client sets this.
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let window = Self.attribute(appElement, kAXFocusedWindowAttribute).map({ $0 as! AXUIElement })
                ?? Self.attribute(appElement, kAXMainWindowAttribute).map({ $0 as! AXUIElement })
                ?? (Self.attribute(appElement, kAXWindowsAttribute) as? [AXUIElement])?.first
        else { throw ComputerError.accessibility("\(app.localizedName ?? "the front app") has no window open") }

        var refs: [AXUIElement] = []
        var visited = 0
        let deadline = Date().addingTimeInterval(Self.readBudget)
        var cut = false
        func read(_ el: AXUIElement, depth: Int) -> RawUINode {
            visited += 1
            var node = Self.node(el)
            node.ref = refs.count
            refs.append(el)
            guard depth < Self.maxDepth else { cut = true; return node }
            for child in Self.attribute(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if visited >= Self.maxVisited || Date() > deadline { cut = true; break }
                node.children.append(read(child, depth: depth + 1))
            }
            return node
        }
        let root = read(window, depth: 0)
        var snapshot = UITreeBuilder.build(app: app.localizedName ?? "App", window: root, toPixels: { self.pixels(for: $0) })
        if cut { snapshot.omitted = max(snapshot.omitted, 1) }
        let table = AccessibilityTable(snapshot: snapshot, elements: refs, pid: pid, window: window)
        withTree { $0 = table }
        return snapshot
    }

    public func elementName(_ id: Int) -> String? { withTree { $0?.snapshot.element(id)?.name } }

    /// Reads the focused element of the frontmost app, which is where `key` presses land. Nil when this app is in
    /// front (keys would reach it, not the target) or the element cannot be read in time.
    public func focusedControl() -> FocusedControl? {
        guard ComputerPermissions.accessibility, let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        guard let value = Self.attribute(appElement, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let el = value as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.5)
        let node = Self.node(el)
        guard node.role != "AXUnknown" else { return nil }
        return FocusedControl(role: node.role, name: UITreeBuilder.name(of: node), expanded: (Self.attribute(el, kAXExpandedAttribute) as? Bool) ?? false)
    }

    public func press(element id: Int) async throws -> String {
        guard ComputerPermissions.accessibility else { throw ComputerError.permission("Accessibility") }
        let table = try current()
        guard let (el, info) = table.element(id) else { throw ComputerError.staleElement(id) }
        guard Self.attribute(el, kAXRoleAttribute) != nil else { throw ComputerError.accessibility("\(info.name) is gone; call ui_tree again") }
        let role = Self.attribute(el, kAXRoleAttribute) as? String ?? ""
        let actions = Self.actions(el)

        // Pressing a field focuses it for typing; keystrokes go to the front app, so activate it first.
        if UITreeBuilder.textFields.contains(role) {
            activate(table)
            if AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
               (Self.attribute(el, kAXFocusedAttribute) as? Bool) == true {
                return "focused \(info.name); type into it now"
            }
        }
        if actions.contains(kAXPressAction) {
            switch AXUIElementPerformAction(el, kAXPressAction as CFString) {
            case .success: return "pressed \(info.name)"
            // A press that opens a modal dialog blocks until it closes, but the press did happen.
            case .cannotComplete: return "pressed \(info.name) (the app did not answer in time; check the result)"
            default: break
            }
        }
        // No press action (list row, custom control): click the centre, but only after a hit test confirms nothing
        // covers it.
        guard let frame = Self.frame(el), frame.width > 0, frame.height > 0 else { throw ComputerError.accessibility("\(info.name) cannot be pressed and has no position; take a screenshot") }
        let p = CGPoint(x: frame.midX, y: frame.midY)
        activate(table)
        AXUIElementPerformAction(table.window, kAXRaiseAction as CFString)
        try await Task.sleep(nanoseconds: 250_000_000)
        guard Self.isHit(el, at: p, pid: table.pid) else { throw ComputerError.accessibility("something covers \(info.name); take a screenshot") }
        try await click(at: p, double: false)
        return "clicked \(info.name) (it has no press action)"
    }

    public func setValue(element id: Int, to text: String) async throws -> String {
        guard ComputerPermissions.accessibility else { throw ComputerError.permission("Accessibility") }
        let table = try current()
        guard let (el, info) = table.element(id) else { throw ComputerError.staleElement(id) }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else {
            throw ComputerError.accessibility("\(info.name) cannot be set directly; press it, then use type")
        }
        activate(table)
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let result = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, text as CFString)
        guard result == .success else { throw ComputerError.accessibility("\(info.name) refused the text (\(result.rawValue)); press it, then use type") }
        let now = Self.attribute(el, kAXValueAttribute) as? String
        if info.role == "password field" || now == text { return "set \(info.name)" }
        return "set \(info.name); it now shows \"\(UITreeBuilder.clean(now ?? "", limit: 120))\""
    }

    // MARK: - Helpers

    private func current() throws -> AccessibilityTable {
        guard let t = withTree({ $0 }) else { throw ComputerError.accessibility("call ui_tree first") }
        return t
    }

    private func activate(_ table: AccessibilityTable) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != table.pid else { return }
        NSRunningApplication(processIdentifier: table.pid)?.activate()
    }

    /// Returns the frontmost app, or, if that is this app (e.g. the notch was clicked), the owner of the frontmost
    /// regular window.
    static func frontApp() -> NSRunningApplication? {
        let me = ProcessInfo.processInfo.processIdentifier
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != me { return f }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else { continue }
            return app
        }
        return nil
    }

    static let attributeNames = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPlaceholderValueAttribute,
        kAXHelpAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute, kAXPositionAttribute, kAXSizeAttribute,
    ] as [String]

    /// Reads one element's attributes in a single batch call.
    static func node(_ el: AXUIElement) -> RawUINode {
        var raw: CFArray?
        AXUIElementCopyMultipleAttributeValues(el, attributeNames as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        let values = (raw as? [AnyObject] ?? []).map { usable($0) }
        func v(_ i: Int) -> AnyObject? { values.indices.contains(i) ? values[i] : nil }
        func s(_ i: Int) -> String? { text(v(i)) }
        var frame: CGRect?
        if let p = point(v(10)), let size = size(v(11)) { frame = CGRect(origin: p, size: size) }
        return RawUINode(role: s(0) ?? "AXUnknown", subrole: s(1), title: s(2), description: s(3), value: s(4), placeholder: s(5), help: s(6),
                         enabled: (v(7) as? Bool) ?? true, focused: (v(8) as? Bool) ?? false, selected: (v(9) as? Bool) ?? false, frame: frame)
    }

    static func attribute(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func actions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = point(attribute(el, kAXPositionAttribute)), let s = size(attribute(el, kAXSizeAttribute)) else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// Returns whether a click at `p` lands on `el` or a descendant (up to 12 levels) in process `pid`.
    static func isHit(_ el: AXUIElement, at p: CGPoint, pid: pid_t) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success, var node = hit else { return false }
        var owner: pid_t = 0
        guard AXUIElementGetPid(node, &owner) == .success, owner == pid else { return false }
        for _ in 0..<12 {
            if CFEqual(node, el) { return true }
            guard let parent = attribute(node, kAXParentAttribute) else { return false }
            node = parent as! AXUIElement
        }
        return false
    }

    /// Returns nil for a missing attribute, which the batch call reports as an error value.
    private static func usable(_ v: AnyObject) -> AnyObject? {
        if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
        if v is NSNull { return nil }
        return v
    }

    private static func text(_ v: AnyObject?) -> String? {
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func point(_ v: AnyObject?) -> CGPoint? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    private static func size(_ v: AnyObject?) -> CGSize? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
}
