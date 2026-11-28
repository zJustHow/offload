import AppKit

/// The notch's text caret, after Spotlight's: a bright white bar whose edge gives off a soft glow,
/// warm gold below and faintly cool at the top. This is the one place the notch carries a hue, and it is deliberately faint.
///
/// AppKit draws the system caret in private views that cannot be restyled, and SwiftUI's text fields
/// insist on their own field editor, so this does not replace either. It watches the panel's field
/// editor, makes its system caret clear, and keeps a `GlowCaretView` at the insertion point. The caret
/// view lives in the window's content view, not inside the text field, because the field clips its
/// subviews and would cut the glow off.
@MainActor
final class GlowCaret {
    private weak var window: NSWindow?
    private let caret = GlowCaretView()
    private var observers: [NSObjectProtocol] = []
    private var responderObservation: NSKeyValueObservation?
    private weak var watchedClip: NSView?
    private var updatePending = false
    private var restartBlink = false
    /// While a field has focus the caret's position is re-checked every frame or so: SwiftUI moves the
    /// field (opening, resizing, a transition) without telling the text view, so no notification fires.
    private var tracker: Timer?

    init(window: NSWindow) {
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

    func invalidate() {
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        responderObservation = nil
        tracker?.invalidate(); tracker = nil
        caret.hide(); caret.removeFromSuperview()
    }

    /// Coalesced, and run on the next turn: the text view finishes laying out and scrolling first.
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
        guard let window, window.isVisible, window.isKeyWindow, let host = window.contentView,
              let tv = window.firstResponder as? NSTextView, tv.isFieldEditor else {
            caret.hide(); tracker?.invalidate(); tracker = nil; return
        }
        if tracker == nil {
            tracker = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update(restart: false) }
            }
        }
        // Hide the system caret (set every time: the text field may reset its field editor's colors).
        if tv.insertionPointColor != .clear { tv.insertionPointColor = .clear }
        watchScrolling(of: tv)
        guard let rect = Self.caretRect(of: tv, in: host) else { caret.hide(); return }
        if caret.superview !== host || host.subviews.last !== caret { host.addSubview(caret, positioned: .above, relativeTo: nil) }
        caret.place(at: rect, restartBlink: restart)
    }

    /// A long line scrolls inside the field, which moves the caret without changing the selection.
    private func watchScrolling(of tv: NSTextView) {
        guard let clip = tv.superview, clip !== watchedClip else { return }
        watchedClip = clip
        clip.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(restart: false) }
        })
    }

    /// The insertion point in `host`'s coordinates, or nil when there is a selection rather than a
    /// caret, or the caret has scrolled out of the field.
    static func caretRect(of tv: NSTextView, in host: NSView) -> NSRect? {
        let sel = tv.selectedRange()
        guard sel.location != NSNotFound, sel.length == 0 else { return nil }
        var local: NSRect?
        if !tv.string.isEmpty, let window = tv.window {
            let screen = tv.firstRect(forCharacterRange: sel, actualRange: nil)
            if screen.height > 0 { local = tv.convert(window.convertFromScreen(screen), from: nil) }
        }
        // An empty field has no line to measure; the caret sits at the start of where text would go.
        if local == nil {
            let font = tv.font ?? .systemFont(ofSize: 13)
            let h = min(font.ascender - font.descender, tv.bounds.height)
            let x = tv.textContainerInset.width + (tv.textContainer?.lineFragmentPadding ?? 0)
            local = NSRect(x: x, y: (tv.bounds.height - h) / 2, width: 0, height: h)
        }
        guard let r = local, tv.visibleRect.insetBy(dx: -2, dy: -2).contains(NSPoint(x: r.minX, y: r.midY)) else { return nil }
        return host.convert(r, from: tv)
    }
}

/// A white bar with a soft warm glow around it. Click-through; it only draws.
final class GlowCaretView: NSView {
    static let width: CGFloat = 2
    /// The glow, after Spotlight's caret: a warm gold light that is strongest along the lower half of
    /// the bar, a faint warm white hugging it, and a hint of cool blue-white at the top. Each is a soft
    /// shape wider than the bar (a 2-pt line's own shadow is too faint to see), blurred by `radius`;
    /// `dy` nudges it up (positive) or down, as a share of the bar's height.
    static let glow: [(r: CGFloat, g: CGFloat, b: CGFloat, opacity: Float, radius: CGFloat, width: CGFloat, dy: CGFloat)] = [
        (0.70, 0.86, 1.00, 0.45, 4, 5, 0.28),
        (1.00, 0.96, 0.84, 0.55, 3, 4, 0),
        (1.00, 0.80, 0.42, 0.95, 5, 7, -0.22),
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
        // The bar itself, with a tight white bloom so its edge looks lit.
        core.backgroundColor = .white
        core.shadowColor = .white; core.shadowOpacity = 0.9; core.shadowRadius = 1.5; core.shadowOffset = .zero
        layer?.addSublayer(core)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func place(at rect: NSRect, restartBlink: Bool) {
        // Just right of the insertion point, so the bar clears the last letter.
        let f = NSRect(x: rect.minX.rounded() + 0.5, y: rect.minY, width: Self.width, height: rect.height)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        frame = f
        let b = CGRect(origin: .zero, size: f.size)
        let path = CGPath(roundedRect: b, cornerWidth: Self.width / 2, cornerHeight: Self.width / 2, transform: nil)
        for (l, g) in zip(halos, Self.glow) {
            // Each glow is a soft capsule around the bar, nudged up or down by a share of its height.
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

    /// How long one blink takes, and how long the caret stays lit at the start of each: the system
    /// caret's rhythm, about half a second on, then a soft fade off and back.
    static let blinkPeriod: CFTimeInterval = 1.06
    static let litFraction: Double = 0.5

    /// Starts at once, lit: each keystroke or click restarts it, so the caret holds still while you
    /// type and first dims about half a second after the last one, as the system caret does.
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
