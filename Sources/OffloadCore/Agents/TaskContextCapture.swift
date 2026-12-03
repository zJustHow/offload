import AppKit
import ApplicationServices
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The foreground source at a user gesture. Reading it never activates an app or asks for permissions.
public struct TaskContextCapture: Sendable {
    public let appID: String
    private let pid: pid_t
    private let windowID: CGWindowID?

    public struct Result: Sendable {
        public let snapshot: TaskContextSnapshot
        public let image: Data?
        public let target: Target
    }

    /// Live AX references are kept in memory and used only to compare remote object identity. Every read uses a
    /// fresh, time-limited app reference. A reused PID alone cannot pass the window and focus checks.
    public struct Target: @unchecked Sendable {
        fileprivate let source: TaskContextCapture
        fileprivate let window: AXUIElement
        fileprivate let focus: AXUIElement?
        fileprivate let content: String
        fileprivate var visual: VisualFingerprint? = nil

        /// Skip the visual comparison for a quick display or submission preflight. The final check also verifies
        /// the original focused window's OCR or image when pixels supplied the context.
        public func isCurrent(checkVisual: Bool = true) async -> Bool {
            let budget: Duration = checkVisual && visual != nil ? .seconds(2) : .milliseconds(450)
            return await TaskContextCapture.bounded(for: budget) {
                await source.matches(self, checkVisual: checkVisual)
            } ?? false
        }
    }

