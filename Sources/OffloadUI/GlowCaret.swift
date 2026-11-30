import AppKit

/// A Spotlight-style text caret for one window (the notch panel or an app window): a white bar in Spotlight's `Lumen`
/// glow, sky blue at the top through mint to amber at the bottom.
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
        caret.place(at: rect, side: GlowCaretView.Side(text: tv.string, location: tv.selectedRange().location, alignment: tv.alignment), restartBlink: restart)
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
        // An empty field has no line to measure: place the caret where its text would start (the left edge, the right
        // edge for a right-aligned field, the middle for a centered one), vertically centered in a field editor or on
        // the first line of a multi-line editor.
        if local == nil {
            let font = tv.font ?? .systemFont(ofSize: 13)
            let h = min(font.ascender - font.descender, tv.bounds.height)
            let inset = tv.textContainerInset.width + (tv.textContainer?.lineFragmentPadding ?? 0)
            let x: CGFloat
            switch tv.alignment {
            case .right: x = tv.bounds.width - inset
            case .center: x = tv.bounds.width / 2
            default: x = inset
            }
            let top = tv.isFlipped ? tv.textContainerInset.height : tv.bounds.height - tv.textContainerInset.height - h
            local = NSRect(x: x, y: tv.isFieldEditor ? (tv.bounds.height - h) / 2 : top, width: 0, height: h)
        }
        guard let r = local, tv.visibleRect.insetBy(dx: -2, dy: -2).contains(NSPoint(x: r.minX, y: r.midY)) else { return nil }
        return host.convert(r, from: tv)
    }
}

/// The caret's view: a white bar with Spotlight's glow. Never hit-tested.
final class GlowCaretView: NSView {
    static let width: CGFloat = 2
    /// Peak opacity of the glow, right beside the bar.
    static let glowOpacity: CGFloat = 0.5
    /// The glow's wide halo reaches further above and below the bar than to the sides (as Spotlight's does): its
    /// vertical width, as a fraction of the bar's height. The tight bloom is the same both ways.
    static let verticalHaloWidth: CGFloat = 0.45
    /// How far past each end of the bar the glow's source extends, as a fraction of the bar's height.
    static let glowOvershoot: CGFloat = 0.04
    /// How far the tight bloom beside the bar fades toward white (0 keeps the spectrum's color).
    static let nearWhite: CGFloat = 0.5

    private let core = CALayer()
    /// The glow: an image of the `Lumen` spectrum under the measured falloff, redrawn when the bar's height or the
    /// screen's scale changes.
    private let halo = CALayer()
    private var haloKey: (height: CGFloat, scale: CGFloat)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(halo)
        // The bar, with a tight white bloom so its edge looks lit.
        core.backgroundColor = .white
        core.shadowColor = .white; core.shadowOpacity = 0.6; core.shadowRadius = 1.2; core.shadowOffset = .zero
        layer?.addSublayer(core)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Where the bar sits relative to the insertion point, so it never covers a glyph: `before` at the start of a
    /// line (including an empty field, where the placeholder starts), `after` at the end, `between` otherwise.
    /// An empty right-aligned field is the exception: its placeholder ends at the insertion point, so the bar goes
    /// `after`, where it will be once typing starts.
    enum Side: Equatable {
        case before, after, between
        /// `location` is in UTF-16 units, as returned by `NSTextView.selectedRange()`.
        init(text: String, location: Int, alignment: NSTextAlignment = .natural) {
            if text.isEmpty, alignment == .right { self = .after; return }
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
        let scale = window?.backingScaleFactor ?? 2
        let h = f.height.rounded()
        if haloKey?.height != h || haloKey?.scale != scale, let g = Self.glowImage(barHeight: h, scale: scale) {
            halo.contents = g.image; halo.contentsScale = scale; haloKey = (h, scale)
        }
        let (padX, padY) = Self.glowPadding(barHeight: h)
        halo.frame = b.insetBy(dx: -padX, dy: -padY)
        core.frame = b; core.cornerRadius = Self.width / 2; core.shadowPath = path
        CATransaction.commit()
        let wasHidden = isHidden
        isHidden = false
        if restartBlink || wasHidden || layer?.animation(forKey: "blink") == nil { startBlinking() }
    }

    /// Returns how far the glow image reaches beyond the bar on each side and above and below, in points.
    static func glowPadding(barHeight h: CGFloat) -> (x: CGFloat, y: CGFloat) {
        ((0.75 * h).rounded(.up), (0.95 * h).rounded(.up))
    }

    /// Renders the glow for a bar `barHeight` points tall at `scale` pixels per point: at each pixel, the `Lumen`
    /// color for its height times the falloff from the bar, horizontally from its sides and vertically from a source
    /// slightly longer than the bar. Row 0 is the top. Returns nil only if the bitmap cannot be made.
    static func glowImage(barHeight h: CGFloat, scale: CGFloat) -> (image: CGImage, pixels: [UInt8], width: Int, height: Int)? {
        guard h > 0, scale > 0 else { return nil }
        let (padX, padY) = glowPadding(barHeight: h)
        let pw = Int(((width + 2 * padX) * scale).rounded()), ph = Int(((h + 2 * padY) * scale).rounded())
        let over = glowOvershoot * h, top = -over, bottom = h + over
        func across(_ u: CGFloat) -> CGFloat { Lumen.falloff.reduce(0) { $0 + $1.weight * exp(-pow(u / ($1.width * h), 2)) } }
        func along(_ y: CGFloat) -> CGFloat {
            // The tight bloom with the same width as across; the halo with its longer vertical reach. Each is a box
            // from `top` to `bottom` blurred by a Gaussian.
            zip(Lumen.falloff, [Lumen.falloff[0].width, verticalHaloWidth]).reduce(0) { sum, l in
                let w = l.1 * h
                return sum + l.0.weight * 0.5 * (erf((y - top) / w) - erf((y - bottom) / w))
            }
        }
        let alongRows = (0..<ph).map { along((CGFloat($0) + 0.5) / scale - padY) }
        let colors = (0..<ph).map { Lumen.rgb(at: ((CGFloat($0) + 0.5) / scale - padY) / h) }
        let us = (0..<pw).map { max(0, abs((CGFloat($0) + 0.5) / scale - padX - width / 2) - width / 2) }
        let acrossCols = us.map(across)
        // Close to the bar the light is whiter, as on Spotlight's: the tight bloom's share, times `nearWhite`.
        let whiteCols = zip(us, acrossCols).map { u, total in
            nearWhite * Lumen.falloff[0].weight * exp(-pow(u / (Lumen.falloff[0].width * h), 2)) / max(total, 0.0001)
        }
        var px = [UInt8](repeating: 0, count: pw * ph * 4)
        for y in 0..<ph {
            let c = colors[y]
            for x in 0..<pw {
                let a = min(glowOpacity * acrossCols[x] * alongRows[y], 1), w = whiteCols[x], i = (y * pw + x) * 4
                func channel(_ v: CGFloat) -> UInt8 { UInt8(((v + (1 - v) * w) * a * 255).rounded()) }
                px[i] = channel(c.r); px[i + 1] = channel(c.g); px[i + 2] = channel(c.b); px[i + 3] = UInt8((a * 255).rounded())
            }
        }
        let image: CGImage? = px.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        return image.map { ($0, px, pw, ph) }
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
