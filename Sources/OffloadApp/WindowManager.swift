import AppKit
import SwiftUI
import OffloadUI

/// Creates and tracks the app's windows by ID. While any window is open the app uses the `.regular` activation policy
/// (Dock icon, Cmd-Tab, focus); it returns to `.accessory` when the last one closes.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    private var windows: [String: NSWindow] = [:]
    /// Per-window glowing caret (the same one the notch uses) for text fields and editors.
    private var carets: [String: GlowCaret] = [:]
    var onClose: ((String) -> Void)?

    func isOpen(_ id: String) -> Bool { windows[id]?.isVisible == true }

    /// Brings the window with `id` forward, creating it on first use. `immersive` hides the title bar.
    func show<V: View>(_ id: String, title: String, size: CGSize, immersive: Bool = false, resizable: Bool = true, minSize: CGSize? = nil, @ViewBuilder content: () -> V) {
        if let w = windows[id] { w.makeKeyAndOrderFront(nil); activate(); return }
        var mask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if resizable { mask.insert(.resizable) }
        if immersive { mask.insert(.fullSizeContentView) }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: mask, backing: .buffered, defer: false)
        w.title = title
        w.appearance = NSAppearance(named: .darkAqua)   // dark native controls and menus to match the app
        w.isReleasedWhenClosed = false
        w.contentView = GlowCaretHostView(content: NSHostingView(rootView: content()))
        w.setContentSize(size)
        if let minSize { w.contentMinSize = minSize }
        if immersive {
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.backgroundColor = NSColor(calibratedWhite: 0.129, alpha: 1)
            if !resizable { w.standardWindowButton(.zoomButton)?.isHidden = true }
        }
        w.delegate = self
        w.center()
        windows[id] = w
        carets[id] = GlowCaret(window: w)
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        activate()
    }

    func close(_ id: String) { windows[id]?.close() }

    private func activate() { NSApp.activate(ignoringOtherApps: true) }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, let id = windows.first(where: { $0.value === closing })?.key else { return }
        windows[id] = nil
        carets[id]?.invalidate(); carets[id] = nil
        onClose?(id)
        if windows.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }
}