    /// A notification offered as help has no window to read: its sender and subtitle stand for the title and its text
    /// for what is visible. Built at `date`, when the offer is considered.
    public static func snapshot(of event: NotificationEvent, at date: Date = Date()) -> TaskContextSnapshot {
        let title = [event.title, event.subtitle].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " — ")
        return TaskContextSnapshot(capturedAt: date, origin: .notification, appID: event.app, title: clipped(title, to: 240),
                                   visibleText: clipped(event.body, to: textLimit))
    }

    @MainActor public static func frontmost() -> TaskContextCapture? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let id = app.bundleIdentifier else { return nil }
        let pid = app.processIdentifier
        return TaskContextCapture(appID: id, pid: pid, windowID: frontWindowID(for: pid))
    }

    /// Reads the original window on a worker. A focused-window image is optional and is never saved to disk.
    public func capture(at date: Date, allowScreenshot: Bool) async -> Result? {
        await Self.bounded(for: .seconds(2)) {
            await captureWindow(at: date, allowScreenshot: allowScreenshot)
        }
    }

    private func captureWindow(at date: Date, allowScreenshot: Bool) async -> Result? {
        guard await sourceMatches(), let state = read(), !Task.isCancelled else { return nil }
        var target = Target(source: self, window: state.window, focus: state.focus, content: state.fingerprint)
        var visible = state.visibleText
        var image: Data?
        if state.selectedText.isEmpty, visible.isEmpty, allowScreenshot, state.canCaptureImage,
           let windowID, let frame = state.frame, ComputerPermissions.screenRecording {
            image = try? await windowImage(id: windowID, frame: frame, title: state.title, target: target)
            guard !Task.isCancelled else { return nil }
            if let image {
                let text = Self.recognizedText(in: image)
                visible = Self.clipped(text, to: Self.textLimit)
                target.visual = VisualFingerprint(image: image, text: text)
            }
        }
        guard !Task.isCancelled, await matches(target), !Task.isCancelled,
              !state.title.isEmpty || !state.selectedText.isEmpty || !visible.isEmpty || image != nil else { return nil }
        return Result(snapshot: TaskContextSnapshot(capturedAt: date, appID: appID, title: state.title,
                                                     selectedText: state.selectedText, visibleText: visible),
                      image: image, target: target)
    }

    @MainActor private func foregroundMatches() -> Bool {
        let active = NSWorkspace.shared.frontmostApplication
        return active?.processIdentifier == pid && active?.bundleIdentifier == appID
    }

    private func sourceMatches() async -> Bool {
        guard !Task.isCancelled, await foregroundMatches() else { return false }
        return windowID.map { Self.frontWindowID(for: pid) == $0 } ?? true
    }

    private func matches(_ target: Target, checkVisual: Bool = false) async -> Bool {
        guard let live = await matchingWindow(target) else { return false }
        guard checkVisual, let expected = target.visual else { return true }
        guard live.canCaptureImage, let windowID, let frame = live.frame, ComputerPermissions.screenRecording,
              let image = try? await windowImage(id: windowID, frame: frame, title: live.title, target: target),
              !Task.isCancelled, expected.matches(image), !Task.isCancelled else { return false }
        return await matchingWindow(target) != nil
    }

    private func matchingWindow(_ target: Target) async -> WindowState? {
        guard await sourceMatches(),
              let live = read(), CFEqual(target.window, live.window), target.content == live.fingerprint,
              !Task.isCancelled, await foregroundMatches() else { return nil }
        switch (target.focus, live.focus) {
        case (let captured?, let current?): return CFEqual(captured, current) ? live : nil
        case (nil, nil): return live
        default: return nil
        }
    }

    fileprivate struct VisualFingerprint: Sendable {
        private let imageKey: String
        private let textKey: String?

        init(image: Data, text: String) {
            imageKey = Hashing.sha256Hex(image)
            textKey = Self.key(for: text)
        }

        func matches(_ image: Data) -> Bool {
            if Hashing.sha256Hex(image) == imageKey { return true }
            guard let textKey else { return false }
            return Self.key(for: TaskContextCapture.recognizedText(in: image)) == textKey
        }

        private static func key(for text: String) -> String? {
            let normalized = text.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : Hashing.sha256Hex(normalized)
        }
    }

    private struct WindowState {
        let window: AXUIElement
        let focus: AXUIElement?
        let title: String
        let document: String
        let selectedText: String
        let visibleText: String
        let canCaptureImage: Bool

        var frame: CGRect? { MacComputerController.frame(window) }
        var fingerprint: String { Hashing.stableID(title, document, selectedText, visibleText) }
    }

    private func read() -> WindowState? {
        guard ComputerPermissions.accessibility, !Task.isCancelled else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let window = Self.element(app, kAXFocusedWindowAttribute), !Task.isCancelled else { return nil }
        let focus = Self.element(app, kAXFocusedUIElementAttribute)
        let role: String?
        if let focus {
            if let owner = Self.element(focus, kAXWindowAttribute), !CFEqual(owner, window) { return nil }
            guard let candidate = Self.nonSecureRole(focus) else { return nil }
            role = candidate
        } else { role = nil }
        guard !Task.isCancelled else { return nil }
        let title = Self.clipped(Self.attribute(window, kAXTitleAttribute) ?? "", to: 240)
        let document = Self.clipped(Self.attribute(window, kAXDocumentAttribute) ?? "", to: 1_024)
        let readableFocus = role.flatMap { $0 == "AXUnknown" ? nil : focus }
        let selected = readableFocus.map { Self.clipped(Self.attribute($0, kAXSelectedTextAttribute) ?? "", to: Self.textLimit) } ?? ""
        let visible = selected.isEmpty ? readableFocus.map { Self.visibleText($0, role: role ?? "") } ?? "" : ""
        return WindowState(window: window, focus: focus, title: title, document: document, selectedText: selected,
                           visibleText: visible, canCaptureImage: readableFocus != nil)
    }

    private static let textLimit = 2_500

    private static func nonSecureRole(_ element: AXUIElement) -> String? {
        guard let role = attribute(element, kAXRoleAttribute), role != kAXSecureTextFieldSubrole else { return nil }
        // An ordinary element may have no subrole. A timeout cannot rule out a secure field.
        var raw: AnyObject?
        let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &raw)
        guard status == .success || status == .attributeUnsupported || status == .noValue,
              raw as? String != kAXSecureTextFieldSubrole else { return nil }
        return role
    }

    /// Read visible characters when AX exposes a range. A text editor's full AX value can include an entire file.
    private static func visibleText(_ element: AXUIElement, role: String) -> String {
        if let raw = MacComputerController.attribute(element, kAXVisibleCharacterRangeAttribute),
           CFGetTypeID(raw) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length > 0 {
                range.length = min(range.length, textLimit)
                if let value = AXValueCreate(.cfRange, &range) {
                    var output: AnyObject?
                    if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                                 value, &output) == .success, let text = output as? String {
                        return clipped(text, to: textLimit)
                    }
                }
            }
        }
        guard [kAXStaticTextRole, "AXHeading"].contains(role) else { return "" }
        return clipped(attribute(element, kAXValueAttribute) ?? attribute(element, kAXTitleAttribute) ?? "", to: textLimit)
    }

    private static func element(_ source: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = MacComputerController.attribute(source, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)
        return element
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> String? {
        let value = MacComputerController.attribute(element, key)
        return value as? String ?? (value as? NSAttributedString)?.string ?? (value as? URL)?.absoluteString
    }

    private static func clipped(_ text: String, to limit: Int) -> String {
        String(text.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func recognizedText(in image: Data) -> String { (try? OCR.recognize(imageData: image)) ?? "" }

    /// Window Server returns these windows front to back. Match the same ID at read, capture and submission time.
    private static func frontWindowID(for pid: pid_t) -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let front = windows.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }
        return front?[kCGWindowNumber as String] as? CGWindowID
    }

    private func windowImage(id: CGWindowID, frame: CGRect, title: String, target: Target) async throws -> Data? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == id && $0.owningApplication?.processID == pid }),
              window.frame.integral == frame.integral, await matchingWindow(target) != nil, !Task.isCancelled else { return nil }
        if let name = window.title, !title.isEmpty, Self.clipped(name, to: 240) != title { return nil }
        let size = MacComputerController.captureSize(width: Int(frame.width), height: Int(frame.height))
        guard size.width > 0, size.height > 0 else { return nil }
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        guard !Task.isCancelled else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// AX and Vision calls may not return immediately on cancellation. Neither can hold the caller past its deadline.
    private static func bounded<T: Sendable>(for duration: Duration, work: @escaping @Sendable () async -> T?) async -> T? {
        let (stream, continuation) = AsyncStream<T>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task.detached(priority: .userInitiated) {
            if let value = await work(), !Task.isCancelled { continuation.yield(value) }
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { continuation.finish() }
        }
        defer { worker.cancel(); timer.cancel() }
        var iterator = stream.makeAsyncIterator()
        let value = await iterator.next()
        return Task.isCancelled ? nil : value
    }
}
