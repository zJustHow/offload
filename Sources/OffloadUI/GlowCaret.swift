import AppKit

/// A Spotlight-style text caret for one window (the notch panel or an app window): a white bar with a faint `Lumen`
/// glow, warm gold below and cool at the top.
///
/// The system caret cannot be restyled and SwiftUI text fields use their own field editor, so this makes the focused
/// text view's caret clear and keeps a `GlowCaretView` at its insertion point. The view is added to the window's
/// content view, not the field, because the field clips its subviews and would cut off the glow.
@MainActor
public final class GlowCaret {
    private weak var window: NSWindow?
    private let caret = GlowCaretView()
    private var observers: [NSObjectProtocol] = []
    private var responderObservation: NSKeyValueObservation?
    private weak var watchedClip: NSView?
    private var updatePending = false
    private var restartBlink = false
    /// Polls the caret position at 30 Hz while a field has focus: SwiftUI moves fields (opening, resizing,
    /// transitions) without any notification to the text view.
    private var tracker: Timer?

    /// Whether the caret may show. Cleared when the field goes away (e.g. on send): it stays focused while it
    /// transitions out, and the caret must not linger on it.
    public var isActive = true {
        didSet {
            guard isActive != oldValue else { return }
            if isActive { schedule(restart: true) } else { update(restart: false) }   // `update` hides it when inactive
        }
    }

    /// Whether the caret is currently on screen.
    var isShowingCaret: Bool { !caret.isHidden && caret.superview != nil }

    public init(window: NSWindow) {
        self.window = window
        let nc = NotificationCenter.default
        for name in [NSTextView.didChangeSelectionNotification, NSText.didChangeNotification, NSText.didBeginEditingNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let tv = note.object as? NSTextView, tv.window === self.window else { return }
                    self.schedule(restart: true)
                }
            })
        }
        observers.append(nc.addObserver(forName: NSText.didEndEditingNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? NSView)?.window === self.window else { return }
                self.schedule(restart: false)
            }
        })
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule(restart: true) }
            })
        }
        responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.schedule(restart: true) } }
        }
    }

    public func invalidate() {
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        responderObservation = nil
        tracker?.invalidate(); tracker = nil
        caret.hide(); caret.removeFromSuperview()
    }

    /// Schedules a coalesced update for the next run-loop turn, after the text view finishes layout and scrolling.
    func schedule(restart: Bool) {
        restartBlink = restartBlink || restart
        guard !updatePending else { return }
        updatePending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePending = false
                self.update(restart: self.restartBlink)
                self.restartBlink = false
            }
        }
    }

    private func update(restart: Bool) {
        guard isActive, let window, window.isVisible, window.isKeyWindow, let host = window.contentView,
              let tv = window.firstResponder as? NSTextView, tv.isEditable else {
            caret.hide(); tracker?.invalidate(); tracker = nil; return
        }
        if tracker == nil {
            tracker = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update(restart: false) }
            }
        }
        // Hide the system caret, every time: the text field may reset its field editor's colors.
        if tv.insertionPointColor != .clear { tv.insertionPointColor = .clear }
        watchScrolling(of: tv)
        guard let rect = Self.caretRect(of: tv, in: host) else { caret.hide(); return }
        if caret.superview !== host || host.subviews.last !== caret { host.addSubview(caret, positioned: .above, relativeTo: nil) }
        caret.place(at: rect, side: GlowCaretView.Side(text: tv.string, location: tv.selectedRange().location), restartBlink: restart)
    }

    /// Observes the text view's clip view: scrolling a long line moves the caret without changing the selection.
    private func watchScrolling(of tv: NSTextView) {
        guard let clip = tv.superview, clip !== watchedClip else { return }
        watchedClip = clip
        clip.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(restart: false) }
        })
    }

    /// Returns the insertion point in `host`'s coordinates, or nil when there is a non-empty selection or the caret
    /// is scrolled out of view.
    static func caretRect(of tv: NSTextView, in host: NSView) -> NSRect? {
        let sel = tv.selectedRange()
        guard sel.location != NSNotFound, sel.length == 0 else { return nil }
        var local: NSRect?
        if !tv.string.isEmpty, let window = tv.window {
            let screen = tv.firstRect(forCharacterRange: sel, actualRange: nil)
            if screen.height > 0 { local = tv.convert(window.convertFromScreen(screen), from: nil) }
        }
        // An empty field has no line to measure: place the caret at the text origin, vertically centered in a field
        // editor or on the first line of a multi-line editor.
        if local == nil {
            let font = tv.font ?? .systemFont(ofSize: 13)
            let h = min(font.ascender - font.descender, tv.bounds.height)
            let x = tv.textContainerInset.width + (tv.textContainer?.lineFragmentPadding ?? 0)
            let top = tv.isFlipped ? tv.textContainerInset.height : tv.bounds.height - tv.textContainerInset.height - h
            local = NSRect(x: x, y: tv.isFieldEditor ? (tv.bounds.height - h) / 2 : top, width: 0, height: h)
        }
        guard let r = local, tv.visibleRect.insetBy(dx: -2, dy: -2).contains(NSPoint(x: r.minX, y: r.midY)) else { return nil }
        return host.convert(r, from: tv)
    }
}

