import AppKit
import Combine
import SwiftUI

/// A borderless, transparent panel that can become key for typing without activating the app.
final class NotchPanel: NSPanel {
    /// Called on Escape regardless of focus. Intercepted here because SwiftUI's `onKeyPress` does not reliably get it
    /// from a focused text field.
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// Disables AppKit's constraint that keeps windows out of the menu-bar band, where this panel must sit.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func sendEvent(_ event: NSEvent) {
        // While an input method is composing (e.g. pinyin), Escape goes to the editor to cancel the composition.
        let composing = (firstResponder as? NSTextView)?.hasMarkedText() ?? false
        if event.type == .keyDown, event.keyCode == 53, !composing, let onEscape { onEscape(); return }
        super.sendEvent(event)
    }
}

/// A hosting view that hit-tests only inside `interactiveRect`, so the large transparent panel does not block the
/// menu bar or windows beneath it.
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    var interactiveRect: () -> CGRect = { .zero }
    override func hitTest(_ point: NSPoint) -> NSView? {
        interactiveRect().contains(convert(point, from: superview)) ? super.hitTest(point) : nil
    }
    required init(rootView: Content) { super.init(rootView: rootView) }
    @MainActor @preconcurrency required dynamic init?(coder: NSCoder) { fatalError("not used") }
}

/// The panel's content view, holding the hosting view and the caret overlay above it (views added inside a hosting
/// view are never drawn). Clicks on the container itself fall through.
final class NotchContainerView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self ? nil : v
    }
}

/// Owns the panel hosting `NotchView`, keeps it positioned on the notch across display changes, and reports clicks
/// on the notch through `onNotchClick` while the surface is hidden.
@MainActor
public final class NotchWindowController {
    public let model: NotchModel
    public var onNotchClick: (() -> Void)?

    private var panel: NotchPanel?
    private var hosting: PassthroughHostingView<NotchView>?
    private var glowCaret: GlowCaret?
    private var clickMonitor: Any?
    private var moveMonitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var phaseSub: AnyCancellable?
    private var changeSub: AnyCancellable?
    private var hideTask: Task<Void, Never>?
    private(set) public var geometry: NotchGeometry

    public init(model: NotchModel) {
        self.model = model
        self.geometry = Self.currentGeometry()
    }

