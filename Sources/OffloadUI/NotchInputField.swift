import AppKit
import SwiftUI

/// The notch's request field: a plain AppKit text view in a scroll view. A long request wraps and the field grows a
/// line at a time (its height is `NotchLayout.inputTextHeight`, the surface's too) up to `NotchLayout.maxInputLines`;
/// only past that does it scroll, by whole lines, and the lines scrolled out of view fade out at the top (and at the
/// bottom, when scrolled up) instead of being cut off. The caret's line is kept clear of the fades.
///
/// SwiftUI's vertical `TextField` cannot do this: at its line limit it scrolls inside its own field editor, which no
/// SwiftUI mask reaches, and it cut the top and bottom lines part way.
///
/// Return sends; Option-Return starts a new line, as in a text field. The text wraps 2 pt in from each side (the text
/// container's line fragment padding), which `NotchLayout` measures at.
struct NotchInputField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NotchInputScrollView {
        let scroll = NotchInputScrollView(placeholder: placeholder)
        scroll.textView.delegate = context.coordinator
        scroll.textView.string = text
        return scroll
    }

    func updateNSView(_ scroll: NotchInputScrollView, context: Context) {
        context.coordinator.parent = self
        let tv = scroll.textView
        // The app replaces the text (a suggestion chosen, the field cleared on send); the caret goes to the end. Never
        // while an input method is composing, which owns the text until it commits.
        if tv.string != text, !tv.hasMarkedText() {
            tv.string = text
            tv.textStorage?.setAttributes(tv.baseAttributes, range: NSRange(location: 0, length: (text as NSString).length))
            tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            scroll.keepCaretClear()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NotchInputField
        init(_ parent: NotchInputField) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            // Includes text an input method is still composing, so the surface is sized for what is drawn.
            if parent.text != tv.string { parent.text = tv.string }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            // After the text view's own scrolling, which only brings the caret to the edge, into a fade.
            guard let scroll = (notification.object as? NSView)?.enclosingScrollView as? NotchInputScrollView else { return }
            DispatchQueue.main.async { scroll.keepCaretClear() }
        }

        /// Always the system font. AppKit otherwise carries on in the fallback font of the character before the caret
        /// (PingFang after Chinese), so English typed after it is set, and wraps, differently from what is measured.
        func textView(_ textView: NSTextView, shouldChangeTypingAttributes oldTypingAttributes: [String: Any] = [:],
                      toAttributes newTypingAttributes: [NSAttributedString.Key: Any] = [:]) -> [NSAttributedString.Key: Any] {
            (textView as? NotchTextView)?.baseAttributes ?? newTypingAttributes
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit(); return true
            case #selector(NSResponder.insertTab(_:)):
                textView.window?.selectNextKeyView(nil); return true
            case #selector(NSResponder.insertBacktab(_:)):
                textView.window?.selectPreviousKeyView(nil); return true
            default:
                // Option-Return (`insertNewlineIgnoringFieldEditor:`) inserts a line break as usual.
                return false
            }
        }
    }
}

/// The field's scroll view: no scrollers or background, the text view as its document, and a gradient mask that fades
/// whatever is scrolled out of view above or below.
final class NotchInputScrollView: NSScrollView {
    let textView: NotchTextView
    private let fadeMask = CAGradientLayer()

    /// How far each fade reaches into the field: one line, so a partly scrolled line is never cut off sharply.
    static let fadeHeight = NotchLayout.inputLineHeight

    init(placeholder: String) {
        // TextKit 1, whose line heights (21 pt at 18 pt) are what `NotchLayout` measures.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 2
        layout.addTextContainer(container)
        textView = NotchTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)

        let font = NSFont.systemFont(ofSize: NotchLayout.inputFontSize), color = NSColor(Theme.text)
        textView.baseAttributes = [.font: font, .foregroundColor: color]
        textView.font = font; textView.textColor = color
        textView.typingAttributes = textView.baseAttributes
        textView.placeholder = NSAttributedString(string: placeholder, attributes: [.font: font, .foregroundColor: NSColor(Theme.tertiary)])
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: NotchLayout.inputLineHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel(placeholder)
        textView.setAccessibilityPlaceholderValue(placeholder)

        contentView = NotchInputClipView()
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = false
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .none
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
        documentView = textView