/// The caret's view: a white bar with a soft glow. Never hit-tested.
final class GlowCaretView: NSView {
    static let width: CGFloat = 2
    /// Glow layers in `Lumen` colors: cool at the top, warm white around the bar, gold along the lower half. Each is a
    /// capsule wider than the bar (a 2-pt line's own shadow is too faint) blurred by `radius`; `dy` offsets it up
    /// (positive) or down as a fraction of the bar's height.
    static let glow: [(r: CGFloat, g: CGFloat, b: CGFloat, opacity: Float, radius: CGFloat, width: CGFloat, dy: CGFloat)] = [
        (Lumen.coolRGB.r, Lumen.coolRGB.g, Lumen.coolRGB.b, 0.45, 4, 5, 0.28),
        (Lumen.warmWhiteRGB.r, Lumen.warmWhiteRGB.g, Lumen.warmWhiteRGB.b, 0.55, 3, 4, 0),
        (Lumen.goldRGB.r, Lumen.goldRGB.g, Lumen.goldRGB.b, 0.95, 5, 7, -0.22),
    ]
    private let core = CALayer()
    private var halos: [CALayer] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        for g in Self.glow {
            let l = CALayer()
            l.shadowColor = CGColor(srgbRed: g.r, green: g.g, blue: g.b, alpha: 1)
            l.shadowOpacity = g.opacity; l.shadowRadius = g.radius; l.shadowOffset = .zero
            layer?.addSublayer(l); halos.append(l)
        }
        // The bar, with a tight white bloom so its edge looks lit.
        core.backgroundColor = .white
        core.shadowColor = .white; core.shadowOpacity = 0.9; core.shadowRadius = 1.5; core.shadowOffset = .zero
        layer?.addSublayer(core)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Where the bar sits relative to the insertion point, so it never covers a glyph: `before` at the start of a
    /// line (including an empty field, where the placeholder starts), `after` at the end, `between` otherwise.
    enum Side: Equatable {
        case before, after, between
        /// `location` is in UTF-16 units, as returned by `NSTextView.selectedRange()`.
        init(text: String, location: Int) {
            let ns = text as NSString
            func isBreak(_ i: Int) -> Bool { i >= 0 && i < ns.length && CharacterSet.newlines.contains(UnicodeScalar(ns.character(at: i)) ?? " ") }
            if location <= 0 || isBreak(location - 1) { self = .before }
            else if location >= ns.length || isBreak(location) { self = .after }
            else { self = .between }
        }
    }

    /// Returns the bar's left edge for an insertion point at `x`. For `before`, the bar ends exactly at the first
    /// glyph, as in Spotlight.
    static func barMinX(insertionX x: CGFloat, side: Side) -> CGFloat {
        switch side {
        case .before: return x.rounded() - width
        case .after: return x.rounded() + 0.5
        case .between: return (x - width / 2).rounded()
        }
    }

    func place(at rect: NSRect, side: Side = .after, restartBlink: Bool) {
        let f = NSRect(x: Self.barMinX(insertionX: rect.minX, side: side), y: rect.minY, width: Self.width, height: rect.height)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        frame = f
        let b = CGRect(origin: .zero, size: f.size)
        let path = CGPath(roundedRect: b, cornerWidth: Self.width / 2, cornerHeight: Self.width / 2, transform: nil)
        for (l, g) in zip(halos, Self.glow) {
            l.frame = b
            let w = g.width, h = f.height * 0.8
            let r = CGRect(x: (Self.width - w) / 2, y: (f.height - h) / 2 + g.dy * f.height, width: w, height: h)
            l.shadowPath = CGPath(roundedRect: r, cornerWidth: w / 2, cornerHeight: w / 2, transform: nil)
        }
        core.frame = b; core.cornerRadius = Self.width / 2; core.shadowPath = path
        CATransaction.commit()
        let wasHidden = isHidden
        isHidden = false
        if restartBlink || wasHidden || layer?.animation(forKey: "blink") == nil { startBlinking() }
    }

    func hide() { isHidden = true; layer?.removeAnimation(forKey: "blink") }

    /// Blink period and the lit fraction at its start, matching the system caret's rhythm: about half a second on,
    /// then a fade off and back.
    static let blinkPeriod: CFTimeInterval = 1.06
    static let litFraction: Double = 0.5

    /// Restarts the blink lit. Called on each keystroke or click, so the caret stays solid while typing and first
    /// dims about half a second after the last input.
    private func startBlinking() {
        guard let layer else { return }
        layer.removeAnimation(forKey: "blink")
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = [1, 1, 0, 0, 1]
        a.keyTimes = [0, NSNumber(value: Self.litFraction), 0.6, 0.9, 1]
        a.duration = Self.blinkPeriod
        a.repeatCount = .infinity
        layer.add(a, forKey: "blink")
    }
}

/// A window content view wrapping a hosting view, where `GlowCaret` can add the caret above it: fields clip their
/// subviews, and views added inside a hosting view are never drawn.
public final class GlowCaretHostView: NSView {
    public let content: NSView

    public init(content: NSView) {
        self.content = content
        super.init(frame: content.frame)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    public override func layout() {
        super.layout()
        if content.frame != bounds { content.frame = bounds }
    }
}