    /// Returns the geometry of the first screen with a notch, else the main screen (or a 1440 x 900 fallback).
    public static func currentGeometry() -> NotchGeometry {
        let screens = NSScreen.screens
        let screen = screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? screens.first
        guard let s = screen else { return NotchGeometry.compute(screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900), safeAreaTop: 0, topLeft: nil, topRight: nil) }
        return NotchGeometry.compute(screenFrame: s.frame, safeAreaTop: s.safeAreaInsets.top, topLeft: s.auxiliaryTopLeftArea, topRight: s.auxiliaryTopRightArea)
    }

    public func install() {
        guard panel == nil else { return }
        let hosting = PassthroughHostingView(rootView: NotchView(model: model, geometry: geometry))
        hosting.interactiveRect = { [weak self] in self?.interactiveRect ?? .zero }
        // The controller owns the window size; SwiftUI content (e.g. a transition mid-scale) must not resize it.
        hosting.sizingOptions = []
        let p = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let container = NotchContainerView()
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        p.contentView = container
        self.hosting = hosting
        p.isOpaque = false
        p.backgroundColor = .clear
        // Always dark: in light mode AppKit-drawn parts (the field's text and placeholder) would use light-mode
        // colors, i.e. near-black text on the black surface.
        p.appearance = NSAppearance(named: .darkAqua)
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        // The system zoom animation would fight the surface's own, and leaves the window scaled when it is shown
        // without activating the app.
        p.animationBehavior = .none
        // Above the menu bar, to cover the notch band.
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.ignoresMouseEvents = true
        // Lets the local monitor below see the pointer leave the surface while the panel receives mouse events.
        p.acceptsMouseMovedEvents = true
        p.onEscape = { [weak self] in self?.model.dismiss() }
        panel = p
        glowCaret = GlowCaret(window: p)
        reposition()

        phaseSub = model.$phase.sink { [weak self] phase in self?.phaseChanged(phase) }
        // `objectWillChange` fires before the change, so the clickable area is recomputed on the next run-loop turn.
        changeSub = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateMousePassthrough() } }
        }

        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        })

        // A click on the notch opens the assistant; a click elsewhere may close it. Global monitors need no
        // permission for mouse events. Clicks on the panel outside the surface fall through, so they arrive here.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.model.phase == .hidden {
                    if event.type == .leftMouseDown, self.geometry.contains(NSEvent.mouseLocation) { self.onNotchClick?() }
                } else {
                    self.closeIfClickedAway(at: NSEvent.mouseLocation)
                }
            }
        }
        // Clicks in the app's own windows (Home, Settings, the menu) do not reach the global monitor.
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] event in
            MainActor.assumeIsolated { if let self, event.window !== self.panel { self.closeIfClickedAway(at: NSEvent.mouseLocation) } }
            return event
        }) { moveMonitors.append(l) }
        // While visible, the panel takes mouse events only over the surface.
        let update: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.updateMousePassthrough() } }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: update) { moveMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { e in update(e); return e }) { moveMonitors.append(l) }
    }

    public func uninstall() {
        if let m = clickMonitor { NSEvent.removeMonitor(m) }
        moveMonitors.forEach(NSEvent.removeMonitor); moveMonitors = []
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        phaseSub = nil; changeSub = nil; hideTask?.cancel()
        glowCaret?.invalidate(); glowCaret = nil
        panel?.orderOut(nil); panel = nil; hosting = nil
    }

    public func present() { model.present() }

    /// The panel, for tests.
    var panelForTesting: NSPanel? { panel }

    /// Diagnostic summary of the panel's frame, layer, level and visibility.
    public var debugDescription: String {
        guard let p = panel else { return "no panel" }
        let layerInfo = p.contentView?.layer.map { "layer.transform=\($0.transform.m11),\($0.transform.m22) layer.frame=\($0.frame)" } ?? "no layer"
        return "contentView=\(String(describing: p.contentView?.frame)) \(layerInfo) alpha=\(p.alphaValue) backing=\(p.backingScaleFactor) frame=\(p.frame) level=\(p.level.rawValue) visible=\(p.isVisible) animationBehavior=\(p.animationBehavior.rawValue) screen=\(String(describing: p.screen?.frame))"
    }

    // MARK: - Internals

    private func reposition() {
        let previous = geometry
        geometry = Self.currentGeometry()
        guard let panel else { return }
        let size = NotchView.canvas
        panel.setFrame(NSRect(x: geometry.rect.midX - size.width / 2, y: geometry.screenFrame.maxY - size.height, width: size.width, height: size.height), display: true)
        // Replacing the root view mid-update is risky; do it only when the geometry changed.
        if geometry != previous, let hosting { hosting.rootView = NotchView(model: model, geometry: geometry) }
    }

    private func phaseChanged(_ phase: NotchModel.Phase) {
        guard let panel else { return }
        hideTask?.cancel()
        glowCaret?.isActive = NotchLayout.hasTextField(phase: phase)
        if phase == .hidden {
            // Order out only after the retract animation, or the surface would vanish outside the cutout.
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(IntelligenceStyle.notchOrderOutDelay))
                guard !Task.isCancelled, let self, self.model.phase == .hidden else { return }
                self.panel?.orderOut(nil)
                self.panel?.ignoresMouseEvents = true
            }
            return
        }
        if !panel.isVisible { reposition(); panel.orderFrontRegardless() }
        if phase == .input { panel.makeKeyAndOrderFront(nil) }
        updateMousePassthrough()
    }

    private var interactiveRect: CGRect { NotchView.interactiveRect(model: model, geometry: geometry) }

    /// The clickable area in screen coordinates (bottom-left origin).
    private var interactiveScreenRect: NSRect? {
        guard let panel else { return nil }
        let r = interactiveRect
        return NSRect(x: panel.frame.minX + r.minX, y: panel.frame.maxY - r.maxY, width: r.width, height: r.height)
    }

    private func updateMousePassthrough() {
        guard let panel, panel.isVisible, let rect = interactiveScreenRect else { return }
        panel.ignoresMouseEvents = !rect.contains(NSEvent.mouseLocation)
    }

    /// Dismisses the surface on a click outside it, if `closesOnClickAway` allows.
    private func closeIfClickedAway(at point: NSPoint) {
        guard let panel, panel.isVisible, model.closesOnClickAway,
              let rect = interactiveScreenRect, !rect.contains(point) else { return }
        // Picking a candidate in an input method's window is part of typing.
        if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return }
        model.dismiss()
    }
}

// MARK: - Whole-display glow

/// A click-through glow around every display, following each one's corners, shown while the assistant operates the
/// Mac. Core Animation runs it (`ScreenEdgeGlowLayerView`), so it costs the app nothing per frame and cannot slow the
/// notch. Hiding fades the glow and orders the panels out afterwards.
@MainActor
public final class ScreenEdgeGlowController {
    private var panels: [NSPanel] = []
    private var glows: [ScreenEdgeGlowLayerView] = []
    private var visible = false
    private var hideTask: Task<Void, Never>?

    public init() {}

    public func show() {
        hideTask?.cancel()
        visible = true
        if panels.isEmpty {
            for screen in NSScreen.screens {
                let p = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                let glow = ScreenEdgeGlowLayerView(corners: ScreenCorners.radii(of: screen))
                p.contentView = glow
                glows.append(glow)
                p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
                p.ignoresMouseEvents = true
                p.level = .statusBar
                p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
                p.setFrame(screen.frame, display: true)
                p.orderFrontRegardless()
                panels.append(p)
            }
        }
        glows.forEach { $0.setVisible(true) }
    }

    public func hide() {
        visible = false
        glows.forEach { $0.setVisible(false) }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled, let self, !self.visible else { return }
            self.panels.forEach { $0.orderOut(nil) }
            self.panels = []; self.glows = []
        }
    }

    /// The glow views, for tests.
    var glowsForTesting: [ScreenEdgeGlowLayerView] { glows }
}