        wantsLayer = true
        layer?.mask = fadeMask
        contentView.postsBoundsChangedNotifications = true
        textView.postsFrameChangedNotifications = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(contentChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        nc.addObserver(self, selector: #selector(contentChanged), name: NSView.frameDidChangeNotification, object: textView)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func tile() {
        super.tile()
        clampScroll()
        updateFade()
    }

    @objc private func contentChanged() {
        clampScroll()
        updateFade()
    }

    /// Whether the text is taller than the field can grow (`NotchLayout.maxInputLines`). Only then does it scroll; text
    /// that fits gets a field tall enough for all of it, and stays put (`NotchInputClipView`).
    var scrolls: Bool { textView.frame.height > NotchLayout.maxInputHeight + 0.5 }

    /// The scroll offset from the top (the text view is flipped, and so is the clip view showing it).
    var offset: CGFloat { contentView.bounds.minY }
    private var maxOffset: CGFloat { scrolls ? max(0, textView.frame.height - contentView.bounds.height) : 0 }
    /// Whether text is scrolled out of view above, and below.
    var fadesTop: Bool { offset > 0.5 }
    var fadesBottom: Bool { offset < maxOffset - 0.5 }

    /// Snaps back when the text shrinks or the field grows past what is left to scroll to.
    private func clampScroll() {
        guard offset > maxOffset else { return }
        scroll(toOffset: maxOffset)
    }

    private func scroll(toOffset y: CGFloat) {
        contentView.scroll(to: NSPoint(x: 0, y: y))
        reflectScrolledClipView(contentView)
    }

    /// Scrolls so the caret's line has a line of room above and below it where there is more text, out of the fades.
    func keepCaretClear() {
        guard textView.selectedRange().length == 0, let line = textView.insertionLineRect() else { return }
        let room = Self.fadeHeight, visible = contentView.bounds
        var y = offset
        if line.minY - room < visible.minY { y = line.minY - room }
        else if line.maxY + room > visible.maxY { y = line.maxY + room - visible.height }
        y = min(max(0, y), maxOffset)
        if abs(y - offset) > 0.5 { scroll(toOffset: y) }
    }

    /// The mask: opaque, fading to clear over `fadeHeight` at an edge with text beyond it.
    private func updateFade() {
        let h = bounds.height
        guard h > 0 else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        let f = min(Self.fadeHeight / h, 0.5)
        let solid = NSColor.black.cgColor, clear = NSColor.clear.cgColor
        // Listed from the top of the field down. The layer's unit space runs bottom-up unless its geometry is flipped.
        var colors = [fadesTop ? clear : solid, solid, solid, fadesBottom ? clear : solid]
        var locations: [NSNumber] = [0, NSNumber(value: Double(f)), NSNumber(value: Double(1 - f)), 1]
        if !(layer?.contentsAreFlipped() ?? false) { colors.reverse(); locations = locations.reversed().map { NSNumber(value: 1 - $0.doubleValue) } }
        fadeMask.colors = colors
        fadeMask.locations = locations
        fadeMask.startPoint = CGPoint(x: 0.5, y: 0); fadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        CATransaction.commit()
    }
}

/// The field's clip view: holds text that fits at the top. Otherwise the text view, bringing the caret into view the
/// moment a request wraps onto another line, scrolls the first line away until the field grows to fit.
private final class NotchInputClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        if let scroll = enclosingScrollView as? NotchInputScrollView, !scroll.scrolls { rect.origin.y = 0 }
        return rect
    }
}

/// The field's text view: draws the placeholder while empty and takes focus when it appears.
final class NotchTextView: NSTextView {
    var placeholder: NSAttributedString?
    /// The field's type: the system font in the text color.
    var baseAttributes: [NSAttributedString.Key: Any] = [:]

    private var focusedOnce = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The field appears when the input opens; typing goes straight to it. Text the app put in it (a suggestion)
        // is selected, as a text field does on focus, so typing replaces it.
        guard window != nil, !focusedOnce else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.focusedOnce, let window = self.window else { return }
            self.focusedOnce = true
            if window.firstResponder !== self { window.makeFirstResponder(self) }
            self.selectAll(nil)
        }
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true   // the placeholder comes and goes with the text
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let placeholder else { return }
        let x = textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0)
        placeholder.draw(with: NSRect(x: x, y: textContainerOrigin.y, width: max(0, bounds.width - 2 * x), height: bounds.height),
                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// Returns the line the caret is on, in this view's coordinates, or nil with no layout.
    func insertionLineRect() -> NSRect? {
        guard let lm = layoutManager, let tc = textContainer else { return nil }
        let length = (string as NSString).length, location = selectedRange().location
        lm.ensureLayout(for: tc)
        var line: NSRect
        // Empty text, or the caret after a final line break: the extra line fragment past the last glyph.
        if location >= length, !lm.extraLineFragmentRect.isEmpty {
            line = lm.extraLineFragmentRect
        } else {
            guard length > 0 else { return nil }
            line = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: min(location, length - 1)), effectiveRange: nil)
        }
        line.origin.y += textContainerOrigin.y
        return line
    }
}
